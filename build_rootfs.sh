#!/bin/bash

if [[ "$(uname)" == "Darwin" ]]; then
GETOPT_CMD="$(brew --prefix gnu-getopt 2>/dev/null)/bin/getopt"
if [[ ! -x "$GETOPT_CMD" ]]; then
  echo "ERROR: GNU getopt not found; install it with 'brew install gnu-getopt'."
  exit 2
fi
HOST_AR="$(brew --prefix llvm 2>/dev/null)/bin/llvm-ar"
if [[ ! -x "$HOST_AR" ]]; then
  echo "ERROR: llvm-ar not found; install it with 'brew install llvm'."
  exit 2
fi
else
GETOPT_CMD="/usr/bin/getopt"
HOST_AR="ar"
fi
# Parallelism for every make below (YASOS_JOBS overrides).
JOBS="${YASOS_JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
OPTIONS=co:d
LONGOPTIONS=clear,output:,debug-regalloc,debug,tcc-ab-knobs,no-kernel,with-pch,zig:

PARSED=$($GETOPT_CMD --options $OPTIONS --longoptions $LONGOPTIONS --name "$0" -- "$@")
if [[ $? -ne 0 ]]; then
    # If getopt has complained about anything, it will return a non-zero exit status
    exit 2
fi

eval set -- "$PARSED"

if [[ -z "${CC+x}" ]]; then
  CC=armv8m-yasc
else
  echo "Using CC: $CC"
fi
# Default value
CLEAR=false
BUILD_IMAGE=false
DEBUG_REGALLOC=false
DEBUG_TCC=false
# --tcc-ab-knobs: compile the getenv-driven bisect knobs (TCC_DISABLE_PASS,
# TCC_NO_REHEARSAL, TCC_KEEP_FWD_DRY, ...) back into the DEVICE compiler while
# leaving everything else exactly as a release build: TCC_DEBUG stays 0 and the
# optimization level stays -O2.  --debug also turns TCC_DEBUG on, which changes
# what the compiler does; that is the wrong tool for reproducing a specific
# fault and then bisecting it, because the arm you measure is not the arm that
# failed.  The knobs are inert unless their env var is set, so the only
# difference from a release build is ~14.6 KB of .text.
TCC_AB_KNOBS=false
# Precompiled headers trade flash space for a compile-time speedup that turned
# out to be too small to justify the size on rp2350. Off by default; re-enable
# with --with-pch.
GENERATE_PCH=false
# --zig <dir>: build the Zig compiler from that source tree into the image.
ZIG_SOURCE=""
# When a rootfs image is produced (-o), also rebuild the kernel so the freshly
# built image (which the kernel .incbin's) is actually embedded. Without this the
# kernel/QEMU silently runs a STALE romfs (e.g. an old armv8m-yasc) after a tcc or
# rootfs change. Opt out with --no-kernel (e.g. when the caller runs zig build
# itself, like scripts/run_qemu_smoke.sh).
REBUILD_KERNEL=true

# Process the options
while true; do
    case "$1" in
        -c|--clear)
            CLEAR=true
            shift
            ;;
        -o|--output)
            BUILD_IMAGE=true
            OUTPUT_FILE=$2
            shift 2
            ;;
        -d|--debug-regalloc)
            DEBUG_REGALLOC=true
            shift
            ;;
        --debug)
          DEBUG_TCC=true
          shift
          ;;
        --tcc-ab-knobs)
          TCC_AB_KNOBS=true
          shift
          ;;
        --no-kernel)
          REBUILD_KERNEL=false
          shift
          ;;
        --with-pch)
          GENERATE_PCH=true
          shift
          ;;
        --zig)
          ZIG_SOURCE=$2
          shift 2
          ;;
        --)
            shift
            break
            ;;
        *)
            echo "Unknown option: $1"
            exit 3
            ;;
    esac
done
SCRIPT_DIR=$(dirname "$(realpath "$0")")

# genromfs packs the image; check before spending minutes on the toolchain.
# Without it the image is never written and the kernel's `.incbin "rootfs.img"`
# fails much later with "can't find .incbin file".
if $BUILD_IMAGE && ! command -v genromfs >/dev/null 2>&1; then
  echo "ERROR: genromfs not found in PATH (needed for -o $OUTPUT_FILE). Install it, e.g. 'sudo apt install genromfs'."
  exit 1
fi

PREFIX=$SCRIPT_DIR/rootfs/usr
# tcc is safe by default (the yasc dialect, -Wall, -Wlifetime, unsafe C as
# errors).  Everything built here is regular C until it is ported, ours and
# third-party alike, so every tcc compile gets -ccompat.
COMPAT_CFLAGS="-ccompat"
TARGET_BUILD_EXTRA_CFLAGS="$COMPAT_CFLAGS"
if ! $DEBUG_TCC; then
  TARGET_BUILD_EXTRA_CFLAGS="$COMPAT_CFLAGS -O2"
fi
# Debug info is opt-in (--debug): -g bloats every binary in the image and, under
# tcc, pins otherwise-collectable code (do_compact keeps dead late-reopt bodies
# when debug info references them). Makefiles receive this as ROOTFS_DEBUG_CFLAGS
# and must not hardcode -g themselves.
DEBUG_CFLAGS=""
if $DEBUG_TCC; then
  DEBUG_CFLAGS="-g"
fi

# ---- Userspace floating point (KConfig: CONFIG_BUILD_USERSPACE_HARDWARE_FP) ----
#
# Rather than sprinkle -mfpu across ~20 Makefiles (half of which pass no CFLAGS
# of their own) and every link line, the mode is compiled into the toolchain:
# both tcc stages get -DCONFIG_TCC_DEFAULT_FPU=<enum>, so `armv8m-yasc` and the
# on-device `tcc` default to that FPU. That reaches libraries, applications,
# tcc's own bootstrap, and programs compiled later on the device, and makes the
# link step select the matching __aeabi_* runtime (librp2350fp / libvfpv4sp /
# libsoftfp) on its own.
#
# The float ABI is deliberately NOT changed: -mfpu only says which instructions
# may be emitted inline. FP arguments stay in general-purpose registers, so
# objects and .so files built before and after the switch stay compatible.
KERNEL_CONFIG_JSON="$SCRIPT_DIR/config/target/config.json"
FP_MODE="soft"
FP_LINKAGE="static"
TCC_FP_DEFINE=""
if [ -f "$KERNEL_CONFIG_JSON" ] && command -v python3 >/dev/null 2>&1; then
  FP_MODE=$(python3 - "$KERNEL_CONFIG_JSON" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    print("soft")
    sys.exit(0)
if not cfg.get("build_userspace_hardware_fp"):
    print("soft")
else:
    print(cfg.get("build_userspace_fp_mfpu") or "soft")
PYEOF
)
  FP_LINKAGE=$(python3 - "$KERNEL_CONFIG_JSON" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    print("static")
    sys.exit(0)
print("shared" if cfg.get("build_userspace_fp_shared") else "static")
PYEOF
)
fi
case "$FP_MODE" in
  soft)
    # Say "no FPU" explicitly instead of leaving tcc at its ARM_FPU_AUTO
    # default. AUTO already lands on the soft codegen tables, so the code is
    # the same either way -- but AUTO still predefines __ARM_FP 12, which tells
    # every library it is being built for a part that has an FPU. libc's
    # vfork() believed it and kept its `vpush {s0-s31}` path, which NOCP-faults
    # on a core with no FPU (QEMU's mps3-an524 Cortex-M33 model, Cortex-M23).
    TCC_FP_DEFINE="-DCONFIG_TCC_DEFAULT_FPU=ARM_FPU_NONE"
    ;;
  rp2350|rp2350-dcp)
    TCC_FP_DEFINE="-DCONFIG_TCC_DEFAULT_FPU=ARM_FPU_RP2350"
    ;;
  fpv5-sp-d16)
    TCC_FP_DEFINE="-DCONFIG_TCC_DEFAULT_FPU=ARM_FPU_FPV5_SP_D16"
    ;;
  fpv5-d16)
    TCC_FP_DEFINE="-DCONFIG_TCC_DEFAULT_FPU=ARM_FPU_FPV5_D16"
    ;;
  fpv4-sp-d16)
    TCC_FP_DEFINE="-DCONFIG_TCC_DEFAULT_FPU=ARM_FPU_FPV4_SP_D16"
    ;;
  *)
    echo "ERROR: unknown CONFIG_BUILD_USERSPACE_FP_MFPU '$FP_MODE'."
    echo "       Add it to the case in build_rootfs.sh (and to tcc's -mfpu parser)."
    exit 1
    ;;
esac

# ---- One shared FP runtime (KConfig: CONFIG_BUILD_USERSPACE_FP_SHARED) ----
#
# Same delivery mechanism as the -mfpu default above, and for the same reason:
# this is a *link* decision, and none of the per-library Makefiles thread
# LDFLAGS. -DCONFIG_TCC_DEFAULT_FP_LIB makes both tcc stages bind
# /usr/lib/lib<runtime>.so instead of copying fp/lib<runtime>.a into every
# module, so the rootfs ends up with one copy of the __aeabi_ set and an image's
# own -mfpu decides which implementation it runs.
if [ "$FP_LINKAGE" = "shared" ]; then
  TCC_FP_DEFINE="$TCC_FP_DEFINE -DCONFIG_TCC_DEFAULT_FP_LIB=ARM_FP_LIB_SHARED"
fi
echo "Userspace floating point: $FP_MODE (runtime linkage: $FP_LINKAGE)"

# ---- Applications (KConfig: apps/Kconfig, CONFIG_APP_<NAME>) ----
#
# The apps the configuration leaves out, by directory name (build_app below);
# with no configuration every app goes in. CONFIG_APP_ZIG builds the Zig
# compiler without --zig: from $YASOS_IMAGE_ZIG, else the fork pinned in
# apps/zig/zig_fork.txt.
APPS_LEFT_OUT=""
APP_ZIG=false
if [ -f "$KERNEL_CONFIG_JSON" ] && command -v python3 >/dev/null 2>&1; then
  APPS_LEFT_OUT=$(python3 - "$KERNEL_CONFIG_JSON" <<'PYEOF'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
print(" ".join(k[len("app_"):] for k, v in sorted(cfg.items()) if k.startswith("app_") and v is False))
PYEOF
)
  grep -q '"app_zig": *true' "$KERNEL_CONFIG_JSON" && APP_ZIG=true
