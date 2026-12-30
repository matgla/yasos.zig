from argparse import Namespace
import ast
import importlib.util
import os
import re
import shlex
import shutil
import subprocess
from pathlib import Path
import sys

import pytest


REPO_ROOT = Path(__file__).resolve().parent.parent
MODULE_PATH = REPO_ROOT / "scripts" / "remote_smoke_tui.py"


def _load_remote_smoke_tui():
    module_name = "test_remote_smoke_tui_module"
    spec = importlib.util.spec_from_file_location(module_name, MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    assert spec is not None and spec.loader is not None
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module


remote_smoke_tui = _load_remote_smoke_tui()


def _default_args(**overrides):
    values = {
        "test_retries": None,
        "with_gcc_torture": None,
        "smoke_tcc_opt_level": None,
        "gcc_test_suite_only": False,
        "profile": False,
        "extra_tcc_cflags": None,
        "pytest_args": None,
        "tests": None,
        "log_cli_level": None,
        "rerun_failed": False,
    }
    values.update(overrides)
    return Namespace(**values)


class _FakeClock:
    def __init__(self):
        self.now = 1000.0

    def __call__(self):
        return self.now

    def advance(self, seconds):
        self.now += seconds


def _tailer(tmp_path, monkeypatch, stream_after=30.0):
    """A tailer over *tmp_path* whose emitted lines land in the returned list."""
    emitted = []
    monkeypatch.setattr(remote_smoke_tui, "_emit", emitted.append)
    clock = _FakeClock()
    tailer = remote_smoke_tui._LogTailer(tmp_path, stream_after=stream_after, clock=clock)
    # Streaming only starts once the remote pytest phase does; every test here
    # is about what happens after that point.
    tailer.note_output("==== test session starts ====")
    return tailer, clock, emitted


def _write_log(tmp_path, name, text, mtime):
    path = tmp_path / name
    path.write_text(text, encoding="utf-8")
    os.utime(path, (mtime, mtime))
    return path


def test_log_tailer_stays_quiet_for_a_fast_test(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)

    _write_log(tmp_path, "fast.txt", "prompt\n", mtime=10.0)
    tailer.poll()
    clock.advance(10.0)
    tailer.poll()

    # Only the "fetched" note; the transcript itself is not replayed.
    assert emitted == [f"[log sync] 1 new log(s) fetched (1 total in {tmp_path})"]


def test_log_tailer_streams_the_stuck_test_log(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)

    _write_log(tmp_path, "stuck.txt", "tcc 31_args.c\n", mtime=10.0)
    tailer.poll()
    emitted.clear()

    clock.advance(30.0)
    tailer.poll()
    assert emitted[0] == "[log tail] stuck.txt still running after 30.0s; streaming its log"
    assert emitted[1] == "  | tcc 31_args.c"

    # Output appended while the test is still running is streamed as it lands.
    emitted.clear()
    _write_log(tmp_path, "stuck.txt", "tcc 31_args.c\npartial output\n", mtime=45.0)
    clock.advance(5.0)
    tailer.poll()
    assert emitted == ["  | partial output"]


def test_log_tailer_replays_only_the_last_context_lines(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)
    lines = [f"line {index}" for index in range(200)]

    _write_log(tmp_path, "stuck.txt", "\n".join(lines) + "\n", mtime=10.0)
    tailer.poll()
    emitted.clear()
    clock.advance(30.0)
    tailer.poll()

    context = remote_smoke_tui.LOG_STREAM_CONTEXT_LINES
    assert emitted[1] == f"[log tail] ... {200 - context} earlier line(s) omitted"
    assert emitted[2:] == [f"  | line {index}" for index in range(200 - context, 200)]


def test_log_tailer_reports_a_log_that_stopped_growing(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)

    _write_log(tmp_path, "stuck.txt", "tcc 31_args.c\n", mtime=10.0)
    tailer.poll()
    clock.advance(30.0)
    tailer.poll()
    emitted.clear()

    clock.advance(remote_smoke_tui.LOG_STREAM_IDLE_NOTICE_SECONDS)
    tailer.poll()

    assert emitted == ["[log tail] stuck.txt: no new output, 1m30s in flight"]


def test_log_tailer_follows_the_newest_log_and_drops_the_previous_one(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)

    _write_log(tmp_path, "first.txt", "first test\n", mtime=10.0)
    tailer.poll()
    clock.advance(30.0)
    tailer.poll()

    # The next test opens its own log, so the first one is no longer in flight.
    _write_log(tmp_path, "second.txt", "second test\n", mtime=60.0)
    clock.advance(5.0)
    tailer.poll()
    emitted.clear()

    # Late writes to the finished test's log must not be streamed...
    _write_log(tmp_path, "first.txt", "first test\nteardown\n", mtime=61.0)
    clock.advance(5.0)
    _write_log(tmp_path, "second.txt", "second test\nstill going\n", mtime=70.0)
    tailer.poll()
    assert emitted == []

    # ...and once the second test is the stuck one, it streams instead.
    clock.advance(30.0)
    tailer.poll()
    assert emitted[0].startswith("[log tail] second.txt still running")
    assert emitted[1:] == ["  | second test", "  | still going"]


def test_log_tailer_announces_each_new_log_once(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch)

    _write_log(tmp_path, "first.txt", "first\n", mtime=10.0)
    tailer.poll()
    clock.advance(5.0)
    tailer.poll()
    _write_log(tmp_path, "second.txt", "second\n", mtime=20.0)
    clock.advance(5.0)
    tailer.poll()

    assert emitted == [
        f"[log sync] 1 new log(s) fetched (1 total in {tmp_path})",
        f"[log sync] 1 new log(s) fetched (2 total in {tmp_path})",
    ]


def test_log_tailer_streaming_can_be_disabled(tmp_path, monkeypatch):
    tailer, clock, emitted = _tailer(tmp_path, monkeypatch, stream_after=0.0)

    _write_log(tmp_path, "stuck.txt", "tcc 31_args.c\n", mtime=10.0)
    tailer.poll()
    emitted.clear()
    clock.advance(600.0)
    tailer.poll()

    assert emitted == []
    assert tailer.streaming is False


def test_log_tailer_ignores_logs_already_in_the_run_directory(tmp_path, monkeypatch):
    """The run directory is created remotely after flashing and its number is one
    past the highest existing run, so anything already in the local mirror under
    that number predates this run (a remote whose logs/ was wiped by hand and
    renumbered) and must not be mistaken for the in-flight test."""
    _write_log(tmp_path, "previous_run.txt", "old transcript\n", mtime=10.0)

    emitted = []
    monkeypatch.setattr(remote_smoke_tui, "_emit", emitted.append)
    clock = _FakeClock()
    tailer = remote_smoke_tui._LogTailer(tmp_path, stream_after=30.0, clock=clock)

    tailer.poll()
    clock.advance(600.0)
    tailer.poll()

    assert emitted == []
    assert tailer.streaming is False
    assert tailer.enabled is False


def test_log_tailer_starts_streaming_when_the_run_directory_fills(tmp_path, monkeypatch):
    """A file appearing in this run's directory is itself the signal that the
    remote is past flashing and into pytest -- no session banner needed."""
    emitted = []
    monkeypatch.setattr(remote_smoke_tui, "_emit", emitted.append)
    clock = _FakeClock()
    tailer = remote_smoke_tui._LogTailer(tmp_path, stream_after=30.0, clock=clock)

    tailer.poll()
    clock.advance(600.0)
    _write_log(tmp_path, "current.txt", "tcc 31_args.c\n", mtime=700.0)
    tailer.poll()
    assert tailer.enabled is True
    emitted.clear()

    clock.advance(30.0)
    tailer.poll()

    assert emitted[0] == "[log tail] current.txt still running after 30.0s; streaming its log"
    assert emitted[1:] == ["  | tcc 31_args.c"]


def test_apply_runtime_pytest_overrides_keeps_log_stream_after_out_of_the_cache():
    config = remote_smoke_tui.apply_runtime_pytest_overrides(
        dict(remote_smoke_tui.DEFAULT_CONFIG),
        _default_args(log_stream_after=5.0),
    )

    assert config["log_stream_after"] == 5.0
    assert "log_stream_after" not in remote_smoke_tui.DEFAULT_CONFIG


def test_apply_runtime_pytest_overrides_sets_keep_runs():
    config = remote_smoke_tui.apply_runtime_pytest_overrides(
        dict(remote_smoke_tui.DEFAULT_CONFIG),
        _default_args(keep_runs=3),
    )

    assert config["keep_runs"] == 3


def test_optimize_override_builds_a_debug_kernel_over_a_release_rootfs():
    """`--optimize Debug` is the kernel's alone: `--debug` would also rebuild the
    rootfs with -g and TCC_DEBUG, which is different firmware from the one the
    smoke runs test. It is a property of one run and never reaches the cache."""
    cached = dict(remote_smoke_tui.DEFAULT_CONFIG)
    config = remote_smoke_tui.apply_runtime_pytest_overrides(
        cached, _default_args(optimize="Debug"),
    )

    assert remote_smoke_tui.effective_optimize(config, debug=False) == "Debug"
    assert cached["optimize"] == remote_smoke_tui.DEFAULT_CONFIG["optimize"]
    untouched = remote_smoke_tui.apply_runtime_pytest_overrides(cached, _default_args())
    assert remote_smoke_tui.effective_optimize(untouched, debug=False) == cached["optimize"]


def test_optimize_flag_takes_only_zigs_modes(monkeypatch):
    assert _parse(monkeypatch, "--optimize", "Debug").optimize == "Debug"
    assert _parse(monkeypatch, "--flash-only").optimize is None
    with pytest.raises(SystemExit):
        _parse(monkeypatch, "--optimize", "RelWithDebInfo")


def test_run_directories_live_outside_the_rsynced_repo_tree():
    """The repo is rsynced with --delete and excludes only the work dir, so a
    runs root under $remote_repo is wiped at the start of every run -- which
    silently hands the previous run's number back and overwrites it. Measured:
    run 2 allocated id 1 again and destroyed run 1."""
    runs_root = remote_smoke_tui.remote_runs_root(
        {"remote_repo_path": "~/yasos-remote-smoke"}
    )

    assert runs_root == f"~/yasos-remote-smoke/{remote_smoke_tui.REMOTE_WORK_DIR_NAME}/logs"
    # The exclude that keeps it alive, asserted from the same constant the
    # rsync builds its argument from.
    assert remote_smoke_tui.REMOTE_WORK_DIR_NAME in runs_root


def test_allocate_remote_run_id_takes_the_next_number(monkeypatch):
    """The remote prints one number; anything else is a broken run directory and
    must not silently become run 0, which would overwrite an existing run."""
    class _Completed:
        returncode = 0
        stdout = "7\n"
        stderr = ""

    monkeypatch.setattr(remote_smoke_tui.subprocess, "run", lambda *a, **k: _Completed())
    config = dict(remote_smoke_tui.DEFAULT_CONFIG, ssh_target="pi@rig")

    assert remote_smoke_tui.allocate_remote_run_id(config) == 7

    class _Garbage(_Completed):
        stdout = "mkdir: permission denied\n"

    monkeypatch.setattr(remote_smoke_tui.subprocess, "run", lambda *a, **k: _Garbage())
    with pytest.raises(remote_smoke_tui.RunnerError):
        remote_smoke_tui.allocate_remote_run_id(config)


def test_apply_runtime_pytest_overrides_sets_smoke_tcc_opt_level():
    config = remote_smoke_tui.apply_runtime_pytest_overrides(
        dict(remote_smoke_tui.DEFAULT_CONFIG),
        _default_args(smoke_tcc_opt_level="-O1"),
    )

    assert config["smoke_tcc_opt_level"] == "-O1"


def test_default_smoke_tcc_opt_levels_cover_the_whole_matrix():
    # Remote smoke is the only place the suites meet real silicon, so a level
    # missing from the default is a level the board never proves.
    assert remote_smoke_tui.DEFAULT_CONFIG["smoke_tcc_opt_level"] == "-O0 -O1 -O2"


def test_normalize_smoke_tcc_opt_levels_accepts_every_spelling():
    normalize = remote_smoke_tui.normalize_smoke_tcc_opt_levels

    assert normalize("-O1") == "-O1"
    assert normalize("O1") == "-O1"
    assert normalize("1") == "-O1"
    assert normalize("all") == "-O0 -O1 -O2"
    assert normalize("-O0,-O2") == "-O0 -O2"
    assert normalize(" -O2  -O0 ") == "-O2 -O0"
    # Duplicates collapse rather than running the same level twice.
    assert normalize("-O1 -O1") == "-O1"
    assert normalize("") == ""


def test_normalize_smoke_tcc_opt_levels_rejects_unsupported_levels():
    for value in ("-O3", "-Os", "junk"):
        try:
            remote_smoke_tui.normalize_smoke_tcc_opt_levels(value)
        except ValueError:
            continue
        raise AssertionError(f"{value!r} should not be accepted as an -O level")


def test_opt_level_flag_absorbs_space_separated_values():
    # argparse reads a bare "-O1" as an option, not a value, so the documented
    # spelling only works because the folder rewrites it first.
    fold = remote_smoke_tui.fold_smoke_tcc_opt_level_args

    assert fold(["--smoke-tcc-opt-level", "-O1"]) == ["--smoke-tcc-opt-levels=-O1"]
    assert fold(["--smoke-tcc-opt-levels", "-O0", "-O2"]) == ["--smoke-tcc-opt-levels=-O0 -O2"]
    # Absorbing stops at the next flag, and at a value meant for another one.
    assert fold(["--smoke-tcc-opt-levels", "-O1", "--tests", "a.py"]) == [
        "--smoke-tcc-opt-levels=-O1",
        "--tests",
        "a.py",
    ]
    # A level-shaped but unsupported value is still absorbed, so the type
    # function rejects it by name instead of argparse calling it an unknown
    # option.
    assert fold(["--smoke-tcc-opt-levels", "-O9"]) == ["--smoke-tcc-opt-levels=-O9"]
    assert fold(["--run-cached"]) == ["--run-cached"]


def _parse(monkeypatch, *argv):
    monkeypatch.setattr(sys, "argv", ["remote_smoke_tui.py", *argv])
    return remote_smoke_tui.parse_args()


def test_short_opt_level_flag_is_spelled_like_the_compilers(monkeypatch):
    assert _parse(monkeypatch, "--stream", "-O0").smoke_tcc_opt_level == "-O0"
    assert _parse(monkeypatch, "-O", "1").smoke_tcc_opt_level == "-O1"
    assert _parse(monkeypatch, "-Oall").smoke_tcc_opt_level == "-O0 -O1 -O2"
    # Not given at all leaves the cached selection in charge.
    assert _parse(monkeypatch, "--stream").smoke_tcc_opt_level is None


def test_repeated_opt_level_flags_add_levels(monkeypatch):
    # The flag picks which levels run, so repeating it is a union, not the
    # compiler's last-one-wins.
    assert _parse(monkeypatch, "-O0", "-O2").smoke_tcc_opt_level == "-O0 -O2"
    assert _parse(monkeypatch, "-O2", "-O0", "-O2").smoke_tcc_opt_level == "-O2 -O0"
    assert _parse(monkeypatch, "--smoke-tcc-opt-levels", "-O1", "-O0").smoke_tcc_opt_level == "-O1 -O0"


def test_short_opt_level_flag_rejects_unsupported_levels(monkeypatch):
    with pytest.raises(SystemExit):
        _parse(monkeypatch, "-O3")


def test_merge_config_keeps_a_multi_level_selection():
    merged = remote_smoke_tui.merge_config({"smoke_tcc_opt_level": "0,2"})

    assert merged["smoke_tcc_opt_level"] == "-O0 -O2"


def test_merge_config_falls_back_when_the_cached_level_is_unusable():
    merged = remote_smoke_tui.merge_config({"smoke_tcc_opt_level": "-O9"})

    assert merged["smoke_tcc_opt_level"] == remote_smoke_tui.SMOKE_TCC_ALL_OPT_LEVELS


def test_legacy_cache_migrates_the_old_single_level_default():
    migrated, notes = remote_smoke_tui.migrate_cached_config({"smoke_tcc_opt_level": "-O0"})

    assert migrated["smoke_tcc_opt_level"] == "-O0 -O1 -O2"
    assert migrated["config_version"] == remote_smoke_tui.CONFIG_VERSION
    assert notes


def test_migration_leaves_a_deliberately_chosen_level_alone():
    # -O1 differs from the old default, so somebody picked it on purpose.
    migrated, notes = remote_smoke_tui.migrate_cached_config({"smoke_tcc_opt_level": "-O1"})

    assert migrated["smoke_tcc_opt_level"] == "-O1"
    assert notes == []

    # And once migrated, -O0 stays -O0: the migration runs once, not per run.
    current, notes = remote_smoke_tui.migrate_cached_config(
        {"smoke_tcc_opt_level": "-O0", "config_version": remote_smoke_tui.CONFIG_VERSION}
    )

    assert current["smoke_tcc_opt_level"] == "-O0"
    assert notes == []


def test_cycle_smoke_tcc_opt_levels_survives_a_custom_selection():
    cycle = remote_smoke_tui.cycle_smoke_tcc_opt_levels

    assert cycle("-O0 -O1 -O2", 1) == "-O0"
    assert cycle("-O0", -1) == "-O0 -O1 -O2"
    # A combination the presets do not list (or a corrupt value) lands on the
    # default rather than raising out of the TUI's key handler.
    assert cycle("-O0 -O2", 1) == "-O0 -O1 -O2"
    assert cycle("junk", 1) == "-O0 -O1 -O2"


def test_collect_smoke_tests_exports_selected_smoke_opt_level(monkeypatch):
    captured = {}

    class CompletedProcess:
        returncode = 0
        stdout = "tests/smoke/tcc_suite_test.py::test_run_gcc_compile_torture_suite[gcc_compile/example[-O1]]\n"
        stderr = ""

    def fake_run(cmd, cwd, env, text, stdout, stderr, check):
        captured["cmd"] = cmd
        captured["cwd"] = cwd
        captured["env"] = env
        return CompletedProcess()

    monkeypatch.setattr(remote_smoke_tui.subprocess, "run", fake_run)

    collected = remote_smoke_tui.collect_smoke_tests(["tests/smoke", "-m", "gcc_torture"], True, "-O1")

    assert collected == [
        "tests/smoke/tcc_suite_test.py::test_run_gcc_compile_torture_suite[gcc_compile/example[-O1]]"
    ]
    assert captured["cwd"] == remote_smoke_tui.REPO_ROOT
    assert captured["env"]["YASOS_SMOKE_ENABLE_GCC_TORTURE"] == "1"
    assert captured["env"]["YASOS_SMOKE_TCC_OPT_LEVELS"] == "-O1"

def _shell_script_literals():
    """Every embedded shell script in remote_smoke_tui.py, as AST nodes."""
    source = MODULE_PATH.read_text()
    tree = ast.parse(source)
    # A Constant inside an f-string is one piece of it, not a literal of its own.
    nested = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.JoinedStr):
            nested.update(id(child) for child in ast.walk(node) if child is not node)
    for node in ast.walk(tree):
        if isinstance(node, (ast.Constant, ast.JoinedStr)) and id(node) not in nested:
            segment = ast.get_source_segment(source, node) or ""
            if "set -euo pipefail" in segment:
                yield node.lineno, segment


