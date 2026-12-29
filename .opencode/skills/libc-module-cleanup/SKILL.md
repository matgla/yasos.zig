---
name: libc-module-cleanup
description: Clean up one libs/libc yasc module (X.yc and its parts under X/) to the current house style. Replace #includes with imports, turn c_header macros into yasc forms, drop needless comments, fix copyright and export-block order, check POSIX coverage, and give every exported function a test. That includes @unimplemented stubs, which must fail with ENOSYS and compile cleanly under -Werror. Use when asked to "clean up module X", "includes -> imports in X", "test coverage of X", "tests for X stubs", "tidy X.yc like unistd/stdlib", or for any mix of these on a libc module.
---

# Cleaning up a libc module

The reference results are `libs/libc/unistd.yc` + `unistd/*.yc` and
`libs/libc/stdlib.yc` + `stdlib/*.yc`. Read one umbrella and two of its parts
before you change anything. Your output should look like them.

Read these as well:

- `libs/libc/docs/module_export_layout.md`: the order inside export blocks.
- `libs/tinycc/docs/yasc_cheatsheet.md`: the dialect. The pointer defaults
  and "Declaration words" are the parts people get wrong.
- `libs/tinycc/docs/yasc_modules.md`: constexpr, constexpr functions, alias,
  `constexpr if`, and re-exports by name list.
- `.opencode/skills/libc-yasc-port/SKILL.md`: how to write contracts and
  bodies in yasc.

Work in `libs/libc` (a submodule). In `libs/tinycc` you only write bug reports
under `docs/bugs/` (step 12), never code. Both are **shared trees**
that other sessions edit at the same time. **Never commit.** Before you edit a
file, run `git -C libs/libc diff --stat -- FILE`. If the file has edits you did
not make, tell the user and leave them alone.

Use the cross at `libs/tinycc/armv8m-tcc`. `libs/tinycc/bin/armv8m-tcc` may be
stale. Never build a cross with plain `make`.

Helper scripts (run them with `python3`):

- `.opencode/skills/libc-module-cleanup/scripts/header_names.py [--kind] libs/libc/include/X.h`
  lists every name the generated header declares.
- `.opencode/skills/libc-module-cleanup/scripts/audit.py libs/libc/include/X.h [--posix LIST]`
  reports MISSING / EXTRA (compared with a POSIX name list), STUB, UNTESTED
  and UNTESTED STUBS.
- `.opencode/skills/libc-module-cleanup/scripts/deps.py libs/libc/X.yc libs/libc/X/*.yc`
  checks every `#include` and `import` in the module's files: HAS MODULE,
  UNUSED, UNUSED NAMES, DEAD, RE-EXPORT (step 3).

## The checklist

Go through it in this order. One step is one subject: finish it, compile, then
start the next.

### 1. Inventory

- Find the module and its parts: `grep -l '^module X' libs/libc/*.yc libs/libc/*/*.yc`
  and `ls libs/libc/X/`.
- Run `make -C libs/libc headers`, then `audit.py libs/libc/include/X.h`. Note
  the starting STUB and UNTESTED lists.
- Run `deps.py libs/libc/X.yc libs/libc/X/*.yc`. Note every line that is not
  `ok`. Step 3 has to fix all of them.
- Copy the header: `cp libs/libc/include/X.h /tmp/X.h.before`, for the
  diff in step 3.
- Find the test file: `libs/libc/tests/X_tests.yc`. There may be none yet.

### 2. Copyright header

- Keep every original copyright line. A neatlibc-derived file (one whose path
  existed in neatlibc) keeps
  `// Copyright (C) 2010-2020 Ali Gholami Rudi <ali at rudi dot ir> (neatlibc)`,
  then `// Please check the LICENCE section of README for copying conditions.`,
  then `// Modified by:` and the Mateusz line. Keep contributor lines (Marcel
  Rodrigues, Thorsten Glaser, musl/Rich Felker) where they exist.
- A new file gets the MIT block (copy it from `devctl.yc`), dated 2026.
- libc is MIT/ISC: never add GPL text.
- Never touch vendored files (`tests/utest.h`, `include/ar.h`) or
  `tests/annotations/*`, whose line numbers are part of the test.

