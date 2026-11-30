#!/usr/bin/env python3
"""header_names.py HEADER [--kind] -- the names a C header declares.

Reads a (generated) libc header such as libs/libc/include/unistd.h and prints
one name per line, sorted: macros (#define), typedefs, struct/union/enum tags
(as "struct x"), enum constants, functions and variables.  A function declared
@unimplemented in yasc (__yasc_unimplemented(...) in C) is kind
"unimplemented".  With --kind every
line is "KIND NAME".  Heuristic, but made for the headers `make headers`
writes: plain C, attributes as __attribute__((...)) or __yl_* macros.

Names starting with "__" or "_<Upper>" whose spelling no standard uses are
reported too: an audit decides whether they belong in the public header.
"""
import re
import sys

IDENT = r"[A-Za-z_][A-Za-z0-9_]*"
KEYWORDS = set("""auto break case char const continue default do double else enum
extern float for goto if inline int long register restrict return short signed
sizeof static struct switch typedef union unsigned void volatile while _Bool
_Noreturn _Alignas _Atomic _Thread_local bool constexpr typeof nullptr""".split())


def strip(text):
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    text = re.sub(r'"(\\.|[^"\\])*"', '""', text)
    text = re.sub(r"'(\\.|[^'\\])*'", "''", text)
    return text


def drop_attrs(s):
    # __attribute__((...)), __yl_xxx(...), __asm__("..."), _Noreturn etc.
    out, i = [], 0
    pat = re.compile(r"\b(__attribute__|__asm__|__asm|__yl_\w+|__yasc_\w+|__declspec|_Alignas)\s*\(")
    while True:
        m = pat.search(s, i)
        if not m:
            out.append(s[i:])
            break
        out.append(s[i:m.start()])
        depth, j = 0, m.end() - 1
        while j < len(s):
            if s[j] == "(":
                depth += 1
            elif s[j] == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        i = j + 1
    s = "".join(out)
    return re.sub(r"\b__(yl|yasc)_\w+\b", " ", s)


def split_top(text):
    """Statements at brace depth 0, ';'-terminated (bodies kept whole)."""
    stmts, depth, cur = [], 0, []
    for ch in text:
        cur.append(ch)
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        elif ch == ";" and depth == 0:
            stmts.append("".join(cur).strip())
            cur = []
    return stmts


def declarator_name(s):
    """Name of a declarator list's first entry, e.g. 'char **environ'."""
    s = re.sub(r"=.*", "", s, flags=re.S)
    # the first '(' at depth 0 decides: `NAME (` is a function, `( * NAME ...`
    # a pointer declarator (to a function, or a function returning one)
    depth = 0
    for i, ch in enumerate(s):
        if ch == "(" and depth == 0:
            before = re.search("(" + IDENT + r")\s*$", s[:i])
            if before and before.group(1) not in KEYWORDS:
                return before.group(1), "function"
            m = re.match(r"\(\s*\*\s*(" + IDENT + r")\s*(\(|\))", s[i:])
            if m:
                return m.group(1), "function" if m.group(2) == "(" else "variable"
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
    s = re.sub(r"\[[^\]]*\]", "", s)
    ids = [x for x in re.findall(IDENT, s) if x not in KEYWORDS]
    return (ids[-1], "variable") if ids else (None, None)


def names(path):
    raw = open(path, encoding="utf-8", errors="replace").read()
    text = strip(raw)
    found = set()
    body = []
    for line in text.splitlines():
        m = re.match(r"\s*#\s*define\s+(" + IDENT + ")", line)
        if m:
            found.add(("macro", m.group(1)))
        if re.match(r"\s*#", line):
            continue
        body.append(line)
    text = "\n".join(body)
    unimpl = set()
    for st in split_top(text):
        if "__yasc_unimplemented" in st:
            n, _ = declarator_name(drop_attrs(st))
            if n:
                unimpl.add(n)
    text = drop_attrs(text)
    text = re.sub(r'extern\s+""\s*\{', " ", text)
    for st in split_top(text):
        st = st.rstrip(";").strip()
        if not st:
            continue
        for kind, tag in re.findall(r"\b(struct|union|enum)\s+(" + IDENT + r")\s*\{", st):
            found.add(("tag", f"{kind} {tag}"))
        for inner in re.findall(r"\benum\b[^{]*\{([^}]*)\}", st):
            for c in inner.split(","):
                m = re.match(r"\s*(" + IDENT + ")", c)
                if m:
                    found.add(("enumconst", m.group(1)))
        flat = re.sub(r"\b(struct|union|enum)\s*\{", "T {", st)
        flat = re.sub(r"\{[^{}]*\}", " ", flat)
        while re.search(r"\{[^{}]*\}", flat):
            flat = re.sub(r"\{[^{}]*\}", " ", flat)
        if re.fullmatch(r"\s*(struct|union|enum)\s+" + IDENT + r"\s*", flat):
            m = re.match(r"\s*(struct|union|enum)\s+(" + IDENT + ")", flat)
            found.add(("tag", f"{m.group(1)} {m.group(2)}"))
            continue
        if re.fullmatch(r"\s*(struct|union|enum)\s*", flat):
            continue
        is_typedef = re.match(r"\s*typedef\b", flat) is not None
        flat = re.sub(r"\b(struct|union|enum)\s+" + IDENT, " T ", flat)
        # the first declarator only, split at top-level commas
        depth, first = 0, []
        for ch in flat:
            if ch in "([":
                depth += 1
            elif ch in ")]":
                depth -= 1
            elif ch == "," and depth == 0:
                break
            first.append(ch)
        name, kind = declarator_name("".join(first))
        if name:
            if name in unimpl:
                kind = "unimplemented"
            found.add(("typedef" if is_typedef else kind, name))
    return found


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    kind = "--kind" in sys.argv
    if len(args) != 1:
        sys.exit(__doc__)
    for k, n in sorted(names(args[0]), key=lambda x: (x[1], x[0])):
        print(f"{k} {n}" if kind else n)


if __name__ == "__main__":
    main()