def test_embedded_shell_scripts_are_raw_strings():
    """Shell text must reach bash exactly as written.

    A plain Python literal expands its own escapes first, so a `\\n` written
    inside a shell comment becomes a real newline and splits the comment: the
    tail lands in the script as a command, and `set -e` then kills the script.
    Raw literals hand `\\` straight to the shell, where printf and line
    continuations want it anyway.
    """
    literals = list(_shell_script_literals())
    assert literals, "no shell scripts found -- has the marker line changed?"
    plain = [line for line, segment in literals
             if "r" not in re.match(r"[rRfFbB]*", segment).group(0).lower()]
    assert plain == [], f"non-raw shell script literals at lines {plain}"


def test_remote_connect_script_survives_bash():
    """The connect script's comments stay comments, and it reaches miniterm."""
    captured = {}
    original = remote_smoke_tui.run_remote_tty_script
    try:
        remote_smoke_tui.run_remote_tty_script = lambda config, script, *a, **k: captured.setdefault("script", script)
        remote_smoke_tui.run_remote_connect({"serial_device": "/dev/ttyACM0"})
    finally:
        remote_smoke_tui.run_remote_tty_script = original

    script = captured["script"]
    assert r"command + '\n'" in script, "the comment's \\n was expanded by Python"

    # Run it for real, with the one line that would take over the terminal stubbed.
    probe = script.replace("exec python3 -m serial.tools.miniterm", "echo REACHED #")
    completed = subprocess.run(["bash", "-lc", probe], text=True, capture_output=True)
    assert completed.returncode == 0, completed.stderr
    assert "REACHED" in completed.stdout
    assert "command not found" not in completed.stderr



