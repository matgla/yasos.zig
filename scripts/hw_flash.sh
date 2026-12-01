#!/bin/bash
# Flash the staged images (rootfs.img, zig-out/bin/yasos_kernel) onto the RP2350 on
# the debug probe through scripts/openocd/yasos_flash.tcl, with one retry after an
# RP2350 debug-port rescue when the first attempt fails.  The board CI jobs
# (run_hw_*.sh) start here.
#
# The jobs of one CI run flash the same images one after another, but another
# flasher on the rig (matgla/tinycc's metrics runner) can come in between, so the
# board is checked instead of trusted: clk_sys goes to 150 MHz (the boot ROM clocks
# the flash at clk_sys / 12), then only the rootfs's 64 KiB blocks whose on-target
# checksum differs are erased and written, and the kernel only when its checksum
# differs -- a board that holds both is compared (~8 s) and reset.
# HW_FLASH_FORCE=1 programs both images whole.
#
# Copyright (c) 2026 Mateusz Stadnik
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.
set -euo pipefail
cd "$(dirname "$0")/.."
for artifact in rootfs.img zig-out/bin/yasos_kernel; do
    [ -f "$artifact" ] || { echo "hw_flash: $artifact missing -- stage the package first" >&2; exit 1; }
done
rescue_dp() {
    openocd -f interface/cmsis-dap.cfg -f target/rp2350-rescue.cfg \
        -c "adapter speed 5000" -c "init" -c "exit" 2>/dev/null || true
    sleep 1
}
prep=$(mktemp -d "${TMPDIR:-/tmp}/hw_flash.XXXXXX")
trap 'rm -rf "$prep"' EXIT
scripts/openocd/yasos_flash_prep.sh "$prep" rootfs rootfs.img 0x10120000
if [ "${HW_FLASH_FORCE:-0}" = 1 ]; then
    program=( -c "program rootfs.img 0x10120000" -c "program zig-out/bin/yasos_kernel verify" )
else
    program=( -c yasos_flash_images -c "yasos_flash_kernel zig-out/bin/yasos_kernel \$yasos_ff" )
fi
flash() {
    openocd -f interface/cmsis-dap.cfg -f target/rp2350.cfg -c "adapter speed 5000" \
        -c init -c "reset halt" -c "source {$prep/delta.tcl}" -c yasos_fast_clocks \
        "${program[@]}" -c "reset run" -c exit
}
# SWD at 5 MHz: at 16 MHz lane B's board (direct-wired
# probe) fails memory reads ("Failed to read memory", SWD WAIT) whenever the on-target
# crc algorithm times out and openocd verifies over SWD -- every time on that board.
# Programming is bound by the flash chip and the SWD verify by latency, so the faster
# clock bought nothing.
echo ">> Flashing rootfs.img + yasos_kernel (no rebuild)"
if ! flash; then
    echo ">> Initial flash failed; rescuing DP and retrying once" >&2
    rescue_dp
    flash
fi
