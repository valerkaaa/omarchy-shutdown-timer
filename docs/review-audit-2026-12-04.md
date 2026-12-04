# Audit of 3.0.10 — findings and fixes (3.0.11)

Six independent reviewers audited `honor.shutdown-timer` at 3.0.10
(`b0b5dab`): state machine and crash consistency, security/IPC/actions,
QML behaviour, test quality, packaging/docs, and an adversarial red-team pass.
Read-only on the repo; every daemon they started used a private
`XDG_STATE_HOME` and `ACTION_OVERRIDE=echo`. No power action was executed.

The rule for this round: a finding is closed only when a test fails on 3.0.10
and passes on the fix, and the suite that contains it is green.

## High — a power action could be lost, duplicated or wrong

| # | Finding | Fix | Test |
|---|---|---|---|
| H1 | `control` is a single slot. Two commands 20 ms apart overwrite each other: with 12 concurrent sends only 2 reached the daemon. A double-click "snooze then cancel" on a 1 s timer can still fire. | Commands are published one file per command in `control.d/` (unique temp, written outside, `mv` in). The daemon claims each by rename, so a command that lands mid-drain waits for the next tick. The old path is still read for external scripts. | `tests/test_command_race.sh` — 12/12 delivered, last deadline wins. |
| H2 | A schedule due in the first 30 s after a start, or while the daemon was not IDLE, was skipped for the whole day; `8:30` never matched the zero-padded `08:30` clock; `once` was stored as the weekday and repeated weekly. | The schedule check runs on every tick (not only IDLE), catches up for 120 s, normalises `H:MM`, and removes a `once` row after firing. | `tests/test_schedule_grace.sh` |
| H3 | A pending set whose deadline passed while the state write was blocked fired ~1 s after recovery with no overlay: the deadline had passed while the user could not see it. | An overdue `ACTIVE`/`COUNTDOWN_SCHED` starts the normal countdown window with the overlay, the same path as wake-from-suspend. | `tests/test_pending_request.sh` scenario 4 |
| H4 | Derived commands (snooze, pause, reset) read `state.json` and ignored a newer `pending.transition`: a snooze after a pending set added minutes to the superseded deadline. | `load_view` overlays the pending record; derived commands compute from it. | `tests/test_pending_request.sh` scenario 5 (~330 s, not 420 s) |
| H5 | A long-running child (webhook `curl`, schedule dispatch, `disarm_now`'s sleep) inherited the `flock` fd, so a replacement daemon could not take the lock after the old one was killed mid-fire. | Every child is opened with `200>&-`; the lock is owned by the daemon shell only. | `tests/test_fire_once.sh`, `test_stale_pid.sh` |
| H6 | If **both** the pending journal and the state write failed, the queued command was deleted anyway; the hold existed only in memory, so a replacement daemon recovered and fired the old timer. The CLI printed a success even when the queue file could not be written. | A command is consumed only when the journal or the state is durable. Otherwise the queue file is kept and replayed; the CLI exits non-zero and names the unwritable state directory. | `tests/test_pending_retention.sh` (9 checks, fails 4 on 3.0.10) |

## Medium

| # | Finding | Fix | Test |
|---|---|---|---|
| M1 | The fixed temp paths (`state.json.tmp`, `pending.transition.new`, history, schedules, settings, override) were opened with `>`: a planted symlink could make the plugin write outside its state dir. | Temp files are created with `mktemp` next to the target and renamed; the temp directories used for the no-replace write keep the old behaviour. | `tests/test_state_files.sh`, `test_persist_failure.sh` |
| M2 | `daemon-stop` accepted any process whose cmdline contained `daemon.sh` — `tail -f daemon.sh` or an editor could be killed. | Identity requires `argv[0]` ending in `bash` and `argv[1]` resolving to this plugin's `daemon.sh`; the pid is read under the lock. | `tests/test_stale_pid.sh`, `test_update_disable.sh` |
| M3 | Leading zeros were parsed as octal: `set:010` armed 8 minutes, `snooze:08` / `set-secs:08` killed the daemon mid-command, settings `08` broke the countdown comparison. | Every digit field goes through `10#` (and negative values are clamped, not replaced by the default). | `tests/test_octal.sh` |
| M4 | `reset` on a PAUSED timer restarted at 1800 s instead of the frozen remainder. | Reset on PAUSED uses the stored remainder; reset on countdown also restores the panel’s confirmed fade, not the always-on one. | `tests/test_reset_paused.sh` |
| M5 | `disarm_now` ignored its state write; with an unwritable dir a removed plugin left `ACTIVE` behind, and a re-install fired it. On the startup refusal path it also left `pending.transition` and the overlay fade. | Disarm retries (25 × 0.2 s on removal), startup runs the same disarm (clears pending, restores the fade), and cleanup makes a final attempt. `uninstall` now stops the daemon even if the cancel cannot be published. | `tests/test_remove.sh`, `test_update_disable.sh` |
| M6 | Settings and history writes used one fixed temp name; a leftover file from a crashed write made the next write append to stale data or fail. | `mktemp` per write; `mv` replaces atomically. | `tests/test_state_files.sh` |
| M7 | Commands sent while a Service/Overlay Process was running were dropped (Quickshell ignores a second `Process.running = true`): wheel bursts, pause+cancel, `Esc`+`Enter`, double-click cancel. | Both QML command paths have a FIFO queue drained in `onExited`. | `tests/test_gestures.sh` |
| M8 | The overlay’s Cancel called `close()` and never checked whether the state write landed; a failed cancel closed the overlay while the timer stayed armed. `.status` was not reset on close, so a reused overlay showed a stale countdown. | Cancel/override write failures set `actionFailed` and keep the overlay; `close()` resets `status`/`loaded`; `open()` resets `loaded`. | `test_layout.sh`, `test_gestures.sh` |
| M9 | Dragging the ring from a 2 h timer produced a huge negative jump (drag started from 7200 while the ring is 3600); typing `720` (12 h) was halved to 6 h. | Drag jumps start from the real remainder; 12 h+ accepts the full value instead of wrapping at 12 h. | `test_layout.sh`, `test_exact_fields.sh` |

## Fixed with the same round (not from a single reviewer)

- **Startup disarm on removal**: a removed plugin no longer leaves a daemon
  that can fire once more; the overlay fade is restored.
- **`pending.transition` is replaced by every mutating command** (not cleared
  by the first one), so a late command cannot release the hold before its own
  record is written.
- **`load_pending` on startup** restores an interrupted request; a broken file
  is ignored and deleted.
- **`once` schedules** are removed after firing; the 120 s grace applies.
- **Webhook test** third phase was vacuous (unset cap, recorder deleted by
  teardown); it now runs a real `curl` against a local HTTP server and checks
  the URL, content type and JSON body, plus the control-character refusal.
- **`run_all`** counts skips, fails on a red, and runs the live-widget tests
  first (a popup losing focus after daemon churn was a real red, not a defect).
- **Layout test** turns the dry-run switch off, so a red run cannot leave the
  live install in `echo` mode.
- **QML**: `snoozeMinutes` from settings in the overlay, `reducedMotion`
  accepts the stored `"true"` string, empty minutes box means 0, IPC `seconds`
  is honoured, a dead daemon is restarted and shown as urgent, settings write
  retries once.

## Known low-severity issues (not fixed in 3.0.11)

- Empty `history.tsv` renders one blank row (`String('').trim().split('\n')`).
- Up/down arrows in the boxes can push a value past the documented maximum;
  only left/right/digits are clamped. Typing is clamped.
- The `Advanced` panel does not re-read the daemon’s state when reopened, so a
  toggle flipped externally can be overwritten by the next save.
- `seconds` IPC argument is clamped to 0..overlaySeconds; a value past the
  manifest maximum is silently lowered.
- The JA/ZH settings tables list the 3.0.9 settings, not `overlaySeconds` and
  `snoozeLimit`; EN/RU are current.
- CI runs manifest/versions/shellcheck but not this suite (the suite needs a
  running Omarchy shell for the live tests; the isolated part could be added
  later).

## Verification

- `tests/run_all.sh`: **27 files, all green** (live tests first).
- `tools/acceptance.sh`: see the run log (`/tmp/accept-final.log`).
- `omarchy plugin validate`: see the run log.
- Each new test was checked against `86c9db3` / 3.0.10 where the bug exists;
  the failure messages are in the round’s chat log.