def test_record_tty_session_writes_keys_and_output(tmp_path):
    """Both directions land in the cast, in order, and the session still works."""
    import json

    keys_r, keys_w = os.pipe()
    screen_r, screen_w = os.pipe()
    os.write(keys_w, b"hello\r")
    os.close(keys_w)
    cast = tmp_path / "sessions" / "s.cast"
    status = remote_smoke_tui.record_tty_session(
        ["sh", "-c", 'read x; echo "got $x"'], cast, title="t",
        stdin_fd=keys_r, stdout_fd=screen_w)
    os.close(screen_w)
    shown = os.read(screen_r, 65536).decode()
    os.close(keys_r)
    os.close(screen_r)

    assert status == 0
    assert "got hello" in shown
    header, *events = [json.loads(line) for line in cast.read_text(encoding="utf-8").splitlines()]
    assert header["version"] == 2 and header["title"] == "t"
    assert [e[2] for e in events if e[1] == "i"] == ["hello\r"]
    printed = "".join(e[2] for e in events if e[1] == "o")
    assert printed == shown
    assert [e[0] for e in events] == sorted(e[0] for e in events)


def test_connect_with_record_goes_through_the_recorder(tmp_path, monkeypatch):
    seen = {}
    monkeypatch.setattr(remote_smoke_tui, "record_tty_session",
                        lambda cmd, path, **kw: seen.update(cmd=cmd, path=path) or 0)
    monkeypatch.setattr(remote_smoke_tui, "run_remote_tty_script",
                        lambda *a: pytest.fail("the plain console ran instead"))
    monkeypatch.setattr(remote_smoke_tui, "ensure_remote_rig_tool", lambda config: None)
    config = {"serial_device": "/dev/ttyACM0", "ssh_port": 22, "ssh_identity_file": "",
              "ssh_target": "pi", "remote_repo_path": "~/yasos_remote_smoke"}
    remote_smoke_tui.run_remote_connect(config, record=tmp_path / "s.cast")
    assert seen["path"] == tmp_path / "s.cast"
    assert seen["cmd"][:2] == ["ssh", "-t"] and "miniterm" in seen["cmd"][-1]


