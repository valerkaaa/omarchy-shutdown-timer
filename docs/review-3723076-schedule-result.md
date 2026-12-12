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
