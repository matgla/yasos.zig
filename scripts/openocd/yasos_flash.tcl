# yasos_flash.tcl -- faster RP2350 flashing through OpenOCD's rp2xxx driver.
#
# Sourced after `init` and `reset halt` (both cores halted) by scripts/flash.sh,
# scripts/hw_flash.sh, scripts/rig/reflash.sh and remote_smoke_tui.py's flash step,
# together with the delta.tcl that scripts/openocd/yasos_flash_prep.sh writes.
#
# yasos_fast_clocks: the driver calls the boot ROM's flash routines, which clock the
#   flash at clk_sys / 12, one bit wide. After a power-on or a rescue reset clk_sys is
#   the ring oscillator (~11 MHz): a page program then takes ~3.7 ms (68 KiB/s). With
#   clk_sys on PLL_SYS at 150 MHz it takes ~1.3 ms (192 KiB/s). Erase is the chip's
#   own time either way (~234 ms per 64 KiB on the W25Q128JV, 270 KiB/s). Measured on
#   the rig 2026-12-01. A `reset halt` (SYSRESETREQ) keeps whatever clocks the kernel
#   had set, so the switch goes through clk_ref before PLL_SYS is touched.
#
# yasos_qspi_recover: gets a flash that has stopped answering back without a power cycle
#   (yasos_fast_clocks ends with it; tests/smoke/reset_target.sh calls it too).
#
# yasos_flash_delta: erase + write only the 64 KiB blocks whose on-target checksum
#   differs from the image (erase alone is ~30 s for an 8 MB rootfs).

proc yasos_r32 {addr} {
    return [read_memory $addr 32 1]
}

proc yasos_wait {addr mask want what} {
    for {set i 0} {$i < 2000} {incr i} {
        if {([yasos_r32 $addr] & $mask) == $want} {
            return
        }
    }
    error "yasos_fast_clocks: timed out waiting for $what"
}

# clk_ref <- XOSC (12 MHz crystal), clk_sys <- PLL_SYS at 150 MHz (1500 MHz VCO / 5 / 2).
proc yasos_fast_clocks {} {
    set clocks 0x40010000
    set resets 0x40020000
    set xosc 0x40048000
    set pll 0x40050000
    set pll_sys_reset [expr {1 << 14}]

    # clk_sys -> clk_ref (glitchless mux), divider 1: it may be running on PLL_SYS now.
    mww [expr {$clocks + 0x3c}] 0
    yasos_wait [expr {$clocks + 0x44}] 0xffffffff 1 "clk_sys on clk_ref"
    mww [expr {$clocks + 0x40}] 0x10000

    # XOSC on (1-15 MHz range, ~1 ms startup), clk_ref -> XOSC, divider 1.
    mww [expr {$xosc + 0x0c}] 47
    mww $xosc 0x00fabaa0
    yasos_wait [expr {$xosc + 0x04}] 0x80000000 0x80000000 "XOSC stable"
    mww [expr {$clocks + 0x30}] 2
    yasos_wait [expr {$clocks + 0x38}] 0xffffffff 4 "clk_ref on XOSC"
    mww [expr {$clocks + 0x34}] 0x10000

    # PLL_SYS: reset, REFDIV 1, FBDIV 125, power up PLL + VCO, lock, POSTDIV 5 / 2.
    mww [expr {$resets + 0x2000}] $pll_sys_reset
    mww [expr {$resets + 0x3000}] $pll_sys_reset
    yasos_wait [expr {$resets + 0x08}] $pll_sys_reset $pll_sys_reset "PLL_SYS out of reset"
    mww $pll 1
    mww [expr {$pll + 0x08}] 125
    mww [expr {$pll + 0x3004}] 0x21
    yasos_wait $pll 0x80000000 0x80000000 "PLL_SYS lock"
    mww [expr {$pll + 0x0c}] [expr {(5 << 16) | (2 << 12)}]
    mww [expr {$pll + 0x3004}] 0x08

    # clk_sys -> aux source PLL_SYS.
    mww [expr {$clocks + 0x3c}] 0
    mww [expr {$clocks + 0x3c}] 1
    yasos_wait [expr {$clocks + 0x44}] 0xffffffff 2 "clk_sys on PLL_SYS"
    echo "Flashing with clk_sys on PLL_SYS at 150 MHz"
    yasos_qspi_recover
}

