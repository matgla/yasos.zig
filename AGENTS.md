# AGENTS.md — yasos.zig

YasOS: Zig kernel + HAL + userspace for ARMv8-M (Cortex-M33/M23). Userspace C is
built by a TinyCC fork (`libs/tinycc`, submodule, own IR → Thumb-2). Self-hosting:
the gcc-built cross `libs/tinycc/bin/armv8m-tcc` builds the native `tcc` that runs
on the device.

## Build / run

```bash
./build_rootfs.sh -o rootfs.img                       # cross+native tcc, userspace, romfs
rm -rf .zig-cache && zig build -Doptimize=ReleaseSafe # kernel (incbins rootfs.img)
./scripts/run_qemu_smoke.sh --no-build tcc_suite_test.py [-k 09_do_while]
```

Native `tcc` lives in the romfs: changing it means romfs + kernel rebuild. Stamps,
opt overrides: [`docs/agents/tooling.md`](docs/agents/tooling.md#build-knobs);
tinycc internals: [`libs/tinycc/CLAUDE.md`](libs/tinycc/CLAUDE.md).

## Where to look

- Self-host miscompiles (most `tests2` failures): [`libs/tinycc/docs/selfhost_miscompile_debugging.md`](libs/tinycc/docs/selfhost_miscompile_debugging.md). Fix the cross codegen bug, not the function source.
- Tools (QEMU + FAT drive, rig, zig/tcc on target, profiling, ratchets): [`docs/agents/tooling.md`](docs/agents/tooling.md).
- Boards/rig: [`docs/agents/board.md`](docs/agents/board.md), [`docs/rig_boards.md`](docs/rig_boards.md). Also [`docs/storage.md`](docs/storage.md), [`docs/debugging.md`](docs/debugging.md), [`docs/board_model.md`](docs/board_model.md).

## Rules

- Rig: never bare `openocd` or open `/dev/ttyACM*`; use `scripts/rig/boards.py run` (lock + probe).
- Build the cross only via `./build_rootfs.sh` (plain `make` drops `-DTARGETOS_YasOS=1` → fake 8-byte frame-shift diffs).
- "file in wrong format" on cross link: `rm -rf libs/tinycc/{armv8m-arch,armv8m-ir,armv8m-*.o,*.o}`.
- Never `pkill -f`/`pgrep -f` (matches your own shell). Kill by comm:
  `ps -eo pid,comm | awk '$2=="qemu-system-arm"{print $1}' | xargs -r kill -9`.
- yasc sources are `.yc` (`-x yc` for stdin); a cross that links `.yc` is stale.
- `-O0` native moves the bug (not a bisector); verify a suspect bump by reverting.

Agent memory (`~/.claude/projects/-home-mateusz-repos-yasos-zig/memory/MEMORY.md`) indexes past tinycc bugs and designs: check it first.
