# yasvi: size, memory and speed on the board model

Baseline measurements of the editor (`apps/yasvi`) as regular C, taken on
2026-12-01 at yasvi `b396909` with tinycc `97b1e79416` plus the shared tree's
uncommitted edits. They are the reference for the yasc port: the same scripts,
pointed at the ported sources, give the numbers to compare.

## How it was measured

Everything runs on a board-model image (`scripts/board_model.py image yasvi-c`):
an an524 kernel with the RP2350's memory map (432 KB process SRAM, 8 MB PSRAM)
under the `rp2350_timing` QEMU plugin. Times are therefore modeled Pico Plus 2
times at 532 MHz (within a few percent of the board, see
[board_model.md](board_model.md)), and each variant runs in place from romfs
(XIP flash) as `/usr/bin/vi` does on the board.

[`scripts/yasvi_bench.py`](../scripts/yasvi_bench.py) does all of it:

```bash
scripts/board_model.py image yasvi-c                       # once
scripts/yasvi_bench.py build yasvi-c "O0=apps/yasvi:-ccompat" "O1=apps/yasvi:-ccompat -O1" \
                                     "O2=apps/yasvi:-ccompat -O2" "Os=apps/yasvi:-ccompat -Os"
scripts/yasvi_bench.py sizes yasvi-c                       # YAFF section sizes
scripts/yasvi_bench.py stage yasvi-c                       # into romfs, kernel rebuilt
scripts/yasvi_bench.py run yasvi-c -j 12 -v O0 O1 O2 Os    # one boot per variant x workload
scripts/yasvi_bench.py report yasvi-c --md tables.md
scripts/yasvi_bench.py build yasvi-c "O2g=apps/yasvi:-ccompat -O2 -g"
scripts/yasvi_bench.py profile yasvi-c O2g open            # instructions per function
```

Use the `.qemu_smoke_venv` Python, and zig 0.17.1 for the kernel rebuild (the
script puts `~/.zvm/0.17.1` first on PATH).

Each session is one fresh boot. [`vibench`](../scripts/yasvi_bench/vibench.c)
starts `vi_LABEL /tmp/e.c`, with the workload's keys on stdin and the screen
output going to a file. The file is a copy of `apps/yasvi/editor.c` (4877
lines, 168 KB). vibench reports:

- `CLOCK_MONOTONIC` from vfork to waitpid, which is board time under the model;
- `/proc/mempeak`'s pool high-water mark during the session, above the pool's
  occupancy just before it;
- the session's `/proc/PID/maps`.

The plugin's per-PC profile is summed over vi's own `.text`/`.plt` (the code a
compiler or language change moves) and over libncurses. "vi code cycles" are
those instructions at the model's 2.203 CPI plus the XIP fetch and data stalls
the plugin charged to them.

**Repeatability:** two full runs gave identical instruction counts in vi's
code for every one of the 36 sessions. Session times differed by at most
1.05%.

The workloads (key scripts in `WORKLOADS`; each one opens the file and ends with
`:q`):

| workload | keys |
|---|---|
| open | `:q` only: load, filetype detection, highlighting, first screen |
| scroll | `j` x 1500 |
| jump | `G` `gg` x 50 |
| search | `/buffer`, then `n` x 200 |
| insert | `Go`, 60 typed lines of C (~1800 characters), Esc |
| complete | `Go`, then 40 x (`edi` Ctrl-N x 3, Esc, `a `) |
| substitute | `:%s/editor/EDITOR/g` |
| undo | `dd` x 200, `u` x 200 |
| write | `:w /tmp/out.c` |

## Sizes

These are the YAFF images (`/usr/bin/vi_LABEL`). Every variant takes the same
`.data` + `.bss` (8.2 KB per process) and the same shared `.rodata` (20 KB, in
flash).

| variant | file | .text | .plt | .rodata (shared, XIP) | .data | .bss |
|---|---:|---:|---:|---:|---:|---:|
| O0 | 195840 | 150552 | 3200 | 20352 | 4360 | 3800 |
| O1 | 151328 | 106032 | 3200 | 20352 | 4360 | 3800 |
| O2 | 156576 | 111280 | 3200 | 20352 | 4360 | 3800 |
| Os | 152592 | 107296 | 3200 | 20352 | 4360 | 3800 |

Against `arm-none-eabi-gcc` 14 under the same ABI (single PIC base in r9, hard
FP; `scripts/gcc_size_compare.py`'s flags), the table below sums `.text` +
`.rodata` over the 31 objects, unlinked:

| | -O0 | -O1 | -O2 | -Os |
|---|---:|---:|---:|---:|
| tcc | 157765 | 113240 | 118498 | 114496 |
| gcc | | | 112686 | 84739 |

tcc at -O2 is 1.05x gcc -O2. tcc's -Os is no smaller than its -O1 (1.35x gcc
-Os).

**The image used to ship -O0.** Until yasvi `6d8f042` its Makefile ignored
`ROOTFS_OPT_CFLAGS`, so `build_rootfs.sh` built it at -O0. Moving to -O2 saved
39 KB of flash and took 13-24% off every session below.

## Memory

| workload | peak pool use above idle, all variants |
|---|---:|
| open, scroll, jump, search, substitute, undo, write | 797 KB |
| insert | 805 KB |
| complete | 813 KB |

