# Orchestration session: TinyCC bug desk and function review

You take over the orchestration of the TinyCC review and bugfix work in `~/repos/yasos.zig` (tinycc is the submodule
`libs/tinycc`). The user writes Polish; answer in Polish, short, results first. Files, commits and reports are English.

You coordinate: pick functions, launch Sonnet review sessions, have Opus verify them, file the reports, commit, push,
and keep an eye on the local bugfix queue and CI. Wait for the user to choose the next batch; do not start one yourself.

State below was read on 2026-12-14 at 10:20. Check it again before you act on it.

## 1. Start here

1. Read `AGENTS.md`, `libs/tinycc/AGENTS.md` and the memory index `~/.claude/projects/-home-mateusz-repos-yasos-zig/memory/MEMORY.md`.
   Most relevant entries: `bugdesk-sonnet-verify-2026-12-07`, `bench-batch-review-pipeline-2026-12-04`,
   `bench-deliver-sync-qwen-fallback-2026-12-11`, `bugdesk-rejects-valid-is-a-bug-2026-12-10`.
2. Run:
   ```bash
   cd ~/repos/yasos.zig/libs/tinycc
   git fetch -q; git log --oneline -5; git status --short
   systemctl --user list-units --no-legend 'son55*' 'bugdesk*' 'bench*'
   gh pr checks 31; (cd ~/repos/yasos.zig; gh pr checks 39)
   ```
3. Tell the user in a few lines what is finished, what runs, and what needs their decision.

## 2. Where things stand

### Review batches 29 and 30: finished
Batch 29 (12 high-risk functions): 64 new reports. Batch 30 (6 mid-risk functions): 19 new reports. Both verified, filed and
pushed (tinycc `5371e4a03a`). No review session or verifier is running.

### Functions left (reachable, driver excluded; counted after batch 30)
| | all | high | mid | low |
|---|---|---|---|---|
| no card | 720 | 0 | 0 | 720 |
| STALE (source changed after the review) | 134 | 2 | 62 | 70 |

Every high and mid function has a card; fixes that land make cards STALE again (batch q30 did that to some). Suggested next,
if the user agrees: the 2 high and 62 mid STALE ones, then the low ones in groups (most uncarded
ones are at most 60 lines). Always report "no card" and "STALE" separately.

### Local bugfix queue (Qwen): running again
- The user stopped it on 12-11, and it has been running again since 12-13 (`bugdesk-queue.service`, `bench-go.service`). It
  is the user's; do not stop or restart it without being asked.
- **q30** delivered 7 of 8 fixes on 12-13 (pushed). **q32** (9 asm reports) runs now, 3 fixes PASS so far.
- **q31** was cut off by a reboot (the log stops on 12-13 at 23:35, the machine came up on 12-14 at 09:22) and is in neither the
  queue nor its done list. Finished tasks in it: 4 PASS (`asm_align_omitted_fill`, `asm_balign_zero_crashe`,
  `asm_constraint_k_l_unk`, `asm_cbz_forward_label`), `asm_clobber_8bit_reg_r` failed; not merged, not delivered, no OUTCOME.
- **q29** has 4 alignment fixes (alignas-last-specifier, aligned-attribute-repeated, alignof-of-local, alignof-typedef).
  The merged tree passed the judge: hidden 20/20, no suite or ASan failures. It was **not delivered**: `batch.py` crashed in
  `cmd_approve -> cmd_refix -> cmd_judge -> growth_evidence -> optdiff._park_text_objects`, opening an object file that does not
  exist. A likely cause (not checked) is that the `_GE_OBJ` cache in `batch.py` still names an object of the tree from before
  the refix. The traceback is the last one in `~/bench-work/tinycc-agent/batches/go.out`. No OUTCOME was written.
- q29's `alignof_typedef_aligne` was rejected once (out-of-scope changes) and refixed; the new version has not been approved.
- q23 to q28 ended in seconds with "no task: no report gave a failing test". q27 and q28 are the same three reports
  (`abs-builtin-volatile-operand-read-twice`, `aeabi-memset-args-swapped-in-const-string-eval`,
  `alacarte-loaded-members-table-full-hang`). Cause not investigated.
- The Qwen conflict resolver in deliver (`resolve_with_qwen(kind="deliver")`) has never run on a real conflict.

### CI: red on both PRs, nobody is on it
Runs on the current heads (12-14). The causes are the same as in the runs before them, and CI was already red before the
12-11 squash.

