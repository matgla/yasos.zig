#!/usr/bin/env python3
"""Count what tcc's safe default says about our C, per directory, and fail
when a count grows.

Every build passes -ccompat for now (regular C); our code moves to the safe
default directory by directory.  This keeps the way there one-directional:
each listed directory's tracked .c and .yc files go through

    armv8m-yasc -fsyntax-only -fmax-errors=0 -I<the file's dir> -I<the directory> [-I<dir>/include] [flags]

in the safe default (the yasc dialect, -Wall, -Wlifetime, -W[maybe-]
uninitialized, unsafe C as errors), and four things are counted per directory:

    warnings   its warnings
    errors     its errors, the strict ones included
    strict     the errors no option lowers (-Wlifetime and the rest the yasc
               dialect makes errors: tcc writes [-Werror=NAME] after them):
               what the checker says about ownership, null and lifetimes
    unsafe     the `unsafe` regions written in its files (-funsafe-report),
               a header's once: what the checker was told not to look at

An error fixed by writing `unsafe` around it moves from one count to another,
so it shows.  The counts live in scripts/safe_mode_ratchet.json; a count
above it fails, a count below it asks for --update so that the new floor is
kept.  tcc keeps parsing after an error (-fmax-errors=0 here: no cap), so a
count is every diagnostic, not only each file's first.

  scripts/safe_mode_ratchet.py                 # check against the baseline
  scripts/safe_mode_ratchet.py --update        # write the current counts
  scripts/safe_mode_ratchet.py --add apps/foo  # start counting a directory
  scripts/safe_mode_ratchet.py --report out.txt  # every diagnostic, by file

The compiler is apps/yascc/bin/armv8m-yasc as build_rootfs.sh leaves it (its
system headers are rootfs/usr/include), or --tcc.  A directory's extra
compiler options (defines, include paths) go in the JSON under "flags".
"""

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASELINE = ROOT / "scripts" / "safe_mode_ratchet.json"
DEFAULT_TCC = ROOT / "apps" / "yascc" / "bin" / "armv8m-yasc"


KINDS = ("warnings", "errors", "strict", "unsafe")

# Files that exist to draw diagnostics, each compared line by line by a test of
# its own (libc's tests/annotations/check.sh, yascc's test_yasc_examples.py),
# and the halves of yasc examples that are regular C (-ccompat in their
# Makefile): not code to clean up.  Named one by one, so that what stands next
# to them is counted.
NOT_COUNTED = (
    "/tests/annotations/yasc_hits.c",
    "/tests/annotations/yasc_refused.c",
    "/tests/annotations/c_use.c",
    "/examples/yasc/03_mistakes.c",
    "/examples/yasc/mem.c",
    "/examples/yasc/counter.c",
    "/examples/yasc/slots.c",
)

STRICT = re.compile(r": error: .* \[-Werror=[a-z-]+\]$")
UNSAFE = re.compile(r"^(.*:\d+): note: unsafe ")


def tracked_c_files(directory, dirs):
    """The .c and .yc files git tracks under DIRECTORY, which may be a
    submodule or a directory inside one.  Another of DIRS below it counts its
    own files, with its own flags."""
    out = subprocess.run(["git", "-C", str(ROOT / directory), "ls-files", "*.c", "*.yc"], capture_output=True, text=True, check=True)
    files = {f"{directory}/{f}" for f in out.stdout.split()}
    below = tuple(f"{d}/" for d in dirs if d.startswith(f"{directory}/"))
    return sorted(f for f in files if not f"/{f}".endswith(NOT_COUNTED) and not f.startswith(below))


def check_file(tcc, directory, rel, flags):
    path = ROOT / rel
    # -fmax-errors=0: tcc keeps parsing after an error; count every one, not
    # the default cap of 8 per file
    cmd = [str(tcc), "-fsyntax-only", "-fmax-errors=0", "-fdiagnostics-show-option", "-funsafe-report", f"-I{path.parent}", f"-I{ROOT / directory}"]
    if (ROOT / directory / "include").is_dir():
        cmd.append(f"-I{ROOT / directory / 'include'}")
    cmd += flags + [str(path)]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120, cwd=ROOT)
    except subprocess.TimeoutExpired:
        return rel, {"warnings": 0, "errors": 1, "strict": 0}, set(), [f"{rel}: error: tcc timed out"]
    lines = [line for line in proc.stderr.splitlines() if ": warning: " in line or ": error: " in line]
    warnings = sum(": warning: " in line for line in lines)
    errors = sum(": error: " in line for line in lines)
    if proc.returncode != 0 and errors == 0:
        errors = 1  # a crash, or an error tcc printed some other way
        lines.append(f"{rel}: error: tcc exited {proc.returncode}: {proc.stderr.strip()[-200:]}")
    strict = sum(bool(STRICT.search(line)) for line in lines)
    # the regions of this directory's own files: a system header's are libc's
    base = os.path.realpath(ROOT / directory) + "/"
    regions = {m.group(1) for m in map(UNSAFE.match, proc.stderr.splitlines()) if m}
    regions = {r for r in (os.path.realpath(ROOT / p) for p in regions) if r.startswith(base)}
    return rel, {"warnings": warnings, "errors": errors, "strict": strict}, regions, [line.replace(str(ROOT) + "/", "") for line in lines]


