# Tool catalogue

Moved from `AGENTS.md` (which keeps the rules most tasks need). Board and rig
specifics: [`board.md`](board.md).

- **`scripts/kernel_compare.py`** — A/B the tcc `-O2` kernel against the
  Zig/LLVM kernel by **guest instruction counts** (gated icount plugin, one
  QEMU boot per workload; `scripts/board_model.py setup` provides the
  plugin-enabled QEMU). Runs userland apps, tcc compiles/runs and the on-board
  zig (`build-obj -ofmt=c`, then tcc compiles the C — the device zig has no
  ELF linker). `--store` saves a baseline; a bare run diffs rc + output hashes
  (failure) and instruction deltas (warn at `--count-warn`, fail with
  `--fail-on-count`). Per-PC CSVs for hotspot work land in
  `.cache/kernel_compare/insns/`.
- **`scripts/qemu_fatdisk_run.py`** + **`scripts/fatimg/`** — host-readable FAT
  drive mounted at `/mnt` on the QEMU guest. Drop sources in, pull device-compiled
  binaries out, **no kernel rebuild, no RAM scan**. This is the fast inner loop.
  (Long names and subdirectories work on the an524 kernel as of 2026-09-30 —
  `qemu_mount.py` relies on them; the old 8.3-only / `ls /mnt` panic notes were
  from an earlier kernel.)
- **`scripts/qemu_mount.py DIR`** — boot the an524 kernel with a host directory
  at `/mnt` (long names, subdirectories, ≤256 MB): `-c CMD` runs commands and
  exits with their status, no `-c` gives a console (Ctrl-] quits), `--dest`
  copies it into a guest directory, `--pull OUT` brings `/mnt` back afterwards.
  The real-board counterpart is **`scripts/transfer.py -r DIR /abs/dest`**
  (zmodem over the debug-probe UART).
- **Developing on the target (no network, no git there):** the PC keeps the
  checkout. `scripts/run_qemu.sh` always mounts a host directory at `/mnt`
  (`--mount DIR`, `YASOS_QEMU_MNT`, default `.cache/qemu_mnt`; `--no-mount`) and
  merges the guest's changes back when QEMU exits. For a board,
  **`scripts/target_sync.py push|pull|status HOST_DIR /abs/board/dir`** moves
  only changed files (rz up, `sz` down). Both are three-way: a file changed on
  both sides is never overwritten -- the target's copy lands as `<file>.target`,
  and push holds that file back until the `.target` is deleted. `--rig` does the
  same on the rig's board over SSH (`.cache/remote_smoke_runner.json`): rsync
  mirror on the Pi, the sync runs there under the board lock, state kept apart from
  a local probe's.
- **Several boards on the rig: `scripts/rig/boards.py`** ([`docs/rig_boards.md`](docs/rig_boards.md)) —
  registry on the Pi (`~/.config/yasos-rig/boards.json`): each board's Debug Probe
  serial, pools (`ci` = CI may use it, `dev` = personal work), power ports, lock.
  Both lanes are `ci,dev` (CI tries A first, your runs B first); `reserve NAME` takes a board out of CI's pool for a while (`release`, or the TUI's `--reserve-rig-board`). `scan`, `register NAME`,
  `list`, `reserve`/`release`, `run --board NAME|auto | --pool ci -- CMD` (holds the board's flock, sets
  `YASOS_PROBE_SERIAL`, `SERIAL_DEVICE`, `OPENOCD_SCRIPTS` -> `scripts/rig/openocd`,
  whose `interface/cmsis-dap.cfg` selects the probe, `YASOS_POWER_PORTS`,
  `YASOS_BOARD_STATE`). Every board-touching tool goes through it: CI's hardware jobs
  (`--pool ci`), `remote_smoke_tui.py` (Rig board field / `--rig-board`,
  `--list-rig-boards`), the `scripts/rig/` wrappers and their `--rig-board`. **Never
  run a bare `openocd` or open a `/dev/ttyACM*` on the rig with two probes attached**:
  without `YASOS_PROBE_SERIAL` openocd takes the first probe, maybe someone else's
  board. No registry = the old single-board lock.