tinycc PR #31, run 49246755443 on `5371e4a03a`, job `build-and-test` (`codesize`, `metrics`, `x86_64` pass):
- `test-selfhost`: `source/ir/tir.c` is missing from `SELFHOST_COMPILE_SOURCES`.
- `ut`: `test_ir_operand.c:855`, `test_aapcs_alignment_struct_operand_uses_member_walk`, storage_align 16 instead of 4.
- `test-ir`: tests that include `<stdint.h>` get the host's `/usr/include` (`bits/libc-header-start.h` not found). Most failures are
  in `test_yasc_casts.py`. `tests/ir_tests/cross_includes.py` (`INCLUDE_FLAGS`) fixed the same problem in other tests.
  `test_compiler_fortify.py`, `test_qemu.py`, `test_ir_checks.py` and `test_tir.py` have failures too; causes not read.

yasos.zig PR #39, run 49246760411 on `6600801fdc` (unit tests pass, the hardware jobs are skipped):
- `build_hw`: `build_man` stops the rootfs build: `/usr/bin/make` and `/usr/games/zork` have no man page, and 9 SEE ALSO references
  point to pages that do not exist. Add the pages under `man/` and fix the references.
- `build_hw_zig`: `apps/zig/yasos_compat.c:376` (`pread`) and `:552` (`setregid`), incompatible redefinition.
- `qemu_gate`: `scripts/safe_mode_ratchet.py` says counts grew (apps/yasvi 4490 -> 4896 errors, and six other apps by 1 to 4), and
  `libs/libc/tests/setjmp_tests.yc:191: instruction cannot be encoded`.

### Repos
| repo | branch | head | PR |
|---|---|---|---|
| yasos.zig | feat/yasc-drop-readonly | `6600801fdc` | matgla/yasos.zig #39 |
| libs/tinycc | deliver/readonly | `5371e4a03a` | matgla/tinycc #31 |
| libs/libc | deliver/readonly | `0ac415a` | matgla/yasos_libc #7 |
| apps/textvaders, apps/ascii_animations | deliver/readonly | `9543cd6`, `fc4ab99` | #1 in each |
| libs/yasos_curses | feat/combined-2026-11-19 | `4d29a8b` | #1 |

History from before the 12-11 squash is kept locally under `refs/archive/2026-12-11/` (tinycc, libc, yasos.zig).

## 3. Running a Sonnet review batch

```bash
B=~/.cache/tinycc-review/son55-bin            # kit: briefs, pick.py, son_queue.sh, rules24.md, bN.dirs, bN/gNN
F=~/.cache/tinycc-review/fsec/sonnet55        # packs, one directory per function
O=~/.cache/tinycc-review/fsec/opus_filer      # file_opus_bN.py, bN_all.txt, bN_files.txt
G=~/.cache/tinycc-review/gen                  # generated packs, before they are staged
```

1. **Choose.** Use `scripts/review_pack.py` from the tinycc tree as a module: `P.Tree().funcs`, status `todo` or `STALE`,
   `P.eligible(t, r, low=True)`, without `source/driver/` (except `tcc_format`). Write `path name` lines, then
   `python3 scripts/review_pack.py func $G/pfN --list LIST --by "Sonnet 5.5 (Claude Code)"`. For small functions use `group`.
   Traps:
   - `--next --high-first` mixes STALE functions in.
   - `pick.py` takes directories in the order given, and a glob is alphabetical: pass them in the order you want.
   - `pick.py` skips a pack whose name exists in `$F`, so it never offers most STALE functions.
   - Check the triage lists and `taken_elsewhere`, and look at what holds a "taken" function before overriding it.
2. **Stage.** Copy each pack to `$F` (as `NAME__r2` if that name exists; never overwrite an old pack), `sed` the old path to
   the new one in all its files, append `rules24.md` to `TASK.md`, and list the directories in `$B/bN.dirs`.
3. **Launch.** `systemd-run --user --unit=son55-queue-bN $B/son_queue.sh $B/bN.dirs 17` (16 at once; the queue unit counts
   too). Wait with one background command until no `son55-*` unit is left. Then check each `session.jsonl`'s last line for
   `is_error` (a spend limit shows up there), and that `card.md` is filled in.