fi
[ -n "$APPS_LEFT_OUT" ] && echo "Applications left out (CONFIG_APP_*=n): $APPS_LEFT_OUT"
if [ -z "$ZIG_SOURCE" ] && $APP_ZIG; then
  if [ -n "${YASOS_IMAGE_ZIG:-}" ]; then
    ZIG_SOURCE=$YASOS_IMAGE_ZIG
  else
    "$SCRIPT_DIR/apps/zig/fetch_fork.sh" "$SCRIPT_DIR/.cache/zig-fork" || exit 1
    ZIG_SOURCE=$SCRIPT_DIR/.cache/zig-fork
  fi
fi

# Switching FP mode changes code generation for every object, but make only
# looks at timestamps -- an incremental build would silently keep soft-float
# objects and link them against a hardware FP runtime. Force the full rebuild
# the switch actually requires.
FP_MODE_STAMP="$SCRIPT_DIR/apps/yascc/.yasos-build/fp-mode"
# The stamp carries the linkage too: switching between one shared runtime and a
# private copy per module changes every link line, and make sees no source
# change at all -- the old .so files would keep their absorbed __aeabi_ copies
# and go on winning every lookup.
FP_MODE_STAMP_VALUE="$FP_MODE/$FP_LINKAGE"
if [ -f "$FP_MODE_STAMP" ] && [ "$(cat "$FP_MODE_STAMP")" != "$FP_MODE_STAMP_VALUE" ]; then
  echo "Userspace floating point changed ($(cat "$FP_MODE_STAMP") -> $FP_MODE_STAMP_VALUE): forcing a clean rebuild."
  CLEAR=true
fi

echo "Building rootfs from $SCRIPT_DIR..."
cd $SCRIPT_DIR

if $CLEAR; then
  echo "Clearing..."
  rm -rf rootfs
  rm -rf apps/shell/build
  rm -rf apps/coreutils/build
  rm -rf apps/cowsay/build
  rm -rf apps/ascii_animations/build
  rm -rf apps/textvaders/build
  rm -rf apps/hello_world/build
  rm -rf apps/prun/build
  rm -rf apps/fbdemo/build
  rm -rf libs/libc/build
  rm -rf libs/libdl/build
  rm -rf libs/pthread/build
  rm -rf libs/yasos_curses/build
  rm -rf apps/textvaders/build
  rm -rf apps/hexdump/build
  rm -rf apps/pioasm/build
  rm -rf apps/more/build
  rm -rf apps/ccat/build
  rm -rf apps/mdcat/build
  rm -rf apps/yaffdump/build
  rm -rf apps/yaffdump/tests/build
  rm -rf apps/strip/build apps/strip/build-host apps/strip/tests/build
  rm -rf apps/ptracetest/build
  rm -rf apps/dltest/build
  rm -rf apps/time/build
  rm -rf libs/libm/build
  rm -rf apps/yasvi/build
  rm -rf apps/mkfs/build
  rm -rf apps/longjump_tester/build
  rm -rf apps/sdbench/build
  rm -rf apps/syscallbench/build
  rm -rf apps/fpbench/build

  rm -rf apps/yascc/bin
  rm -rf apps/yascc/.yasos-build
  ( cd apps/yascc && make clean ) || true
  ( cd apps/zork && make clean ) || true
