#!/bin/bash
#
# yasos_flash_prep.sh DIR [NAME IMAGE ADDR]...
#
# Writes DIR/delta.tcl for OpenOCD. Sourced after `init` and `reset halt`, it loads
# scripts/openocd/yasos_flash.tcl, sets yasos_ff (a 256-byte 0xff file in DIR) and
# defines yasos_flash_images, which runs yasos_flash_delta for each NAME IMAGE ADDR
# (IMAGE split into 64 KiB parts under DIR/NAME). Call yasos_fast_clocks first.
# DIR is recreated.
#
set -euo pipefail
[ "$#" -ge 1 ] && [ $(( ($# - 1) % 3 )) = 0 ] || {
    echo "usage: $0 DIR [NAME IMAGE ADDR]..." >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
dir=$1; shift
rm -rf "$dir"
mkdir -p "$dir"
dir=$(realpath "$dir")
head -c 256 /dev/zero | tr '\0' '\377' > "$dir/ff256.bin"
{
    printf 'source {%s}\n' "$here/yasos_flash.tcl"
    printf 'set yasos_ff {%s}\n' "$dir/ff256.bin"
    printf 'proc yasos_flash_images {} {\n    global yasos_ff\n'
    while [ "$#" -gt 0 ]; do
        name=$1 image=$(realpath -e "$2") addr=$3; shift 3
        mkdir -p "$dir/$name"
        split -b 65536 -d -a 4 "$image" "$dir/$name/part."
        printf '    yasos_flash_delta %s {%s} %s $yasos_ff {' "$name" "$image" "$addr"
        for p in "$dir/$name"/part.*; do printf ' {%s}' "$p"; done
        printf ' }\n'
    done
    printf '}\n'
} > "$dir/delta.tcl"
