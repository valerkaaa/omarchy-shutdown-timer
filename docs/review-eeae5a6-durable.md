# Review of `eeae5a6` — the pending hold must be durable

Reviewer: HANCORE-linux, 2026-12-04. Follow-up to the two findings fixed in
3.0.9: the pending request and its firing hold were still only in memory.

## Medium — a pending cancel/pause is lost on restart, and a later command clears the hold

The 3.0.9 pending transition was correct while the daemon lived, but:

1. `drain_control` consumed the control file, so the only record of the request
   was the `pending_*` shell variables. A restart (update, crash, SIGKILL)
   started with no hold, read `ACTIVE`/`COUNTDOWN` from disk and fired the
   previous timer.
2. `process_command` cleared `pending_kind` at the top for any timer command
   **before** that command's state write was attempted. If the write failed, the
   old request was gone and the old deadline was free to fire.

## Fix

`pending.transition` (`$STATE_DIR`) is the durable record: kind, target state,
deadline, mode, start, snooze count and the history line, separated by the ASCII
unit separator (a tab is IFS whitespace, so `read` would collapse the empty
action field and shift the rest).

- `request_state` writes the file **before** attempting the state write.
- `apply_pending_request` removes the file only after `set_state` commits the
  replacement state.
- `load_pending` runs before the first tick: a restart restores the request and
  the final gate refuses to fire until it lands.
- No command clears the hold. Every state-changing command (`set`, `set-secs`,
  `set-abs`, `reset`, `resume`, `snooze`, `cancel`, `pause`) goes through
  `request_state`, which replaces the pending file with the new intent; the old
  deadline stays inhibited until the new state is committed.
- `disarm_now` (plugin removed or disabled) drops the file: a pending set must
  not re-arm a timer for a plugin that is gone.
- A corrupt pending file is logged and removed rather than blocking forever.

Movement history for `set`/`set-at`/`reset` is now also written only on commit,
not when the command is parsed.

## Proof

`tests/test_pending_request.sh` gained two scenarios:

```
# restart with the state still blocked
$ bash tests/test_pending_request.sh        # on eeae5a6
ok   restart with the state still blocked does not fire
FAIL pending cancel is not durable across restart
ok   the pending cancel is applied once the write works
FAIL the timer fired after the pending cancel landed
...
FAIL the pending set was not applied (status IDLE)
FAIL the later set did not land (status IDLE)
FAIL wrong deadline on disk (0s left)
FAIL the old timer fired after the later set landed
-- pending-request: 11 passed, 8 failed

$ bash tests/test_pending_request.sh        # on 3.0.10
ok   a cancel that cannot be persisted does not fire
ok   the state on disk is untouched (COUNTDOWN)
ok   the refusal is in the log
ok   restart with the state still blocked does not fire
ok   the pending cancel is restored from disk
ok   the pending cancel is applied once the write works
ok   still no fire after the pending cancel landed
ok   the retry is in the log
ok   restart does not fire the cancelled timer
ok   a pause that cannot be persisted does not fire
ok   the pause refusal is in the log
ok   the pending pause is applied once the write works
ok   the paused timer did not fire
ok   cancel after the pause works
ok   the old deadline does not fire while the later set is pending
ok   the later set lands as ACTIVE
ok   the new 30 s timer is the one on disk (30s left)
ok   no fire after the later set landed
-- pending-request: 18 passed, 0 failed
```

The restart scenario kills the daemon while `state.json.tmp` is a directory,
then removes the blocker and starts it again. On `eeae5a6` the hold is gone and
the old `COUNTDOWN` fires on the first writable tick; on 3.0.10 the pending file
is restored, then applied as `IDLE` without a fire.

The later-set scenario sends `cancel` and then `set-secs:30` while the write is
still blocked. On `eeae5a6` the new set clears the hold and the old deadline
fires; on 3.0.10 the pending set is the record, nothing fires at the old
deadline, and the 30 s timer is the one on disk after the unblock.

## Verification

```
bash tests/run_all.sh        # 23 test files, SUITE: ALL GREEN
bash tools/acceptance.sh     # 27/28: test_exact_fields lost the popup focus under load
                             # (passes standalone and inside run_all)
qmllint                      # 0 errors
omarchy plugin validate .    # clean
```