# The flash (CS0) and the PSRAM (CS1) share the QSPI data lines, and no reset of the RP2350
# resets either chip: only their own commands or a power cycle do. The reset does let go of
# the PSRAM's chip select, though, and a PSRAM that then takes itself for selected drives
# the lines over the flash's answers: "QSPI Flash id = 0xffffff not recognised", random ids
# in between, through every reset and rescue (rig board a, 2026-12-29; it answered again
# once the PSRAM was deselected). The boot ROM's flash_exit_xip, which the driver runs, does
# not know the PSRAM. A flash in power-down (B9h) looks much the same. So the commands go
# out by hand through the QMI's direct mode, mildest remedy first, with the flash id read
# after each one -- the log then says which one it took.

# One chip-select window: CS is the ASSERT_CSxN bit (4 flash, 8 PSRAM), WORDS go to
# DIRECT_TX. Returns what came back. SCK is clk_sys / 250: any clk_sys will do.
proc yasos_qspi_xfer {cs words} {
    set qmi 0x400d0000
    set csr [expr {(250 << 22) | 1}]
    set rx {}
    mww $qmi $csr
    mww $qmi [expr {$csr | $cs}]
    foreach w $words {
        mww [expr {$qmi + 4}] $w
        # TXEMPTY and not BUSY
        yasos_wait $qmi 0x802 0x800 "the QMI direct mode"
        while {([yasos_r32 $qmi] & 0x10000) == 0} {
            lappend rx [expr {[yasos_r32 [expr {$qmi + 8}]] & 0xff}]
        }
    }
    mww $qmi $csr
    return $rx
}

# BYTE on all four lines: IWIDTH quad, OE, NOPUSH.
proc yasos_qspi_quad {byte} {
    return [expr {$byte | (2 << 16) | (1 << 19) | (1 << 20)}]
}

# The JEDEC id in the driver's byte order (W25Q128: 0x1840ef).
proc yasos_qspi_flash_id {} {
    set rx [yasos_qspi_xfer 4 {0x9f 0 0 0}]
    return [expr {[lindex $rx 1] | ([lindex $rx 2] << 8) | ([lindex $rx 3] << 16)}]
}

# A manufacturer, a capacity of 1 to 64 MiB, and the same answer twice.
proc yasos_qspi_flash_answers {} {
    set id [yasos_qspi_flash_id]
    set maker [expr {$id & 0xff}]
    set capacity [expr {$id >> 16}]
    return [expr {$maker != 0 && $maker != 0xff && $capacity >= 0x14 && $capacity <= 0x1a
        && [yasos_qspi_flash_id] == $id}]
}

# Out of continuous read (ones on all lines through the address and mode bits) and of
# QPI, out of power-down, then a reset. The status register's QE bit is non-volatile.
proc yasos_qspi_reset_flash {} {
    set ones [yasos_qspi_quad 0xff]
    yasos_qspi_xfer 4 [list $ones $ones $ones $ones]
    yasos_qspi_xfer 4 [list $ones]
    yasos_qspi_xfer 4 {0xff 0xff}
    foreach cmd {0xab 0x66 0x99} {
        yasos_qspi_xfer 4 [list $cmd]
    }
    sleep 1
}

# The PSRAM's chip select: the pin's pull-up on (IE, 4 mA, Schmitt, no isolation), XIP_CS1.
proc yasos_qspi_deselect_psram {gpio} {
    mww [expr {0x40038004 + 4 * $gpio}] 0x5a
    mww [expr {0x40028004 + 8 * $gpio}] 9
}

# Out of quad mode (F5h) and a reset, in quad mode and then in serial mode.
proc yasos_qspi_reset_psram {} {
    foreach cmd {0xf5 0x66 0x99} {
        yasos_qspi_xfer 8 [list [yasos_qspi_quad $cmd]]
    }
    foreach cmd {0x66 0x99} {
        yasos_qspi_xfer 8 [list $cmd]
    }
    sleep 1
}