def _board_config(**overrides):
    config = {"ssh_port": 22, "ssh_identity_file": "", "ssh_target": "pi",
              "remote_repo_path": "~/yasos_remote_smoke", "board": "pimoroni_pico_plus2_and_vga"}
    config.update(overrides)
    return config


def test_remote_board_prefix_holds_the_configured_board(monkeypatch):
    monkeypatch.setattr(remote_smoke_tui, "ensure_remote_rig_tool", lambda config: None)
    prefix = remote_smoke_tui.remote_board_prefix(_board_config(rig_board="b"), "reset")
    line = " ".join(prefix)
    assert line.startswith('python3 "$HOME"/yasos_remote_smoke/scripts/rig/boards.py run ')
    assert "--board b" in line and "--pool dev" in line
    assert "--type pimoroni_pico_plus2_and_vga" in line
    assert "--keeps-state" in line and prefix[-1] == "--"
    # Without a board: auto. A command that may flash unrecorded drops the records.
    prefix = remote_smoke_tui.remote_board_prefix(_board_config(), "rescue", keeps_state=False)
    assert "--board auto" in " ".join(prefix) and "--keeps-state" not in prefix


def test_tty_board_command_keeps_the_whole_script_under_the_lock(monkeypatch):
    """ssh joins its arguments into one line: the script must be one quoted word,
    or everything after its first line would run in the login shell, unlocked."""
    monkeypatch.setattr(remote_smoke_tui, "ensure_remote_rig_tool", lambda config: None)
    script = "set -euo pipefail\necho one\necho 'two'\n"
    cmd = remote_smoke_tui.remote_tty_board_command(_board_config(), script, "console")
    run = cmd.index("run")
    assert cmd[run + 1:].count("--") >= 1 and cmd[-3:-1] == ["bash", "-lc"]
    assert shlex.split(cmd[-1]) == [script]