### 3. `#include` → `import`

In the export section **and** the bodies:

1. Get the list of modules: `grep -l '^module ' libs/libc/*.yc libs/libc/*/*.yc libs/libc/*/*/*.yc`.
   Compiler headers are modules too (`stddef`, `stdarg`, `float`, ...).
2. Replace `#include <Y.h>`, where Y has a module, with `import Y: a, b;` that
   names what the file uses. Use `import Y *;` for constant-heavy modules such
   as `errno`.
3. **Import the part, never the umbrella**, from below the umbrella:
   `import stdlib.env: getenv;`, `import stdlib.process: abort;`. That keeps
   the module graph free of cycles.
4. An import that only the bodies need goes **below** the export block. An
   import above the block becomes part of the module's interface.
5. Keep an `#include` only for a header that has no module (check the list
   from item 1, not your memory: `<string.h>`, `<stddef.h>`, `<sys/types.h>`
   and `<sys/_attrs.h>` are modules). Remove the include and compile. If the
   compile fails because a macro is missing, put the include back with a
   one-line comment that names the macro.
6. Types the export block needs (`size_t`, `ssize_t`) come by
   `import M: name;` inside the block.
7. If the header changed, re-export by name list in the umbrella:
   `import X.part: a, b;` inside `export public { }`.
8. **Check that every include and import is used. This step is required.
   Do not skip it, even when items 1-7 changed nothing.**
   Run `deps.py libs/libc/X.yc libs/libc/X/*.yc`. Fix every line until only
   `ok` and `RE-EXPORT` lines are left:
   - `HAS MODULE`: the `#include` has a module. Replace it with
     `import Y: a, b;` that names what the file uses.
   - `UNUSED`: nothing from it is used. Delete it.
     `<sys/_attrs.h>` is needed only when the file itself writes a `__yl_*`
     macro.
   - `UNUSED NAMES`: delete those names from the import list.
   - `DEAD`: a commented-out `// #include` or `// import`. Delete the line.
   - `RE-EXPORT`: an import inside an export block. Its names go into the
     generated `include/X.h` for C programs. Keep a name there only if the
     POSIX page of `<X.h>` lists it. A name that only the function bodies use
     goes into an import below the export block.
   The script can be wrong. After each deletion run `make -C libs/libc headers`
   and compile the module. If that fails, put the line back and add a
   one-line comment saying why it stays.
   Then compare the header: `diff /tmp/X.h.before libs/libc/include/X.h`.
   No name may appear or disappear unless you meant it to.
   Run `deps.py` once more at the end and paste its output in the report.

### 4. Macros → yasc forms

There should be no `#pragma yasc c_header` block unless the code cannot be
written any other way. Each form below generates the C macro in the header:

| C (old) | yasc (new) |
|---|---|
| `#define X 3` | `constexpr int X = 3;` (the header keeps the source spelling) |
| `#define S "abc"`, `#define P __PRI64 "d"` | `constexpr char S[] = "abc";` (joining works) |
| `#define SIG_ERR ((sighandler_t)-1)` | `constexpr sighandler_t SIG_ERR = unsafe_cast<fn(sighandler_t)>(-1);` |
| `#define F(s) (((s) & 0xff00) >> 8)` | `constexpr int F(int s) { return (s & 0xff00) >> 8; }` |
| `#define f(x) g(x)` | `alias int f(int x) = g;` (typed; follows namespaces) |
| `#define complex _Complex` | `alias complex = _Complex;` |
| `#define __packed __attribute__((__packed__))` | `alias __packed = __attribute__((__packed__));` |
| `#define st_atime st_atim.tv_sec` | `alias st_atime = st_atim.tv_sec;` **inside** the struct |
| `#if defined(__arm__) ... #else ...` around constants | `constexpr if (__arm__) { ... } else if (__x86_64__) { ... }` |
| `assert(...)` macro | `alias void assert(bool e) = @assert;` |
| `FD_SET`-style statement macros | exported `inline` functions |
| `__attribute__((noreturn))` | `@noreturn` |
| `__yl_nonnull(...)` in yasc code | nothing: nullability is `?`, and tcc derives C `nonnull` itself |

