# Review response — the fire is bound to the timer it was decided for (8e2f219)

**Finding (12 Dec 2026, comment 7650113886):** Medium — `daemon.sh:475–494`
(now 486–496), `1248–1282` (now 1252–1287), `1498–1512`, `1557–1570`. "The final
gate rereads timer state but can still dispatch the action captured before
draining commands. A replacement that already reached its deadline, or was given
a fresh countdown window after a delayed write, can be consumed with the previous
timer's action. Bind dispatch to the same timer identity and action throughout
the final check. If draining changes either, restart evaluation and honor the
replacement deadline for every armed state."

**Confirmed**, and the reachable path is narrower than "any replacement" but
exactly the one the comment names.

## What was broken

`final_gate()` (`daemon.sh:1252–1287` on 8e2f219) ran `drain_control; read_state`
and then checked only:

```bash
if [[ "$status" == "ACTIVE" ]] && (( target_time > EPOCHSECONDS )); then
  log "timer changed during the final checks — re-evaluating"; return 1
fi
```

Two holes:

1. **Nothing compared the action or the timer identity.** `$local_action` and
   `$target_time` were captured before the guards; after the drain only an
   `ACTIVE` future deadline stopped the dispatch.
2. **`COUNTDOWN` / `COUNTDOWN_SCHED` did not participate at all.** That is the
   status a drained replacement is rewritten into when its own deadline has
   already passed: `apply_pending_request()` (`daemon.sh:486–496`) commits the
   journaled state, sees `pending_status == ACTIVE && pending_target <=
   EPOCHSECONDS`, and rewrites it as `COUNTDOWN` with a fresh
   `now + overlay_seconds` window (`daemon.sh:507–517`, was `486–496` on
   8e2f219). The gate then saw a
   `COUNTDOWN` with a deadline in the future, matched neither `IDLE` nor
   `PAUSED` nor `ACTIVE`, and returned 0 — dispatching the action captured for
   the *previous* timer and consuming the window the user's replacement had just
   been given.

`consume_one_shot()` (`daemon.sh:414–425` on 8e2f219) had the same gap one step
later: it wrote `IDLE` without asking whether the timer on disk was still the one
the gate approved.

## Reproduction

`tests/test_final_gate_identity.sh` (new). The daemon runs on an isolated
`XDG_STATE_HOME` from `tests/harness.sh`, the action goes to a recorder through
`action-override`, and a `pgrep` shim holds the daemon **only** while
`state.json` reports `COUNTDOWN` (i.e. already inside the final checks) **and**
a hold file exists. The hold is released explicitly by the test, so no step
depends on a sleep landing in the right second.

1. `set-secs:6:poweroff` → `ACTIVE` → `COUNTDOWN`, deadline *t₀+6*.
2. `state.json.tmp` is turned into a directory (the technique from
   `tests/test_persist_failure.sh` / `test_pending_request.sh`), so every state
   write fails while the journal, log and queue keep working.
3. `set-secs:10:reboot` → `process_command_impl` → `request_state` writes
   `pending.transition` (target *t₀+11*), `apply_pending_request` cannot commit,
   the daemon logs `user request 'set' could not be persisted — the timer is
   inhibited until it can`. This is the "delayed write".
4. *t₀+6*: the deadline arrives, the process guard calls the shim, and the
   daemon is now inside the final checks with the hold open.
5. The test waits until the journaled target is 62 s in the past (so the
   derived command computed from that view is itself overdue), then queues
   `snooze:1`, removes the blocking directory and releases the hold.
6. The drain inside `final_gate()` processes `snooze:1`. `load_view` builds it
   from the pending journal (`ACTIVE`, action `reboot`, target *t₀+11*), so its
   own target (*t₀+11 + 60*) is already in the past → `apply_pending_request`
   rewrites it as `COUNTDOWN reboot` with a fresh 5 s window.

On 8e2f219 (`daemon.log` of the run against `git show HEAD:daemon.sh`,
sha256 `4e9f8f62…`):

```
14:18:08 pending snooze arrived overdue — 5s window
14:18:08 firing poweroff (from COUNTDOWN)
14:18:08 action poweroff executed via override: …/record-fire
```

The fresh window lasted 0 s and the action was the one from before the drain.
The test fails on that line; 4 of 7 checks pass before it.

