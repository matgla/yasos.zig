# AGENTS.md — yasos.zig

Orientation for AI agents working in this repo. Keep this file short: rules most
tasks need live here, everything else in the files it points to.

## What this is

YasOS is a small operating system (Zig kernel + HAL + userspace) for ARMv8-M
(Cortex-M33/M23). Userspace C is built with a custom fork of **TinyCC**
(`libs/tinycc`, a submodule) that targets ARM Thumb-2 via its own IR pipeline.
The compiler is **self-hosting**: a gcc-built **cross** (`libs/tinycc/bin/armv8m-tcc`,
x86, emits ARM) compiles tinycc's own source into the **native** `tcc` that runs
on the device.

## Build / run

```bash
./build_rootfs.sh -o rootfs.img        # build cross+native tcc, userspace, romfs image
rm -rf .zig-cache && zig build -Doptimize=ReleaseSafe   # kernel (re-embeds rootfs.img via incbin)
./scripts/run_qemu_smoke.sh --no-build tcc_suite_test.py        # full tcc suite on QEMU
./scripts/run_qemu_smoke.sh --no-build tcc_suite_test.py -k 09_do_while
```

- The native `tcc` lives in the incbin'd romfs, so changing it needs the romfs +
  kernel rebuilt. Native rebuild ~3-5 min; kernel re-embed ~1 min.
- `rm libs/tinycc/.yasos-build/{cross,native-stage1,native-stage2}.stamp` to force
  rebuilds (drop the `cross` stamp only when a file compiled into the cross changed).
- `NATIVE_TCC_OPT_OVERRIDE=-O0 ./build_rootfs.sh …` overrides the native opt level
  for experiments (default `-O1`).
- tinycc-internal build/test details: [`libs/tinycc/CLAUDE.md`](libs/tinycc/CLAUDE.md).

## Where to look

- **Self-host miscompiles** (most remaining `tests2` failures: the cross builds a
  tinycc function into wrong ARM): [`libs/tinycc/docs/selfhost_miscompile_debugging.md`](libs/tinycc/docs/selfhost_miscompile_debugging.md).
  Prefer fixing the cross codegen bug over a per-function source workaround; one
  fix often clears several tests.
- **Tool catalogue** (QEMU + FAT drive, board/rig tools, zig and tcc on the target,
  profiling, formatting, man pages, ratchets): [`docs/agents/tooling.md`](docs/agents/tooling.md).
- **RP2350 boards and the rig** (flash layout, flashing, board-side traps):
  [`docs/agents/board.md`](docs/agents/board.md), [`docs/rig_boards.md`](docs/rig_boards.md).
- Storage: [`docs/storage.md`](docs/storage.md). Debug data / `strip` / ptrace:
  [`docs/debugging.md`](docs/debugging.md). Board-speed profiling:
  [`docs/board_model.md`](docs/board_model.md).

## Rules (these waste time when broken)

- **Never run a bare `openocd` or open a `/dev/ttyACM*` on the rig**: go through
  `scripts/rig/boards.py run` (it holds the board lock and selects the probe).
  Without `YASOS_PROBE_SERIAL` openocd takes the first probe, maybe someone else's board.
- **Never hand-build the cross with plain `make`**: a bare make over an old
  `config.mak` drops `-DTARGETOS_YasOS=1` and the sysroot paths, and every
  host-vs-device comparison then "fails" by 8-byte frame shifts without any
  miscompile. Build crosses through `./build_rootfs.sh` (or its exact configure line).
- **Stale ARM objects break the x86 cross link** ("file in wrong format"):
  `rm -rf libs/tinycc/{armv8m-arch,armv8m-ir,armv8m-*.o,*.o}` before a cross build.
- **`pkill -f qemu-system-arm` self-kills the shell.** Kill QEMU by `comm`:
  `ps -eo pid,comm | awk '$2=="qemu-system-arm"{print $1}' | xargs -r kill -9`.
  Never write `until ! pgrep -f qemu_fatdisk_run; …` — the loop never exits.
  Same for any process filter: match `comm`, never text in your own command line.
- **yasc sources are `.yc`** (libc `*.yc`, tests `*_tests.yc`): tcc compiles them as
  yasc even under `-ccompat`, `-x yc` for stdin; gcc/clang never see them. A cross
  that treats `.yc` as a linker input is too old: rebuild it.
- **Debugging:** `-O0`-native shifts the bug elsewhere (not a clean bisector), and the
  bump commit is not automatically the cause — verify by reverting.

## Memory

Persistent findings live in the agent memory at
`~/.claude/projects/-home-mateusz-repos-yasos-zig/memory/` (indexed by `MEMORY.md`).
The tinycc self-host bugs, the FAT-drive design, and the debugging guide are all
indexed there — check it before re-deriving anything.