fi
mkdir -p rootfs
mkdir -p rootfs/usr/include
mkdir -p rootfs/usr/lib
mkdir -p rootfs/proc
# Mount points for /etc/fstab: the SD card's partitions (/boot, /var, /opt,
# /home), /root bound to /home/root, and the QEMU exchange disk (/mnt).
mkdir -p rootfs/root
mkdir -p rootfs/home
mkdir -p rootfs/mnt
mkdir -p rootfs/boot
mkdir -p rootfs/var
mkdir -p rootfs/opt
# /etc is kept in-tree under etc/ (fstab), like include/ below, and so are the
# scripts that ship in /usr (usr/bin/cardreformat).
mkdir -p rootfs/etc
cp $SCRIPT_DIR/etc/* rootfs/etc/
# The system time zone (docs/timezones.md): /etc/localtime is read-only here,
# so it points to the card, where `settz` puts a link to a zone. Dangling --
# no card, nothing chosen -- means UTC.
ln -sfn /var/etc/localtime rootfs/etc/localtime
mkdir -p rootfs/usr/bin
# The previous image build linked duplicate files (scripts/rootfs_dedupe.py);
# turn them back into files before anything installs over them.
python3 "$SCRIPT_DIR/scripts/rootfs_dedupe.py" rootfs --undo || exit 1
cp -r $SCRIPT_DIR/usr/. rootfs/usr/
cd rootfs
if [ ! -e lib ] && [ ! -L lib ]; then
  ln -s usr/lib lib
fi
if [ ! -e bin ] && [ ! -L bin ]; then
  ln -s usr/bin bin
fi
ls -lah
pwd
cd ..
# /tmp is an empty directory, not a symlink: the kernel mounts the hybrid
# RAM/disk filesystem over it at boot (CONFIG_TMPFS_ENABLE, source/main.zig), and
# a mount point has to be a real directory — the VFS verifies it exists in the
# parent filesystem, and resolving a romfs symlink to /root/tmp inside the romfs
# finds nothing. Bodies too large for the arena still end up in
# CONFIG_TMPFS_SPILL_DIRECTORY on the writable rootfs.
rm -rf rootfs/tmp
mkdir -p rootfs/tmp
cp $SCRIPT_DIR/hello_world.c rootfs/usr
cp $SCRIPT_DIR/hello_script.sh rootfs/usr

# yasos-specific userspace headers (kept in-tree under include/, since
# rootfs/ is generated). yasos/fb.h is the /dev/fb0 interface.
mkdir -p rootfs/usr/include/yasos
cp $SCRIPT_DIR/include/yasos/*.h rootfs/usr/include/yasos

mkdir -p rootfs/dev
pwd
cd libs

TINYCC_DIR="$SCRIPT_DIR/apps/yascc"
TINYCC_STAMP_DIR="$TINYCC_DIR/.yasos-build"

touch_stamp()
{
  mkdir -p "$TINYCC_STAMP_DIR"
  touch "$1"
}

tinycc_sources_newer_than()
{
  local stamp_file="$1"

  if [ ! -f "$stamp_file" ]; then
    return 0
  fi

  # Compare real source files against the stamp written after a successful
  # build.  Exclude directories and files that are generated during the
  # build itself (config.h, config.mak, conftest.c, include/, .yasos-build/,
  # and the generated tccdefs_*_.h: configure rewrites config.mak, which the
  # Makefile regenerates tccdefs_table_.h from, so counting them made every
  # run look stale).  tests/ is pruned: nothing in it feeds the compiler and
  # its generated trees hold hundreds of thousands of files.
  find "$TINYCC_DIR" \
    \( -path "$TINYCC_DIR/.git" \
       -o -path "$TINYCC_DIR/.github" \
       -o -path "$TINYCC_DIR/.pytest_cache" \
       -o -path "$TINYCC_DIR/.claude" \
       -o -path "$TINYCC_DIR/.venv" \
       -o -path "$TINYCC_DIR/venv" \
       -o -path "$TINYCC_DIR/tests" \
       -o -path "$TINYCC_DIR/.yasos-build" \
       -o -path "$TINYCC_DIR/bin" \
       -o -path "$TINYCC_DIR/build" \
       -o -path "$TINYCC_DIR/include" \
       -o -path "$TINYCC_DIR/lib" \
       -o -path "$TINYCC_DIR/rootfs" \) -prune -o \
    -type f \( -name '*.c' \
       -o -name '*.h' \
       -o -name '*.s' \
       -o -name '*.S' \
       -o -name 'Makefile' \
       -o -name 'configure' \
       -o -name 'VERSION' \) \
    ! -name 'config.h' \
    ! -name 'config.mak' \
    ! -name 'conftest.c' \
    ! -name '*_.h' \
    -newer "$stamp_file" -print -quit | grep -q . && return 0

  # lib/ is pruned above because the build copies headers and archives into it,
  # which would otherwise make every rebuild look stale forever.  lib/fp is the
  # exception: it is hand-written FP runtime source, and leaving it unscanned
  # meant an edit to librp2350fp (__aeabi_d2f, the DCP sequences) rebuilt
  # nothing and silently shipped the previous archive -- the change appears to
  # have no effect at all, which is a bad way to spend a device test cycle.
  # Its build/ subdirectory holds the generated objects and stays pruned.
  # libtcc1's own sources are the files directly in lib/.
  find "$TINYCC_DIR/lib" -maxdepth 1 \
    -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' -o -name 'Makefile' \) \
    -newer "$stamp_file" -print -quit | grep -q . && return 0
  find "$TINYCC_DIR/lib/fp" \
    -path "$TINYCC_DIR/lib/fp/build" -prune -o \
    -type f \( -name '*.c' -o -name '*.h' -o -name '*.S' -o -name 'Makefile' \) \
    -newer "$stamp_file" -print -quit | grep -q .
}

# Copy the four __aeabi_ runtimes into the rootfs.
#
# Called twice, and the early call is the load-bearing one: with
# CONFIG_BUILD_USERSPACE_FP_SHARED the runtime is a *dependency* of libc.so
# rather than something absorbed into it, and libc is the very first thing
# stage 1 builds.  The cross compiler searches rootfs/usr/lib for it (see
# YASOS_LIBPATHS below), so on a clean tree the link fails with
# "library 'rp2350fp' not found" unless the .so is already sitting there.
# Both the .so and the .a go in: the .a is what -mfp-lib=static links, which
# apps/fpbench uses deliberately to price the dynamic path against.
install_fp_libraries()
{
  local fplib
  mkdir -p "$1"
  for fplib in $SCRIPT_DIR/apps/yascc/lib/fp/libsoftfp.{a,so} \
               $SCRIPT_DIR/apps/yascc/lib/fp/libvfpv4sp.{a,so} \
               $SCRIPT_DIR/apps/yascc/lib/fp/libvfpv5dp.{a,so} \
               $SCRIPT_DIR/apps/yascc/lib/fp/librp2350fp.{a,so}; do
    if [ -f "$fplib" ]; then
      cp "$fplib" "$1"
      echo "Installed $(basename $fplib) to $1"
    fi
  done
}

build_cross_compiler()
{
  echo "Building cross compiler..."
  cd "$SCRIPT_DIR/apps/yascc" || exit 1
  if $CLEAR; then
    # Only force a fresh tinycc rebuild when explicitly requested.
    make distclean 2>/dev/null || true
    rm -f config.h config.mak *.o
  fi
  mkdir -p bin
  # Use explicit workspace paths to avoid system newlib
  YASOS_SYSROOT="$SCRIPT_DIR/rootfs"
  YASOS_LIBPATHS="$SCRIPT_DIR/rootfs/usr/lib:{B}:$SCRIPT_DIR/rootfs/lib"
  YASOS_CRTPREFIX="$SCRIPT_DIR/rootfs/usr/lib"
  # rootfs/usr/include first (the tcc intrinsic headers are mirrored there
  # byte-identically), so libc headers resolve on the first probe instead of
  # missing {B}/include with an ENOENT every time -- each failed open is a VFS
  # path-walk + dir scan on device.  {B}/include stays as fallback for tcclib.h.
  YASOS_SYSINCLUDES="$SCRIPT_DIR/rootfs/usr/include:{B}/include"

  CROSS_TCC_DEBUG_DEFINE="-DTCC_DEBUG=0"
  CROSS_EXTRA_CFLAGS="$CROSS_TCC_DEBUG_DEFINE -O2 -DTARGETOS_YasOS=1 -DCONFIG_TCC_BCHECK=0 -Wall -Werror"
  CROSS_CONFIG_DEBUG=""
  if $DEBUG_TCC; then
    CROSS_CONFIG_DEBUG="--debug --enable-O2"
    CROSS_TCC_DEBUG_DEFINE="-DTCC_DEBUG=1"
    CROSS_EXTRA_CFLAGS="$CROSS_TCC_DEBUG_DEFINE -g -O2 -DTARGETOS_YasOS=1 -DCONFIG_TCC_BCHECK=0 -Wall -Werror"
  fi
  if $DEBUG_REGALLOC; then
    CROSS_EXTRA_CFLAGS="$CROSS_EXTRA_CFLAGS -DTCC_REGALLOC_DEBUG"
  fi
  # Default -mfpu for everything this compiler builds (see the FP_MODE block
  # near the top). Empty when userspace floating point is soft.
  CROSS_EXTRA_CFLAGS="$CROSS_EXTRA_CFLAGS $TCC_FP_DEFINE"
  CROSS_STAMP_FILE="$TINYCC_STAMP_DIR/cross.stamp"

  if ! $CLEAR && [ -f "$CROSS_STAMP_FILE" ] && [ -f "$SCRIPT_DIR/apps/yascc/bin/armv8m-yasc" ] && ! tinycc_sources_newer_than "$CROSS_STAMP_FILE" && [ ! "$SCRIPT_DIR/build_rootfs.sh" -nt "$CROSS_STAMP_FILE" ]; then
    echo "Cross compiler already up to date."
    PATH=$SCRIPT_DIR/apps/yascc/bin:$PATH
    cd "$SCRIPT_DIR/libs"
    return
  fi

  ./configure --extra-cflags="$CROSS_EXTRA_CFLAGS" \
    --enable-cross --config-asm=yes --config-bcheck=no --config-pie=yes --config-pic=yes \
    $CROSS_CONFIG_DEBUG \
    --prefix="$SCRIPT_DIR/apps/yascc" \
    --sysroot="$YASOS_SYSROOT" \
    --libpaths="$YASOS_LIBPATHS" \
    --crtprefix="$YASOS_CRTPREFIX" \
    --sysincludepaths="$YASOS_SYSINCLUDES"
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  # Save cross-compiler config for later comparison with native build
  cp config.h config.h.cross
  # A previous run's native bootstrap (build_c_compiler) leaves ARM-target
  # objects in armv8m-arch/arm/libarm.a and the armv8m-*.o files. The nested
  # arch Makefile keys recompilation on source timestamps only — not on the
  # active CC — so a cross rebuild here would re-archive those ARM objects and
  # the host-gcc link of armv8m-yasc rejects them ("relocations in generic ELF
  # (EM: 40)" / "file in wrong format"). Drop the prior build objects so the
  # cross stage recompiles everything for the host. (Symmetric to the cleanup
  # in build_c_compiler before the native bootstrap.)
  # armv8m-source/ holds the relocated opt/backend objects (post source/opt
  # reorg) — dropping only armv8m-arch/armv8m-ir would reuse the other stage's
  # objects and fail the link with "unrecognized file type".
  rm -rf armv8m-arch armv8m-ir armv8m-source armv8m-*.o *.o
  make -j$JOBS AR="$HOST_AR" CROSS_FLAGS=-I$SCRIPT_DIR/libs/libc/include INC-armv8m="$YASOS_SYSINCLUDES"
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  PATH=$SCRIPT_DIR/apps/yascc/bin:$PATH
  echo "Installing cross compiler..."
  make install AR="$HOST_AR" INC-armv8m="$YASOS_SYSINCLUDES"
  if [ $? -ne 0 ]; then
    exit -1;
  fi

  # Verify cross-compiler was installed
  if [ ! -f "$SCRIPT_DIR/apps/yascc/bin/armv8m-yasc" ]; then
    echo "ERROR: Cross-compiler armv8m-yasc not found after install!"
    exit 1
  fi
  touch_stamp "$CROSS_STAMP_FILE"
  echo "Cross-compiler installed at: $SCRIPT_DIR/apps/yascc/bin/armv8m-yasc"

  cd "$SCRIPT_DIR/libs"
}

build_c_compiler()
{
  echo "Building C compiler..."
  cd "$SCRIPT_DIR/apps/yascc" || exit 1
  mkdir -p bin
  PATH=$SCRIPT_DIR/apps/yascc/bin:$PATH
  # gcc -o armv8m-yasc.o -c tcc.c -DTCC_TARGET_ARM -DTCC_ARM_VFP -DTCC_ARM_EABI -DTCC_ARM_HARDFLOAT -DTCC_TARGET_ARM_THUMB -DTCC_TARGET_ARM_ARCHV8M -DCONFIG_TCC_CROSSPREFIX="\"armv8m-\"" -I. -DTCC_GITHASH="\"2025-05-11 armv8m@ec701fe2*\"" -DTCC_DEBUG=2 -g -O0 -Wdeclaration-after-statement -Wno-unused-result

  # Use the workspace rootfs as sysroot to avoid linking against system newlib
  YASOS_SYSROOT="$SCRIPT_DIR/rootfs"
  YASOS_LIBPATHS="$SCRIPT_DIR/rootfs/usr/lib:{B}:$SCRIPT_DIR/rootfs/lib"
  YASOS_CRTPREFIX="$SCRIPT_DIR/rootfs/usr/lib"
  YASOS_SYSINCLUDES="$SCRIPT_DIR/rootfs/usr/include:{B}/include"

  NATIVE_TCC_DEBUG_CONFIG=""
  # CONFIG_TCC_DEBUG (the on-target `-dump-ir` / `-dump-ir-passes=` flags) is off
  # here, and -DCONFIG_TCC_CHECKS=0 drops -bench's allocation sites, the
  # per-instruction R9 check and the ICE messages: --tcc-ab-knobs and --debug-tcc put
  # them back.
  # -DCONFIG_TCC_DEBUG_ENV=0 compiles out the ~30 getenv-driven debug/bisect
  # knobs (TCC_DISABLE_PASS, TCC_NO_COALESCE, DBG_CLINL, SCAN_OVERLAP, ...); see
  # apps/yascc/tccdbgenv.h.  The device compiler is XIP-miss-bound, so the dead
  # trace blocks and verifiers cost flash and cache lines for nothing: dropping
  # them is .text -14,584 B / -17,272 B total, with byte-identical output.  The
  # HOST cross keeps them (the Makefile default follows CONFIG_TCC_DEBUG), so the
  # bisect tooling is unaffected.  --debug-tcc puts them back on-device.
  NATIVE_TCC_DEBUG_DEFINE="-DTCC_DEBUG=0 -DCONFIG_TCC_DEBUG_ENV=0 -DCONFIG_TCC_CHECKS=0"
  NATIVE_TCC_DEBUG_OPT="${NATIVE_TCC_OPT_OVERRIDE:--O2}"
  if $DEBUG_TCC; then
    NATIVE_TCC_DEBUG_CONFIG="--debug --enable-O2"
    NATIVE_TCC_DEBUG_DEFINE="-DTCC_DEBUG=1 -DCONFIG_TCC_DEBUG -DCONFIG_TCC_DEBUG_ENV=1"
    NATIVE_TCC_DEBUG_OPT="-O2"
  elif $TCC_AB_KNOBS; then
    # Knobs only. TCC_DEBUG stays 0 and the -O level is untouched, so this
    # binary behaves like the release one and a fault reproduced here is the
    # same fault -- which is what makes the TCC_DISABLE_PASS bisect valid.
    NATIVE_TCC_DEBUG_DEFINE="-DTCC_DEBUG=0 -DCONFIG_TCC_DEBUG -DCONFIG_TCC_DEBUG_ENV=1"
  fi
  # The on-device compiler defaults to the same FPU as the cross compiler, so a
  # program compiled on the device matches the libraries it links against.
  # (Appended after the --debug-tcc branch, which replaces the string wholesale
  # and used to drop this.)
  NATIVE_TCC_DEBUG_DEFINE="$NATIVE_TCC_DEBUG_DEFINE $TCC_FP_DEFINE ${TCC_NATIVE_EXTRA_CFLAGS:-}"
  # The functions the loader runs from SRAM (docs/hot_text.md in tinycc).
  # TCC_HOT_TEXT_FILE overrides the list; empty means none.
  NATIVE_HOT_TEXT_FILE="${TCC_HOT_TEXT_FILE-$SCRIPT_DIR/apps/yascc/source/driver/hot_functions.txt}"
  NATIVE_HOT_TEXT_FLAG=""
  if [ -n "$NATIVE_HOT_TEXT_FILE" ]; then
    # Without it the compiler still works and takes twice as long: not by accident.
    if [ ! -f "$NATIVE_HOT_TEXT_FILE" ]; then
      echo "ERROR: hot function list '$NATIVE_HOT_TEXT_FILE' not found (TCC_HOT_TEXT_FILE= builds without one)"
      exit 1
    fi
    NATIVE_HOT_TEXT_FLAG="-Wl,--hot-text=$NATIVE_HOT_TEXT_FILE"
  fi

  NATIVE_STAGE1_OUTPUT="$SCRIPT_DIR/apps/yascc/bin/armv8m-yasc.elf"
  NATIVE_STAGE2_OUTPUT="$PREFIX/bin/yasc"
  NATIVE_STAGE1_STAMP_FILE="$TINYCC_STAMP_DIR/native-stage1.stamp"
  NATIVE_STAGE2_STAMP_FILE="$TINYCC_STAMP_DIR/native-stage2.stamp"
  SKIP_NATIVE_STAGE1=false
  SKIP_NATIVE_STAGE2=false

  if ! $CLEAR && [ -f "$NATIVE_STAGE1_STAMP_FILE" ] && [ -f "$NATIVE_STAGE1_OUTPUT" ] && ! tinycc_sources_newer_than "$NATIVE_STAGE1_STAMP_FILE"; then
    SKIP_NATIVE_STAGE1=true
  fi

  if ! $CLEAR && [ -f "$NATIVE_STAGE2_STAMP_FILE" ] && [ -f "$NATIVE_STAGE2_OUTPUT" ] && ! tinycc_sources_newer_than "$NATIVE_STAGE2_STAMP_FILE"; then
    SKIP_NATIVE_STAGE2=true
  fi

  # First stage: build with host paths to get working binary
  # Link against YasOS libraries, not host libraries.
  # The native armv8m bootstrap also needs the target runtime helpers archive explicitly.
  YASOS_LIBS="$SCRIPT_DIR/apps/yascc/lib/tcc/armv8m-libtcc1.a -lpthread -ldl -lc -lm"
  if $SKIP_NATIVE_STAGE1; then
    echo "Native compiler stage 1 already up to date."
  else
    ./configure --cc=yasc --cpu=armv8m \
      --extra-cflags="$COMPAT_CFLAGS -Wall -Werror $NATIVE_TCC_DEBUG_DEFINE $DEBUG_CFLAGS $NATIVE_TCC_DEBUG_OPT -DTCC_ARM_VFP -DTCC_ARM_EABI=1 -DCONFIG_TCC_BCHECK=0 -DTCC_ARM_HARDFLOAT -DTCC_TARGET_ARM_ARCHV8M -DTARGETOS_YasOS=1 -DTCC_TARGET_ARM_THUMB -DTCC_TARGET_ARM -DTCC_IS_NATIVE -I$PREFIX/include -fpie -fPIE -mcpu=cortex-m33 -fvisibility=hidden -ffunction-sections" \
      --extra-ldflags="-fpie -fPIE -fvisibility=hidden $DEBUG_CFLAGS -stack-size=$TCC_NATIVE_STACK_SIZE $NATIVE_HOT_TEXT_FLAG -Wl,--gc-sections -Wl,-Ttext=0x0 -Wl,-section-alignment=0x4 -DTCC_ARM_VFP -DTCC_TARGET_ARM -DTCC_ARM_EABI -DTCC_ARM_HARDFLOAT -DTCC_TARGET_ARM_ARCHV8M -DTCC_TARGET_ARM_THUMB -Wl,-oformat=elf32-littlearm" \
      --enable-cross --config-asm=yes --config-bcheck=no --config-pie=yes --config-pic=yes --config-ldl=no --config-pthread=no \
      --disable-asan \
      $NATIVE_TCC_DEBUG_CONFIG \
      --prefix="$SCRIPT_DIR/apps/yascc" \
      --sysroot="$YASOS_SYSROOT" \
      --libpaths="$YASOS_LIBPATHS" \
      --crtprefix="$YASOS_CRTPREFIX" \
      --sysincludepaths="$YASOS_SYSINCLUDES" \
      --cross-prefix=armv8m-
    if [ $? -ne 0 ]; then
      exit -1;
    fi
    # The cross-compiler stage compiled the arch/ISA objects (armv8m-arch) and
    # the IR/core objects with the host gcc (x86).  The nested arch Makefile keys
    # recompilation on source timestamps only — not on the active CC or config.h —
    # so a plain `make armv8m-yasc` here re-archives those host objects into
    # armv8m-arch/arm/libarm.a, and the native armv8m-yasc link rejects them with
    # "invalid object file".  Drop all cross-stage build objects so the native
    # bootstrap recompiles everything with armv8m-yasc for the ARM target.
    # armv8m-source/ holds the relocated opt/backend objects (post source/opt
    # reorg) — dropping only armv8m-arch/armv8m-ir would reuse the other
    # stage's objects and fail the link with "unrecognized file type".
    rm -rf armv8m-arch armv8m-ir armv8m-source armv8m-*.o *.o
    # Archive with the host `ar`: archiving is target-agnostic, and the cross
    # stage's objects are not the target's.  (The tree builds with `yasc -ar`
    # too: that is how it builds on the board.)
    VERBOSE=1 make armv8m-yasc -j$JOBS AR="$HOST_AR" LIBS="$YASOS_LIBS" INC-armv8m="$YASOS_SYSINCLUDES"

    if [ $? -ne 0 ]; then
      exit -1;
    fi
    mv armv8m-yasc bin/armv8m-yasc.elf
    touch_stamp "$NATIVE_STAGE1_STAMP_FILE"

    if $CLEAR; then
      # Only force a fresh native tinycc reconfigure when explicitly requested.
      # Save the cross-compiler and FP libraries before distclean removes them.
      cp $SCRIPT_DIR/apps/yascc/bin/armv8m-yasc $SCRIPT_DIR/apps/yascc/bin/armv8m-yasc.saved
      mkdir -p /tmp/yasos-fp-libs-save
      cp $SCRIPT_DIR/apps/yascc/lib/fp/lib*.{a,so} /tmp/yasos-fp-libs-save/ 2>/dev/null || true
      cp $SCRIPT_DIR/apps/yascc/lib/fp/lib*.so.elf /tmp/yasos-fp-libs-save/ 2>/dev/null || true
      make distclean
      rm -f *.o armv8m-*.o
      # Restore the cross-compiler and FP libraries.
      mv $SCRIPT_DIR/apps/yascc/bin/armv8m-yasc.saved $SCRIPT_DIR/apps/yascc/bin/armv8m-yasc
      mkdir -p $SCRIPT_DIR/apps/yascc/lib/fp
      cp /tmp/yasos-fp-libs-save/* $SCRIPT_DIR/apps/yascc/lib/fp/ 2>/dev/null || true
      rm -rf /tmp/yasos-fp-libs-save
    fi
  fi

  # Second stage build with target prefix for correct embedded paths
  # Use target-relative paths for the native compiler
  NATIVE_LIBPATHS="/usr/lib:{B}:/lib"
  NATIVE_CRTPREFIX="/usr/lib"
  NATIVE_SYSINCLUDES="/usr/include:{B}/include"
  if $SKIP_NATIVE_STAGE2; then
    echo "Native compiler stage 2 already up to date."
  else
    ./configure --cc=yasc --cpu=armv8m \
      --extra-cflags="$COMPAT_CFLAGS -Wall -Werror $NATIVE_TCC_DEBUG_DEFINE $DEBUG_CFLAGS $NATIVE_TCC_DEBUG_OPT -DTCC_ARM_VFP -DTCC_ARM_EABI=1 -DCONFIG_TCC_BCHECK=0 -DTCC_ARM_HARDFLOAT -DTCC_TARGET_ARM_ARCHV8M -DTARGETOS_YasOS=1 -DTCC_TARGET_ARM_THUMB -DTCC_TARGET_ARM -DTCC_IS_NATIVE -I$PREFIX/include -fpie -fPIE -mcpu=cortex-m33 -fvisibility=hidden -ffunction-sections" \
      --extra-ldflags="-fpie -fPIE -fvisibility=hidden $DEBUG_CFLAGS -stack-size=$TCC_NATIVE_STACK_SIZE $NATIVE_HOT_TEXT_FLAG -Wl,--gc-sections -Wl,-Ttext=0x0 -Wl,-section-alignment=0x4 -DTCC_ARM_VFP -DTCC_TARGET_ARM -DTCC_ARM_EABI -DTCC_ARM_HARDFLOAT -DTCC_TARGET_ARM_ARCHV8M -DTCC_TARGET_ARM_THUMB" \
      --enable-cross --config-asm=yes --config-bcheck=no --config-pie=yes --config-pic=yes --config-ldl=no --config-pthread=no \
      --disable-asan \
      $NATIVE_TCC_DEBUG_CONFIG \
      --prefix=/usr \
      --libpaths="$NATIVE_LIBPATHS" \
      --crtprefix="$NATIVE_CRTPREFIX" \
      --sysincludepaths="$NATIVE_SYSINCLUDES" \
      --cross-prefix=armv8m- \
      --sysroot=/
    if [ $? -ne 0 ]; then
      exit -1;
    fi
    # Compare critical config values between cross and native builds.
    # Differences in these defines cause PCH keyword/predefines mismatches.
    if [ -f config.h.cross ]; then
      echo "Comparing cross vs native config.h..."
      # Extract defines that affect keyword tables and predefines
      for def in CONFIG_TCC_BCHECK CONFIG_TCC_BACKTRACE CONFIG_TCC_PIE CONFIG_TCC_PIC CONFIG_TCC_PREDEFS; do
        cross_val=$(grep -o "#define $def [0-9]*" config.h.cross | head -1)
        native_val=$(grep -o "#define $def [0-9]*" config.h | head -1)
        if [ "$cross_val" != "$native_val" ]; then
          echo "WARNING: Config mismatch: cross='$cross_val' native='$native_val'"
        fi
      done
    fi
    # Host `ar`, as in stage 1 above.
    VERBOSE=1 make armv8m-yasc -j$JOBS AR="$HOST_AR" LIBS="$YASOS_LIBS" INC-armv8m="$NATIVE_SYSINCLUDES"
    if [ $? -ne 0 ]; then
      exit -1;
    fi
    # Copy the libtcc1.a files from cross-compiler install to build dir for make install
    cp $SCRIPT_DIR/apps/yascc/lib/tcc/armv8m-libtcc1.a .
    make install armv8m-yasc DESTDIR=$SCRIPT_DIR/rootfs LIBS="$YASOS_LIBS" INC-armv8m="$NATIVE_SYSINCLUDES"
    if [ $? -ne 0 ]; then
      exit -1;
    fi
    mv $PREFIX/bin/armv8m-yasc $PREFIX/bin/yasc
    # The default C compiler name build systems look for (autoconf's
    # AC_PROG_CC tries gcc, then cc), so `./configure` needs no CC=yasc.
    ln -sf yasc $PREFIX/bin/cc
    cp $PREFIX/lib/tcc/armv8m-libtcc1.a $PREFIX/lib/armv8m-libtcc1.a
    # Install FP libraries (shared .so for dynamic linking, .a for static).
    # Also done right after the cross compiler is built, since libc needs them
    # before this stage runs; repeated here so a rebuilt runtime reaches the
    # rootfs even when only this stage ran.
    install_fp_libraries "$PREFIX/lib"
    touch_stamp "$NATIVE_STAGE2_STAMP_FILE"
  fi
  cd "$SCRIPT_DIR/libs"
}

# GNU make, built from the autoconf tree in apps/make (a git submodule, so it
# ships without a generated ./configure -- ./bootstrap pulls gnulib and runs
# autoreconf, once).
#
# Two overrides go on every make command line.  Both come from maintMakefile,
# which make's configure includes verbatim whenever it is present -- i.e. in
# every git checkout, with no --disable switch to turn it off:
#   MAKE_CFLAGS         -Wall -Wextra -Werror ... , a GCC-only warning set.
#                       tcc reaches -Werror on warnings gcc does not emit
#                       ("assignment discards qualifiers", src/ar.c:63), so the
#                       build stops on the first object.
#   MAKE_MAINTAINER_MODE  -DMAKE_MAINTAINER_MODE, which compiles make's internal
#                       assertions in.  Not something to ship in the image.
GNUMAKE_MAKE_ARGS="MAKE_CFLAGS= MAKE_MAINTAINER_MODE="

# Per-image stack hint in the YaFF header (the loader reads module.stack_size).
# make wants a deep stack: pattern_search alone builds a ~4.8 KB frame and then
# alloca()s inside three of its loops, and it recurses through
# try_implicit_rule.  It knows this -- main() raises RLIMIT_STACK to rlim_max at
# startup -- but on yasos setrlimit only records the limit; the stack a process
# runs on is fixed when exec() builds it, so the only lever that reaches make is
# the header hint.  At the 32 KiB default it overflows (UsageFault STKOF, PSP ==
# PSPLIM) on a Makefile as small as one rule with one prerequisite.
GNUMAKE_STACK_SIZE=65536
CTAGS_STACK_SIZE=65536
# The native tcc's own hint, so a board can run everything else on a small
# default stack (the Pico 2 defconfig uses 8 KiB).  The expression parser
# recurses roughly 1 KiB per nesting level: measured on the board (2026-10-06)
# 8 KiB overflows on hello world, 16 KiB compiles libc's string.c and scanf.c
# but not 20 nested parentheses + 12 nested blocks + a 20-argument call, which
# 32 KiB -- the old default it always ran on -- does.
TCC_NATIVE_STACK_SIZE=32768

build_gnumake()
{
  cd $1
  if [ ! -x ./configure ]; then
    # One-time, and the one step here that needs the network: bootstrap clones
    # gnulib (~160 MB) into ./gnulib and runs autoreconf.  A submodule checkout
    # ships no generated ./configure, so there is nothing to build until this
    # has run once; it is skipped on every later build.
    echo "Bootstrapping GNU make (clones gnulib, needs network + autoconf/automake)..."
    # Clone gnulib ourselves, at the revision bootstrap.conf pins.  bootstrap
    # skips its own clone when ./gnulib exists, and its own is fragile: when the
    # shallow fetch of GNULIB_REVISION fails (Savannah hiccups), it falls back
    # to a plain `git fetch origin` and `reset --hard FETCH_HEAD`, which lands
    # on whatever ref sorts first -- a 1990s tag without gnulib-tool -- and
    # then dies on that.  A gnulib/ left behind by such a run is removed first.
    if [ ! -f gnulib/gnulib-tool ]; then
      rm -rf gnulib
      gnulib_rev=$(sed -n 's/^GNULIB_REVISION=//p' bootstrap.conf)
      for gnulib_url in https://git.savannah.gnu.org/git/gnulib.git \
                        https://github.com/coreutils/gnulib.git; do
        git clone --depth 1 --branch "$gnulib_rev" "$gnulib_url" gnulib && break
        rm -rf gnulib
      done
    fi
    ./bootstrap
    if [ $? -ne 0 ]; then
      echo "ERROR: apps/make/bootstrap failed -- GNU make cannot be built." >&2
      echo "       It needs network access (to clone gnulib) plus autoconf," >&2
      echo "       automake, autopoint and makeinfo on PATH." >&2
      exit -1;
    fi
  fi
  if [ $CLEAR = true ]; then
    make distclean 2>/dev/null || true
  fi
  # configure is slow (~40 s) and its answers only depend on the compiler and
  # the flags, so re-run it when the generated Makefile is missing or stale
  # rather than on every rootfs build.
  # CPPFLAGS=-ccompat: configure runs the preprocessor ($CPP = yasc -E) with
  # CPPFLAGS only, not CFLAGS.  Without it tcc preprocesses as yasc, where the
  # module-generated libc headers are `#pragma yasc import`, so the egrep-style
  # type checks (AC_TYPE_UID_T) miss uid_t, confdefs gets `#define gid_t int`,
  # and every later check including <sys/types.h> fails with "too many basic
  # types".
  if [ ! -f Makefile ] || [ configure -nt Makefile ] || [ "$SCRIPT_DIR/build_rootfs.sh" -nt Makefile ]; then
    CPPFLAGS="-ccompat" CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS $DEBUG_CFLAGS" LDFLAGS="-stack-size=$GNUMAKE_STACK_SIZE -slow-memory" \
      CC="$CC" ./configure --host=arm-none-eabi --prefix=$PREFIX
    if [ $? -ne 0 ]; then
      exit -1;
    fi
  fi
  # `src/mkconfig.h: src/mkconfig.h.in config.status` -- config.status leaves
  # mkconfig.h alone when its contents are unchanged, so after any reconfigure
  # make regenerates it, and relinks make, on every later run.  Regenerate it
  # once and bring its timestamp up to date.
  if [ config.status -nt src/mkconfig.h ]; then
    ./config.status --header=src/mkconfig.h && touch src/mkconfig.h
  fi
  make -j$JOBS $GNUMAKE_MAKE_ARGS
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  # Same objects, two links: make.elf is the copy host tools can read (nm,
  # addr2line, objdump, and scripts/parse_yaff_syms.py's ELF oracle), while the
  # default link emits the YaFF the loader wants.  Relinking is enough -- the
  # earlier version of this reconfigured and rebuilt the whole tree twice.
  mv make make.yaff
  make $GNUMAKE_MAKE_ARGS LDFLAGS="-stack-size=$GNUMAKE_STACK_SIZE -slow-memory -Wl,-oformat=elf32-littlearm"
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  mv make make.elf
  mv make.yaff make

  # install-exec, not install: `make install` also drops doc/make.info* into
  # the image -- 700 KB of texinfo on a 4.7 MB rootfs, with no reader on the
  # device to open it.  The man page goes in because it is 12 KB and the rest
  # of the image already carries one (zork installs its own); nothing on the
  # device reads either yet.
  make install-exec $GNUMAKE_MAKE_ARGS
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  mkdir -p $PREFIX/share/man/man1
  cp doc/make.1 $PREFIX/share/man/man1/
  cd ..
}

# These Makefiles do not depend on the compiler, so a new cross (a YAFF version
# bump, a codegen fix) left every app as it was: 25 programs, rz/sz and fdisk
# among them, kept YAFF v4 binaries the loader refuses ("UnsupportedYaffVersion").
# Each app remembers which cross built it and starts clean when that changes.
# So do libtcc1 (linked into every program), the flags and the app's Makefile.
clean_if_compiler_changed()
{
  # Kept under .cache, not in the app directory: several apps are submodules.
  local stamp="$SCRIPT_DIR/.cache/cc-stamps/$(basename "$PWD")"
  local id
  [ -n "$(command -v "$CC")" ] &&
    id=$({ cat "$(command -v "$CC")" "$SCRIPT_DIR/apps/yascc/lib/tcc/armv8m-libtcc1.a" Makefile 2>/dev/null
           echo "$TARGET_BUILD_EXTRA_CFLAGS $DEBUG_CFLAGS"; } | sha256sum | cut -d' ' -f1)
  if [ -n "$id" ] && [ "$(cat "$stamp" 2>/dev/null)" != "$id" ]; then
    make clean > /dev/null 2>&1
    mkdir -p "$(dirname "$stamp")"
    echo "$id" > "$stamp"
  fi
}

build_makefile()
{
  cd $1
  if [ $CLEAR = true ]; then
    make clean
  fi
  clean_if_compiler_changed
  make CC="$CC" ROOTFS_OPT_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS" ROOTFS_DEBUG_CFLAGS="$COMPAT_CFLAGS $DEBUG_CFLAGS" -j$JOBS
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  make CC="$CC" ROOTFS_OPT_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS" ROOTFS_DEBUG_CFLAGS="$COMPAT_CFLAGS $DEBUG_CFLAGS" install PREFIX=$PREFIX
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  cd ..
}


build_zork_makefile()
{
  cd $1
  clean_if_compiler_changed
  make CC="$CC" ROOTFS_OPT_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS" CFLAGS="$DEBUG_CFLAGS $TARGET_BUILD_EXTRA_CFLAGS -Wl,-oformat=elf32-littlearm" -j$JOBS
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  mv zork zork.elf

  make CC="$CC" ROOTFS_OPT_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS" ROOTFS_DEBUG_CFLAGS="$COMPAT_CFLAGS $DEBUG_CFLAGS" -j$JOBS
  if [ $? -ne 0 ]; then
    exit -1;
  fi

  mkdir -p $PREFIX/games
  mkdir -p $PREFIX/games/lib

  make CC="$CC" ROOTFS_OPT_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS" ROOTFS_DEBUG_CFLAGS="$COMPAT_CFLAGS $DEBUG_CFLAGS" install BINDIR=$PREFIX/games/ DATADIR=$PREFIX/games/lib/ MANDIR=$PREFIX/share/man/man6
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  cd ..
}

# build_app <app> <builder>: build an app with its builder, or leave it out
# (CONFIG_APP_<APP>=n). rootfs/ is cleared by -c only, so what an app installs
# is recorded -- the files its builder wrote into rootfs/ -- and a later build
# that leaves it out removes them.
build_app()
{
  local list="$SCRIPT_DIR/.cache/rootfs-apps/$1.files"
  case " $APPS_LEFT_OUT " in
    *" $1 "*)
      echo "Leaving $1 out of the rootfs (CONFIG_APP_$(echo "$1" | tr a-z A-Z)=n)"
      [ -f "$list" ] && (cd "$SCRIPT_DIR/rootfs" && xargs -r rm -f < "$list")
      return 0
      ;;
  esac
  local mark="$SCRIPT_DIR/.cache/rootfs-apps/.mark"
  mkdir -p "$(dirname "$mark")"
  touch "$mark"
  "$2" "$1"
  local installed
  installed=$(cd "$SCRIPT_DIR/rootfs" && find . -newer "$mark" \( -type f -o -type l \))
  [ -n "$installed" ] && echo "$installed" > "$list"
  return 0
}

build_ctags()
{
  cd $1
  if [ ! -x ./configure ]; then
    # A submodule checkout ships no generated ./configure.
    ./autogen.sh
    if [ $? -ne 0 ]; then
      echo "ERROR: apps/ctags/autogen.sh failed (needs autoconf, automake, pkg-config)." >&2
      exit -1;
    fi
  fi
  if [ $CLEAR = true ]; then
    make distclean 2>/dev/null || true
  fi
  # Reconfigure when the Makefile is missing or stale, or when it was
  # configured for another compiler: a plain ./configure in this tree makes an
  # x86 build (CC = gcc), which the gnumake-style rerun check cannot see.
  if [ ! -f Makefile ] || [ ! -f gnulib/Makefile ] || [ configure -nt Makefile ] ||
     [ "$SCRIPT_DIR/build_rootfs.sh" -nt Makefile ] || ! grep -q "^CC = $CC\$" Makefile; then
    make distclean 2>/dev/null || true
    # packcc generates the parsers at build time, so it is built for the host
    # (CC_FOR_BUILD). The optional libraries are not in the rootfs.
    # GNULIB_MBRTOWC_SINGLE_THREAD: gnulib's mbtowc-lock.h has no variant for a
    # platform without a thread API unless this is set, and its configure
    # never sets it; ctags is single-threaded.
    # EXTERNAL_PARSER_LIST_FILE / -UHAVE_PACKCC: only the languages in
    # apps/ctags_config/yasos_parsers.h are built in (C, Asm, Make, Sh,
    # Kconfig, Zig). All ~150 upstream parsers made a 1.30 MB binary; this is
    # 0.45 MB. It also shrinks the GOT from ~13 KB to ~3.5 KB, back within
    # the 4 KB reach of `ldr Rt,[r9,#imm12]`, so -mno-sb-relative-got is no
    # longer needed (a GOT that outgrows it again fails the link loudly).
    # -include strings.h: ctags' general.h counts on <string.h> declaring
    # strcasecmp; libc keeps that to <strings.h>, as POSIX does (the submodule
    # tracks upstream, so the include comes from here).
    # -ccompat: $CPP (yasc -E) sees CPPFLAGS only; see build_gnumake.
    CPPFLAGS="-ccompat -include strings.h -DGNULIB_MBRTOWC_SINGLE_THREAD=1 -UHAVE_PACKCC -I$SCRIPT_DIR/apps/ctags_config -DEXTERNAL_PARSER_LIST_FILE='\"yasos_parsers.h\"'" \
      CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS $DEBUG_CFLAGS" LDFLAGS="-stack-size=$CTAGS_STACK_SIZE" \
      CC="$CC" CC_FOR_BUILD=gcc ./configure --host=arm-none-eabi --prefix=$PREFIX \
      --disable-xml --disable-json --disable-yaml --disable-seccomp --disable-pcre2 \
      --disable-iconv --disable-readcmd --disable-external-sort --disable-threads
    if [ $? -ne 0 ]; then
      exit -1;
    fi
  fi
  # Zig has no upstream parser. apps/ctags_config/zig.ctags is one; optlib2c
  # turns it into C the way upstream builds its optlib/*.ctags, and the object
  # goes into libctags.a next to them (yasos_parsers.h lists ZigParser). The
  # generated files stay out of the submodule.
  local zig_dir="$SCRIPT_DIR/build/ctags"
  local zig_ctags="$SCRIPT_DIR/apps/ctags_config/zig.ctags"
  mkdir -p "$zig_dir"
  if [ ! -f "$zig_dir/zig.o" ] || [ "$zig_ctags" -nt "$zig_dir/zig.o" ] ||
     [ Makefile -nt "$zig_dir/zig.o" ]; then
    perl misc/optlib2c "$zig_ctags" > "$zig_dir/zig.c" &&
      $CC -DHAVE_CONFIG_H -I. -Imain -Idsl -Ignulib $TARGET_BUILD_EXTRA_CFLAGS $DEBUG_CFLAGS \
        -c "$zig_dir/zig.c" -o "$zig_dir/zig.o"
    if [ $? -ne 0 ]; then
      exit -1;
    fi
  fi
  # automake's `config.h: stamp-h1` rule never updates config.h, so once
  # stamp-h1 is newer (every configure/config.status run) make treats config.h
  # as perpetually remade and recompiles every object on every run.  Bring
  # config.h up to date once; later runs find it newer than stamp-h1.
  if [ stamp-h1 -nt config.h ]; then
    touch config.h
  fi
  make -j$JOBS ctags libctags_a_LIBADD="$zig_dir/zig.o" \
    EXTRA_libctags_a_DEPENDENCIES="\$(GNULIB_LIBS) $zig_dir/zig.o"
  if [ $? -ne 0 ]; then
    exit -1;
  fi
  mkdir -p $PREFIX/bin
  cp ctags $PREFIX/bin/ctags
  cd ..
}


build_cross_compiler

# The FP runtime has to be in the rootfs before anything links against it; see
# install_fp_libraries().
install_fp_libraries "$SCRIPT_DIR/rootfs/usr/lib"

# ---- Stage 1: Build and install core libraries into rootfs ----
# The cross-compiler (armv8m-yasc) is configured to look for headers in
# rootfs/usr/include and libraries in rootfs/usr/lib + rootfs/lib.
# Libraries are built with -nostdlib/-nostdinc so they do not depend on
# a pre-existing libc.  Once installed, every subsequent compilation
# (including the target C compiler and all applications) will
# automatically pick them up from rootfs.

# tcc links the -mfpu runtime (librp2350fp.a and friends) into every shared
# object it produces, and none of the per-library Makefiles knows that.  When
# only the FP runtime changed, their own sources were untouched, make relinked
# nothing, and libc.so kept the __aeabi_* copies it absorbed on some earlier
# build.  That split is genuinely hard to read from the outside: the freshly
# built compiler used the new __aeabi_d2f (so hex float literals were right)
# while every program it compiled resolved the symbol to libc.so's stale one.
# Drop any built library older than the FP runtime so the next make relinks it.
# Written as an explicit glob rather than `find ... -delete`: -delete implies
# -depth, which silently disables -prune, so the obvious spelling would have
# walked into apps/yascc and removed the FP archives it was comparing against.
refresh_fp_dependents()
{
  local newest lib stale
  newest=$(ls -t "$SCRIPT_DIR"/apps/yascc/lib/fp/lib*.a 2>/dev/null | head -n 1)
  if [ -z "$newest" ]; then
    return 0
  fi
  stale=0
  for lib in "$SCRIPT_DIR"/libs/*/build/*.so \
             "$SCRIPT_DIR"/libs/*/build/*.so.elf \
             "$SCRIPT_DIR"/libs/*/build/*.a; do
    [ -f "$lib" ] || continue
    if [ "$lib" -ot "$newest" ]; then
      echo "  relink (FP runtime is newer): ${lib#"$SCRIPT_DIR"/}"
      rm -f "$lib"
      stale=$((stale + 1))
    fi
  done
  echo "FP-dependent libraries dropped for relink: $stale (reference: ${newest#"$SCRIPT_DIR"/})"
}
refresh_fp_dependents

echo "Building libc..."
build_makefile libc

echo "Building libdl..."
build_makefile libdl

echo "Building libpthread..."
build_makefile pthread

echo "Building libm..."
build_makefile libm

echo "Building yasos_curses..."
build_makefile yasos_curses

echo "Building termcap..."
build_makefile termcap

# ---- Stage 2: Build the target (on-device) C compiler ----
# At this point rootfs/usr/lib contains libc.a, libdl.so, libpthread.so,
# etc., so the target tcc can link against them.

echo "Building target C compiler..."
build_c_compiler

if $DEBUG_TCC; then
  echo "TCC debug mode enabled. Native and cross compilers include CONFIG_TCC_DEBUG."
  echo "Use: yasc -dump-ir -c your_file.c"
  echo "Use: armv8m-yasc -dump-ir -c your_file.c"
fi

cd ..

cd apps

# Each one can be left out in menuconfig (apps/Kconfig).
build_app coreutils build_makefile
build_app cowsay build_makefile
build_app ascii_animations build_makefile
build_app textvaders build_makefile
build_app hello_world build_makefile
build_app prun build_makefile
build_app fbdemo build_makefile
build_app hexdump build_makefile
build_app pioasm build_makefile
build_app more build_makefile
build_app ccat build_makefile
build_app mdcat build_makefile
build_app yaffdump build_makefile
build_app strip build_makefile
build_app ptracetest build_makefile
build_app dltest build_makefile
build_app time build_makefile
build_app yasvi build_makefile
build_app mkfs build_makefile
build_app fdisk build_makefile
build_app zork build_zork_makefile
build_app rzsz build_makefile
build_app sha build_makefile
# Benchmarks and test programs are not in the image any more (sdbench,
# syscallbench, fpbench, longjump_tester's jump_test); build one by hand with
# `make -C apps/<name>` and copy it to the card when it is wanted.
build_app make build_gnumake
build_app ctags build_ctags

TOYBOX_EXTRA_CFLAGS="$TARGET_BUILD_EXTRA_CFLAGS $DEBUG_CFLAGS" $SCRIPT_DIR/apps/toybox_builder/build.sh $PREFIX
if [ $? -ne 0 ]; then
  exit -1;
fi

# --zig <zig-source-dir> (or CONFIG_APP_ZIG, above): the Zig compiler, rendered
# to C by a compiler built from that tree and compiled by the cross
# (apps/zig/build_zig.sh).  Opt-in: it takes minutes and 3.7 MB of image.
if [ -n "$ZIG_SOURCE" ]; then
  "$SCRIPT_DIR/apps/zig/build_zig.sh" "$ZIG_SOURCE" "$SCRIPT_DIR/rootfs" "$SCRIPT_DIR/.cache/zig-build" || exit 1
fi

cd ..

# ---- Stage 4: Precompile common headers for the native TCC ----
# Generate PCH files using the cross compiler.  The sysroot-stripping
# logic in tccpp.c ensures the stored paths match the target filesystem.
#
# The set of predefined macros depends on the optimization level
# (-O1 and up define __OPTIMIZE__, while -O0 does not), and the PCH
# loader rejects a header whose predefine state differs from the current
# compile.  So we emit one PCH per predefine state: an unoptimized variant
# (foo.pch, matches -O0) and an optimized variant (foo.opt.pch, matches
# -O1/-O2/-O3, and -Os/-Oz, which alias -O2).  Both are listed in
# auto.index against the same header; the loader silently picks whichever
# matches the current invocation.
PCH_DIR="$SCRIPT_DIR/rootfs/usr/lib/tcc/pch/armv8m"
if ! $GENERATE_PCH; then
  # Disabled to save flash on rp2350. Remove any stale PCH left in the tree by a
  # previous build so it does not get packed into the image (the loader silently
  # falls back to parsing the real headers when no auto.index is present).
  rm -rf "$SCRIPT_DIR/rootfs/usr/lib/tcc/pch"
  echo "Skipping precompiled headers (pass --with-pch to enable)"
else
mkdir -p "$PCH_DIR"
PCH_HEADERS="stdio.h stdlib.h string.h"
# "<opt-flags>:<pch-suffix>" — one entry per distinct predefine state.
PCH_VARIANTS=":  -O1:.opt"
PCH_INDEX=""
echo "Generating precompiled headers..."
for hdr in $PCH_HEADERS; do
  hdr_path="$SCRIPT_DIR/rootfs/usr/include/$hdr"
  if [ ! -f "$hdr_path" ]; then
    echo "  WARNING: Header $hdr_path not found, skipping PCH"
    continue
  fi
  for variant in $PCH_VARIANTS; do
    oflags="${variant%:*}"
    suffix="${variant#*:}"
    pch_name="${hdr%.h}${suffix}.pch"
    if armv8m-yasc $COMPAT_CFLAGS $oflags -generate-pch "$hdr_path" -o "$PCH_DIR/$pch_name"; then
      PCH_INDEX="${PCH_INDEX}/usr/include/${hdr}\t${pch_name}\n"
      echo "  Generated $pch_name (${oflags:-unoptimized})"
    else
      echo "  WARNING: Failed to generate $pch_name"
    fi
  done
done
if [ -n "$PCH_INDEX" ]; then
  printf "$PCH_INDEX" > "$PCH_DIR/auto.index"
  echo "  Wrote auto.index"
fi

# Validate that generated PCH files can be loaded by the native compiler.
# The cross-compiler (armv8m-yasc) and native compiler share the same
# keyword table and predefines, so validating with the cross-compiler
# catches mismatches before flashing.  Each variant is validated at the
# optimization level it was generated for.
echo "Validating precompiled headers..."
PCH_VALID=true
for hdr in $PCH_HEADERS; do
  for variant in $PCH_VARIANTS; do
    oflags="${variant%:*}"
    suffix="${variant#*:}"
    pch_name="${hdr%.h}${suffix}.pch"
    pch_path="$PCH_DIR/$pch_name"
    if [ -f "$pch_path" ]; then
      # Create a minimal test file that includes the header
      echo "#include <$hdr>" > /tmp/pch_validate_$$.c
      echo "int main(void){return 0;}" >> /tmp/pch_validate_$$.c
      output=$(armv8m-yasc $oflags -verbose-pch -use-pch "$pch_path" -c /tmp/pch_validate_$$.c -o /dev/null 2>&1)
      if echo "$output" | grep -q "ignoring PCH"; then
        echo "  ERROR: PCH validation failed for $pch_name:"
        echo "$output" | grep -E "pch:|ignoring PCH" | sed 's/^/    /'
        PCH_VALID=false
      else
        echo "  Validated $pch_name OK (${oflags:-unoptimized})"
      fi
      rm -f /tmp/pch_validate_$$.c
    fi
  done
done
if ! $PCH_VALID; then
  echo "ERROR: PCH validation failed! Cross and native compilers produce incompatible precompiled headers."
  echo "Check keyword table, predefines, and config.h defines for mismatches."
  exit 1
fi
fi # GENERATE_PCH

if $BUILD_IMAGE; then
  echo "Outputing file to: $OUTPUT_FILE"
  rm -f rootfs/bin/armv8m-yasc
  rm -f rootfs/lib/libc.a
  rm -rf rootfs/usr/share
  # rootfs/ is a staging dir only --clear wipes, so a zig copied in by hand
  # (for QEMU) rides along into every later image; at 11.6 MB it was three
  # quarters of the image the board is flashed with.  On rp2350 the compiler
  # stays only when this build was asked for it (--zig, CONFIG_APP_ZIG): 3.7 MB,
  # its lib on the card (/var/lib/zig).
  if [ -z "$ZIG_SOURCE" ] && [ -f "$KERNEL_CONFIG_JSON" ] && grep -q '"cpu": *"rp2350"' "$KERNEL_CONFIG_JSON"; then
    if [ -e rootfs/usr/bin/zig ] || [ -e rootfs/usr/lib/zig ]; then
      echo "Leaving the Zig compiler out of the rp2350 rootfs (CONFIG_APP_ZIG=n)."
    fi
    rm -rf rootfs/usr/bin/zig rootfs/usr/bin/zig-maker rootfs/usr/lib/zig
  fi
  # Man pages (usr/bin/man reads them with apps/more): the hand-written ones in
  # man/, the yasos libc headers and Linux man-pages for what libc implements,
  # tinycc, FatFs and -- with --zig, or ZIG_DOC_SOURCE=<zig tree> -- the Zig
  # language reference and CLI.  After the rm of usr/share above, which drops
  # what autotools installs there.  Packed into 64 KB xz blocks (needs toybox
  # xzcat, CONFIG_XZCAT in apps/toybox_builder/yasos.config): about 0.55 MB
  # of the romfs (2.1 MB as plain text, 0.77 MB as gzip per page).
  ZIG_DOC_SOURCE=${ZIG_DOC_SOURCE:-$ZIG_SOURCE}
  MAN_ZIG_ARGS=()
  [ -n "$ZIG_DOC_SOURCE" ] && MAN_ZIG_ARGS+=(--zig-source "$ZIG_DOC_SOURCE")
  [ -n "$ZIG_DOC_SOURCE" ] && [ -x .cache/zig-build/host-st/bin/zig ] && \
    MAN_ZIG_ARGS+=(--zig .cache/zig-build/host-st/bin/zig)
  # --check: every program in the image has a page (section 1, 6 or 8) and no
  # YasOS page's SEE ALSO names a missing one -- exit 3, with the pages
  # written.  A new program needs man/NAME.txt (or a generator in build_man.py).
  python3 scripts/man/build_man.py rootfs/usr/share/man --rootfs rootfs --check "${MAN_ZIG_ARGS[@]}"
  man_rc=$?
  if [ $man_rc -eq 3 ]; then
    echo "ERROR: programs without a man page (UNDOCUMENTED lines above); add man/NAME.txt."
    exit 1
  elif [ $man_rc -ne 0 ]; then
    echo "WARNING: scripts/man/build_man.py failed; the image has no man pages."
    rm -rf rootfs/usr/share/man
  fi
  # The C library's tags for yasvi (YASVI_SYSTEM_TAGS in apps/yasvi/editor.h:
  # Ctrl-N completion and Ctrl-] in C files): the headers' functions, macros,
  # types and enum values, without struct members and _reserved names, with
  # absolute paths so a jump opens /usr/include/... .  Needs a host ctags
  # (Universal Ctags); without one the image has none and yasvi does without.
  if command -v ctags >/dev/null 2>&1; then
    mkdir -p rootfs/usr/share/yasvi
    libc_tags_raw="$(mktemp)"
    if (cd rootfs && ctags -f "$libc_tags_raw" --languages=C --langmap=C:+.h \
          --kinds-C=pdtsuegx --fields=k --exclude=tcclib.h -R usr/include 2>/dev/null) &&
       awk -F'\t' 'BEGIN { OFS = "\t" } /^!/ { print; next } $1 !~ /^_/ { $2 = "/" $2; print }' \
         "$libc_tags_raw" > rootfs/usr/share/yasvi/libc.tags; then
      echo "yasvi libc tags: $(grep -vc '^!' rootfs/usr/share/yasvi/libc.tags) names"
    else
      echo "WARNING: ctags failed; yasvi has no libc tags."
      rm -rf rootfs/usr/share/yasvi
    fi
    rm -f "$libc_tags_raw"
  else
    echo "WARNING: no host ctags; yasvi has no libc tags (completion keeps keywords and project tags)."
  fi
  # Time zones (docs/timezones.md): the IANA database compiled from the
  # in-tree tools/tzdata/tzdata.zi -- the same zones whatever tzdata this
  # machine has -- by the host's zic. -b slim: no 32-bit data, and the rules
  # after the last transition left to each file's POSIX footer, which libc
  # reads; about 200 KB for 600 names once rootfs_dedupe.py below has turned
  # zic's hard-linked aliases into symlinks. Without zic the image has no
  # zones, and only POSIX TZ strings and UTC work.
  if command -v zic >/dev/null 2>&1; then
    if zic -b slim -d rootfs/usr/share/zoneinfo "$SCRIPT_DIR/tools/tzdata/tzdata.zi"; then
      echo "zoneinfo: $(find rootfs/usr/share/zoneinfo -type f | wc -l) zones," \
           "tzdata $(sed -n '1s/^# version //p' "$SCRIPT_DIR/tools/tzdata/tzdata.zi")"
    else
      echo "WARNING: zic failed; the image has no time zones (TZ strings and UTC only)."
      rm -rf rootfs/usr/share/zoneinfo
    fi
  else
    echo "WARNING: no host zic; the image has no time zones (TZ strings and UTC only)."
  fi
  # Stale programs: rootfs/ is only cleared by -c, so what earlier builds
  # installed stays unless removed here -- the benchmarks and test programs
  # no longer built (above), and zig build's maker (YASOS_ZIG_MAKER).
  rm -f rootfs/usr/bin/sdbench rootfs/usr/bin/syscallbench rootfs/usr/bin/jump_test \
        rootfs/usr/bin/fpbench-* rootfs/usr/bin/fpbench.sh
  [ "${YASOS_ZIG_MAKER:-0}" = 1 ] || rm -f rootfs/usr/bin/zig-maker
  # Identical files (tcc's include/ and runtime copies in usr/lib/tcc/ next to
  # usr/include and usr/lib) become relative symlinks to one copy: romfs has
  # no hard links.  Before the precache, which then sees the final files.
  if ! python3 scripts/rootfs_dedupe.py rootfs; then
    echo "WARNING: scripts/rootfs_dedupe.py failed; duplicates stay in the image."
  fi
  # Loader precache: every image relocated once here, by the device's own
  # loader built for the host, so the board replays the result from flash
  # instead of relocating on each exec (dynamic_loader/source/template.zig).
  # Keyed by image content -- a stale or missing cache only costs speed.
  rm -f rootfs/lib/yasld.cache
  if (cd dynamic_loader && zig build prelink); then
    find rootfs -type f | dynamic_loader/zig-out/bin/yasld-prelink rootfs/lib/yasld.cache rootfs/lib - \
      || { echo "yasld-prelink failed; building the image without a loader precache"; rm -f rootfs/lib/yasld.cache; }
  else
    echo "yasld-prelink did not build; building the image without a loader precache"
  fi
  if ! genromfs -f "$OUTPUT_FILE" -d rootfs -V rootfs; then
    echo "ERROR: genromfs failed; $OUTPUT_FILE was not written."
    exit 1
  fi
  # The board's romfs flash region (rp2350 linker_script*.ld): an image past it
  # faults on the first instruction of whatever lies beyond (IACCVIOL).
  if [ -f "$KERNEL_CONFIG_JSON" ] && grep -q '"cpu": *"rp2350"' "$KERNEL_CONFIG_JSON"; then
    romfs_kb=$(sed -n 's/^ *romfs[^:]*: *ORIGIN *= *0x[0-9a-fA-F]*, *LENGTH *= *\([0-9]*\)K.*/\1/p' \
               hal/source/raspberry/rp2350/linker_script.ld | head -1)
    size=$(stat -c %s "$OUTPUT_FILE")
    if [ -n "$romfs_kb" ] && [ "$size" -gt $((romfs_kb * 1024)) ]; then
      echo "ERROR: $OUTPUT_FILE is $size bytes, past the ${romfs_kb}K romfs region of rp2350."
      exit 1
    fi
  fi
