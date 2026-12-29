#!/usr/bin/env python3
"""yasvi measurements: image sizes, RAM and board-time cost of editor sessions.

Every number comes from a board-model image (scripts/board_model.py image NAME:
an an524 tree with the RP2350's memory map, 432 KB process SRAM + 8 MB PSRAM),
run under the rp2350_timing plugin, so times are modeled Pico Plus 2 time and
the editor executes in place from romfs as it does on the board.

  yasvi_bench.py build  IMAGE VARIANT...   compile each variant with IMAGE's cross
  yasvi_bench.py sizes  IMAGE              YAFF section sizes of the built variants
  yasvi_bench.py stage  IMAGE              put the variants + vibench in IMAGE's
                                           romfs, rebuild rootfs.img and the kernel
  yasvi_bench.py run    IMAGE [-j N] [-w WORKLOAD...] [-v VARIANT...]
                                           one boot per (variant, workload)
  yasvi_bench.py report IMAGE [--md FILE]  tables of the last run

VARIANT is LABEL=SRCDIR:FLAGS, e.g. O2=apps/yasvi:-ccompat -O2 ; SRCDIR's *.c,
*.yc and filetypes/*.c|yc are compiled, linked as /usr/bin/vi_LABEL with the
app's own link line (-lncurses -stack-size=16384 -slow-memory).

A run: vibench (scripts/yasvi_bench/vibench.c) runs vi_LABEL on a copy of
apps/yasvi/editor.c (4876 lines) in /tmp with the workload's keys on stdin and
its screen output to a file.  It reports CLOCK_MONOTONIC across the session
(board time under the model), /proc/mempeak's pool high-water mark during it,
and the session's maps; the plugin's per-PC profile is then summed over vi's
own .text/.plt (its code, the part a compiler change moves) and libncurses.
"""
import argparse
import concurrent.futures
import csv
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "scripts"))
import board_model  # noqa: E402

CACHE = REPO / ".cache" / "yasvi_bench"
VIBENCH = REPO / "scripts" / "yasvi_bench" / "vibench.c"
SAMPLE = REPO / "apps" / "yasvi" / "editor.c"
ZIG_PATH = Path.home() / ".zvm" / "0.17.1"

ESC = "\x1b@"  # yasos_curses reads the byte after ESC to look for '[': feed it one

# The key scripts.  Every one ends with :q (yasvi's :q never refuses).
TYPED = "".join(f"static int value_{i} = {i} * 2;\r" for i in range(60))
WORKLOADS = {
    "open":     ":q\r",
    "scroll":   "j" * 1500 + ":q\r",
    "jump":     "Ggg" * 50 + ":q\r",
    "search":   "/buffer\r" + "n" * 200 + ":q\r",
    "insert":   "Go" + TYPED + ESC + ":q\r",
    "complete": "Go" + "".join(f"edi\x0e\x0e\x0e{ESC}a " for _ in range(40)) + ESC + ":q\r",
    "substitute": ":%s/editor/EDITOR/g\r:q\r",
    "undo":     "dd" * 200 + "u" * 200 + ":q\r",
    "write":    ":w /tmp/out.c\r:q\r",
}


def log(msg):
    print(f">> {msg}", flush=True)


def image_dir(name):
    d = board_model.ROOT / "images" / name
    if not (d / "zig-out/bin/yasos_kernel").exists():
        sys.exit(f"no image {name} (scripts/board_model.py image {name})")
    return d


def cross(image):
    return str(image / "libs/tinycc/bin/armv8m-tcc")


def state_path(image):
    return CACHE / image.name / "state.json"


def load_state(image):
    p = state_path(image)
    return json.loads(p.read_text()) if p.exists() else {"variants": {}}


def save_state(image, st):
    p = state_path(image)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(st, indent=1))


# --------------------------------------------------------------------------- build

def parse_variant(spec):
    label, _, rest = spec.partition("=")
    src, _, flags = rest.partition(":")
    if not label or not src:
        sys.exit(f"variant {spec!r}: want LABEL=SRCDIR:FLAGS")
    return label, Path(src).resolve(), flags.split()