The optimisation level does not change it. Holding the 168 KB file costs about
4.7x its size. Every line is a 44-byte `BufferRow` plus two heap blocks of
`allocated_size` bytes each: the text, and `highlight_data`, one byte per
character. The rest is the process (16 KB stack from `-stack-size=16384`,
8.2 KB data/bss, libc and libncurses data).

What the pool still holds after vi exits (`used_after`) varied between 116 and
501 KB from boot to boot, so it is not reported. The kernel reaps on its own
schedule.

Peak stack could not be measured. `/proc/stackuse` (`source/kernel/process/stackuse_file.zig`,
`enabled = false`; turned on in the image for a try) counts zero bytes left at
the bottom of a stack. Stacks are not zeroed, so every program reads as using
all of it.

## Speed

**Session time, modeled board** (ms):

| workload | O0 | O1 | O2 | Os |
|---|---:|---:|---:|---:|
| open | 1262.6 | 1011.8 | 994.9 | 1106.1 |
| scroll | 7683.4 | 6648.9 | 6635.0 | 6814.4 |
| jump | 2119.3 | 1729.9 | 1713.2 | 1828.8 |
| search | 2120.9 | 1729.4 | 1712.2 | 1828.4 |
| insert | 11135.8 | 9277.5 | 9262.4 | 9348.3 |
| complete | 8019.2 | 6627.3 | 6593.2 | 6696.5 |
| substitute | 4308.4 | 3309.7 | 3284.1 | 3418.1 |
| undo | 3055.8 | 2563.6 | 2544.4 | 2665.2 |
| write | 1386.4 | 1136.9 | 1113.5 | 1224.3 |

**Instructions in vi's own code** (millions), whole session:

| workload | O0 | O1 | O2 | Os |
|---|---:|---:|---:|---:|
| open | 229.82 | 191.68 | 191.52 | 191.56 |
| scroll | 534.74 | 352.04 | 353.81 | 353.66 |
| jump | 280.65 | 213.06 | 213.05 | 213.08 |
| search | 282.54 | 216.95 | 216.97 | 216.99 |
| insert | 782.68 | 427.99 | 427.79 | 427.79 |
| complete | 1338.54 | 1043.42 | 1042.98 | 1034.96 |
| substitute | 535.62 | 337.05 | 336.83 | 336.86 |
| undo | 322.46 | 242.95 | 243.04 | 243.05 |
| write | 231.78 | 192.74 | 192.58 | 192.62 |

**The same, minus the open session**, which is each workload's own cost
(millions):

| workload | O0 | O1 | O2 | Os |
|---|---:|---:|---:|---:|
| scroll | 304.92 | 160.36 | 162.29 | 162.10 |
| jump | 50.83 | 21.38 | 21.53 | 21.52 |
| search | 52.72 | 25.27 | 25.45 | 25.43 |
| insert | 552.86 | 236.31 | 236.27 | 236.23 |
| complete | 1108.72 | 851.74 | 851.46 | 843.40 |
| substitute | 305.80 | 145.37 | 145.30 | 145.30 |
| undo | 92.64 | 51.27 | 51.52 | 51.49 |
| write | 1.96 | 1.06 | 1.06 | 1.06 |

**vi code cycles incl. XIP stalls** (millions of cycles at 2.203 CPI):

| workload | O0 | O1 | O2 | Os |
|---|---:|---:|---:|---:|
| open | 619.36 | 476.97 | 462.93 | 543.59 |
| scroll | 2435.41 | 1806.25 | 1796.40 | 1923.17 |
| jump | 942.42 | 719.77 | 705.70 | 789.76 |
| search | 895.26 | 668.33 | 654.59 | 738.43 |
| insert | 4683.26 | 3576.64 | 3557.66 | 3632.64 |
| complete | 3889.46 | 3113.82 | 3091.52 | 3176.73 |
| substitute | 2307.03 | 1745.55 | 1723.07 | 1827.94 |
| undo | 1193.58 | 898.86 | 883.45 | 971.12 |
| write | 632.75 | 489.47 | 473.02 | 553.65 |

**Instructions in libncurses** (yasos_curses, millions; the same for every
variant): open 0.83, scroll 568.53, jump 45.34, search 63.13, insert 262.55,
complete 71.11, substitute 3.80, undo 107.2, write 2.8.

-O1, -O2 and -Os execute the same instructions within 1%. -Os loses 6-17% in
cycles to more XIP fetch stalls.

## Where the time goes