def measure(tcc, dirs, flags_by_dir, jobs):
    counts = {d: dict.fromkeys(KINDS, 0) | {"files": 0} for d in dirs}
    regions = {d: set() for d in dirs}
    report = {}
    work = [(d, f) for d in dirs for f in tracked_c_files(d, dirs)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = {pool.submit(check_file, tcc, d, f, flags_by_dir.get(d, [])): d for d, f in work}
        for fut in concurrent.futures.as_completed(futures):
            d = futures[fut]
            rel, found, unsafe, lines = fut.result()
            for kind, n in found.items():
                counts[d][kind] += n
            regions[d] |= unsafe
            counts[d]["files"] += 1
            if lines:
                report[rel] = lines
    for d in dirs:
        counts[d]["unsafe"] = len(regions[d])
    return counts, report


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tcc", default=str(DEFAULT_TCC), help="the cross compiler (default: %(default)s)")
    ap.add_argument("--baseline", default=str(BASELINE), help="the counts file (default: %(default)s)")
    ap.add_argument("--update", action="store_true", help="write the current counts as the baseline")
    ap.add_argument("--add", nargs="+", metavar="DIR", help="start counting these directories (implies --update)")
    ap.add_argument("--report", metavar="FILE", help="write every diagnostic, by file")
    ap.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    args = ap.parse_args()

    tcc = Path(args.tcc)
    if not tcc.exists():
        print(f"safe_mode_ratchet: {tcc} not found -- run build_rootfs.sh first", file=sys.stderr)
        return 2
    baseline_path = Path(args.baseline)
    baseline = json.loads(baseline_path.read_text()) if baseline_path.exists() else {"dirs": {}}
    dirs = dict(baseline.get("dirs", {}))
    for d in args.add or []:
        d = d.rstrip("/")
        if not (ROOT / d).is_dir():
            print(f"safe_mode_ratchet: no directory {d}", file=sys.stderr)
            return 2
        dirs.setdefault(d, {"warnings": 0, "errors": 0})
    flags_by_dir = baseline.get("flags", {})
    missing = [d for d in dirs if not (ROOT / d).is_dir()]
    if missing:
        print(f"safe_mode_ratchet: listed but missing: {', '.join(missing)}", file=sys.stderr)
        return 2

    counts, report = measure(tcc, sorted(dirs), flags_by_dir, args.jobs)
    if args.report:
        with open(args.report, "w") as out:
            for rel in sorted(report):
                out.write("\n".join(report[rel]) + "\n")

    if args.update or args.add:
        baseline["dirs"] = {d: {kind: c[kind] for kind in KINDS} for d, c in sorted(counts.items())}
        baseline.setdefault("flags", {})
        baseline_path.write_text(json.dumps(baseline, indent=2, sort_keys=True) + "\n")
        totals = ", ".join(f"{sum(c[kind] for c in counts.values())} {kind}" for kind in KINDS)
        print(f"safe_mode_ratchet: baseline written: {len(counts)} directories, {totals}")
        return 0

    grew, shrank = [], []
    width = max((len(d) for d in counts), default=10)
    for d, c in sorted(counts.items()):
        base = dirs[d]
        for kind in KINDS:
            if c[kind] > base.get(kind, 0):
                grew.append(f"{d}: {kind} {base.get(kind, 0)} -> {c[kind]}")
            elif c[kind] < base.get(kind, 0):
                shrank.append(f"{d}: {kind} {base.get(kind, 0)} -> {c[kind]}")
        print(f"{d:<{width}}  {c['files']:4d} files  " + "  ".join(f"{c[kind]:5d} {kind}" for kind in KINDS))
    if grew:
        print("\nsafe_mode_ratchet: counts grew (the safe default says more about them than before):")
        for line in grew:
            print(f"  {line}")
        print("Fix the new diagnostics (scripts/safe_mode_ratchet.py --report FILE lists them all).")
        return 1
    if shrank:
        print("\nsafe_mode_ratchet: counts went down -- keep the new floor with --update:")
        for line in shrank:
            print(f"  {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