fi

# Re-embed the freshly built rootfs image into the kernel. The kernel pulls the
# romfs in via `.incbin "<image>"`. build.zig already busts zig's assembly cache
# when the image changes (it hashes rootfs.img into the generated rootfs.S), so a
# plain `zig build` re-embeds the fresh image — the staleness people hit is simply
# forgetting to run `zig build` after regenerating rootfs.img. Do it here. Skip
# when no image was produced, when --no-kernel was passed (caller drives its own
# zig build, e.g. scripts/run_qemu_smoke.sh), when this target doesn't embed the
# image (no matching .incbin), or when the kernel hasn't been configured yet.
#
# The zig that builds it: the kernel's build.zig.zon names a minimum_zig_version,
# and a zig dev build older than it (a zvm "master" first in PATH) fails deep in
# the std library (`fs.path` has no member ...), not with a version message.
# $YASOS_ZIG if set; else the PATH zig when it is that version; else zvm's install
# of it (~/.zvm/<version>/zig); else a newer PATH zig.  Prints the path, or why
# there is none (and fails).
pick_kernel_zig() {
  local want have zvm
  if [ -n "${YASOS_ZIG:-}" ]; then
    echo "$YASOS_ZIG"
    return 0
  fi
  want=$(sed -n 's/^ *\.minimum_zig_version *= *"\([^"]*\)".*/\1/p' "$SCRIPT_DIR/build.zig.zon")
  have=$(command -v zig >/dev/null 2>&1 && zig version)
  zvm="$HOME/.zvm/$want/zig"
  if [ -z "$want" ] || [ "$have" = "$want" ]; then
    command -v zig >/dev/null 2>&1 && { command -v zig; return 0; }
  elif [ -x "$zvm" ]; then
    echo "$zvm"
    return 0
  elif [ -n "$have" ] && [ "$(printf '%s\n%s\n' "$want" "$have" | sort -V | head -1)" = "$want" ]; then
    command -v zig
    return 0
  fi
  [ -z "$have" ] && return 2 # no zig at all: the caller skips the kernel
  echo "zig $have; build.zig.zon needs $want (set YASOS_ZIG=/path/to/zig, or install it with zvm)"
  return 1
}

