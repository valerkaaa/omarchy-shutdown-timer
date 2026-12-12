# Review response — a removal result inferred from the file (3723076)

**Finding (5 Dec 2026, HANCORE-linux, comment 7435515959 in
`omacom/omarchy-plugin-marketplace#15116`):** Medium at `3723076`
(`control.sh:431–434,444–459`, `daemon.sh:599–610`). Schedule removal now
checks staging and replacement. The CLI still infers success from the row
disappearing after a fixed delay. A one-shot schedule can disappear because it
fired, leaving a shutdown countdown active while the CLI reports removal. Use a
request-specific daemon result for schedule changes and distinguish an
already-fired schedule.

**Confirmed.** The daemon owned the file but the CLI owned the verdict:

- `control.sh:449–458` pre-checked the row, submitted `schedule-remove:<id>`,
  slept `0.3`, and looked at `schedules.tsv` again. "The row is gone" was the
  whole answer.
- `daemon.sh:915–958` only wrote to `daemon.log`. It had no per-request channel,
  and `check_schedules` (`daemon.sh:605–613`) removes a `once` row as part of
  firing it, after `set_state "COUNTDOWN_SCHED"`. The same disappearance is
  therefore produced by a successful removal and by a fire that arms a power
  action.
- Nothing durable recorded that an occurrence had fired, so after a one-shot
  removed its own row the daemon could not tell "already fired" from "never
  existed".

**Reproduction on 3723076.** A scratch script in a worktree of the reviewed
commit, with an isolated `XDG_STATE_HOME` and `ACTION_OVERRIDE=echo`:
a due `once` row is appended, the daemon fires it, the row disappears. The
state and the CLI then disagree:

```
state_after_fire={"status":"COUNTDOWN_SCHED","action":"poweroff","timeLeft":30,...}
row_after_fire=[]
fired_file=absent
old_cli_rc=1
old_cli_out=ERROR: no schedule #7777
```

A countdown is running, yet the old CLI has no "already fired" answer. In the
other order — the pre-check sees the row, then the fire happens inside the
0.3 s window — the post-check sees the same row gone and prints
`Schedule #7777 removed`. That is the reported false success: the user is told
the schedule is gone while the machine is about to power off.

**Fix.**

