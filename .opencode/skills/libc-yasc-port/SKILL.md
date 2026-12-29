---
name: libc-yasc-port
description: Port a yasos libc source file (libs/libc/*.c) and its header from regular C to yasc, tinycc's checked C dialect (ownership, nullability, in/inout/out parameters, checked casts, slices). Use when asked to "port X to yasc", "convert X.c to yasc", "make X.c yasc", or to add a libc file to YASC_SRCS, or when fixing yasc errors in a libc file that already says `#pragma yasc`.
---

# Porting a libc file from C to yasc

yasc is tinycc's own dialect of C. In it, every pointer says who frees it,
whether it can be null, and whether the callee may write through it. The
compiler checks all of that. A port turns what the C code assumes into
contracts the compiler checks. **It is not about adding words until the
errors stop.** The rule is: if the checker can guarantee an invariant, write
the code so that it does. Don't leave it to a comment, a runtime guard or an
`unsafe`.

Work in `libs/libc` (a git submodule). Do **not** commit unless the user asks.
The user combines branches in another session.

## 1. Read before writing anything

- `libs/tinycc/docs/yasc_cheatsheet.md`: the whole dialect on one page. Read
  it all. The pointer rules (what a plain `*` means on a parameter, a local,
  a member or a global) are the part people get wrong.
- `libs/tinycc/docs/yasc_casts.md` (casts), `yasc_c_api.md` (`c_api(T)`),
  `yasc_c_headers.md` (how the C headers are generated).
- Already-ported files to copy patterns from (`YASC_SRCS` in
  `libs/libc/Makefile` lists them all):

  | File | Shows |
  |---|---|
  | `libgen.c` | slices (`[]const char`, `p[0:len:0]`), `borrows(static, path)` results, `inout char *?path` |
  | `dirent.c`, `dbfile.c` | fd handles `int ?owned(close)`, `malloc` into `*?owned(free)`, `move()` / `borrow()`, `cast<int(size_t)>`, `cast<ptr(T *), align(4)>` |
  | `malloc.c` | a trust root: raw `mmap` memory at small boundary helpers, `#pragma tcc c_begin/c_end`, `unsafe(...)` used sparingly |
  | `localtime.c` | globals that borrow from a global owner: `static const unsigned char *?borrows(zfile) ztrans;` |
  | `grp.c`, `pwd.c` | an ordinary port of a mid-sized file |

## 2. Before you start

- **Never port a vendored file.** The ones listed in
  `libs/libc/.tcc-format-ignore` (TRE/musl: `regcomp.c`, `regexec.c`,
  `tre_mem.c`, `regerror.c`, `internal/tre.h`) keep their upstream form.
- Find the file's public header. If `include/yasc/X.h` exists, it is the
  **source**, and `include/X.h` is generated from it. Never hand-edit a file
  that starts with `/* Written by \`tcc -yasc-c-header\``.
- Make sure the cross is current: `libs/tinycc/bin/armv8m-tcc -v`. If tinycc
  changed since it was built, rebuild it with `./build_rootfs.sh -o rootfs.img`
  (first remove `libs/tinycc/.yasos-build/cross.stamp`). **Never** build the
  cross with a plain `make`.

## 3. The header first

The declarations in the header are the contract. The definitions in the `.c`
file must say exactly the same thing. Otherwise you get "'f' is declared again
with another yasc contract".

- If the header has no yasc source yet, create `include/yasc/X.h`. It starts
  with `#pragma yasc`. Wrap the license comment and anything that must stay
  regular C in `#pragma tcc c_begin` / `#pragma tcc c_end` (see
  `include/yasc/libgen.h`). Move the declarations over and write their
  contracts in yasc.
- Then run `make -C libs/libc headers` to regenerate `include/X.h`, and
  `make -C libs/libc headers-check` to check it. Commit both files together.
- What the generated C header says must keep C's meaning for gcc, clang and
  the kernel. `nonnull` / `returns_nonnull` are **not** derived from yasc:
  write them by hand where POSIX allows it. A C type that differs from the
  yasc one only in const goes in `c_api(T)`.
- Write the parameter contract from what POSIX says the function does, not
  from what the current body happens to do. Examples: `?` where POSIX allows
  null, `out` where the function writes the value before it reads it, `?out`
  where some returns leave it unwritten, and sized buffers (`out void buf[n]`,
  `const char s[?:0]`) so that every call gets checked.

## 4. Turn the file into yasc

1. Add `#pragma yasc` after the license, before the first `#include`. Add the
   file to `YASC_SRCS` in `libs/libc/Makefile`. That builds it without
   `-ccompat` and leaves it out of the host gcc build.
2. Go through the file in this order:
   - **Null:** `NULL`, `0` and `(T *)0` used as pointers become `nullptr`.
     `= {}` zeroes a struct.
   - **Casts:** every C cast `(T)x` becomes `cast<perm(T)>(x)`. Choose the
     permission that says what is allowed to change: `as` (lossless), `int`
     (the value must fit), `trunc` (keep the low bits), `ptr` + `align`
     (pointee type), `addr`, `enum`, `float`, `bits`. Use `unsafe_cast<qual…>`
     only where a const really has to go, as in `strchr`. Keep `(void)x`.
   - **Parameters:** a plain `T *p` is a read-only view; that is the default,
     so don't write `view` or `const` on what it points to (that gives
     `-Wredundant-view` / `-Wredundant-const`). Write `inout` if the function
     reads and writes `*p`, `out` / `?out` if it only writes it, `*?p` if null
     is allowed, `*owned` / `drop` if ownership is handed over, and `unused`
     on callback parameters the body ignores.
   - **Results:** `T *?owned(free)` for a new allocation,
     `borrows(static)` for static storage (put `inout` before the type if the
     caller may write it, as with `localtime`), and `borrows(param)` for a
     pointer into an argument.
   - **Locals:** every local needs a value on every path before it is read.
     Use an initializer or `= undefined` (for a buffer that a call fills in).
     A local that receives `malloc`, is freed, or is handed on as owned says
     `*?owned(free)`. Hand it on with `move(p)`, lend it with `borrow(p)`.
   - **Handles:** use `int ?owned(close) fd` for an fd you own and `int view fd`
     for a borrowed one. Get the number with `cast<as(int)>(fd)`. Test with
     `fd < 0`, not `if (fd)`.
   - **Members and globals:** a pointer is a non-null view by default. Write
     `*?` where it can be null, `*owned` where the struct owns it, and
     `borrows(owner)` where it points into another global or member.
   - **Unbounded writes:** `strcpy`, `strcat`, `sprintf` and `vsprintf` are
     `yasc_unsafe`. Replace them with `strlcpy(b, s, sizeof b)` /
     `snprintf(b, sizeof b, …)`.
   - **Cleanup:** use `defer` / `errdefer` instead of `goto out` ladders where
     that makes the code clearer.
   - **Index loops over a buffer and its length:** a slice (`[]const T s`,
     `p[0:n]`) checks every access, and the compiler removes the checks it
     can prove.
3. **Raw memory and syscalls** (`mmap`, `munmap`, the syscall trigger): put
   them in one small boundary helper, either in a `#pragma tcc c_begin` /
   `c_end` section or behind one `unsafe(...)` with a comment that says why it
   is sound. Use `malloc.c` as the model. Never wrap a whole function in
   `unsafe { }`. `-Wno-…` and `#pragma diagnostic` cannot lower lifetime
   errors anyway; only `unsafe` can.

## 5. Check after each step

Check one file (run from `libs/libc`, with the flags `make` uses):

```bash
../tinycc/bin/armv8m-tcc -fsyntax-only -Wall -Werror -Wno-nonnull-compare \
  -Ilibs -nostdlib -nostdinc -Iinclude -I../../source/sys/include \
  -I../tinycc/include -U_FORTIFY_SOURCE -D__YL_LIBC_SOURCE \
  -DYASLIBC_ARM_SVC_TRIGGER X.c
```

It must be clean. Warnings count, because `-Werror` is on. Then:

- **Tests:** `tests/X_tests.c` becomes a yasc, QEMU-only test as soon as `X.c`
  is in `YASC_SRCS`. It calls the functions under test as `sut_name`, declared
  with the same yasc contract. Run `make -C libs/libc/tests qemu-O1` while
  iterating and `make -C libs/libc/tests qemu` (O0, O1, O2, Os) at the end.
  Every level must pass. A regular-C test that calls a yasc file's functions
  goes in `HOST_SKIP` in `tests/Makefile`. Add tests for any behaviour you
  changed.
- **Includers:** run `make -C libs/libc headers-check`. If the header changed,
  find its users with
  `grep -rl '<X.h>' apps libs/libc source --include=*.c` and check that they
  still compile. The C side is checked by `scripts/safe_mode_ratchet.py`
  (counts may only go down; run it with `python3`).
- **Layout:** `libs/tinycc/bin/armv8m-tcc -format -i X.c include/yasc/X.h`
  (libc has a `.tcc-format`).

## 6. When the checker seems wrong

First reduce it to a 10-line repro in your scratch directory. It is often a
word on the wrong level. C reads a declarator from the name outwards, so
`struct mset *?owned(munmap) *n` owns the *inner* pointer, not `n`. If it
really is a false positive or a checker gap, **do not** work around it with
`unsafe` or a code contortion. Stop and show the user the repro and the exact
message. A checker fix goes in `libs/tinycc` (with a regression test), not in
libc.

## Pitfalls seen in earlier ports

- Inside the arguments of a regular-C function-like macro, yasc words lose
  their meaning. Don't put `move()` / `borrow()` / casts in `mmap(...)` when
  `mmap` is a macro. Use a temporary variable.
- A regular-C file (a test, a header without the pragma) cannot contain yasc
  words: `*view` there is a parse error.
- Host gcc drivers that `#include` a ported `.c` file (`tests/malloc_*`)
  cannot build it any more. Say so; don't hack around it.
- yasc's `restrict` is strict: two arguments pointing into one object is an
  error.
- A header and its definition must agree on `out` vs `?out`, `?`, `owned`,
  `borrows(...)`, word for word.

## When you report back

List: the files changed, every `unsafe` / `unsafe_cast` / `c_begin` section
with why it is sound, every **behaviour change** (for example a new `ENOMEM`
instead of a wrap, or `EINVAL` on null), the QEMU results per level, and any
checker gaps you found (with repros).