if $BUILD_IMAGE && $REBUILD_KERNEL; then
  IMG_BASE=$(basename "$OUTPUT_FILE")
  EMBEDS_IMG=$(grep -rlE "\.incbin[[:space:]]+\"$IMG_BASE\"" "$SCRIPT_DIR/hal" 2>/dev/null | head -1)
  KERNEL_CONFIG="$SCRIPT_DIR/config/target/config.json"
  if [ -z "$EMBEDS_IMG" ]; then
    echo "Kernel: no source .incbin's '$IMG_BASE' — not a romfs-embedded target, skipping kernel rebuild."
  elif [ ! -f "$KERNEL_CONFIG" ]; then
    echo "Kernel: not configured ($KERNEL_CONFIG missing). Run 'zig build defconfig -Ddefconfig_file=<cfg>' first; skipping kernel rebuild."
  elif ! KERNEL_ZIG=$(pick_kernel_zig); then
    if [ -z "$KERNEL_ZIG" ]; then
      echo "Kernel: zig not found in PATH; skipping kernel rebuild."
    else
      echo "ERROR: kernel rebuild: $KERNEL_ZIG"
      exit 1
    fi
  else
    KERNEL_OPTIMIZE="${YASOS_KERNEL_OPTIMIZE:-${YASOS_QEMU_OPTIMIZE:-ReleaseSafe}}"
    echo "Kernel: re-embedding $IMG_BASE and rebuilding (-Doptimize=$KERNEL_OPTIMIZE, $KERNEL_ZIG $("$KERNEL_ZIG" version))..."
    if ! ( cd "$SCRIPT_DIR" && "$KERNEL_ZIG" build -Doptimize="$KERNEL_OPTIMIZE" ); then
      echo "ERROR: kernel rebuild failed."
      exit 1
    fi
    echo "Kernel: rebuilt zig-out/bin/yasos_kernel with fresh romfs."
  fi
fi

# Record the floating point mode this tree was built with, last, so a run that
# died half-way leaves the previous value and the next run still forces the
# clean rebuild a mode change needs (see the FP_MODE block at the top).
mkdir -p "$TINYCC_STAMP_DIR"
echo "$FP_MODE_STAMP_VALUE" > "$FP_MODE_STAMP"