- **`scripts/tinycc_board.py push | make | run CMD | pull | all`** — work on
  tinycc on the board: the whole repository (or `--sources-only`) goes to
  `/root/tinycc/tree/src` as a compressed delta (first push ~5.5 min, then only
  what changed), `make` runs `./configure && make` there (`--configure=` for
  options; plain `./configure` needs none on YasOS), `pull` brings the board's
  edits back with the target_sync three-way merge, and a push refuses to
  overwrite a file edited on the board. Default is the rig's board under its
  lock (`--flash` installs this checkout's images first); `--serial DEV` for a
  probe on this PC, `--qemu all` for a guest (sources in `/tmp`: QEMU's RAM
  `/root` holds ~14 MB). tinycc side: `apps/yascc/docs/native_build.md`.
- **`scripts/kernel_tcc/zig_device.py prepare | qemu | tcc | full`** — the whole kernel
  built ON the target: `prepare` captures the two C-backend compiles of `zig build
  kernel-tcc-plan` (kernel, compiler-rt) and ships every source, generated .zig and the
  device zig lib; `qemu` renders them with the device zig (must equal the fork's host
  compiler at `-j1`); `full` does renders + `scripts/kernel_tcc/zigfix.c` (the Python
  fix-ups in C, built by tcc on the device) + all plan commands through the link in one
  QEMU boot, compared output by output with the same script run on the host.
- **Board self-build CI** (`.github/workflows/yasos_smoke.yml`): `hardware_selfhost` runs
  `scripts/run_hw_selfhost.sh` (the build_hw package + a `tcc_selfhost.py --prepare-only`
  payload, `tcc_selfhost.py --uart --payload`, stage 3 fixpoint); `hardware_zig_kernel` runs
  `scripts/run_hw_zig_kernel.sh` (an image built with `YASOS_IMAGE_ZIG=<fork>` from
  `apps/zig/fetch_fork.sh`, the fork pinned in `apps/zig/zig_fork.txt`, and a
  `zig_device.py full --package` package; `zig_device.py board-run` compares every output
  with the host reference). From this PC: `zig_device.py full --board [--flash]` (rig).
  Host references use the fork's SINGLE-THREADED host compiler
  (`.cache/zig-build/host-st`, built by build_zig.sh): single-threaded, the fork creates a
  declaration's Nav on first use, which numbers the C differently from a threaded build.
- **`scripts/zig_board.py [--flash] push | run CMD`** — the device zig on the rig's board:
  `./build_rootfs.sh -c -o rootfs.img --zig ~/repos/zig` keeps it in an rp2350 image
  (3.7 MB; the build fails if the image passes the 8 MB romfs region), `push` puts its lib
  on the card (`/var/lib/zig` -> `/var/lib/zigm/tree/src`), `run` runs a command under the
  board lock. A `std.fmt` build-obj takes ~10 s and 2.5 MB on the Pico Plus 2.
- **`scripts/tcc_selfhost.py --qemu | --uart --dest /abs/dir`** — the tinycc
  self-host test: builds the stage-2 native tcc with the cross in
  `.cache/tcc_selfhost`, sends sources + host-cross objects, the device's tcc
  builds tinycc (compared with the host objects), then that new tcc rebuilds
  itself and must reach a byte-identical fixpoint -- skipped when the new tcc is
  byte-identical to the rootfs tcc (CI builds both from one checkout, so the
  fixpoint holds by identity; `--full-fixpoint` runs it anyway). `--tu REGEX` for
  a quick compile-only check; `--stages 2` to skip the fixpoint.
- **Storage layout** ([`docs/storage.md`](docs/storage.md)): the kernel mounts
  from `/etc/fstab` (in-tree `etc/fstab`) -- SD partitions by `LABEL=`: FAT
  `/boot` (yasboot reads it), ext4 `/var /home` (lwext4 fork in
  `libs/lwext4`, driver `source/fs/ext4/`), swap on a type-82 partition
  (processes waiting in `waitpid` are written out when the pool is full), `/root` bound to `/home/root`, `/tmp` spilling to
  `/var/tmp`, kernel log in `/var/log`. Partitions are `/dev/mmc0p1..4`
  (1-based). `cardreformat` (romfs `/usr/bin`, in-tree `usr/bin/`) lays a card
  out with `fdisk` + `mkfs.fat`/`mkfs.ext4` (host builds for a PC:
  `make -C apps/fdisk host`, `make -C apps/mkfs host`); `scripts/qemu_mount.py --sdcard`
  boots QEMU with a partitioned card image. No card: `/var` and `/home` are RAM.
- **`scripts/board_model.py`** ([`docs/board_model.md`](docs/board_model.md)) — profile
  on-device tcc compiles **at board speed on QEMU**: a TCG plugin
  (`tools/board_model/rp2350_timing.c`) models the RP2350's XIP cache / flash /
  PSRAM costs on a board-shaped an524 image and drives the guest clock, so tcc's
  own `-bench`/`PASS_TIME` read Pico Plus 2 time (within ~3-7% of the board).
  `setup`, `image NAME --tinycc REV|DIR`, `run IMAGE [-k ...]`, `report`,
  `compare A B`, `calibrate`; `kernel` builds this tree's kernel with the board's
  memory map (`.cache/board_model/kernel`) for `qemu_mount.py --kernel`: real workloads
  in 8 MB, swap and fragmentation included (run with zig 0.17.1 first in PATH). Host and plain-QEMU profiles mis-rank passes for
  the board — use this before optimising compile time.
- **`scripts/selfhost_profile.py`** — where a self-compile's board time goes, on a
  board-model image: `run` (units of the tcc_selfhost payload), `funcs` (cycles per
  function across tcc, libc and the kernel), `allocs` (misses per allocation site
  and what SRAM could hold; needs a `-DTCC_ALLOC_PROFILE` image), `compare`,
  `poolmap` (who owns SRAM, `/proc/poolmap`), `identity` (do two images' crosses
  produce the same objects), `hotlist` (regenerate a `--hot-text`/`--ram-text` list,
  `--marks` keeps its `=` marks), `callers` (the device's call graph; the host's
  inlining hides it), `ab` (two images at -O0 and -O2: time and object identity),
  `run --fast` (what if these functions cost no fetch). The device tcc keeps its heap in PSRAM and its hot IR
  arrays in an SRAM arena (`MAP_SLOW` / `MAP_FAST`, see `apps/yascc/source/driver/libtcc.c`).
- **`scripts/board_selfhost.py`** — the self-compile on the rig's board at each level:
  `--build` for the board config + images, `--opt=-O0` for one level, `--no-wait` and
  `--logs`. Holds the board lock, flashes private images with hash checks, and keeps a
  per-checkout tree on the card (`/root/selfhost-<label>`). Rig side: `scripts/rig/`.
- **Debug data and `strip`** ([`docs/debugging.md`](docs/debugging.md)): `yasc -g`
  appends a `YDBG` blob (DWARF + full symtab) after the YAFF image (v6,
  `debug_offset`); `strip [-f FILE.debug]` takes it out;
  `apps/yascc/scripts/yaff_debug_to_elf.py` makes an ELF of it for gdb/readelf.
  `ptrace(2)` (stops, UDF #1 breakpoints, registers, memory, ATTACH to
  descendants; `apps/ptracetest` on the device) -- a traced exec runs from RAM.
- **`yasc -format [-i|-n] FILES`** (tinycc `docs/tcc_format.md`) — lays out C and
  yasc (clang-format's LLVM style, the yasc words understood), on the host and
  the board. Opt-in per directory with `.tcc-format` (libc has one; vendored files
  and line-sensitive fixtures in `.tcc-format-ignore`); the VSCode extension
  formats those files on save. It re-lexes its output and refuses any token change.
- **Man pages** (`scripts/man/build_man.py`, run by `build_rootfs.sh`): every program in
  the image needs a section 1/6/8 page or the build fails (`--check`, exit 3). Toybox
  commands, vi, make, zork and ctags are generated; anything else is `man/NAME.txt`
  (`NAME.1.txt` when libc has a page of that name: `man NAME` tries NAME.1 first, `man 3
  NAME` the function). The file format is `man yaff` (`man/yaff.txt`): keep it in step
  with `tccyaff.h` when the format changes.
- **`scripts/md2txt.py IN.md [-o OUT.txt] [-w 78]`** — Markdown as ASCII text for the
  board's console (`more`): underlined headings, `+---+` tables with wrapped cells.
  pandoc via `pypandoc_binary` in `yasos_venv` (`scripts/requirements.txt`, installed by
  `build.zig`); run it with `yasos_venv/bin/python`.
- **`scripts/qemu_capture_yaff.py`** — older RAM-scan capture (slower/flakier;
  prefer the FAT drive).
- **`scripts/safe_mode_ratchet.py`** — tcc's safe default (`-fsyntax-only`, no
  `-ccompat`) over our C, per directory listed in `scripts/safe_mode_ratchet.json`:
  warnings, errors, strict errors (ownership, null, lifetimes: a part of the errors)
  and `unsafe` regions may only go down (CI smoke step). `--update` keeps a new
  floor, `--add DIR` starts counting a directory, `--report FILE` lists every
  diagnostic. Needs `build_rootfs.sh`'s cross (`apps/yascc/bin/armv8m-yasc`).
- **`scripts/run_qemu_smoke.sh`** — the pytest smoke suite on QEMU (no hardware).
  `--no-build` reuses the current kernel; `-k <name>` selects tests.
- **`scripts/stack_overflow_sweep.py [--kernel ELF] [--step N]`** — overflow a
  process stack at every depth of the ext4 and FAT paths on a QEMU SD card; fails
  on a panic, a broken filesystem afterwards, or a process killed holding a
  filesystem lock. Run it after changing those paths or their `stack_needed`
  margins (`source/fs/ext4/ext4fs.zig`, `source/fs/fatfs/fs_lock.zig`): the smoke
  suite has no card. Its sweep without a disk is in `tests/smoke/user_fault_test.py`.
- **`scripts/vfs_cache_baseline.py --kernel ELF`** — FAT/ext4 repeated-read,
  compile and spawn traffic on a perf-profiling kernel. Keeps raw UART logs,
  cache counters and hashes; `--board-model` uses a board-shaped kernel with
  the RP2350 timing plugin (the disk remains RAM-backed). For the boards'
  cache-off FAT path, configure `configs/qemu_mps3_an524_nofatcache_defconfig`,
  build, then use the smoke runner's `--no-build` so it retains that config.

## Build knobs

- Native tcc rebuild ~3-5 min; kernel re-embed ~1 min.
- Force rebuilds: `rm apps/yascc/.yasos-build/{cross,native-stage1,native-stage2}.stamp`
  (drop `cross` only when a file compiled into the cross changed).
- `NATIVE_TCC_OPT_OVERRIDE=-O0 ./build_rootfs.sh …` overrides the native opt
  level (default `-O1`).