def cmd_build(args):
    image = image_dir(args.image)
    st = load_state(image)
    inc, lib = image / "rootfs/usr/include", image / "rootfs/lib"
    for spec in args.variants:
        label, src, flags = parse_variant(spec)
        out = CACHE / image.name / label
        shutil.rmtree(out, ignore_errors=True)
        (out / "obj").mkdir(parents=True)
        sources = sorted([*src.glob("*.c"), *src.glob("*.yc"), *src.glob("filetypes/*.c"),
                          *src.glob("filetypes/*.yc")])
        objs = []
        for s in sources:
            o = out / "obj" / (s.relative_to(src).as_posix().replace("/", "_") + ".o")
            cmd = [cross(image), "-Wall", "-Wextra", *flags, f"-I{inc}", f"-I{src}", "-c", str(s), "-o", str(o)]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode:
                sys.exit(f"{label}: {s.name} failed:\n{r.stdout}{r.stderr}")
            objs.append(str(o))
        exe = out / f"vi_{label}"
        link_flags = [f for f in flags if f == "-g"]  # the debug blob is written at link time
        r = subprocess.run([cross(image), *link_flags, *map(str, objs), f"-L{lib}", "-lncurses", "-stack-size=16384",
                            "-slow-memory", "-o", str(exe)], capture_output=True, text=True)
        if r.returncode:
            sys.exit(f"{label}: link failed:\n{r.stdout}{r.stderr}")
        st["variants"][label] = {"src": str(src), "flags": flags, "exe": str(exe), "files": len(sources)}
        log(f"{label}: {exe} ({exe.stat().st_size} bytes, {len(sources)} files)")
    save_state(image, st)


# --------------------------------------------------------------------------- sizes

HDR = struct.Struct("<4sBHBIIIIIHBBHH" + "I" * 9 + "I" * 10 + "IIIIIIII")


def yaff_sizes(path):
    data = Path(path).read_bytes()
    f = HDR.unpack_from(data)
    (magic, _mt, _arch, ver, code, _init, data_len, bss, _entry, _libs, _al, _sep, _vmaj, _vmin) = f[:14]
    rels = f[14:23]
    got, got_plt, plt = rels[6], rels[7], rels[8]
    (stack, heap, const_rodata, _da, _dao, _mf, dbg_off, dbg_len) = f[33:41]
    return {"file": len(data), "text": code, "rodata_shared": const_rodata,
            "data": data_len - const_rodata, "bss": bss, "got_entries": got, "plt": plt,
            "stack": stack, "debug": dbg_len, "yaff_version": ver}


def cmd_sizes(args):
    image = image_dir(args.image)
    st = load_state(image)
    rows = {}
    for label, v in st["variants"].items():
        rows[label] = yaff_sizes(v["exe"])
    st["sizes"] = rows
    save_state(image, st)
    print(f"{'variant':<10} {'file':>8} {'.text':>8} {'rodata':>8} {'.data':>7} {'.bss':>7} {'got':>5}")
    for label, s in rows.items():
        print(f"{label:<10} {s['file']:>8} {s['text']:>8} {s['rodata_shared']:>8} {s['data']:>7} "
              f"{s['bss']:>7} {s['got_entries']:>5}")


# --------------------------------------------------------------------------- stage

def cmd_stage(args):
    image = image_dir(args.image)
    st = load_state(image)
    bindir = image / "rootfs/usr/bin"
    for old in bindir.glob("vi_*"):
        old.unlink()
    for label, v in st["variants"].items():
        shutil.copy2(v["exe"], bindir / f"vi_{label}")
    r = subprocess.run([cross(image), "-ccompat", "-O2", f"-I{image / 'rootfs/usr/include'}",
                        f"-L{image / 'rootfs/lib'}", str(VIBENCH), "-o", str(bindir / "vibench")],
                       capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"vibench: {r.stdout}{r.stderr}")
    subprocess.run(["genromfs", "-f", "rootfs.img", "-d", "rootfs", "-V", "rootfs"], cwd=image, check=True)
    env = dict(os.environ)
    if ZIG_PATH.is_dir():
        env["PATH"] = f"{ZIG_PATH}:{env['PATH']}"
    log("kernel (re-embeds rootfs.img)")
    with open(image / "yasvi_bench_kernel.log", "w") as fh:
        subprocess.run(["zig", "build", "-Doptimize=ReleaseSafe"], cwd=image, env=env, check=True,
                       stdout=fh, stderr=subprocess.STDOUT)
    st["staged"] = sorted(st["variants"])
    save_state(image, st)
    log(f"staged {', '.join(st['staged'])} in {image.name}")


