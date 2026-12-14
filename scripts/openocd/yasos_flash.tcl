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
