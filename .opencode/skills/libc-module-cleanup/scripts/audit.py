#!/usr/bin/env python3
"""audit.py HEADER [--posix LIST] [--tests DIR] -- a libc header against
POSIX and against the unit tests.

HEADER  the generated C header (libs/libc/include/X.h), after `make headers`.
--posix a text file, one name per line ('#' comments; "struct x" for a tag;
        "?NAME" for a name the header may leave out). Default: the header's
        generated list, ../docs/posix/X.posix next to include/ (written by
        generate.py there), when there is one.
--tests the test directory (default: libs/libc/tests next to HEADER).

Prints:
  MISSING   in LIST, not declared by HEADER
  EXTRA     declared by HEADER, not in LIST (internal macros like
            YASC_MODULE_*_H and __yasc_* attribute macros are skipped)
  STUB      declared @unimplemented
  UNTESTED  functions/variables HEADER declares that no tests/*_tests.{c,yc}
            calls as NAME( or mentions as sut_NAME (stubs listed separately: a stub's
            test checks it fails with ENOSYS-or-documented errno)
Exit status 1 when MISSING or EXTRA is non-empty.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from header_names import names  # noqa: E402

INTERNAL = re.compile(r"^(YASC_MODULE_\w+_H|__yasc_\w+|__yl_\w+)$")


def main():
    argv = sys.argv[1:]
    posix = tests = None
    rest = []
    while argv:
        a = argv.pop(0)
        if a == "--posix":
            posix = argv.pop(0)
        elif a == "--tests":
            tests = argv.pop(0)
        else:
            rest.append(a)
    if len(rest) != 1:
        sys.exit(__doc__)
    header = rest[0]
    if posix is None:
        top, sep, rel = os.path.abspath(header).rpartition(os.sep + "include" + os.sep)
        default = os.path.join(top, "docs", "posix", os.path.splitext(rel)[0] + ".posix")
        if sep and os.path.isfile(default):
            posix = default
    print("POSIX LIST:", posix or "none (MISSING / EXTRA not checked)")
    if tests is None:
        tests = os.path.join(os.path.dirname(os.path.abspath(header)), "..", "tests")

    decl = {n: k for k, n in names(header)}
    # what the header's own #includes bring (NULL, size_t, ...): it satisfies
    # POSIX's "shall define" for MISSING, but is never EXTRA here
    top, sep, _ = os.path.abspath(header).rpartition(os.sep + "include" + os.sep)
    inc_dirs = [top + sep.rstrip(os.sep)] if sep else \
        [os.path.dirname(os.path.abspath(header))]
    inc_dirs.append(os.path.dirname(os.path.abspath(header)))
    seen, todo, via = set(), [header], {}
    while todo:
        h = todo.pop()
        for m in re.finditer(r'^\s*#\s*include\s*[<"]([^>"]+)[>"]',
                             open(h, encoding="utf-8", errors="replace").read(), re.M):
            for d in inc_dirs + [os.path.join(inc_dirs[0], "..", "..", "tinycc", "include")]:
                f = os.path.normpath(os.path.join(d, m.group(1)))
                if os.path.isfile(f):
                    if f not in seen:
                        seen.add(f)
                        todo.append(f)
                        for _, n in names(f):
                            via.setdefault(n, m.group(1))
                    break
    public = {n: k for n, k in decl.items() if not INTERNAL.match(n)}
    bad = False

    if posix:
        want, optional = set(), set()
        for line in open(posix, encoding="utf-8"):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            if line.startswith("?"):
                optional.add(line[1:].strip())
            else:
                want.add(line)
        missing = sorted(want - public.keys() - via.keys())
        through = sorted(n for n in want if n not in public and n in via)
        if through:
            print(f"VIA INCLUDES ({len(through)}):",
                  " ".join(f"{n}<{via[n]}>" for n in through))
        extra = sorted(public.keys() - want - optional)
        print(f"MISSING ({len(missing)}):", " ".join(missing) or "-")
        print(f"EXTRA ({len(extra)}):", " ".join(extra) or "-")
        absent_opt = sorted(optional - public.keys())
        if absent_opt:
            print(f"OPTIONAL ABSENT ({len(absent_opt)}):", " ".join(absent_opt))
        bad = bool(missing or extra)

    stubs = sorted(n for n, k in public.items() if k == "unimplemented")
    print(f"STUB ({len(stubs)}):", " ".join(stubs) or "-")

    text = ""
    if os.path.isdir(tests):
        for f in sorted(os.listdir(tests)):
            if re.search(r"_tests\.(c|yc)$", f):
                text += open(os.path.join(tests, f), encoding="utf-8",
                             errors="replace").read()
    callable_ = [n for n, k in public.items() if k in ("function", "variable")]
    def used(n):
        # sut_NAME anywhere (the QEMU suite renames libc's symbols), or a call
        # NAME( -- a heuristic: a mention in a comment followed by '(' counts
        return re.search(r"\bsut_" + re.escape(n) + r"\b", text) or \
            re.search(r"(?<![\w.>])" + re.escape(n) + r"\s*\(", text)
    untested = sorted(n for n in callable_ if not used(n))
    untested_stubs = sorted(n for n in stubs if not used(n))
    print(f"UNTESTED ({len(untested)}/{len(callable_)}):", " ".join(untested) or "-")
    print(f"UNTESTED STUBS ({len(untested_stubs)}/{len(stubs)}):",
          " ".join(untested_stubs) or "-")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
