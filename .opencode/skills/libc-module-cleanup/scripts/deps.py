#!/usr/bin/env python3
"""deps.py FILE.yc [FILE.yc ...] -- are a libc module's #includes and imports
needed?

Give the module's files (X.yc and its parts X/*.yc).  For every
`#include <Y.h>` and `import M ...;` in each file it prints one line:

  HAS MODULE   #include of a header a module writes: use `import Y: ...;`
  UNUSED       nothing it brings is named in the file (comments, strings and
               the import lines themselves do not count)
  UNUSED NAMES `import M: a, b;` lists names the file never uses
  DEAD         a commented-out #include or import: delete it
  RE-EXPORT    an import inside an export block: its names are in X.h for
               C callers too -- keep only names POSIX puts in <X.h> (the
               file may also use them)
  ok           used

Names an include or a `*` / plain import brings come from the generated C
header (header_names.py): libs/libc/include, tinycc's include, the kernel's
sys include.  An include it cannot find is reported UNKNOWN: check it by hand
(remove it, `make -C libs/libc headers`, compile).  Heuristic: a name used only
inside a macro another header defines is missed -- confirm an UNUSED by
removing it and building, never delete on this report alone.
Exit status 1 when any line is not `ok` / RE-EXPORT.
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from header_names import names  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))


def strip(text):
    """header_names.strip, each comment and string keeping its newlines (line numbers)"""
    out, i = [], 0
    for m in re.finditer(r"/\*.*?\*/|//[^\n]*|\"(\\.|[^\"\\\n])*\"|'(\\.|[^'\\\n])*'", text, re.S):
        out.append(text[i:m.start()])
        out.append(" " + "\n" * m.group(0).count("\n"))
        i = m.end()
    out.append(text[i:])
    return "".join(out)


def repo_root(start):
    d = os.path.abspath(start)
    while d != "/":
        if os.path.isdir(os.path.join(d, "libs", "libc")) and os.path.isdir(os.path.join(d, "libs", "tinycc")):
            return d
        d = os.path.dirname(d)
    sys.exit("deps.py: run it on files inside the yasos.zig tree")


def module_names(libc):
    mods = set()
    for dp, _, fs in os.walk(libc):
        if "/tests" in dp or "/build" in dp:
            continue
        for f in fs:
            if f.endswith(".yc"):
                m = re.search(r"^module\s+([\w.]+)", open(os.path.join(dp, f), encoding="utf-8",
                                                          errors="replace").read(), re.M)
                if m:
                    mods.add(m.group(1))
    return mods


def header_path(root, h):
    for d in ("libs/libc/include", "libs/tinycc/include", "source/sys/include"):
        f = os.path.join(root, d, h)
        if os.path.isfile(f):
            return f
    return None


def brought(root, h, depth=1):
    """the names header H declares, and those of the headers it includes
    (DEPTH levels: what `#include <Y.h>` makes visible)"""
    f = header_path(root, h)
    if not f:
        return None
    out = {n.split()[-1] for _, n in names(f)}
    if depth:
        for m in re.finditer(r'^\s*#\s*include\s*<([^>]+)>', open(f, encoding="utf-8", errors="replace").read(),
                             re.M):
            sub = brought(root, m.group(1), depth - 1)
            if sub:
                out |= sub
    return out


def export_spans(text):
    """[start, end) of each `export ... { ... }` block"""
    spans = []
    for m in re.finditer(r"\bexport\b[^{;]*\{", text):
        depth, i = 1, m.end()
        while i < len(text) and depth:
            depth += {"{": 1, "}": -1}.get(text[i], 0)
            i += 1
        spans.append((m.start(), i))
    return spans


def main():
    files = sys.argv[1:]
    if not files:
        sys.exit(__doc__)
    root = repo_root(files[0])
    mods = module_names(os.path.join(root, "libs", "libc")) | {
        os.path.basename(f)[:-3] for f in os.listdir(os.path.join(root, "libs", "tinycc", "include"))
        if f.endswith(".yc")}
    bad = False
    for path in files:
        raw = open(path, encoding="utf-8", errors="replace").read()
        print(f"== {os.path.relpath(path, root)}")
        for m in re.finditer(r"^\s*//\s*(#\s*include\b.*|import\b.*)$", raw, re.M):
            print(f"  DEAD          {m.group(1).strip()}")
            bad = True
        text = strip(raw)
        lines = text.split("\n")
        spans = export_spans(text)
        dep_re = re.compile(r"^[ \t]*(#\s*include\s*<([^>]+)>|import\s+([\w.]+)\s*(.*?);)", re.M)
        # the file without its include/import lines: where a use counts
        body = dep_re.sub("", text)
        words = set(re.findall(r"[A-Za-z_]\w*", body))
        for m in dep_re.finditer(text):
            line = text[:m.start()].count("\n") + 1
            in_export = any(a <= m.start() < b for a, b in spans)
            what = m.group(1).strip()
            tag = f"{line}: {what}"
            if m.group(2):
                h = m.group(2)
                mod = h[:-2].replace("/", ".")
                if mod in mods:
                    print(f"  HAS MODULE    {tag}  -> import {mod}: <the names used>;")
                    bad = True
                    continue
                got = brought(root, h)
                if got is None:
                    print(f"  UNKNOWN       {tag}")
                    continue
                used = sorted(got & words)
                if not used:
                    print(f"  UNUSED        {tag}")
                    bad = True
                else:
                    print(f"  ok            {tag}  ({' '.join(used[:6])}{' ...' if len(used) > 6 else ''})")
                continue
            mod, rest = m.group(3), m.group(4).strip()
            if rest.startswith(":"):
                listed = [n.strip() for n in rest[1:].split(",") if n.strip()]
                if in_export:
                    print(f"  RE-EXPORT     {tag}")
                    continue
                unused = [n for n in listed if n not in words]
                if unused:
                    print(f"  UNUSED NAMES  {tag}  ({' '.join(unused)})")
                    bad = True
                else:
                    print(f"  ok            {tag}")
                continue
            if in_export:
                print(f"  RE-EXPORT     {tag}  (all of {mod}: name the ones POSIX puts in the header)")
                continue
            alias = re.match(r"as\s+(\w+)", rest)
            if rest.startswith("*"):
                got = brought(root, mod.replace(".", "/") + ".h", 0)
                if got is None:
                    print(f"  UNKNOWN       {tag}")
                    continue
                used = sorted(got & words)
                if not used:
                    print(f"  UNUSED        {tag}")
                    bad = True
                else:
                    print(f"  ok            {tag}  ({' '.join(used[:6])}{' ...' if len(used) > 6 else ''})")
                continue
            prefix = alias.group(1) if alias else mod
            if re.search(r"\b" + re.escape(prefix) + r"\s*\.", body):
                print(f"  ok            {tag}")
            else:
                print(f"  UNUSED        {tag}  (no {prefix}.NAME)")
                bad = True
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
