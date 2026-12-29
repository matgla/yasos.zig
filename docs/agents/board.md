# RP2350 boards and the rig

Moved from `AGENTS.md`. Rig registry and locking: [`../rig_boards.md`](../rig_boards.md);
the tool catalogue: [`tooling.md`](tooling.md).

## Flash layout (partitions)

`hal/source/raspberry/rp2350/partitions/partition_table.json` (2026-11-16): the
RP2350 partition table at flash offset 0, partition 0 "yasboot" at 0x2000
(120 KB, the bootloader, tried first), partition 1 "yasos" at 0x20000 (kernel,
then romfs) to 0xFFF000. The bootrom boots the first partition with a valid
IMAGE_DEF and maps it at 0x10000000 (QMI ATRANS), so the kernel stays linked at
0x10000000; the linker scripts load it at `flash_load` (0x10020000) and the
romfs (virtual 0x10100000) is flashed at 0x10120000. The table itself is in
the kernel ELF (`partitions/partition_table.zig`, regenerated with
`partitions/generate.sh` from the JSON, picotool): section `.partition_table`,
run 0x1c000000 (the untranslated XIP alias), load 0x10000000 -- so every flash
path writes it with the kernel. This needs the tinycc linker fixes of
2026-11-16 (`AT(lma)`, explicit section addresses, `LOADADDR() - const`).

## Flashing

- **RP2350 flashing: `scripts/openocd/yasos_flash.tcl`** (+ `yasos_flash_prep.sh`), used by
  `flash.sh`, `hw_flash.sh`, `rig/reflash.sh` and the TUI: clk_sys to 150 MHz first (the
  boot ROM clocks the flash at clk_sys/12; after a rescue/power-on that is the ring
  oscillator, ~40-68 KiB/s writes), then only the 64 KiB rootfs blocks whose on-target
  checksum differs are erased + written. Unchanged board ~8 s, full 8 MB ~80 s (erase is
  the W25Q128JV's own ~234 ms/64 KiB). The rig's OpenOCD has no `rp2xxx rom_api_call`.
- **"QSPI Flash id = 0xffffff not recognised"** (or random ids): flash and PSRAM share the
  QSPI lines and no RP2350 reset resets them. `yasos_qspi_recover` (same file; every flash
  path and `tests/smoke/reset_target.sh`) resets both by command and logs which step helped
  (`QSPI: ...`). It needs `YASOS_BOARD_TYPE` (set by `boards.py run`) or `YASOS_PSRAM_CS`.
  If it ends in "needs a power cycle": reboot the Pi, `uhubctl` does not cut the power there.

## Board-side traps

- **`zig build` on the board** (fork `-ftcc`): a prebuilt maker plus a configurer compiled
  on the device, its C at tcc `-O0`. Pico Plus 2, hello: cold 14 min, rebuild after an edit
  7 min, cached 4 s; the fixed cost is the configurer (6.3 MB of C). The shipped std ZIR
  (`<lib>/zir/`) is keyed by file path and compiler version, not content: a lib file edited
  on the card without regenerating `zir/` compiles the OLD source, and a fork commit with a
  new `git describe` starts every cache cold.
- **LDREX/STREX never succeed in RP2350 PSRAM** (the global monitor does not cover it). User
  code gets plain atomics from libtcc1 (`-DTCC_ATOMICS_PLAIN`); the kernel keeps exclusives
  for its locks in SRAM. A process spinning with no children and no I/O: read the `Resume:`
  line of `/proc/<pid>/status` for its pc.
- **Watching a build on the board: no shell loops.** A loop with `$(...)` or pipes allocates
  and can starve the pool or block a swap-in until the watchdog kills the build (5 s, exit
  137; pid 1 panics). Use a non-allocating tracer.
- **Killing the local `zig_board.py` does not stop the job on the rig**, and it keeps the
  board lock. Filter processes by `comm`, never by text that matches your own command line.
- **Flash with both cores halted: never `set USE_CORE 0` around `program`.** OpenOCD's
  work area is SRAM 0x20010000, the start of the process pool on the PSRAM boards, so a
  running core 1 writes into the buffer being programmed. Erase and write report nothing;
  verify shows `Was 0x00` / SRAM pointers at a repeatable address. A Pi reboot does not
  clear it. For reset-only and GDB commands core 0 alone is fine.
- **`source/kernel/hot_functions.txt` rots silently:** Zig's inner numbers (`__func_N`,
  `struct_N`) move with any edit and differ per board, and `--ram-text` drops what it cannot
  find. After kernel changes run `scripts/hot_functions_refresh.py`; rank new lists only on
  a kernel with no list.