Compile after each group of changes. If a macro has no yasc form and you think
the compiler should have one, stop and ask the user. Do not invent a
workaround.

### 5. Export block: shape and order

- Use `module X;` + `export public { ... }` (the installed header). Use
  `export private { ... }` for what only libc uses (`itoa`, `__malloc_*`).
  `module public X;` is an error now.
- Order inside a block (see `module_export_layout.md`): re-exports, then types,
  then constants in commented groups (`/* lseek() */`), then variables, then
  functions in `/* --- topic --- */` sections.
- Write contracts from POSIX, not from what the body happens to do:
  - `?` where null is allowed.
  - NULL-terminated pointer arrays (`argv`, `envp`, `gr_mem`) get `*?`
    elements. POSIX's `char *const argv[]` is written
    `char *?@(c_api(char *const)) argv[]` (see `unistd/proc.yc execv`).
  - `out` / `?out` buffers carry their size: `out void buf[?n]`.
  - `borrows(static)` for static results; put `inout` before the type when the
    caller may write the result.
  - C types must match POSIX (`size_t` counts, not `int`). A const difference
    goes in `c_api(T)`.
- Don't write `view` or `const` where they are the default. They warn
  (`-Wredundant-view`, `-Wredundant-const`).

### 6. Comments

Remove:

- comments that repeat the code or the POSIX page (`/* returns -1 on error */`
  above `return -1;`);
- stale TODOs for things that are done, notes about the old C header or
  neatlibc layout, commented-out code;
- section banners left with nothing under them.

Keep or write:

- the copyright header;
- one module doc comment right after `module X;`. Model it on the existing
  ones: "`<X.h>` (POSIX.1-2024): <topic>. <what is not written yet>." A part
  also says: "A part of the `X` umbrella (X.yc), whose C header holds it."
- **one** line above a declaration only where behaviour here differs from
  POSIX or isn't obvious ("not atomic: lseek around read", "no setuid, so the
  same as getenv");
- comments that say why an `#include` stays, or why an `unsafe` is sound;
- group comments in the export block (step 5).

Comments above a module's first line of code that say "Copyright" are copied
into the generated C header, so keep them accurate.

### 7. Coverage against POSIX

1. **Do not fetch the POSIX pages.** Read the header's name list,
   `libs/libc/docs/posix/X.posix` (generated once by `generate.py` there). XSI
   and OB names count too. A line `# check: NAME` or a surprising result is a
   reason to look at the page named at the top of the list. Lines marked
   `# [C23]` are names C23 adds (from the `C23` table in `generate.py`); they
   count like the rest. Only a C-only header has no list: write one from the
   C23 section to a scratch file and pass it with `--posix`.
2. Run `audit.py libs/libc/include/X.h`.
3. **MISSING** names. **Never implement a missing function, however small it
   looks.** The user writes the implementations. For each one:
   1. Re-export it if another module already defines it
      (`import syscalls: close;`).
   2. Otherwise declare it with its full POSIX contract and make it an
      `@unimplemented` stub (step 8).

   Types, constants and macros are not functions: add them complete, with
   POSIX's values. Leave existing implementations as they are. Don't rewrite
   or "finish" them; if one is wrong, list it in the report.
4. **EXTRA** names:
   - If POSIX puts it in another header, move it there and fix its users'
     imports.
   - If it is an extension that programs in `apps/`, `source/` or `libs/` use
     (grep for it), keep it public and list it in the umbrella's "Beyond
     POSIX" comment.
   - If only libc uses it, move it to `export private`.
   - If nothing uses it, remove it. If it is public API that someone outside
     the tree could depend on, ask the user before removing it.

### 8. `@unimplemented` stubs

```c
export public {
  @unimplemented("posix_devctl is not written yet: use ioctl")
  int posix_devctl(int fildes, int dcmd, inout void *?dev_data_ptr,
                   size_t nbyte, ?out int *?dev_info_ptr);
}
...
int posix_devctl(int fildes, int dcmd, inout void *?dev_data_ptr,
                 size_t nbyte, ?out int *?dev_info_ptr) {
  unused(fildes, dcmd, dev_data_ptr, nbyte, dev_info_ptr);
  return ENOSYS;
}
```

