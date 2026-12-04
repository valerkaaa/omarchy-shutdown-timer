# Review of `662da67` — two persistence findings

Reviewer: HANCORE-linux, 2026-12-04. Both findings are about the same rule:
a state change that did not reach the disk must not be treated as done.

## Medium 1 — a schedule armed without its last-fired stamp

`daemon.sh` → `check_schedules()`.

The old code rewrote `schedules.tsv` to mark today's occurrence and then armed
the countdown, but it never checked whether that rewrite succeeded:

```bash
awk ... "$SCHEDULES_FILE" > "$SCHEDULES_FILE.tmp" && mv -f ...
set_state "COUNTDOWN_SCHED" ...
```

On a read-only or full state dir `awk`/`mv` fail, the stamp stays unmarked, and
the countdown is armed anyway. After the countdown is consumed the state is
`IDLE`; the next IDLE tick sees the same occurrence (time matches, `last` is
still `-`) and arms it again — the same occurrence fires repeatedly.

Fix: the stamp is written and committed **before** arming. If either step
fails, the daemon logs and skips the occurrence; a later tick retries. If the
stamp is committed but `set_state COUNTDOWN_SCHED` fails, the stamp stands and
the occurrence is consumed: at-most-once beats a second firing.

Proof: `tests/test_schedule_persist.sh` writes a schedule for the current
minute and blocks the stamp path with a directory at `schedules.tsv.tmp`
(the state file, control file and log keep working).

```
$ bash tests/test_schedule_persist.sh          # on 662da67
FAIL: schedule armed without a saved stamp (status COUNTDOWN_SCHED)

$ bash tests/test_schedule_persist.sh          # on 3.0.9
ok - no countdown while the stamp cannot be written
ok - no fire while the stamp cannot be written
ok - the refusal is logged
ok - schedule arms once the stamp is saved
ok - stamp saved for today
ok - the occurrence fired exactly once
ok - no re-arm of the same occurrence
ok - still exactly one fire
test_schedule_persist: all passed
```

## Medium 2 — cancel/pause dismissed the overlay without persisting

`daemon.sh` → `process_command()` (`cancel`, `pause`, `snooze`).

The old branches called `set_state` and then unconditionally:

- appended `cancelled`/`snoozed` to the history,
- restored the screen fade and closed the overlay.

`set_state` returned non-zero on a failed write, but the result was ignored.
The disk still had `ACTIVE`/`COUNTDOWN` with the old target, so the user saw
the overlay go away and the machine still powered off at the old deadline.

Fix: a request is now a pending transition. `request_state` captures the exact
target state (for pause, the frozen remainder at request time; for snooze, the
new absolute deadline). `apply_pending_request` writes it; only after the write
is committed does it close the overlay, restore the fade and add the history
line. While `pending_kind` is non-empty:

- `final_gate()` refuses to fire (logged at most once a minute),
- the main loop retries the request every tick, including from IDLE/PAUSED,
- a new timer command clears the pending request, so the user's last intent
  wins (a pending cancel cannot cancel a timer that was just re-armed).

Proof: `tests/test_pending_request.sh` blocks `state.json.tmp` with a directory
and sends `cancel` / `pause` through the control file.

```
$ bash tests/test_pending_request.sh           # on 662da67
  ok   a cancel that cannot be persisted does not fire
  ok   the state on disk is untouched (COUNTDOWN)
  FAIL no refusal line for the cancel
  ok   the pending cancel is applied once the write works
  FAIL the timer fired after the pending cancel landed
  FAIL no retry line for the cancel
  FAIL restart fired the cancelled timer
  ...
  -- pending-request: 5 passed, 8 failed

$ bash tests/test_pending_request.sh           # on 3.0.9
  ok   a cancel that cannot be persisted does not fire
  ok   the state on disk is untouched (COUNTDOWN)
  ok   the refusal is in the log
  ok   the pending cancel is applied once the write works
  ok   still no fire after the pending cancel landed
  ok   the retry is in the log
  ok   restart does not fire the cancelled timer
  ok   a pause that cannot be persisted does not fire
  ok   the pause refusal is in the log
  ok   the pending pause is applied once the write works
  ok   the paused timer did not fire
  ok   cancel after the pause works
  -- pending-request: 12 passed, 0 failed
```

Both tests use an isolated `XDG_STATE_HOME`, a copy of the plugin, and
`ACTION_OVERRIDE=echo` (plus a state-dir override recorder), so no real power
action can run. The live widget's daemon and state are not touched.

## Verification on the final tree

```
bash tests/run_all.sh        # 23 test files, SUITE: ALL GREEN
bash tools/acceptance.sh     # 28 passed, 0 failed
qmllint                      # 0 errors
omarchy plugin validate .    # clean
```

`tools/acceptance.sh` now cancels the live timer before running the suite, so a
timer left by an earlier acceptance check cannot make the live tests flaky. The
harness gained `t_wait_log`: a state write commits before the log line that
describes it, so tests that grep the instant `state.json` says `IDLE` wait for
the line instead of racing it under load.
