"""The self-host script skips stage 3 when stage 2 linked the rootfs tcc itself.

The board's sh is toybox's, which has no `command` builtin: the script looked the
compiler up with `command -v`, got nothing, and ran the 40 minutes of stage 3 every
time.  Here `command` fails the same way, and the compiler is a stub.
"""

import os
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from tcc_selfhost import SELFHOST_SH  # noqa: E402

#: Stands for yasc and for the tcc stage 2 links: whatever it compiles says hello.
STUB_YASC = """#!/bin/sh
while [ $# -gt 0 ]; do
  if [ "$1" = -o ]; then out=$2; fi
  shift
done
printf '#!/bin/sh\\necho "selfhost hello 42"\\n' > "$out"
chmod 755 "$out"
"""


def _selfhost(tmp_path: Path, stages: str, link_suffix: str = "") -> str:
    payload, bindir = tmp_path / "payload", tmp_path / "bin"
    src, ref = payload / "tree/src", payload / "tree/ref"
    for d in (bindir, src, ref):
        d.mkdir(parents=True)
    yasc = bindir / "yasc"
    yasc.write_text(STUB_YASC)
    yasc.chmod(0o755)
    (payload / "tree/.complete").write_text("")
    (src / "objects.txt").write_text("a.o\n")
    (ref / "a.o").write_text("obj\n")
    (src / "build.sh").write_text('echo obj > "$3/a.o"\n')
    (src / "link.sh").write_text(f'cp "{yasc}" "$2/armv8m-yasc"\nprintf "{link_suffix}" >> "$2/armv8m-yasc"\n')
    script = payload / "selfhost.sh"
    script.write_text('command() { echo "sh: command: No such file or directory" >&2; return 127; }\n' + SELFHOST_SH)
    env = dict(os.environ, PATH=f"{bindir}:/usr/bin:/bin")
    done = subprocess.run(["sh", str(script), str(payload), str(tmp_path / "work"), stages, "1"],
                          env=env, capture_output=True, text=True, timeout=60)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "SELFHOST RESULT PASS fixpoint" in done.stdout
    return done.stdout


def test_stage_3_is_skipped_for_the_rootfs_tcc(tmp_path):
    out = _selfhost(tmp_path, "3")
    assert "SELFHOST stage 3 skipped" in out
    assert "SELFHOST stage 3: the new tcc compiles itself" not in out


@pytest.mark.parametrize("stages, link_suffix", [("3full", ""), ("3", "# another build\\n")])
def test_stage_3_runs_when_asked_or_when_the_tcc_differs(tmp_path, stages, link_suffix):
    out = _selfhost(tmp_path, stages, link_suffix)
    assert "SELFHOST stage 3: the new tcc compiles itself" in out
    assert "skipped" not in out