- The reason string is a few words: what is missing and, where there is one,
  what to use instead.
- The body fails **the way POSIX says the function fails**:
  - `-1` with `errno = ENOSYS` for most calls (`fork`, `lockf`);
  - the error number as the result for the `pthread_*`, `posix_*` and `aio`
    families that return it (`return ENOSYS;`);
  - `nullptr` with `errno = ENOSYS` for pointer results.
- Never `return 0;` silently. Never write to an `out` parameter.
- `unused(...)` names every parameter.
- The contract is complete (`?`, `out`, sizes), as it would be for the real
  function.

### 9. Tests

The goal: `audit.py` shows `UNTESTED (0/…)` and `UNTESTED STUBS (0/…)`. The
only allowed exceptions are names that cannot run bare-metal on QEMU (`_exit`,
`exec*` past the argument checks). List each of those, with its reason, in the
test file's header comment.

- One suite per module: `libs/libc/tests/X_tests.yc`. `qemu_suite.sh` picks up
  every `*_tests.yc` by itself. Copy the shape of `unistd_tests.yc`,
  `termios_tests.yc` or `poll_tests.yc`: MIT header, a comment naming the POSIX
  pages it checks, then `#include "utest.h"`.
- The suite renames libc's symbols, so call libc as `sut_NAME`. Declare
  `sut_NAME` in the test with **the same yasc contract** as the export. Declare
  libc's data as `extern int sut_errno;`.
- **The suite builds with `-Wall -Werror`.** Declare a stub's `sut_NAME`
  **without** `@unimplemented`. Otherwise every call warns
  (`-Wunimplemented-call`) and the suite stops compiling.
- newlib's constants may differ from libc's. Compare libc's values with a
  comment: `ASSERT_EQ(38 /* libc's ENOSYS */, sut_errno);`. If the module's
  types or constants differ from newlib's, add the test to the `-I$libc/include`
  case list in `tests/qemu_suite.sh`.
- Syscalls: `#include "syscalls_stub.h"` and set
  `trigger_supervisor_call_fake.custom_fake` to a fake that checks what libc
  passes the kernel. Reset the fakes and `sut_errno` in every test with a
  `reset()` helper.
- For each real function, test:
  - the normal case;
  - each POSIX error path it implements, checking the result **and** errno;
  - edge values: 0, size 1, null where allowed, a buffer exactly full.
- For each stub, write one test that checks it fails as step 8 says (`-1` and
  ENOSYS, or ENOSYS as the result, or `nullptr`), leaves `out` parameters
  untouched, and makes no syscall:

```c
UTEST(devctl, posix_devctl_is_not_written) {
  reset();
  int info = 1234;
  ASSERT_EQ(38 /* libc's ENOSYS */, sut_posix_devctl(0, 1, nullptr, 0, &info));
  ASSERT_EQ(1234, info);
  ASSERT_EQ(0, calls);
}
```

- Any behaviour you changed in steps 5–8 gets a test that fails on the old
  code.

### 10. Layout

Run `libs/tinycc/armv8m-tcc -format -i FILES` on every file you touched (libc
has a `.tcc-format`; ColumnLimit is 80). **Never break a line by hand.** VSCode
formats on save and would undo it. If the formatter lays something out badly,
that is a tinycc bug (step 12).

### 11. Verify

From the repo root:

```bash
make -C libs/libc headers && make -C libs/libc headers-check   # gcc -Wall -Werror reads every header
make -C libs/libc                                              # libc.a / libc.so
make -C libs/libc/tests qemu-O1                                # while iterating
make -C libs/libc/tests qemu                                   # O0 O1 O2 Os: all must pass
python3 .opencode/skills/libc-module-cleanup/scripts/audit.py libs/libc/include/X.h
python3 .opencode/skills/libc-module-cleanup/scripts/deps.py libs/libc/X.yc libs/libc/X/*.yc   # only ok / RE-EXPORT
python3 scripts/safe_mode_ratchet.py                           # C users: counts may only go down
```

- If names moved or disappeared, compile their users (grep `apps/`, `source/`,
  `libs/`).
- After a compiler change, clear stale interfaces:
  `rm -rf libs/libc/tests/build/qemu/*/modules`.