def test_smoke_script_uses_the_boards_probe_uart_power_and_records():
    script = _smoke_script()
    assert 'artifact_state_dir="${YASOS_BOARD_STATE:-$remote_work_dir/.artifact-state}"' in script
    assert "serial_device=${serial_device:-${SERIAL_DEVICE:-}}" in script
    assert '"$(cat "$dev/serial" 2>/dev/null)" != "$YASOS_PROBE_SERIAL"' in script
    assert "rig_power_ports=$YASOS_POWER_PORTS" in script


@pytest.fixture
def colour_off():
    """Leave the module's colour flag as it was; every test here sets it."""
    previous = remote_smoke_tui.colour_enabled()
    yield
    remote_smoke_tui.set_colour_mode("always" if previous else "never")


def test_colour_mode_never_leaves_every_line_untouched(colour_off):
    remote_smoke_tui.set_colour_mode("never")
    assert remote_smoke_tui._step("[1/4] Building") == "[1/4] Building"
    assert remote_smoke_tui.highlight_remote_line("ERROR: nope\n") == "ERROR: nope\n"
    assert remote_smoke_tui.colour_enabled() is False


def test_colour_mode_auto_honours_no_color(colour_off, monkeypatch):
    monkeypatch.setenv("NO_COLOR", "1")
    monkeypatch.setenv("FORCE_COLOR", "1")
    remote_smoke_tui.set_colour_mode("auto")
    assert remote_smoke_tui.colour_enabled() is False


def test_colour_mode_auto_honours_force_color(colour_off, monkeypatch):
    monkeypatch.delenv("NO_COLOR", raising=False)
    monkeypatch.setenv("FORCE_COLOR", "1")
    remote_smoke_tui.set_colour_mode("auto")
    assert remote_smoke_tui.colour_enabled() is True


def test_highlight_classifies_the_remote_lines_it_relays(colour_off):
    remote_smoke_tui.set_colour_mode("always")
    red = remote_smoke_tui.highlight_remote_line("ERROR: flashing failed after 4 attempts\n")
    yellow = remote_smoke_tui.highlight_remote_line("WARNING: no debug probe\n")
    green = remote_smoke_tui.highlight_remote_line("OK: flashed\n")
    assert red.startswith("\033[1;31m") and red.endswith("\033[0m\n")
    assert yellow.startswith("\033[33m")
    assert green.startswith("\033[32m")
    # A verdict word inside a sentence is not a verdict.
    assert remote_smoke_tui.highlight_remote_line("NOT OK yet\n") == "NOT OK yet\n"


def test_highlight_never_paints_over_output_that_coloured_itself(colour_off):
    """pytest --color=yes and --stream both emit escapes; those lines pass through.

    Wrapping them again would nest a reset inside the runner's own sequence and
    turn the per-case block into a mess of half-terminated colours.
    """
    remote_smoke_tui.set_colour_mode("always")
    line = "tests/smoke/shell_test.py::test_echo \033[32mPASSED\033[0m [1/9] 0.42s\n"
    assert remote_smoke_tui.highlight_remote_line(line) == line


def test_highlight_keeps_the_line_ending(colour_off):
    """The reset goes before the newline, or every coloured line eats its break."""
    remote_smoke_tui.set_colour_mode("always")
    assert remote_smoke_tui.highlight_remote_line("ERROR: x\n").endswith("\033[0m\n")
    assert remote_smoke_tui.highlight_remote_line("ERROR: x").endswith("\033[0m")
    assert remote_smoke_tui.highlight_remote_line("\n") == "\n"