# The GPIO of the PSRAM's chip select: YASOS_PSRAM_CS, else by the board's type
# (hal/boards/*, psram.cs); empty when unknown -- another board's pin is not ours to drive.
proc yasos_psram_cs {} {
    global env
    if {[info exists env(YASOS_PSRAM_CS)]} {
        return $env(YASOS_PSRAM_CS)
    }
    if {[info exists env(YASOS_BOARD_TYPE)]} {
        switch -glob -- $env(YASOS_BOARD_TYPE) {
            pimoroni_pico_plus2* { return 47 }
            mspc* { return 0 }
        }
    }
    return ""
}

# Never fails: whatever comes next reports a flash that is still silent.
proc yasos_qspi_recover {} {
    if {[catch {yasos_qspi_recover_steps} err]} {
        echo "QSPI: recovery stopped: $err"
    }
    catch {mww 0x400d0000 0}
}

proc yasos_qspi_recover_steps {} {
    # IO and pads of both banks out of reset; the QSPI pins to the QMI, not isolated.
    mww 0x40023000 0x6c0
    yasos_wait 0x40020008 0x6c0 0x6c0 "the pads out of reset"
    foreach ctrl {0x14 0x1c 0x24 0x2c 0x34 0x3c} {
        mww [expr {0x40030000 + $ctrl}] 0
    }
    foreach pad {0x04 0x08 0x0c 0x10 0x14 0x18} {
        mww [expr {0x40043000 + $pad}] 0x100
    }

    if {[yasos_qspi_flash_answers]} {
        return
    }
    echo [format "QSPI: the flash does not answer (id 0x%06x)" [yasos_qspi_flash_id]]
    set steps [list {flash reset} {yasos_qspi_reset_flash}]
    set cs [yasos_psram_cs]
    if {$cs ne ""} {
        lappend steps {PSRAM deselected} \
            "yasos_qspi_deselect_psram $cs; yasos_qspi_reset_flash" \
            {PSRAM reset} {yasos_qspi_reset_psram; yasos_qspi_reset_flash}
    } else {
        echo "QSPI: PSRAM left alone, its chip select is unknown (YASOS_PSRAM_CS=<gpio>)"
    }
    foreach {what step} $steps {
        eval $step
        if {[yasos_qspi_flash_answers]} {
            if {$what eq "PSRAM deselected"} {
                # The next reset lets go of the pin again: leave nothing that would answer.
                yasos_qspi_reset_psram
            }
            echo [format "QSPI: the flash answers again after: %s (id 0x%06x)" $what \
                [yasos_qspi_flash_id]]
            return
        }
        echo [format "QSPI: still silent after: %s (id 0x%06x)" $what [yasos_qspi_flash_id]]
    }
    echo "QSPI: the flash needs a power cycle (on the rig: reboot the Pi)"
}

# Make the flash readable through XIP: after a reset the chip may still be in the
# kernel's continuous-read mode and the QMI reset or set up for other clocks. Programming
# a page of 0xff changes no bit (programming only clears bits), but the driver runs
# connect_internal_flash + flash_exit_xip around it, and afterwards the boot ROM leaves
# XIP on serial 03h reads at clk_sys / 12 and the driver resets the QMI address
# translation, so 0x10000000 is flash 0 again (it can survive a reset and map partition
# 1 there). (Newer OpenOCD has `rp2xxx rom_api_call`; the rig's has not.) The read clock
# then goes to clk_sys / 4 = 37.5 MHz (03h is good to 50 MHz): through the cached window
# that checksums at ~1.2 MB/s, against 260 KiB/s at /12 through the uncached alias,
# where OpenOCD's CRC routine pays a whole flash transaction per byte. Every later
# driver call puts /12 back.
proc yasos_flash_xip_readable {ff addr} {
    flash write_image $ff $addr bin
    yasos_flash_fast_reads
}

proc yasos_flash_fast_reads {} {
    set m0_timing 0x400d000c
    mww $m0_timing [expr {([yasos_r32 $m0_timing] & ~0xff) | 4}]
}