# --------------------------------------------------------------------------- run

VB = re.compile(r"VB (\S+) rc=(-?\d+) ns=(\d+) used_before=(-?\d+) peak=(-?\d+) used_after=(-?\d+)")
VBMAP = re.compile(r"VBMAP (\S+) (\.\w+) 0x([0-9a-f]+) 0x([0-9a-f]+)")


def one_run(image, label, wl, outdir, exe=None, keep_csv=False):
    """exe: run this file from /mnt (loaded into RAM) instead of the romfs vi_LABEL."""
    work = Path(tempfile.mkdtemp(prefix=f"{label}-{wl}-", dir=outdir))
    mnt = work / "mnt"
    mnt.mkdir()
    shutil.copy(SAMPLE, mnt / "e.c")
    prog = f"/usr/bin/vi_{label}"
    if exe:
        shutil.copy(exe, mnt / f"vi_{label}")
        prog = f"/mnt/vi_{label}"
    (mnt / "keys").write_bytes(WORKLOADS[wl].encode())
    csvf = outdir / f"{label}-{wl}.pc.csv"
    plog = outdir / f"{label}-{wl}.plugin.log"
    env = board_model.qemu_env(image, f",pcprof={csvf} -D {plog}")
    env["YASOS_QEMU_EXTRA_ARGS"] = board_model.AN524_ARGS + " " + env.pop("YASOS_QEMU_EXTRA_ARGS_APPEND")
    cmd = (f"cp /mnt/e.c /mnt/keys /tmp/ && cd /tmp && "
           f"vibench {wl} /tmp/keys /tmp/screen {prog} /tmp/e.c && "
           f"cat /proc/stackuse; true")
    py = REPO / ".qemu_smoke_venv/bin/python"
    r = subprocess.run([str(py), str(REPO / "scripts/qemu_mount.py"), "--kernel",
                        str(image / "zig-out/bin/yasos_kernel"), str(mnt), "--silence", "600", "-c", cmd],
                       env=env, capture_output=True, text=True, cwd=REPO)
    shutil.rmtree(work, ignore_errors=True)
    text = r.stdout.replace("\x1b", "")
    res = {"variant": label, "workload": wl, "qemu_rc": r.returncode}
    m = VB.search(text)
    if not m:
        res["error"] = (text + r.stderr)[-2000:]
        return res
    res.update(rc=int(m.group(2)), ns=int(m.group(3)), used_before=int(m.group(4)),
               peak=int(m.group(5)), used_after=int(m.group(6)))
    maps = {}
    for mm in VBMAP.finditer(text):
        maps.setdefault(mm.group(1), {})[mm.group(2)] = (int(mm.group(3), 16), int(mm.group(4), 16))
    res["maps"] = {k: {s: list(v) for s, v in d.items()} for k, d in maps.items()}
    res["stackuse_raw"] = "\n".join(l for l in text.splitlines() if re.match(r"^\S+ \d+ \d+ \d+$", l.strip()))
    sm = re.search(rf"vi_{label} (\d+) (\d+) (\d+)", text)
    if sm:
        res["stack_max"] = int(sm.group(1))
    res.update(sum_pcprof(csvf, maps))
    if not keep_csv:
        csvf.unlink(missing_ok=True)
    res["csv"] = str(csvf)
    return res