`profile` output for the -O2 -g variant, as instructions per function of vi
(the `-g` image runs from `/mnt`, so its own instruction counts match `O2`'s):

| open, 191.5 M in vi | | scroll (1500 x `j`) | | complete | |
|---|---:|---|---:|---|---:|
| `__tcc_strlen` | 78.8 M | `__tcc_strlen` | 79.9 M | `__tcc_strncmp` | 472.7 M |
| `__tcc_strchr` | 36.2 M | `editor_draw_buffers` | 41.7 M | `completion_add_row` | 215.0 M |
| `c_highlight` | 30.1 M | `indent_leading` | 37.8 M | `__tcc_strlen` | 111.0 M |
| `is_token` | 20.8 M | `__tcc_strchr` | 36.2 M | `c_highlight` | 49.4 M |
| `__tcc_strncmp` | 11.7 M | `indent_detect` | 35.9 M | `__tcc_strchr` | 48.6 M |
| `word_end` | 5.6 M | `c_highlight` | 30.1 M | `completion_add` | 37.0 M |

For `insert`, the top entries are `__tcc_strlen` 90.8 M,
`buffer_get_current_line_number` 52.6 M, `buffer_get_row` 46.7 M,
`indent_leading` 44.9 M and `indent_detect` 42.7 M.

Across the whole boot, a scroll session executes 592 M instructions in romfs
libraries (libncurses 568.5 M of them), 363 M in vi and 97 M in the kernel.

What that says:

- **The libtcc1 string routines are most of the load.** In `open`,
  `__tcc_strlen` + `__tcc_strchr` + `__tcc_strncmp` are 127 of the 191 M
  instructions (66%). They are hand-written assembly, the same at every `-O`,
  which is why -O0 to -O2 saves only 17% there. The highlighter asks for
  string lengths and searches delimiter sets character by character.
- **Every keystroke rescans the file.** `indent_detect` / `indent_leading`
  (about 50 K instructions a key, for the status line's indent guess),
  `buffer_get_row` and `buffer_get_current_line_number` (walks of the row
  list) cost per key in proportion to the file, not to the edit.
- **Completion compares every candidate against every other.**
  `completion_add_row` + `strncmp` de-duplicate the candidate list
  quadratically.
- **Redraw is whole-screen.** yasos_curses spends about 380 K instructions per
  `j`: the whole screen is redrawn after every key, with no scroll region.

None of these change with the optimisation level. They are algorithms and data
layout, so they are also what a yasc port can and cannot reach. Length-carrying
slices (`[]T`) would remove the `strlen` calls outright. Nonnull views and
`in` parameters give the optimiser alias and null facts. The list walks and
the quadratic de-duplication need different code in either language.

## yasc port, stage 1: the same algorithms

Taken on 2026-12-02. Yasvi's branch `feat/yasc-port` (`d12b31e`, worktree
`.cache/yasvi-yasc`) is all 31 source files as yasc, against the C sources at
`b396909`. Both were built at -O2 by one cross and run on one image
(`yasvi-2`): tinycc `188cd69702` + `9c2d57c19b` + two fixes that exist only as
uncommitted changes (`method.c`: `bool (*f)()` members; `lifetime.c`: `?out`
arguments). These numbers are not comparable with the tables above, which are
from an older compiler.

**Same behaviour.** C and yasc write the same file and the same screen bytes in
20 key scripts on QEMU (the nine workloads plus mixed editing, buffers, shell
commands, the file tree, `:man`, `:set`, `.yasvirc`, tags, an unnamed buffer).
The port is not a pure annotation pass. It adds null guards where C assumed a
pointer, checks allocations C did not, and restructures ownership (rows,
buffers, widgets and the file tree move). yasvi's unit tests do not cover it:
they are built with gcc, which does not read yasc.

**Size** (bytes):

| | C | yasc | yasc, no cast checks | and no yasc facts |
|---|---:|---:|---:|---:|
| .text | 110416 | 112008 | 110632 | 110400 |
| file | 155712 | 157216 | 155840 | 155608 |

"No cast checks" is `-fno-sanitize=cast`: `cast<int(T)>` then truncates without
its run-time range check. "No yasc facts" adds `-fno-yasc-facts`, so the
optimiser does not use what the checked types say. `.data`, `.bss` and peak
memory are the same in all four (797 / 805 / 813 KB).

**Instructions in vi's own code** (millions):

| workload | C | yasc | yasc, no cast checks | and no yasc facts |
|---|---:|---:|---:|---:|
| open | 191.51 | 195.86 | 187.97 | 187.95 |
| scroll | 353.02 | 352.97 | 346.15 | 346.13 |
| jump | 212.99 | 216.99 | 209.20 | 209.19 |
| search | 216.91 | 220.73 | 212.97 | 212.95 |
| insert | 427.67 | 432.31 | 423.27 | 423.24 |
| complete | 1042.81 | 1051.00 | 1038.10 | 1038.07 |
| substitute | 336.94 | 342.60 | 331.49 | 331.46 |
| undo | 242.92 | 246.84 | 238.89 | 238.87 |
| write | 192.56 | 196.91 | 189.02 | 189.00 |

**Session time, modeled board** (ms):

| workload | C | yasc | yasc, no cast checks | and no yasc facts |
|---|---:|---:|---:|---:|
| open | 1035.7 | 1147.5 | 1102.9 | 1118.9 |
| scroll | 6689.3 | 6822.6 | 6784.2 | 6795.6 |
| jump | 1754.5 | 1867.5 | 1823.0 | 1838.9 |
| search | 1754.0 | 1868.6 | 1824.0 | 1841.8 |
| insert | 9296.6 | 9406.4 | 9339.2 | 9353.8 |
| complete | 6635.2 | 6801.8 | 6713.1 | 6730.0 |
| substitute | 3330.1 | 3474.8 | 3400.2 | 3418.0 |
| undo | 2600.4 | 2711.7 | 2656.2 | 2671.7 |
| write | 1170.2 | 1281.8 | 1234.5 | 1252.9 |

**Link order alone moves the time more than the language does.** The same
objects linked in reverse order execute the same instructions:

| ms | open | jump | substitute | insert |
|---|---:|---:|---:|---:|
| C | 1035.8 | 1754.7 | 3330.0 | 9296.1 |
| C, reversed | 1016.9 | 1736.3 | 3336.8 | 9312.2 |
| yasc, no cast checks | 1102.5 | 1822.7 | 3400.4 | 9338.8 |
| yasc, no cast checks, reversed | 1009.7 | 1732.0 | 3292.5 | 9251.2 |

The code runs from flash through a 16 KB cache, so where functions fall decides
the stalls. Two layouts per variant show the spread; they do not bound it. Read
the instruction counts as the compiler's and the language's effect, and session
times as the same within layout (up to 8% on `open`). The -Os "6-17% more
cycles" finding above was one layout too, and needs the same control before it
is believed.

**What stage 1 says:**

- **The optimiser gains nothing measurable from yasc's types here.** With and
  without `-fyasc-facts` the instruction counts differ by 0.01% and `.text` by
  232 bytes (larger with the facts).
- **Unchecked yasc executes 1.25% fewer instructions than C** over the nine
  sessions. With the facts ruled out this comes from the source: the port's
  restructured code. It was not traced further.
- **The run-time cast checks cost about 2.5% in instructions** and 1.4 KB of
  `.text`.
- libncurses executes slightly more in the yasc sessions (0.7% in `scroll`),
  with identical screen output. Not explained.
- The load is still what "Where the time goes" lists: strings without lengths,
  list walks, whole-screen redraws. Stage 2 (slices) is the one that can
  change that.

### Would whole-program inlining help?

An upper bound for what moving yasvi to yasc modules could give through
inlining: all 31 C files as one translation unit, at -O2, with the functions of
the headers left global ("one unit") or made `static` ("one unit, static", so
the compiler may drop an inlined function's own copy).

| | .text | open | scroll | insert | complete | substitute |
|---|---:|---:|---:|---:|---:|---:|
| C, separate files | 110416 | 191.5 | 353.0 | 427.7 | 1042.8 | 336.9 |
| C, one unit | 116280 | 191.5 | 353.1 | 427.6 | 1042.8 | 336.9 |
| C, one unit, static | 112952 | 191.4 | 353.1 | 427.6 | 1042.7 | 336.9 |

(Instructions in vi's own code, millions.) The instruction counts do not move.
`.text` grows 2-5%. Session times went down 0.3-3.8%, which is within the
layout spread measured above. The hot code was already inside one file
(`filetypes/c.c`) or in libtcc1's hand-written `strlen` / `strchr` / `strncmp`,
which no inliner reaches, and libncurses is a separate library.

tcc has no whole-program mode, and a module does not bring one: importers get
the bodies of `export inline` functions and prototypes of the rest
(tinycc `docs/yasc_modules.md`). The yasc version of this experiment did not
compile at -O1 and up (tinycc
`docs/bugs/yasc-null-fact-lost-after-inlined-null-check.md`).

## New baseline before stage 2

Taken on 2026-12-02 on image `yasvi-3`: the same C (`b396909`) and yasc
(`d12b31e`) sources, rebuilt at -O2 with tinycc `56d82ef237` (the x86_64 merge's
optimiser, slice fixes) and libc `f8fc08e`. Stage 2 is compared with this
table, not with the ones above. One layout per variant, so read session times
with the layout caveat above.

| | C | yasc | yasc, no cast checks |
|---|---:|---:|---:|
| .text | 109200 | 110440 | 109544 |
| file | 154496 | 155648 | 154752 |

Instructions in vi's own code (millions), and session time (ms):

| workload | C | yasc | yasc, no cast checks | C ms | yasc ms | no cast checks ms |
|---|---:|---:|---:|---:|---:|---:|
| open | 190.38 | 192.14 | 186.87 | 1017.2 | 1035.7 | 1013.5 |
| scroll | 350.12 | 349.49 | 345.30 | 6645.4 | 6812.6 | 6744.7 |
| jump | 211.74 | 213.29 | 208.13 | 1735.9 | 1762.2 | 1738.5 |
| search | 215.63 | 217.04 | 211.91 | 1736.0 | 1766.3 | 1740.4 |
| insert | 426.49 | 428.30 | 422.27 | 9251.4 | 9316.6 | 9225.8 |
| complete | 1012.09 | 1016.06 | 1007.49 | 6506.9 | 6525.9 | 6480.1 |
| substitute | 335.34 | 337.29 | 329.93 | 3318.1 | 3324.3 | 3294.1 |
| undo | 241.58 | 243.11 | 237.86 | 2569.8 | 2612.2 | 2568.4 |
| write | 191.44 | 193.19 | 187.93 | 1147.4 | 1165.4 | 1143.4 |

Summed over the nine sessions, against the `yasvi-2` compiler:

| | yasvi-2 | yasvi-3 |
|---|---:|---:|
| C, instructions | 3217.3 M | 3174.8 M (-1.3%) |
| yasc against C | +1.21% | +0.48% |
| yasc, no cast checks, against C | -1.25% | -1.17% |

The run-time cast checks now cost 1.7% in instructions (2.5% before). Peak
memory, `.data` and `.bss` are unchanged.

## Stage 2, part 1: word tables that know their lengths

Taken on 2026-12-02 on image `yasvi-5` (tinycc `f60f77dd96`), six variants built
by one compiler. The keyword, type and completion tables were arrays of
pointers; every lookup ran `strlen` and `strncmp` on each word. Now each word
carries its length:

- `cO2`: the shipped C (`b396909`)
- `cW`: the control, C with a `struct Word {ptr, len}` and the same lookups
  (`feat/c-word-lengths`)
- `yO2`, `yO2nc`: yasc 1:1 (`d12b31e`), the second with `-fno-sanitize=cast`
- `yS`, `ySnc`: yasc with `[:0]const char` words and `[]const Word` tables
  (`feat/yasc-slices`), the second with `-fno-sanitize=cast`

Twenty key scripts on QEMU: `cW`, `yS` and `ySnc` leave the same file and write
the same bytes to the screen as `cO2`.

Summed over the nine sessions, against `cO2` (3174.8 M instructions, 33875 ms):

| | cW | yO2 | yO2nc | yS | ySnc |
|---|---:|---:|---:|---:|---:|
| vi's own instructions | -22.92% | +0.48% | -1.17% | -22.96% | -22.96% |
| session time | -9.03% | +0.54% | +0.71% | -7.39% | -7.96% |

**The gain is the algorithm, not the language.** C with lengths and yasc with
slices run the same number of instructions (2447.3 M and 2445.8 M). What yasc
adds is that it says so in the type and checks the indexes, at no measurable
cost in instructions. The 1-2 points between their session times are within the
layout noise described above: one link order per variant.

The cost is `.data`, +2.5 KB of RAM for both: the tables hold addresses, and
a word is 8 bytes instead of 4.

| variant | file | .text | .plt | .rodata (shared, XIP) | .data | .bss |
|---|---:|---:|---:|---:|---:|---:|
| cO2 | 154496 | 109200 | 3200 | 20352 | 4360 | 3800 |
| cW | 158152 | 109776 | 3200 | 20904 | 6888 | 3800 |
| yO2 | 155648 | 110440 | 3136 | 20336 | 4360 | 3800 |
| yO2nc | 154752 | 109544 | 3136 | 20336 | 4360 | 3800 |
| yS | 159480 | 111720 | 3136 | 20336 | 6912 | 3800 |
| ySnc | 158728 | 110968 | 3136 | 20336 | 6912 | 3800 |

Instructions in vi's own code (millions):

| workload | cO2 | cW | yO2 | yO2nc | yS | ySnc |
|---|---:|---:|---:|---:|---:|---:|
| open | 190.38 | 117.56 | 192.14 | 186.87 | 117.65 | 117.62 |
| scroll | 350.12 | 277.30 | 349.49 | 345.30 | 275.01 | 276.05 |
| jump | 211.74 | 138.91 | 213.29 | 208.13 | 138.81 | 138.88 |
| search | 215.63 | 142.81 | 217.04 | 211.91 | 142.56 | 142.66 |
| insert | 426.49 | 342.97 | 428.30 | 422.27 | 342.88 | 342.85 |
| complete | 1012.09 | 910.51 | 1016.06 | 1007.49 | 912.14 | 910.83 |
| substitute | 335.34 | 231.84 | 337.29 | 329.93 | 231.41 | 231.47 |
| undo | 241.58 | 166.76 | 243.11 | 237.86 | 166.58 | 166.70 |
| write | 191.44 | 118.62 | 193.19 | 187.93 | 118.71 | 118.68 |

Session time, modeled board (ms):

| workload | cO2 | cW | yO2 | yO2nc | yS | ySnc |
|---|---:|---:|---:|---:|---:|---:|
| open | 1013.9 | 709.1 | 1035.6 | 1044.7 | 731.5 | 728.8 |
| scroll | 6668.4 | 6355.3 | 6674.9 | 6689.4 | 6625.3 | 6535.7 |
| jump | 1733.9 | 1428.8 | 1754.2 | 1763.3 | 1462.2 | 1457.7 |
| search | 1732.6 | 1427.7 | 1755.2 | 1764.4 | 1472.9 | 1461.8 |
| insert | 9221.1 | 8875.3 | 9256.2 | 9249.7 | 8911.7 | 8890.0 |
| complete | 6498.0 | 6065.3 | 6516.3 | 6512.1 | 6124.7 | 6082.4 |
| substitute | 3304.8 | 2862.3 | 3319.7 | 3329.3 | 2882.1 | 2875.5 |
| undo | 2557.9 | 2251.1 | 2579.1 | 2588.1 | 2298.2 | 2285.0 |
| write | 1144.1 | 839.3 | 1165.5 | 1174.5 | 861.3 | 861.7 |

Peak memory is the same for all six (797 to 813 KB above the idle pool).

Open in the compiler when this was measured: two `ssa:vrp` wrong-code reports
(`vrp-induction-bound-overflow`, `vrp-var-writes-use-this-trips-facts`), which
can drop a check that is needed. The key scripts show no effect on yasvi.
Both are fixed in tinycc `71e915d47e`, which compiles all four source trees to the
same code and data as `f60f77dd96` (31 files each), so the numbers stand.

## Stage 2, part 2: completion candidates and character sets

Taken on 2026-12-02 on image `yasvi-5` (tinycc `f60f77dd96`), ten variants in one
run. Each step is in the C control (`feat/c-word-lengths`) and in yasc
(`feat/yasc-slices`); `nc` is without cast checks.

- `cW`, `yS`, `ySnc`: part 1, the word tables
- `cW2`, `yS2`, `yS2nc`: + the candidates' lengths, so a word of another length
  is not compared; in yasc the words and the rows scanned are slices
- `cW3`, `yS3`, `yS3nc`: + character sets with their lengths, a loop in place of
  `strchr`. A NUL byte is in no set now (`strchr` finds it at the end of every one)

The twenty key scripts leave the same file and screen as `cO2` for each of the
six new variants (240 comparisons).

Summed over the nine sessions, against `cO2` (3174.8 M instructions, 33875 ms):

| | C | yasc | yasc, no cast checks |
|---|---:|---:|---:|
| part 1, instructions | -22.92% | -22.96% | -22.96% |
| + candidates | -35.37% | -35.19% | -35.16% |
| + character sets | -42.02% | -40.41% | -40.38% |
| part 1, session time | -9.03% | -8.58% | -8.69% |
| + candidates | -13.22% | -13.60% | -13.59% |
| + character sets | -15.78% | -14.53% | -15.31% |

The gain is again the algorithm. In the last step yasc is behind C by 2.8% in
instructions (1891.8 M against 1840.8 M), 41.7 M of the 51 M in `complete`. One
difference is that `is_any_of` was a call per character in yasc and inlined in C;
part 3 has that fixed, and what it was worth.

| variant | file | .text | .plt | .rodata (shared, XIP) | .data | .bss |
|---|---:|---:|---:|---:|---:|---:|
| cO2 | 154496 | 109200 | 3200 | 20352 | 4360 | 3800 |
| cW | 158152 | 109776 | 3200 | 20904 | 6888 | 3800 |
| yS | 159480 | 111720 | 3136 | 20336 | 6912 | 3800 |
| ySnc | 158728 | 110968 | 3136 | 20336 | 6912 | 3800 |
| cW2 | 158176 | 109800 | 3200 | 20904 | 6888 | 3800 |
| yS2 | 159560 | 111800 | 3136 | 20336 | 6912 | 3800 |
| yS2nc | 158792 | 111032 | 3136 | 20336 | 6912 | 3800 |
| cW3 | 158568 | 110232 | 3200 | 20960 | 6856 | 3800 |
| yS3 | 159936 | 112144 | 3136 | 20336 | 6944 | 3800 |
| yS3nc | 159168 | 111376 | 3136 | 20336 | 6944 | 3800 |

Instructions in vi's own code (millions):

| workload | cO2 | cW | yS | ySnc | cW2 | yS2 | yS2nc | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| open | 190.38 | 117.56 | 117.65 | 117.62 | 117.56 | 117.65 | 117.62 | 97.17 | 98.74 | 98.70 |
| scroll | 350.12 | 277.30 | 275.01 | 276.05 | 277.30 | 275.01 | 276.05 | 256.91 | 256.09 | 257.13 |
| jump | 211.74 | 138.91 | 138.81 | 138.88 | 138.91 | 138.81 | 138.88 | 118.53 | 119.89 | 119.96 |
| search | 215.63 | 142.81 | 142.56 | 142.66 | 142.81 | 142.56 | 142.66 | 122.43 | 123.64 | 123.74 |
| insert | 426.49 | 342.97 | 342.88 | 342.85 | 342.97 | 342.88 | 342.85 | 321.05 | 322.55 | 322.52 |
| complete | 1012.09 | 910.51 | 912.14 | 910.83 | 515.13 | 523.98 | 523.57 | 475.84 | 517.51 | 517.10 |
| substitute | 335.34 | 231.84 | 231.41 | 231.47 | 231.84 | 231.41 | 231.47 | 204.64 | 206.29 | 206.35 |
| undo | 241.58 | 166.76 | 166.58 | 166.70 | 166.76 | 166.58 | 166.70 | 146.02 | 147.34 | 147.46 |
| write | 191.44 | 118.62 | 118.71 | 118.68 | 118.62 | 118.71 | 118.68 | 98.23 | 99.79 | 99.76 |

Session time, modeled board (ms):

| workload | cO2 | cW | yS | ySnc | cW2 | yS2 | yS2nc | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| open | 1013.7 | 709.3 | 723.1 | 721.9 | 742.2 | 720.2 | 697.5 | 652.8 | 650.4 | 646.7 |
| scroll | 6669.4 | 6355.6 | 6367.0 | 6365.6 | 6378.8 | 6353.3 | 6484.3 | 6294.5 | 6293.0 | 6315.0 |
| jump | 1733.4 | 1429.1 | 1441.3 | 1440.4 | 1461.1 | 1437.8 | 1424.8 | 1372.0 | 1368.7 | 1367.3 |
| search | 1732.8 | 1427.8 | 1442.2 | 1441.8 | 1460.2 | 1439.2 | 1431.0 | 1370.7 | 1368.5 | 1367.0 |
| insert | 9220.8 | 8875.4 | 8888.0 | 8899.5 | 8874.3 | 8887.7 | 8866.6 | 8806.1 | 9029.3 | 8808.2 |
| complete | 6497.7 | 6065.4 | 6103.5 | 6071.2 | 4439.5 | 4457.9 | 4438.9 | 4280.0 | 4474.7 | 4439.2 |
| substitute | 3304.8 | 2862.4 | 2886.6 | 2873.2 | 2891.8 | 2870.1 | 2846.2 | 2782.4 | 2776.4 | 2770.9 |
| undo | 2558.0 | 2251.0 | 2261.4 | 2261.8 | 2276.4 | 2251.4 | 2252.9 | 2187.6 | 2210.5 | 2186.8 |
| write | 1144.3 | 839.2 | 854.2 | 854.6 | 871.9 | 849.9 | 827.5 | 782.8 | 781.0 | 786.0 |

Peak memory is unchanged (797 to 813 KB above the idle pool).

## Stage 2, part 3: `is_any_of` inlined in yasc

Taken on 2026-12-02 on image `yasvi-6`, tinycc `6d2b0bb6f5`: a local of a module's
typedef (`size_t`) no longer keeps a saved body from being inlined. The sources are
those of part 2. The instruction counts of `cO2` and `cW3` are those of part 2, and
the twenty key scripts leave the same file and screen as `cO2` (120 comparisons).

Summed over the nine sessions, against this image's `cO2` (3174.8 M instructions,
34965 ms):

| | C (`cW3`) | yasc (`yS3`) | yasc, no cast checks (`yS3nc`) |
|---|---:|---:|---:|
| instructions, part 2 | -42.02% (1840.8 M) | -40.41% (1891.8 M) | -40.38% |
| instructions, now | -42.02% (1840.8 M) | -40.15% (1900.0 M) | -40.13% |
| session time, now | -18.93% | -16.80% | -17.67% |

`cO2`, whose code did not change, took 3.2% longer here than on `yasvi-5`: that is
the layout noise of session times, so the instructions are what to compare.

The inlining did not close the gap; the sum is 0.4% worse. Per session it goes two
ways:

- `complete`: 517.5 M to 502.0 M, C 475.8 M. The calls are gone.
- `open`, and with it every session but `complete`: 98.7 M to 101.6 M, C 97.2 M. In
  a profile (`-g`, `open`) `c_highlight` and `is_any_of` took 42.8 M together as
  a function and a call, and `c_highlight` takes 45.6 M with the loops inlined. C has the
  same cost (45.9 M): the call was the better choice there, for both languages.

So part 2's 41.7 M in `complete` was not mainly the call, as first written here.
What is left there (26 M) is in `completion_add_row` (191.0 M against 175.8 M),
`completion_add` (35.6 against 29.6) and `is_token` (40.0 against 36.1); in `open`
it is `is_token` (29.1 against 26.3). Not the checks: with
`-fno-sanitize=bounds -fno-sanitize=cast` these functions take the same to within
0.4 M. It is the code for the slices themselves; why it is longer than C's
pointer and length is not looked into yet.

| variant | file | .text | .plt | .rodata (shared, XIP) | .data | .bss |
|---|---:|---:|---:|---:|---:|---:|
| cO2 | 154496 | 109200 | 3200 | 20352 | 4360 | 3800 |
| cW3 | 158568 | 110232 | 3200 | 20960 | 6856 | 3800 |
| yS3 | 160136 | 112344 | 3136 | 20336 | 6944 | 3800 |
| yS3nc | 159368 | 111576 | 3136 | 20336 | 6944 | 3800 |

Instructions in vi's own code (millions):

| workload | cO2 | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|
| open | 190.38 | 97.17 | 101.55 | 101.51 |
| scroll | 350.12 | 256.91 | 258.90 | 259.94 |
| jump | 211.74 | 118.53 | 122.70 | 122.77 |
| search | 215.63 | 122.43 | 126.45 | 126.52 |
| insert | 426.49 | 321.05 | 325.55 | 325.52 |
| complete | 1012.09 | 475.84 | 502.01 | 501.61 |
| substitute | 335.34 | 204.64 | 210.03 | 209.95 |
| undo | 241.58 | 146.02 | 150.20 | 150.32 |
| write | 191.44 | 98.23 | 102.60 | 102.57 |

Session time, modeled board (ms):

| workload | cO2 | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|
| open | 1128.6 | 627.3 | 701.0 | 667.2 |
| scroll | 6759.4 | 6333.3 | 6365.7 | 6337.7 |
| jump | 1847.2 | 1351.3 | 1420.1 | 1388.0 |
| search | 1845.6 | 1353.3 | 1420.8 | 1389.8 |
| insert | 9372.1 | 8761.9 | 8863.3 | 8806.0 |
| complete | 6628.3 | 4251.1 | 4415.9 | 4398.8 |
| substitute | 3448.7 | 2745.2 | 2834.1 | 2799.1 |
| undo | 2677.6 | 2165.7 | 2239.8 | 2202.6 |
| write | 1257.9 | 757.1 | 830.7 | 796.7 |

Peak memory is unchanged (797 to 813 KB above the idle pool).

## Where tcc's code is behind gcc's

Taken on 2026-12-02. gcc 15.2 `-O2 -mfdpic -fPIE`, Cortex-M33, hard FP,
`-fno-short-enums` (an ABI flag: enums are `int` on YasOS), its output left as it is.
It is compared as objects only and is not run: YasOS' function pointers are bare
addresses, FDPIC's are descriptors. FDPIC is the right mode to compare with, since it
restores r9 after calls, as tcc does. `-msingle-pic-base`, used for the gcc sizes
further up, takes r9 as preserved, so those sizes flatter gcc.

`.text` of the 31 objects: shipped C: tcc 96428, gcc 100692; with the lengths and
sets (`cW3`): tcc 97464, gcc 101060; yasc (`yS3`) 99574. The libtcc1 and libc
functions called are in none of them. gcc inlines more (418 functions left
against 472), so tcc is not behind in size but in the loops.

Instructions per turn, counted in the disassembly (C, `cW3`):

| loop | gcc | tcc | yasc |
|---|---:|---:|---:|
| `is_any_of`, another character (in `completion_add_row`) | 5 | 9 | 9 |
| `is_token`, a word of another length (gcc: in `is_cast_permission_at`) | 6 | 9 | 10 |
| `word_end`, a lower case letter | 8 | 23 | 23 |
| `completion_add_row`, a lower case letter of a word | 9 | 14 | 14 |

What makes the difference:

1. **A range test is two compares.** `c >= 'a' && c <= 'z'` is `cmp; blt; cmp; ble`
   in tcc, `sub; cmp; bls` in gcc, which also folds the two letter ranges into one
   (`bic #32`).
2. **`uxtb` of a byte `ldrb` has just loaded**, again before every compare.
3. **The result of an inlined predicate is built and tested again**: `movs #1; b;
   cbz`, where gcc jumps straight to the target (jump threading).
4. **Loops with the test at the top and a `b` at the end**, no pointer in place of
   `base + i * 8` (`is_token`: `lsls; add; ldr`), where gcc has one `ldr [r4, #4]`.
5. **Loads repeated in a loop without a store**: `word_end` reloads `ctx->line` and
   `ctx->len` at every turn, and loads the same byte twice (`ldrb r3,[r2]; ldrb r4,[r2]`).
   gcc passes the two fields by value (`.isra`).
6. **Copies of slice members (yasc only)**: `mov` of the pointer or length in the loop
   in `is_token` and `completion_add_row`, and an `ldrd` of both members where only the length is
   used. This is most of what yasc loses to C.

Executed on QEMU in vi's own code without the libtcc1 helpers (`-g` builds), millions:

| | C `open` | yasc `open` | C `complete` | yasc `complete` |
|---|---:|---:|---:|---:|
| all | 84.4 | 88.7 | 386.4 | 412.6 |
| `uxtb` of an `ldrb` result | 3.0 | 3.0 | 30.0 | 30.0 |
| `mov reg, reg` | 1.8 | 10.8 | 8.5 | 28.8 |
| load from the stack | 6.9 | 5.8 | 18.4 | 20.2 |
| `b` backwards | 6.0 | 5.6 | 14.4 | 13.8 |
| `nop` | 0.3 | 0.3 | 5.6 | 5.5 |

Each is described in tinycc, `docs/plans/perf/perf-*.md`, with a small example; the loads (5) are fixed since
(2026-12-24), so their file is gone.

Not all of it is waste (gcc has stack loads and moves too). In `complete` yasc runs
20.3 M more `mov` than C, and 26.2 M more instructions in all.

## libncurses and libtcc1 at -O2

Taken on 2026-12-02 on image `yasvi-7`. Until then libncurses and libtcc1 (the
`__tcc_str*` and `__tcc_mem*` helpers linked into every program) were built at -O0, as
were the apps `ascii_animations` and `textvaders`: their Makefiles ignored
`ROOTFS_OPT_CFLAGS`, and tinycc's `lib/Makefile` passed no -O. Every number above this
section was taken with them at -O0. The build log has no C source compiled without -O2 now.

The sources and variants are those of part 3. The twenty key scripts leave the same files
and screens as on `yasvi-6` (160 files). Summed over the nine sessions:

| | `cO2` | `cW3` (C) | `yS3` (yasc) | `yS3nc` |
|---|---:|---:|---:|---:|
| vi's own code, M instructions, before | 3174.8 | 1840.8 | 1900.0 | 1900.7 |
| now | 2560.3 | 1708.7 | 1767.9 | 1768.6 |
| libncurses, M instructions, before | 1125.2 | 1125.2 | 1130.7 | 1130.7 |
| now | 637.0 | 637.0 | 640.4 | 640.4 |
| session time, ms, before | 34965 | 28346 | 29091 | 28786 |
| now | 30142 | 25485 | 25795 | 25515 |

The shipped C (`cO2`) gains most in vi's own code (-19.4%): it calls the helpers most. Against
the new `cO2` the stage 2 steps are worth less than measured above: -33.3% in instructions for `cW3`
and -30.9% for `yS3`, where they were -42.0% and -40.2%.

Instructions in vi's own code (millions):

| workload | cO2 | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|
| open | 161.14 | 89.21 | 93.59 | 93.55 |
| scroll | 320.80 | 248.88 | 250.86 | 251.90 |
| jump | 182.48 | 110.55 | 114.72 | 114.79 |
| search | 185.57 | 113.64 | 117.67 | 117.74 |
| insert | 394.20 | 311.58 | 316.09 | 316.06 |
| complete | 649.87 | 416.99 | 443.17 | 442.76 |
| substitute | 292.35 | 189.87 | 195.26 | 195.18 |
| undo | 211.69 | 137.77 | 141.95 | 142.07 |
| write | 162.17 | 90.25 | 94.62 | 94.58 |

Session time, modeled board (ms):

| workload | cO2 | cW3 | yS3 | yS3nc |
|---|---:|---:|---:|---:|
| open | 1001.9 | 589.7 | 600.8 | 587.9 |
| scroll | 5502.4 | 5108.2 | 5122.1 | 5093.8 |
| jump | 1634.8 | 1223.7 | 1235.2 | 1220.7 |
| search | 1591.5 | 1180.5 | 1193.0 | 1179.5 |
| insert | 8707.7 | 8214.7 | 8327.9 | 8197.4 |
| complete | 4981.6 | 3858.0 | 3969.6 | 3944.5 |
| substitute | 3263.5 | 2681.5 | 2685.1 | 2670.6 |
| undo | 2343.2 | 1925.6 | 1947.2 | 1919.6 |
| write | 1115.3 | 703.3 | 714.4 | 701.1 |