def test_remote_script_reads_every_positional_it_is_given():
    """The reflash flag is positional argument 31; the shift must match.

    A mismatch here does not fail loudly -- the extra argument would silently
    become the first pytest path and the run would collect the wrong tests.
    """
    source = MODULE_PATH.read_text()
    assert "console_baudrate=${30}\nreflash=${31}\nshift 31\n" in source
    start = source.index("    remote_args = [")
    end = source.index("    ]\n", start)
    entries = [line.strip() for line in source[start:end].splitlines()[1:] if line.strip()]
    assert entries[-1] == "*pytest_args,"
    assert entries[-2] == '"1" if reflash else "0",'
    assert entries[-3] == "str(board.console_baudrate),"
    assert len(entries) - 1 == 31


def _smoke_script() -> str:
    source = MODULE_PATH.read_text()
    start = source.index('remote_script = r"""set -euo pipefail\nremote_repo=$1\nremote_work_dir=$2')
    body_start = source.index('r"""', start) + 4
    return source[body_start:source.index('"""', body_start)]


def test_erase_chunk_lines_are_hidden_and_progress_is_not():
    assert remote_smoke_tui.is_flash_noise("Info :   Erase chunk: 0x00100000 -> 0x0011ffff\n")
    assert not remote_smoke_tui.is_flash_noise(
        "Writing rootfs: 3.0/14.6 MiB (20%), 210 KiB/s, 14s elapsed, ETA 56s\n")
    assert not remote_smoke_tui.is_flash_noise(
        "Erasing rootfs: 3.0/14.6 MiB (20%), 250 KiB/s, 12s elapsed, ETA 46s\n")
    assert not remote_smoke_tui.is_flash_noise("Warn : Adding extra erase range, 0x10f99800 .. 0x10f99fff\n")
    assert remote_smoke_tui.is_flash_noise("Error: checksum mismatch\n")
    assert not remote_smoke_tui.is_flash_noise(
        "Error: rootfs: flash at 0x10130000 differs from the image after programming\n")


FLASH_PREP = REPO_ROOT / "scripts" / "openocd" / "yasos_flash_prep.sh"
FLASH_TCL = REPO_ROOT / "scripts" / "openocd" / "yasos_flash.tcl"


def test_flash_prep_splits_the_rootfs_into_64k_parts(tmp_path):
    """yasos_flash_delta takes block i at ADDR + i * 64 KiB: the parts must be the
    image's 64 KiB pieces in order, the last one short."""
    rootfs = tmp_path / "rootfs.img"
    data = bytes(range(256)) * (3 * 256 + 16)
    rootfs.write_bytes(data)
    subprocess.run([str(FLASH_PREP), str(tmp_path / "prep"), "rootfs", str(rootfs), "0x10120000"],
                   check=True)
    delta = (tmp_path / "prep" / "delta.tcl").read_text()
    assert f"source {{{FLASH_TCL}}}" in delta
    parts = re.findall(r"\{(\S+/rootfs/part\.\d{4})\}", delta)
    assert [Path(p).name for p in parts] == ["part.0000", "part.0001", "part.0002", "part.0003"]
    assert b"".join(Path(p).read_bytes() for p in parts) == data
    assert [Path(p).stat().st_size for p in parts] == [65536, 65536, 65536, 4096]
    assert f"yasos_flash_delta rootfs {{{rootfs}}} 0x10120000 $yasos_ff" in delta
    assert (tmp_path / "prep" / "ff256.bin").read_bytes() == b"\xff" * 256


def test_flash_prep_without_images_still_gives_the_ff_page(tmp_path):
    subprocess.run([str(FLASH_PREP), str(tmp_path / "prep")], check=True)
    delta = (tmp_path / "prep" / "delta.tcl").read_text()
    assert "proc yasos_flash_images {} {" in delta
    assert "yasos_flash_delta" not in delta
    assert (tmp_path / "prep" / "ff256.bin").read_bytes() == b"\xff" * 256


# OpenOCD's commands, recorded: blocks listed in ::differs fail their checksum until
# written, writes and erases are logged with their address and size.
_OPENOCD_STUBS = r"""
proc ms {} { return 0 }
proc echo {msg} { puts "ECHO $msg" }
proc mww {addr value} {}
proc read_memory {addr width count} { return 0x6000720c }
set ::written {}
proc flash {cmd args} {
    if {$cmd eq "erase_address"} {
        puts [format "ERASE 0x%08x %d" [lindex $args 1] [lindex $args 2]]
    } elseif {$cmd eq "write_image"} {
        lassign $args f a
        if {[file size $f] != 256} {
            puts [format "WRITE 0x%08x %d" $a [file size $f]]
            for {set o 0} {$o < [file size $f]} {incr o 0x10000} { lappend ::written [expr {$a + $o}] }
        }
    }
}
proc verify_image_checksum {f addr args} {
    set i [expr {($addr - 0x10120000) / 0x10000}]
    if {$i in $::differs && ($addr ni $::written)} { error "checksum mismatch" }
}
"""


def _run_flash_delta(tmp_path, blocks: int, differs: list[int]) -> str:
    shell = shutil.which("jimsh") or shutil.which("tclsh")
    if shell is None:
        pytest.skip("needs jimsh or tclsh")
    rootfs = tmp_path / "rootfs.img"
    rootfs.write_bytes(b"\x5a" * (blocks * 65536 - 1000))
    subprocess.run([str(FLASH_PREP), str(tmp_path / "prep"), "rootfs", str(rootfs), "0x10120000"],
                   check=True)
    script = tmp_path / "run.tcl"
    script.write_text(_OPENOCD_STUBS + f"set ::differs {{{' '.join(map(str, differs))}}}\n"
                      + f"source {{{tmp_path}/prep/delta.tcl}}\nyasos_flash_images\n")
    return subprocess.run([shell, str(script)], check=True, capture_output=True,
                          text=True, encoding="utf-8").stdout