- If other sessions' WIP breaks the full suite, run your suite from a scratch
  copy that has only your files. Say so in the report. Never "fix" their files.

### 12. When tinycc gets in the way

libc is being ported in order to shake out bugs in tinycc. Any of these is a
compiler bug until proven otherwise:

- a crash;
- a checker false positive, or an error that is missing;
- a wrong line in the generated header;
- a re-export that leaks names or drops them;
- a cycle that isn't real;
- `-format` changing tokens or laying out badly;
- a test that passes at one `-O` level and fails at another.

**Never work around it in libc.** That means no `unsafe`, no `c_begin`, no
`-Wno-…`, no lower `-O` for one file, no skipped test, and no code reshuffled
to dodge the bug.

**Don't fix the compiler either.** Never edit `libs/tinycc/source`,
`libs/tinycc/tests` or tinycc's docs, apart from the report below. A stronger
model fixes the bugs later, working from the reports. Your job is a report that
person can act on without asking you anything.

1. **Rule out your own mistake first.** Common ones:
   - a yasc word on the wrong declarator level (`T *?owned *p` owns the
     *inner* pointer);
   - a header and a definition whose contracts really differ;
   - yasc words inside the arguments of a regular-C macro;
   - a stale cross (`armv8m-tcc -v`) or stale `.ymi` files (clear
     `tests/build/qemu/*/modules`).

   Where the question is plain C, compare with
   `gcc -fsyntax-only -std=c23`.
2. **Reduce it** to a repro of 10–30 lines in a scratch directory. Avoid libc
   includes where you can; for a module bug, use two or three small `.yc`
   files. Keep the exact command line and the exact output.
3. **Check it is not already reported**:
   `grep -ril 'KEYWORD' libs/tinycc/docs/bugs/`. If it is, add your repro
   under that report's `## Reproducer` as a second case, with today's date.
4. **Write `libs/tinycc/docs/bugs/<slug>.md`.** The slug is short, lowercase
   and dashed, and names the area: `yasc-out-param-false-leak.md`,
   `module-reexport-drops-typedef.md`, `format-breaks-borrows-parens.md`,
   `o2-miscompile-<shape>.md`. Copy the shape of the existing reports:

   ````markdown
   # <one line: what goes wrong, in which construct>

   **Status:** open · **Severity:** <crash | miscompile | false positive | missing diagnostic | wrong C header | module | format> · **Found:** <YYYY-MM-DD> (libc cleanup of <module>) · **Reported by:** <model name>

   ## Summary

   What you did, what tcc did, and what it should have done (cite the
   cheatsheet / yasc_modules.md rule, or the C standard, that says so).

   ## Reproducer

   ```c
   <the reduced files, each with its name>
   ```

   ```
   $ libs/tinycc/armv8m-tcc <exact flags> repro.yc
   <exact output>
   ```

   Expected: <the output or behaviour it should have>.
   For a miscompile: the -O levels that pass and the ones that fail.

   ## Where it shows in libc

   `libs/libc/<file>:<line>`, and how that code is left for now.

   ## Root cause

   Only if you found it: the file/function in `libs/tinycc/source`. Otherwise
   write "not investigated". Never guess.
   ````

5. **Leave the libc code waiting, not worked around.** Write the code the way
   it should be written. If it cannot compile because of the bug, leave that
   function an `@unimplemented("blocked by tinycc docs/bugs/<slug>.md")` stub,
   or leave the test out with a comment naming the report. The final run must
   still pass at all levels. Name the report in the libc code with one comment
   line, so whoever fixes the bug can find the place.
6. If the question is what the dialect should *mean* (is this rule right?),
   not a plain defect, write the report anyway and also list it under the
   open questions for the user.

## Report

Tell the user:

- the files changed;
- the includes turned into imports, and the ones kept, with why;
- the final `deps.py` output (only `ok` / `RE-EXPORT` lines);
- the macros turned into yasc forms;
- the MISSING / EXTRA decisions, as a table (no function newly implemented);
- stubs added;
- the final `audit.py` output;
- the test count and the QEMU levels that passed;
- the tinycc bug reports written or extended (path of each, one line on what
  it is, and the libc places waiting on it);
- open questions.

Leave everything uncommitted.