def sum_pcprof(csvf, maps):
    """Instructions and modeled cycles of vi's own code and of libncurses."""
    ranges = {}
    for mod, secs in maps.items():
        key = "ncurses" if "ncurses" in mod else "vi"
        for sec in (".text", ".plt"):
            if sec in secs:
                lo, size = secs[sec]
                ranges.setdefault(key, []).append((lo, lo + size))
    tot = {f"{k}_{m}": 0 for k in ("vi", "ncurses") for m in ("insns", "extra", "fetch")}
    if not csvf.exists():
        return {"pcprof": "missing"}
    with open(csvf) as fh:
        for row in csv.reader(fh):
            try:
                pc = int(row[0], 16) & ~1
            except ValueError:
                continue
            for key, rs in ranges.items():
                if any(lo <= pc < hi for lo, hi in rs):
                    tot[f"{key}_insns"] += int(row[1])
                    tot[f"{key}_extra"] += int(row[2])
                    tot[f"{key}_fetch"] += int(row[3])
                    break
    return tot


def cmd_run(args):
    image = image_dir(args.image)
    st = load_state(image)
    variants = args.variants or st.get("staged") or []
    if not variants:
        sys.exit("nothing staged (yasvi_bench.py stage)")
    wls = args.workloads or list(WORKLOADS)
    outdir = CACHE / image.name / "run"
    shutil.rmtree(outdir, ignore_errors=True)
    outdir.mkdir(parents=True)
    tasks = [(v, w) for v in variants for w in wls]
    log(f"{len(tasks)} boots, {args.jobs} at a time")
    results = []
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as ex:
        futs = {ex.submit(one_run, image, v, w, outdir): (v, w) for v, w in tasks}
        for f in concurrent.futures.as_completed(futs):
            r = f.result()
            results.append(r)
            if "error" in r:
                log(f"{r['variant']}/{r['workload']}: FAILED\n{r['error'][-600:]}")
            else:
                log(f"{r['variant']}/{r['workload']}: rc={r['rc']} {r['ns'] / 1e6:.1f} ms "
                    f"peak+{(r['peak'] - r['used_before']) // 1024} KB vi_insns={r.get('vi_insns')}")
    st["run"] = sorted(results, key=lambda r: (r["variant"], r["workload"]))
    save_state(image, st)


# --------------------------------------------------------------------------- profile

def functions_of(exe):
    """(offset, size, name) of every function, from the image's -g debug blob."""
    elf = Path(exe).with_suffix(".debug.elf")
    subprocess.run([sys.executable, str(REPO / "libs/tinycc/scripts/yaff_debug_to_elf.py"), str(exe), str(elf)],
                   check=True, capture_output=True)
    nm = subprocess.run(["arm-none-eabi-nm", "-S", "--defined-only", str(elf)], capture_output=True,
                        text=True).stdout
    funcs = []
    for line in nm.splitlines():
        f = line.split()
        if len(f) == 3:  # assembler functions (libtcc1's __tcc_str*) carry no size
            f = [f[0], "0", f[1], f[2]]
        if len(f) == 4 and f[2] in "tTwW" and not f[3].startswith(".L"):
            funcs.append((int(f[0], 16) & ~1, int(f[1], 16), f[3]))
    return sorted(funcs)


def cmd_profile(args):
    """Where a session's instructions go, per function of vi (a -g variant, from /mnt)."""
    image = image_dir(args.image)
    st = load_state(image)
    v = st["variants"][args.variant]
    outdir = CACHE / image.name / "profile"
    outdir.mkdir(parents=True, exist_ok=True)
    r = one_run(image, args.variant, args.workload, outdir, exe=v["exe"], keep_csv=True)
    if "error" in r:
        sys.exit(r["error"])
    mod = next(k for k in r["maps"] if "ncurses" not in k)
    base, text_size = r["maps"][mod][".text"]
    funcs = functions_of(v["exe"])
    starts = [f[0] for f in funcs]
    import bisect
    per = {}
    with open(r["csv"]) as fh:
        for row in csv.reader(fh):
            try:
                pc = (int(row[0], 16) & ~1) - base
            except ValueError:
                continue
            i = bisect.bisect_right(starts, pc) - 1
            # nm's sizes miss tcc's literal pools and outlined tails: a pc
            # belongs to the function before it unless it is past the text.
            n = funcs[i][2] if 0 <= i and 0 <= pc < text_size else "(outside .text)"
            per[n] = per.get(n, 0) + int(row[1])
    total = sum(per.values())
    print(f"{args.variant}/{args.workload}: {total / 1e6:.2f} M instructions in vi ({r['ns'] / 1e6:.1f} ms)")
    print(r.get("stackuse_raw", ""))
    for n, c in sorted(per.items(), key=lambda kv: -kv[1])[:args.top]:
        print(f"{c / 1e6:10.2f} M {100 * c / total:5.1f}%  {n}")