def test_flash_delta_writes_only_the_blocks_that_differ_in_runs(tmp_path):
    """Contiguous changed blocks go out as one erase + one write (each driver call
    costs ~0.25 s), at most 1 MiB per run, at the blocks' own addresses; the last
    block is short."""
    out = _run_flash_delta(tmp_path, 40, [1, 2, 3, 7] + list(range(10, 30)) + [39])
    ops = re.findall(r"^(ERASE|WRITE) (0x[0-9a-f]+) (\d+)$", out, re.MULTILINE)
    k = 65536
    expected = [(0x10120000 + 1 * k, 3 * k), (0x10120000 + 7 * k, k),
                (0x10120000 + 10 * k, 16 * k), (0x10120000 + 26 * k, 4 * k),
                (0x10120000 + 39 * k, k - 1000)]
    assert ops == [(op, f"0x{a:08x}", str(n)) for a, n in expected for op in ("ERASE", "WRITE")]
    assert "Compared rootfs: 25 of 40 blocks of 64 KiB differ" in out
    assert "Verified rootfs" in out


def test_flash_delta_writes_nothing_when_the_flash_matches(tmp_path):
    out = _run_flash_delta(tmp_path, 5, [])
    assert "ERASE" not in out and "WRITE" not in out
    assert "Compared rootfs: 0 of 5 blocks of 64 KiB differ" in out


def test_smoke_flash_tcl_clocks_up_then_flashes_rootfs_and_kernel(tmp_path):
    """The generated flash.tcl: delta.tcl, 150 MHz clocks before any flash call, the
    rootfs delta, and the kernel only when it is to be flashed."""
    script = _smoke_script()
    block = script[script.index('    flash_tcl="$artifact_state_dir/flash.tcl"'):
                   script.index('    } > "$flash_tcl"\n') + len('    } > "$flash_tcl"\n')]
    rootfs = tmp_path / "rootfs.img"
    rootfs.write_bytes(b"\xa5" * 70000)
    for flash_kernel in (0, 1):
        driver = (
            "set -euo pipefail\n"
            f"remote_repo={REPO_ROOT}; artifact_state_dir={tmp_path}/state; mkdir -p {tmp_path}/state\n"
            f"flash_rootfs=1; flash_kernel={flash_kernel}; remote_rootfs={rootfs}\n"
            "remote_kernel=/k/yasos_kernel; rootfs_address=0x10120000\n"
            + block
        )
        subprocess.run(["bash", "-c", driver], check=True)
        lines = (tmp_path / "state" / "flash.tcl").read_text().splitlines()
        assert lines[:3] == [f"source {{{tmp_path}/state/rootfs-parts/delta.tcl}}",
                             "yasos_fast_clocks", "yasos_flash_images"]
        assert lines[3:] == (["yasos_flash_kernel {/k/yasos_kernel} $yasos_ff"] if flash_kernel else [])


def test_flash_speed_backs_off_only_after_a_link_failure():
    """A killed attempt, or one that could not open a probe another openocd
    holds, must retry at the same speed -- backing off on those once left a
    15 MB rootfs flashing at 2000 kHz."""
    script = _smoke_script()
    loop = script[script.index("    for flash_attempt in 1 2 3 4; do"):script.index("    if (( ! flash_ok )); then")]
    backoff = loop.index("flash_speed=8000")
    killed = loop.index("if (( flash_rc >= 128 )); then")
    busy = loop.index("could not open the probe")
    counted = loop.index("link_failures=$(( link_failures + 1 ))")
    assert killed < busy < counted < backoff
    assert loop[killed:busy].count("continue") == 1
    assert loop[busy:counted].count("continue") == 1
    assert "if (( link_failures >= 2 )); then" in loop
    assert "if (( link_failures >= 3 && flash_attempt < 4 )); then" in loop


def test_first_flash_attempt_runs_at_the_configured_speed():
    script = _smoke_script()
    start = script.index("    flash_speed=$adapter_speed\n")
    before_loop = script[start:script.index("    for flash_attempt in 1 2 3 4; do")]
    assert "flash_speed=8000" not in before_loop


def test_remote_script_dies_with_its_ssh_session():
    script = _smoke_script()
    assert "ssh_session_pid=$PPID" in script
    assert "kill -TERM 0" in script


def _write_elf32(path, segments):
    """A minimal little-endian ELF32 with (p_type, p_paddr, p_filesz) segments."""
    phoff = 52
    header = bytearray(52)
    header[:5] = b"\x7fELF\x01"
    header[28:32] = phoff.to_bytes(4, "little")
    header[42:44] = (32).to_bytes(2, "little")
    header[44:46] = len(segments).to_bytes(2, "little")
    table = bytearray()
    for ptype, paddr, filesz in segments:
        entry = bytearray(32)
        entry[0:4] = ptype.to_bytes(4, "little")
        entry[12:16] = paddr.to_bytes(4, "little")
        entry[16:20] = filesz.to_bytes(4, "little")
        table += entry
    path.write_bytes(bytes(header + table))
    return path


def test_check_kernel_fits_flash_accepts_an_rp2350_kernel(tmp_path):
    kernel = _write_elf32(tmp_path / "k", [
        (1, 0x10000000, 0x3DCC8),
        (1, 0x1003DCC8, 0x2854),
        (1, 0x640000A0, 0),  # .bss: no file contents, never flashed
    ])
    remote_smoke_tui.check_kernel_fits_flash(kernel)


def test_check_kernel_fits_flash_refuses_a_qemu_kernel(tmp_path):
    kernel = _write_elf32(tmp_path / "k", [(1, 0x10000000, 0x3DCC8), (1, 0x60000000, 0x342800)])
    with pytest.raises(remote_smoke_tui.RunnerError, match="0x60000000"):
        remote_smoke_tui.check_kernel_fits_flash(kernel)