- `control.sh` sends `schedule-remove:<id>:<reqid>` and waits up to 2 s
  (40 × 0.05 s) for `$STATE_DIR/results/<reqid>`. It prints only what the
  daemon says: `removed` (rc 0), `not-found`, `already-fired` (both name the
  running countdown and `cancel`), `error`, or a timeout error (rc 1, "may
  still be armed"). The result file is removed after it is read. The old
  `schedule-remove:<id>` form is still accepted and gets no result.
- `daemon.sh` has `request_result <reqid> <word>`: a private `mktemp` in
  `results/`, then `mv -fT`. Every return path of the removal branch answers
  exactly once — bad id, empty id, missing row, missing file, failed staging,
  failed replacement, success.
- `$STATE_DIR/fired.tsv` (`id<TAB>epoch<TAB>HH:MM`) is appended under its own
  `flock` before a `once` row is removed, and trimmed to the last 50 entries.
  A removal for an absent row checks it: known id → `already-fired`, otherwise
  `not-found`.

**Verification.**

```
$ bash tests/test_schedule_remove.sh
ok - a real removal removes the row and logs it
ok - a failed replacement keeps the schedule and is reported as a failure
ok - a planted symlink at schedules.tsv.tmp is not followed
ok - a missing id is not reported as removed
ok - no staging file is left behind
ok - the CLI reports the daemon's result for a normal removal
ok - an already-fired once schedule is refused, not reported as removed
ok - an unknown id is reported as not-found
ok - no result file is left behind after the CLI reads it
ok - a daemon that does not answer produces an error, not a success
test_schedule_remove: all passed
```

On 3723076 the same test stops at the fired record:

```
FAIL: firing a schedule left no fired.tsv record
```

## 3.0.16 — the same finding on `schedule add`, and result-file leaks

The finding says "schedule changes", not only `remove`. Two leftovers of the
same class remained at `48f0da0`.

### Medium — `schedule add` still inferred success from a fixed delay

`control.sh:431–435` slept 0.3 s after `submit` and printed
`Schedule added: #…` unconditionally. `daemon.sh:938–968`
(`schedule-add:*`) appended with `printf … >> "$SCHEDULES_FILE"`, ignored the
exit status and logged "schedule added" without proving anything reached disk.
A full or read-only state directory therefore produced a schedule the user
could see in the CLI and not in `schedules.tsv`. The `>>` also followed a
symlink planted at `schedules.tsv` and wrote into its target.

**Reproduction on 48f0da0.** A `mv` shim fails only when the destination is
`schedules.tsv`; the old add does not use `mv`, so it succeeds anyway:

```
FAIL: a blocked write returned success: Schedule added: #4466452 в 23:30 Пн Вт Ср — Выключить
```

**Fix.** `schedule-add:<id>:<time>:<days>:<action>:<reqid>`; the daemon stages
the existing file plus the new row in a private `mktemp` and commits with
`mv -fT`, answering `added` or `error` on every return path. A symlink or
non-regular file at `schedules.tsv` is refused before the write, so the link
target is untouched. The CLI accepts only `added`, exits non-zero on `error`,
and exits non-zero without printing success when no answer arrives. The old
no-reqid command still works and gets no result.

### Low — a late result file lived forever

If the daemon answered after the CLI's 2 s budget, the CLI had already exited
and its `rm -f` had nothing to remove: `results/<reqid>` stayed forever. Both
the daemon and the CLI now run
`find "$RESULTS_DIR" -maxdepth 1 -type f -mmin +2 -delete`. Age is the safe
test: a result being written now has a fresh mtime, while an orphan is minutes
old; two minutes is far outside the 2 s wait. The daemon also prunes in its
IDLE loop, so an orphan is removed even without a later schedule command.

**Verification.**

```
$ bash tests/test_schedule_result.sh
ok - a blocked write fails and does not print Schedule added
ok - a symlink at schedules.tsv is refused and its target is untouched
ok - a normal add is confirmed by the daemon and the row is on disk
ok - an orphaned result is cleaned up and no result is left behind
test_schedule_result: all passed
```

## 3.0.16 follow-up — armed scheduled countdowns and symlink refusal

A red-team pass on the 3.0.16 tree found three more cases of the same rule and
one hardening gap.

### B1 — a recurring schedule removed while its countdown ran

A non-`once` row stays after firing. `daemon.sh` removed that row and answered
`removed` while the live state was `COUNTDOWN_SCHED` / mode `schedule`, so the
CLI was silent about the arming. The daemon now checks the live state after a
successful removal and answers `removed-armed`; `control.sh` still prints
`Schedule #id removed` (rc 0) and adds a warning that the countdown is running
and `cancel` stops it. A user timer (mode not `schedule`) produces no warning.

### B2 — a failed fired record still deleted the once row

`record_fired … || log …` was followed by the `once` row removal. If the record
failed (read-only disk, `fired.tsv` a directory, lock held), the firing left no
trace and the next removal answered `not-found` with a countdown active. The
once row is now kept when the record fails; its existing `last` stamp already
prevents a second fire.

### B3 — `already-fired` without a live-state check

`fired.tsv` was only an id grep, so yesterday's firing produced "a countdown is
running" in `IDLE`. The daemon now distinguishes `already-fired-armed` (live
`ACTIVE` / `COUNTDOWN` / `COUNTDOWN_SCHED` with mode `schedule`) from
`already-fired` (otherwise, with the original time and action). Rows carry
`id<TAB>epoch<TAB>date<TAB>HH:MM<TAB>action`.

### H1 — symlinks at `results/` and `fired.tsv`

`results/` must be a real directory owned by the daemon user with mode `700`;
an existing mode is tightened with `chmod`, a symlink or foreign owner is
refused. `fired.tsv` is rewritten with `mktemp` + `mv -fT` under its lock and
refuses a symlink or non-regular file. A failed result-dir check means the CLI
gets no answer (non-zero, never success).

**Verification.**

```
$ bash tests/test_schedule_guard.sh
ok - a fired recurring schedule is removed with a countdown warning
ok - a user timer does not produce a schedule countdown warning
ok - a failed fired record keeps the once row and remove still sees it
ok - a fired record at IDLE says nothing is armed
ok - a symlink at results/ is refused
ok - a symlink at fired.tsv is refused and its target is untouched
test_schedule_guard: all passed
```
