#!/bin/bash

# Rescue DP first to clear QSPI Quad I/O mode left by overclock firmware.
openocd -f interface/cmsis-dap.cfg -f target/rp2350-rescue.cfg \
    -c "adapter speed 5000" -c "init" -c "exit" 2>/dev/null || true
sleep 1

# A flash that went silent boots nothing, and no reset of the RP2350 wakes it: that takes
# commands of its own.  A flash that answers is left as it is.
qspi_tcl="$(cd "$(dirname "$0")/../.." && pwd)/scripts/openocd/yasos_flash.tcl"
recover=()
if [ -f "$qspi_tcl" ]; then
    recover=( -c "source {$qspi_tcl}" -c "yasos_qspi_recover" )
fi

openocd -c "set USE_CORE 0" -f interface/cmsis-dap.cfg -f target/rp2350.cfg \
    -c "adapter speed 20000" -c "init" -c "reset halt" "${recover[@]}" -c "reset run" -c "exit"