# --------------------------------------------------------------------------- report

def cmd_report(args):
    image = image_dir(args.image)
    st = load_state(image)
    lines = []
    sizes = st.get("sizes", {})
    if sizes:
        lines += ["| variant | file | .text | .plt | .rodata (shared, XIP) | .data | .bss |",
                  "|---|---:|---:|---:|---:|---:|---:|"]
        for label, s in sizes.items():
            lines.append(f"| {label} | {s['file']} | {s['text']} | {s['plt']} | {s['rodata_shared']} | "
                         f"{s['data']} | {s['bss']} |")
        lines.append("")
    run = [r for r in st.get("run", []) if "error" not in r]
    if run:
        variants = sorted({r["variant"] for r in run}, key=list(st["variants"]).index)
        wls = [w for w in WORKLOADS if any(r["workload"] == w for r in run)]
        get = {(r["variant"], r["workload"]): r for r in run}

        def table(title, fn, unit):
            out = [f"**{title}** ({unit})", "", "| workload | " + " | ".join(variants) + " |",
                   "|---|" + "---:|" * len(variants)]
            for w in wls:
                cells = []
                for v in variants:
                    r = get.get((v, w))
                    cells.append(fn(r) if r else "-")
                out.append(f"| {w} | " + " | ".join(cells) + " |")
            return out + [""]

        lines += table("Session time, modeled board", lambda r: f"{r['ns'] / 1e6:.1f}", "ms")
        lines += table("Instructions in vi's own code", lambda r: f"{r['vi_insns'] / 1e6:.2f}", "millions")
        def own(r, key):
            base = get.get((r["variant"], "open"))
            return r[key] - base[key] if base and r["workload"] != "open" else r[key]

        lines += table("Instructions in vi's own code, minus the open session",
                       lambda r: f"{own(r, 'vi_insns') / 1e6:.2f}", "millions; open itself as is")
        lines += table("Instructions in libncurses", lambda r: f"{r['ncurses_insns'] / 1e6:.2f}", "millions")
        lines += table("vi code cycles incl. XIP stalls",
                       lambda r: f"{(r['vi_insns'] * 2.203 + r['vi_extra'] + r['vi_fetch']) / 1e6:.2f}",
                       "M cycles, 2.203 CPI")
        lines += table("Peak process memory during the session",
                       lambda r: f"{(r['peak'] - r['used_before']) / 1024:.0f}", "KB above the idle pool")
    text = "\n".join(lines)
    print(text)
    if args.md:
        Path(args.md).write_text(text + "\n")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("build")
    s.add_argument("image")
    s.add_argument("variants", nargs="+")
    s.set_defaults(fn=cmd_build)
    for name, fn in (("sizes", cmd_sizes), ("stage", cmd_stage)):
        s = sub.add_parser(name)
        s.add_argument("image")
        s.set_defaults(fn=fn)
    s = sub.add_parser("run")
    s.add_argument("image")
    s.add_argument("-j", "--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 4))
    s.add_argument("-w", "--workloads", nargs="+", choices=list(WORKLOADS))
    s.add_argument("-v", "--variants", nargs="+")
    s.set_defaults(fn=cmd_run)
    s = sub.add_parser("profile")
    s.add_argument("image")
    s.add_argument("variant")
    s.add_argument("workload", choices=list(WORKLOADS))
    s.add_argument("--top", type=int, default=25)
    s.set_defaults(fn=cmd_profile)
    s = sub.add_parser("report")
    s.add_argument("image")
    s.add_argument("--md")
    s.set_defaults(fn=cmd_report)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