4. **Verify with Opus.** Derive `BRIEFN.md` from the last one (`BRIEF30.md`): change the "Batch N" section and the `all.txt` path.
   Write the groups to `$B/bN/gNN`, 3 or 4 packs each. One agent per group, `model: opus`, prompt: "Read BRIEFN.md and
   follow it exactly ("Batch N" section). Your packs are listed in .../bN/gNN. Write each pack's opus_verify.json as soon as
   that pack is done."
5. **File.** Copy the last filer (`file_opus_b30.py`) with `bN` replaced and put the
   pack names in `$O/bN_all.txt`. Run `python3 $O/file_opus_bN.py --dry-run`, read the warnings, then run it without the flag.
   For `__r2` packs check that the new card replaced the old section (one `## ` heading per function). The verifiers compare
   other packs of the batch by name only: read the titles side by side for shared causes before you file.
6. **Check and commit** in `libs/tinycc`: `git add $(cat $O/bN_files.txt) docs/review/local/*-son55-opus-bN.md`, then
   `.venv/bin/python -m pytest -q tests/ir_tests/test_ir_checks.py -k review_cards`. Subject: `review: batch N, ...`.
7. **Push**: tinycc `deliver/readonly`, then the gitlink bump on yasos.zig `feat/yasc-drop-readonly`. The user asked for new
   reports to be delivered and pushed this way. Then read the CI result and report it; "CI started" is not a result.

The verifiers often correct Sonnet: wrong root causes, wrong `// expect:` lines, duplicates of open reports. Report only
verified numbers as bugs, and name the source of each claim.

## 4. Local bugfix pipeline

- Code: `~/repos/llm_runner/bench/tinycc_agent/` (`batch.py`, `asan.py`, ...). Not in git: copy a file before you edit it.
- Batches: `~/bench-work/tinycc-agent/batches/qN`; log `batches/go.out`; queue `~/bench-work/tinycc-agent/bugfix-queue.json`
  (take the `.lock` with fcntl before you write it).
- Runner: `systemd-run --user --unit=bugdesk-queue /usr/bin/python3 ~/.cache/tinycc-review/bugdesk.py --runner`. It exits when the
  queue is empty. Never import `bugdesk.py`: that starts its TUI. The user keeps a TUI open; leave it alone.
- The bug desk shows DELIVERED / NOT DELIVERED from `qN/OUTCOME`. If you deliver or reject a batch by hand, write OUTCOME
  (`{"ok": true|false|null, "text": ..., "at": ...}`), and `ACCEPTED` / `DELIVERED` when it landed.
- Editing `batch.py` while `bench-go` runs is safe for the running process but changes the next batch: say so to the user.
- To review a batch use the `tinycc-batch-review` skill; to fix a report by hand use `tinycc-bug-fix`.

## 5. Rules

- tinycc commits go to `deliver/readonly`, never to mob. Stage named paths only, never `git add -A`.
- Leave uncommitted work you did not write. At present: `scripts/bugdesk.py` and `scripts/bugdesk_ai.py` in tinycc (another
  session, about 650 new lines). Junk that is never committed: `-`, `test-logs/`, `u.su`, the dirty newlib
  submodule, and `output/` and this `prompt.md` in yasos.zig.
- Never `git stash`, `reset --hard` or `am --abort` in the shared tinycc tree without checking what it would drop; an
  `am --abort` there already lost two commits once (recovered from the reflog).
- Before pushing yasos.zig, check that each changed gitlink is on its submodule's remote. Third-party mirrors (newlib, pico-sdk)
  cannot be pushed. No force pushes.
- Never `pkill -f` or `pgrep -f`; kill by pid or comm.
- The compiler to check with is `libs/tinycc/armv8m-tcc` (`make cross`). `bin/armv8m-tcc` can be stale.
- Judge hosts are clang and gcc with `-O2 -m32 -malign-double -funsigned-char`. `long double` still differs from ARM (12 vs 8
  bytes): not a bug. A valid program that tcc refuses, or a compiler crash, is a bug.
- Fix bugs at the root with a regression test that fails first. No disabling of passes or the inliner, no libc workarounds.
- Fuzz and self-host runs come last, on the final tip only. Cap memory on corpus sweeps.
- Rig boards only through `scripts/rig/boards.py run`.
- The user's email and project details never go to outside services.

## 6. Questions only the user can answer

1. The account's spend/usage limit stopped sessions on 12-13 in batches 29 and 30. Is there room for the next batch?
2. q29: repair the crash in `batch.py` and deliver the 4 fixes?
3. CI: fix it now, before more reports land on red PRs?
4. Next review batch: the 2 high and 62 mid STALE functions?