With the fix (`daemon.log` of the same run):

```
14:15:23 pending snooze arrived overdue — 5s window
14:15:23 timer changed during the final checks (COUNTDOWN/poweroff/1797074056 -> COUNTDOWN/reboot/1797074128) — re-evaluating
14:15:28 firing reboot (from COUNTDOWN)
```

The replacement's window runs to its end and the replacement's action fires
exactly once.

## The fix

- `final_gate() # local_action state_action state_target state_status`
  (`daemon.sh:1281–1325`). After `drain_control; read_state` the previous checks
  stay (removed / disabled / pending / `IDLE` / `PAUSED`), then the snapshot is
  compared:

  ```bash
  if [[ "$status" != "$snap_status" || "$action" != "$snap_action" \
        || "$target_time" != "$snap_target" ]]; then
    log "timer changed during the final checks ($snap_status/$snap_action/$snap_target -> $status/$action/$target_time) — re-evaluating"
    return 1
  fi
  if (( target_time > EPOCHSECONDS )); then
    log "timer is still $((target_time - EPOCHSECONDS))s ahead — re-evaluating"; return 1
  fi
  ```

  The second test is the general fuse (was `ACTIVE`-only): a deadline that is
  still ahead is never consumed, whatever the status. `return 1` makes the
  caller `continue`, so the next tick re-evaluates with the new action and the
  new deadline — the same path a freshly armed timer already took.
- Both firing branches take the snapshot **before** the guards, where the
  decision to act is made: `gate_status="$status"; gate_action="$action";
  gate_target="$target_time"` at `daemon.sh:1517` (`ACTIVE`) and `:1598`
  (`COUNTDOWN`/`COUNTDOWN_SCHED`), passed as
  `final_gate "$local_action" "$gate_action" "$gate_target" "$gate_status"`
  (`:1549`, `:1614`).
- `state_identity()` (`daemon.sh:411–418`) prints `status|action|targetTime`
  read straight from `state.json` (it does not touch the in-memory view).
  `consume_one_shot() # action state_action state_target state_status`
  (`:429–446`) re-reads that identity before writing `IDLE` and refuses with
  `NOT firing <act>: the timer changed after the final checks (…)` when it no
  longer matches the snapshot; the caller `continue`s and the tick is
  recomputed. `IDLE` is written with the snapshot's target, as before.
- Unchanged on purpose: the pending journal, at-most-once semantics, the
  `COUNTDOWN` windows and the battery guard. `local_action` may still differ
  from `$action` because of the battery guard — the comparisons use the state
  snapshot, never `local_action`.

## Verification

| run | result |
| --- | --- |
| `tests/test_final_gate_identity.sh` on 8e2f219 (`git show HEAD:daemon.sh`) | **FAIL** — `the action fired inside the replacement's countdown window (poweroff )` |
| `tests/test_final_gate_identity.sh` with the fix | **all passed** (7 checks) |
| `tests/test_pause_final_gate.sh` | all passed — the pause still wins inside the final checks |
| `tests/test_pending_request.sh` | 21/21 |
| `tests/test_command_race.sh` | all passed |
| `tests/test_fire_once.sh` | 11/11 — the `ACTIVE` branch still dispatches an expired timer and consumes it once |
| `tests/test_daemon.sh` | all passed |
| `bash tests/run_all.sh` | see the commit message and the review thread |
| `bash -n daemon.sh control.sh write-settings.sh` | clean |
| `shellcheck -f gcc control.sh daemon.sh write-settings.sh` | clean, no new findings |
| `omarchy plugin validate .` | clean |

The old `ACTIVE`-only fuse is still covered by `test_fire_once.sh` (the `ACTIVE`
branch dispatches an expired timer) and `test_pause_final_gate.sh`; the new
identity check is covered by `test_final_gate_identity.sh`.

**Files:** `daemon.sh`, `manifest.json` (3.0.17), `CHANGELOG.md`,
`tests/test_final_gate_identity.sh` (new), `docs/review-8e2f219-final-gate.md`
(this file).

**Hashes (this commit):** `daemon.sh` `3ac168f7…`, test
`67db7d71…`; the reviewed pre-fix daemon was `4e9f8f62…` (== `git show
8e2f219:daemon.sh`).