def test_upload_artifacts_checks_the_kernel_before_uploading(tmp_path, monkeypatch):
    kernel = _write_elf32(tmp_path / "k", [(1, 0x60000000, 0x10)])
    monkeypatch.setattr(remote_smoke_tui, "KERNEL_ARTIFACT", kernel)
    monkeypatch.setattr(remote_smoke_tui, "prepare_remote_work_dir",
                        lambda config: pytest.fail("uploaded a kernel that does not fit flash"))
    with pytest.raises(remote_smoke_tui.RunnerError):
        remote_smoke_tui.upload_artifacts({})
    with pytest.raises(remote_smoke_tui.RunnerError):
        remote_smoke_tui.upload_kernel_artifact({})


# The QSPI bus behind the QMI's direct mode: a flash in ::flash_mode (ok, xip, dead) and a
# PSRAM (::psram: ok, selected -- its chip select floats low --, quad) that spoils the
# flash's answers unless it is ok.
_QSPI_MODEL = r"""
proc echo {msg} { puts $msg }
proc sleep {ms} {}
set ::cs 0
set ::sent {}
set ::rx {}
proc deselect {} {
    if {[llength $::sent] == 0} { return }
    set quad [expr {([lindex $::sent 0] >> 16) & 3}]
    set bytes {}
    foreach w $::sent { lappend bytes [expr {$w & 0xff}] }
    if {$::cs == 4 && $quad == 2 && [llength $bytes] == 4 && $::flash_mode eq "xip"} {
        set ::flash_mode ok
    }
    if {$::cs == 8} {
        puts "PSRAM $quad $bytes"
        if {$quad == 2 && $bytes eq "245" && $::psram eq "quad"} { set ::psram ok }
    }
    set ::sent {}
}
proc mww {addr value} {
    if {$addr == 0x400d0000} {
        set cs [expr {$value & 12}]
        if {$cs != $::cs} { deselect; set ::cs $cs }
    } elseif {$addr == 0x400d0004} {
        lappend ::sent $value
        if {($value >> 20) & 1} { return }
        set n [expr {[llength $::sent] - 1}]
        set reply 0xff
        if {$::cs == 4 && $::flash_mode eq "ok" && $::psram eq "ok" && [lindex $::sent 0] == 0x9f} {
            set reply [lindex {0xff 0xef 0x40 0x18} $n]
        }
        lappend ::rx $reply
    } elseif {($addr & 0xffff8000) in {1073905664 1073971200}} {  ;# IO_BANK0, PADS_BANK0
        puts [format "PIN 0x%08x 0x%x" $addr $value]
        if {$::psram eq "selected"} { set ::psram ok }
    }
}
proc read_memory {addr width count} {
    if {$addr == 0x400d0000} { return [expr {0x800 | ([llength $::rx] ? 0 : 0x10000)}] }
    if {$addr == 0x400d0008} {
        set v [lindex $::rx 0]
        set ::rx [lrange $::rx 1 end]
        return $v
    }
    return 0xffffffff
}
"""


def _run_qspi_recover(tmp_path, flash_mode: str, psram: str, **env: str) -> str:
    shell = shutil.which("jimsh") or shutil.which("tclsh")
    if shell is None:
        pytest.skip("needs jimsh or tclsh")
    script = tmp_path / "run.tcl"
    script.write_text(f"source {{{FLASH_TCL}}}\n" + _QSPI_MODEL
                      + f"set ::flash_mode {flash_mode}\nset ::psram {psram}\nyasos_qspi_recover\n")
    base = {k: v for k, v in os.environ.items() if k not in ("YASOS_BOARD_TYPE", "YASOS_PSRAM_CS")}
    return subprocess.run([shell, str(script)], check=True, capture_output=True, text=True,
                          env={**base, **env}).stdout


PICO_PLUS2 = {"YASOS_BOARD_TYPE": "pimoroni_pico_plus2_and_vga"}


def test_qspi_recover_leaves_a_flash_that_answers_alone(tmp_path):
    assert _run_qspi_recover(tmp_path, "ok", "ok", **PICO_PLUS2) == ""


@pytest.mark.parametrize("flash_mode, psram, step", [
    ("xip", "ok", "flash reset"),
    ("ok", "selected", "PSRAM deselected"),
    ("xip", "quad", "PSRAM reset"),
])
def test_qspi_recover_names_the_step_that_helped(tmp_path, flash_mode, psram, step):
    out = _run_qspi_recover(tmp_path, flash_mode, psram, **PICO_PLUS2)
    assert f"answers again after: {step} (id 0x1840ef)" in out
    assert "power cycle" not in out
    if step == "flash reset":
        assert "PIN" not in out and "PSRAM" not in out
    else:  # GPIO47: pad, then the XIP_CS1 function
        assert re.findall(r"^PIN .*$", out, re.MULTILINE) == ["PIN 0x400380c0 0x5a", "PIN 0x4002817c 0x9"]
        assert "PSRAM 2 245" in out and out.count("PSRAM 0 153") == 1  # and it was reset, too


def test_qspi_recover_says_when_only_a_power_cycle_is_left(tmp_path):
    assert "needs a power cycle" in _run_qspi_recover(tmp_path, "dead", "ok", **PICO_PLUS2)


def test_qspi_recover_drives_no_pin_of_an_unknown_board(tmp_path):
    out = _run_qspi_recover(tmp_path, "dead", "quad")
    assert "chip select is unknown" in out and "PIN" not in out
    out = _run_qspi_recover(tmp_path, "dead", "quad", YASOS_BOARD_TYPE="mspc_v2")
    assert "PIN 0x40028004 0x9" in out