# Erase with retries: failed erases ("failed erasing sectors") come in bursts on the
# rig's boards, and a retry a moment later goes through.
proc yasos_flash_erase {addr size} {
    for {set i 1} {$i <= 6} {incr i} {
        if {[catch {flash erase_address pad $addr $size} err] == 0} {
            return
        }
        echo [format "Erase of 0x%08x (%d bytes) failed (try %d): %s" $addr $size $i $err]
    }
    error [format "erase of 0x%08x failed 6 times" $addr]
}

proc yasos_cat {out files} {
    set o [open $out wb]
    foreach f $files {
        set i [open $f rb]
        puts -nonewline $o [read $i]
        close $i
    }
    close $o
}

# Program IMAGE (a binary) at ADDR (64 KiB aligned XIP address) where the flash differs.
# PARTS: IMAGE split into 64 KiB pieces, in order. FF: a 256-byte file of 0xff. Each
# driver call costs ~0.25 s of setup, so contiguous changed blocks go out as one erase
# and one write per run of up to 1 MiB (one progress line each).
proc yasos_flash_delta {what image addr ff parts} {
    set block 0x10000
    set max_run 16
    yasos_flash_xip_readable $ff $addr

    set t0 [ms]
    set changed {}
    set total 0
    set i 0
    foreach p $parts {
        if {[catch {verify_image_checksum $p [expr {$addr + $i * $block}] bin}]} {
            lappend changed $i
            incr total [file size $p]
        }
        incr i
    }
    echo [format "Compared %s: %d of %d blocks of 64 KiB differ (%.1fs)" $what \
        [llength $changed] [llength $parts] [expr {([ms] - $t0) / 1000.0}]]
    if {[llength $changed] == 0} {
        return
    }

    # Runs of consecutive changed blocks, at most max_run long.
    set runs {}
    set run {}
    foreach i $changed {
        if {[llength $run] && ($i != [lindex $run end] + 1 || [llength $run] == $max_run)} {
            lappend runs $run
            set run {}
        }
        lappend run $i
    }
    lappend runs $run

    set t0 [ms]
    set done 0
    set written {}
    set dir [file dirname [lindex $parts 0]]
    foreach run $runs {
        set files {}
        foreach i $run {
            lappend files [lindex $parts $i]
        }
        set a [expr {$addr + [lindex $run 0] * $block}]
        set f [lindex $files 0]
        if {[llength $files] > 1} {
            set f $dir/run.[lindex $run 0].bin
            yasos_cat $f $files
        }
        lappend written $f $a
        set size [file size $f]
        yasos_flash_erase $a $size
        flash write_image $f $a bin
        incr done $size
        set dt [expr {([ms] - $t0) / 1000.0}]
        set rate [expr {$dt > 0 ? $done / 1024.0 / $dt : 0}]
        set eta [expr {$rate > 0 ? int(($total - $done) / 1024.0 / $rate) : 0}]
        echo [format "Writing %s: %.1f/%.1f MiB (%d%%), %.0f KiB/s, %ds elapsed, ETA %ds" \
            $what [expr {$done / 1048576.0}] [expr {$total / 1048576.0}] \
            [expr {$done * 100 / $total}] $rate [expr {int($dt)}] $eta]
    }

    # The unchanged blocks were just compared; check what was written.
    yasos_flash_fast_reads
    set t0 [ms]
    foreach {f a} $written {
        if {[catch {verify_image_checksum $f $a bin}]} {
            error [format "%s: flash at 0x%08x differs from the image after programming" $what $a]
        }
    }
    echo [format "Verified %s (checksum of the written blocks, %.1fs)" $what \
        [expr {([ms] - $t0) / 1000.0}]]
}

# Program the kernel ELF (segments at 0x10000000 = flash 0, the partition table, and
# 0x10020000) unless the flash already holds it.
proc yasos_flash_kernel {elf ff} {
    yasos_flash_xip_readable $ff 0x10120000
    if {[catch {verify_image_checksum $elf}] == 0} {
        echo "Unchanged kernel on the board (checksum), skipped"
        return
    }
    set t0 [ms]
    echo "Flashing kernel ([file size $elf] byte ELF, with verify)..."
    program $elf verify
    echo [format "Flashed kernel in %.1fs" [expr {([ms] - $t0) / 1000.0}]]
}
