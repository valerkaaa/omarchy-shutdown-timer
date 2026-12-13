# Changelog

## 3.0.22 — the overlay stops closing on an unconfirmed snooze

- **The overlay's `control.sh` path was relative** (found in review of 3.0.22).
  `String(Qt.resolvedUrl("control.sh")).replace(/^file:\/\/+/, "")` stripped
  *all* leading slashes, so `file:///home/…` became `home/…`; the live shell runs
  from `/home/honor`, and `bash home/honor/…/control.sh snooze 5` exited 127 —
  the button the fix was built for did nothing. The old queue-only `send` path
  hid it, because its fallback writes the command into `control.d` and the
  daemon still acted on it. The regex is now `/^file:\/\//`, as in
  `Service.qml`, and `tests/test_overlay_control_path.sh` asserts that the
  expression in the file resolves to an absolute path, that the overlay's argv
  is runnable from `/home/honor`, and that it reaches the daemon (the deadline
  moves) rather than dying on 127 or leaning on the queue.
- **The overlay closed on a snooze the daemon could refuse** (reviewer). The
  window closed as soon as `control.sh send snooze:N` returned — that command
  exits 0 once the request is queued — so the Cancel button could vanish while
  the timer stayed armed (limit reached, or a state write that could not land).
  The snooze button now runs the confirmed `control.sh snooze N`: the CLI gives
  the request an id, the daemon answers by that id — `ok` only after the new
  deadline is on disk, `refused limit` / `refused no-timer` / `refused minutes`
  on every refusal — and no answer is a failure, not a success. On a non-zero
  exit the overlay keeps the window, shows the reason above the buttons and
  leaves Cancel live.
  `tests/test_snooze_honest.sh` covers the limit, a state write that cannot
  land, the accepted case and the overlay's code path.
- **The `flock` probe proved the wrong thing: it locked `/dev/null`.** `/dev/null`
  is one inode shared by every process on the machine, so two daemons starting
  at the same moment fought over the same lock and one of them refused to start
  with `flock is present … but does not work` — a working binary reported as
  broken, and the timer not served. Found while starting test daemons in
  parallel; the probe now uses a private `mktemp` file.
- **Test harness: no daemon outlives its test.** `tests/harness.sh` finds its
  daemons by reading `/proc` (argv + `XDG_STATE_HOME`) and the lock holder with
  `fuser`, never with `pgrep`: half of these tests put a `pgrep` shim on PATH on
  purpose, and a cleanup that asked the shim who was alive got an empty answer
  and left the process running — eight such daemons from earlier runs were
  found, the oldest 5 h 40 min old, holding the locks of scratch directories
  that no longer existed. Kill order is TERM, a bounded wait, KILL, then a
  repeat until the lock is free — a SIGSTOPped daemon never runs its trap, and
  "we sent a signal" is not "it is gone". `tests/run_all.sh` refuses to print
  `ALL GREEN` while a test daemon is alive: it names the test, prints the pid,
  the state directory and whether the daemon is an orphan (its directory was
  deleted), kills it, verifies the disappearance, and fails the run. The live
  widget daemon from `~/.local/state` is never counted or killed.
## 3.0.21 — the state directory cannot be moved out from under the fire

*Held back: not pushed while the marketplace issue #18043 waits for the
maintainer. It ships as one package with whatever he finds, or on its own once
the freeze is lifted.*

- **Moving the state *directory* between the last check and the write still
  split the lock.** The daemon held the inode of the old directory but wrote
  `state.json` by pathname, so the write landed in the replacement directory —
  one another process may be holding a lock on — and the action fired on a
  decision taken against a directory that was no longer there. The consumed
  state is now written through the locked fd (`/proc/self/fd/7`), and the move
  is detected immediately after the write; the action is refused and the log
  says `the state directory was moved under the lock`.
- `control.sh write_idle_state()` writes through its own fd 8 and checks the
  owner as well as the device and inode, so both writers apply the same
  criterion instead of two similar ones.
- `tests/test_lock_dir_move.sh`: a `flock` shim marks the moment the fire path
  takes the lock, and an `rm` shim — `write_state()`'s first external command,
  inside the same critical section — does `mv state state.old; mkdir state`
  right before the temp file is written. Red on 3.0.20 (the daemon fires),
  green here (no action, the move named, and the consumed state in the
  directory that was actually locked).
- **`uninstall` printed "timer disarmed" without confirming it** (reviewer,
  Medium). The success line was unconditional, both `write_idle_state` results
  were ignored — and under `set -e` a failed one aborted the script silently —
  and the post-stop check fell through when it did not match. A busy or
  unwritable state lock therefore left an `ACTIVE` timer on disk behind a
  success message, and the daemon restores an `ACTIVE` timer on the next start:
  the machine powers off after a "successful" removal. The return code of both
  attempts is kept, the status is re-read from the disk after `daemon_stop`,
  and the success line is printed only when both agree on `IDLE`; otherwise
  `ERROR: could not disarm the timer (…) — the timer may still be armed …` goes
  to stderr and the command exits 1. The whole operation is serialized by its
  own lock, so a second concurrent `uninstall` refuses instead of claiming
  success.
  `tests/test_uninstall_honest.sh` runs four scenarios — busy state lock,
  read-only state directory, a second uninstall holding the lock, and a clean
  run — and insists on rc, stdout, stderr and the bytes of `state.json` in each.
  Red on 3.0.20.
- `tests/test_exact_fields.sh` no longer sleeps between keystrokes: it types
  against the box text, resends a lost key and clears a box that shows
  something else, because a loaded machine once turned `1440` into `10`. The
  acceptance was three consecutive full suite runs with another test kept
  running in the background.

## 3.0.20 — the lock is the state directory, and flock is probed, not just found

- **`command -v flock` proved the name, not the binary.** 3.0.19 refused to start
  when `flock` was missing, but a present and broken (or non-executable) `flock`
  failed the singleton lock exactly like a held one and the daemon exited 0 as
  "another instance". It now probes the binary (`flock -n` on an fd on
  `/dev/null`) and refuses to start with the path it found and a non-zero
  status.
- **`flock` locks inodes, not pathnames, so the lock object is no longer a
  file.** 3.0.19 first locked `state.lock` and re-checked its owner/device/inode
  right before the `IDLE` write. That check can only narrow the window: a swap
  landing after the last check still splits the lock — the daemon writes under
  the inode it holds while a second process locks the fresh one at the path.
  The lock is now taken on the **state directory** (`exec 7<"$STATE_DIR"` plus
  `flock`), the same object `control.sh` locks on fd 8. A non-empty directory
  cannot be replaced by an atomic rename the way a lock file can, so the window
  is gone rather than narrowed; `state_lock_id_ok()` still verifies the fd is
  that directory and still belongs to this user, and refuses the fire when the
  directory itself was moved out from under the daemon.
  `tests/test_lock_mutual_exclusion.sh` holds the lock from another process and
  shows the timer refuses and then fires when it is released (red on 3.0.19 /
  `8d11dca`: fires while the lock is held). `tests/test_lock_late_swap.sh`
  replaces the old `state.lock` on every attempt: the timer must fire exactly
  once and log no refusal (red on 3.0.19 / `8d11dca`: refuses forever, a stuck
  timer). The narrow `test_lock_inode_swap.sh` from 3.0.19 is gone with the file
  lock it tested.
- Test hygiene: `tests/test_update_disable.sh` waits for its daemons to be
  reaped before `rm -rf`, so a cleanup race no longer prints "directory not
  empty" after a green run.
- The single-writer model is now written next to `write_state()`: the daemon is
  the only writer in normal operation, `control.sh write_idle_state()` is the
  documented exception and takes the same lock, and any new write path must take
  it too. That is the assumption the lock's guarantee rests on, stated rather
  than implied.

## 3.0.19 — flock is a declared dependency, and the lock cannot be swapped

- **`flock` was an undeclared hard dependency.** Without it the first
  `flock -n 200` failed as "command not found", the `if !` read that as "another
  instance holds the lock", and the daemon exited 0 with a wrong reason — a
  healthy-looking start with no timer behind it. `daemon.sh` now checks
  `command -v flock` before anything else, names the missing package on stderr
  and in the log, and exits 1. README (en/ru) lists `flock`/`util-linux` as
  required. `tests/test_flock_missing.sh` starts the daemon with a PATH that has
  no `flock`: red on 3.0.18 / `e7f6a82` (exit 0), green here (exit 1 with the reason).
- **`flock` locks inodes, not pathnames.** A `state.lock` replaced between the
  open and the lock lets two processes hold "the" lock on different inodes.
  `state_lock_id_ok()` compares owner, device and inode of fd 7 with the path
  after taking the lock, and again immediately before the `IDLE` write; a
  mismatch refuses the fire and says so. The file must also still be owned by
  this user. `tests/test_lock_inode_swap.sh` swaps the path on every attempt:
  nothing may fire while it moves, and the same timer must fire once it stops —
  a refusal is not a stuck timer.
- The single-writer model is now written next to `write_state()`: the daemon is
  the only writer in normal operation, `control.sh write_idle_state()` is the
  documented exception and takes the same lock, and any new write path must take
  it too. That is the assumption the lock's guarantee rests on, stated rather
  than implied.

## 3.0.18 — the fire decision is taken and committed as one step

- **The identity check in `consume_one_shot()` was a check-then-write, not a
  compare-and-swap.** 3.0.17 read `status`/`action`/`targetTime` from disk and
  then wrote `IDLE` a few instructions later; another writer of `state.json` in
  that gap would have had its timer erased and the action captured for the old
  one dispatched. The read, the comparison and the write now happen under
  `state.lock`, and every writer takes it: the daemon (`consume_one_shot`) and
  `control.sh` (`write_idle_state`, used by `uninstall` when no daemon answers).
  A writer that does not cooperate — a hand edit — is still refused by the
  identity check; no file protocol can lock a text editor out.
- **A disable or a removal that landed after `final_gate()` could still power
  the machine off.** The check existed only in the gate, while `do_action()` ran
  later. `consume_one_shot()` now re-checks `plugin_removed` and
  `plugin_disabled` inside the same locked step, and `do_action()` checks once
  more immediately before the action, so the remaining gap is a few syscalls
  instead of the whole history/webhook path. A filesystem fact cannot be made
  atomic with the power action itself; the honest claim is a bounded gap, not
  zero.
- `tests/test_consume_atomic.sh` holds the window open with a `flock` shim that
  plays the writer reaching the lock first: it re-arms the timer with a
  different action (the replacement must survive and nothing may fire) and then
  disables the plugin (the action must be refused). `tests/test_do_action_guard.sh`
  uses a `tail` shim to disable the plugin between the consumed state and
  `do_action()`. Both are red on 3.0.17 — no lock, no second check — and green
  here.
- The check is documented as "the timer the gate approved", which is what it
  proves — not a generation counter. A `generation` field in `state.json` was
  considered and deliberately left out: two re-arms with the same status,
  action and deadline are indistinguishable, but firing either one performs the
  same action at the same moment, so no wrong power action follows from it.
- The lock is re-entrant (a second `exec 7>>` would drop the lock it already
  holds), a lock that cannot be taken refuses the fire with one log line a
  minute instead of one per tick, and the lock file is created at startup so a
  state dir that goes read-only later still locks and then reports the failed
  write honestly. `tests/test_lock_fail_closed.sh` covers the third path: with
  `state.lock` replaced by a directory the timer must not fire, must say why
  once, and must fire as soon as the lock works again.
## 3.0.17 — the fire is bound to the timer it was decided for

- **A replacement that landed inside the final checks was dispatched with the
  previous timer's action.** `final_gate()` re-read the state after
  `drain_control` but compared only an `ACTIVE` deadline, so a request drained
  there could rewrite the timer — a new `set`, or a journaled request that
  arrived late and was turned into a fresh `COUNTDOWN` window by
  `apply_pending_request` — while the action captured before the drain fired
  anyway. Both branches now take a snapshot of `status`/`action`/`targetTime`
  before the process, inhibitor and battery guards and pass it to
  `final_gate()`; any difference (including a `COUNTDOWN` with a deadline still
  ahead) logs `timer changed during the final checks (…) — re-evaluating` and
  re-evaluates on the next tick with the new action and the new deadline.
- **`consume_one_shot()` now verifies the disk before writing `IDLE`.** Between
  the gate and the consuming write the state file can still change; a timer that
  is no longer the one the gate approved must not be erased and dispatched.
  The helper re-reads `status`/`action`/`targetTime` through `state_identity()`
  and refuses with `NOT firing <act>: the timer changed after the final checks`.
- `tests/test_final_gate_identity.sh` reproduces the review scenario: a poweroff
  counting down, a `reboot` replacement stuck in the pending journal behind a
  blocked state write, and the journal released inside the final checks once its
  own deadline has passed. On 3.0.16 the daemon logged `firing poweroff`
  instantly and consumed the fresh window; 3.0.17 logs the re-evaluation and
  fires `reboot` when that window ends.

## 3.0.16 — schedule changes answer on the add path too

- **`schedule add` reported success without confirmation.** `daemon.sh` did
  `printf … >> "$SCHEDULES_FILE"` and logged "schedule added" without checking
  the write, and `control.sh` slept 0.3 s and printed "Schedule added"
  unconditionally. A full or read-only state directory showed a schedule that
  did not exist — the same false success 3.0.15 removed from `schedule remove`.
  The CLI now sends `schedule-add:<id>:<time>:<days>:<action>:<reqid>` and
  accepts only `added`; a daemon `error` or no answer exits non-zero and says
  the schedule may not have been added. The old no-reqid form still works.
- **The add wrote through a symlink at `schedules.tsv` and could not report a
  failed write.** The row is now staged in a private `mktemp` file and committed
  with `mv -fT`, so a failed write is an `error`. A symlink or non-regular file
  at `schedules.tsv` is refused before the write, and the link target is never
  touched.
- **A fired recurring schedule was removed silently while its countdown ran.**
  The row of a non-`once` schedule stays after firing, so `schedule remove`
  answered `removed` while `COUNTDOWN_SCHED` (mode `schedule`) was still
  counting down. The daemon now checks the live state after a successful row
  removal and answers `removed-armed`; the CLI prints the removal and a warning
  naming `cancel`. A user timer (`mode` not `schedule`) gets no warning.
- **A failed `fired.tsv` write still removed the `once` row.** That lost the
  only trace of the firing and made the next removal answer `not-found` while a
  countdown was armed. A failed record now keeps the row (its `last` stamp
  already prevents a second fire), and the failure is logged.
- **An old `fired.tsv` row was called a running countdown.** A row from
  yesterday or a reused id produced "a countdown is running" in `IDLE`. The
  daemon now answers `already-fired-armed` only when the live state is
  `ACTIVE` / `COUNTDOWN` / `COUNTDOWN_SCHED` with mode `schedule`; otherwise
  `already-fired` with the original time and action. `fired.tsv` rows carry
  `id<TAB>epoch<TAB>date<TAB>HH:MM<TAB>action`.
- **Results and the fired record were written through symlinks.** `results/`
  must be a real directory owned by the daemon user with mode `700` (it is
  tightened, not followed); `fired.tsv` is rewritten with `mktemp` + `mv -fT`
  and refuses a symlink or non-regular file. `tests/test_schedule_guard.sh`
  covers the fired recurring schedule, a user timer, the failed record, the
  old record at IDLE, and both symlinks.
- **A late result file leaked.** A daemon answering after the CLI's 2 s wait
  left `results/<reqid>` behind forever. Both the daemon and the CLI now delete
  result files older than two minutes (`find -mmin +2`), so a fresh answer is
  never raced. `tests/test_schedule_result.sh` covers a blocked write, a
  symlink at `schedules.tsv`, a confirmed add and an orphaned result.

## 3.0.15 — schedule removal answers the request, not the file

- **A schedule removal could report success while a shutdown was counting
  down.** The CLI printed "Schedule #id removed" when the row was gone after a
  fixed 0.3 s delay. A `once` row also disappears when it fires, and firing
  arms `COUNTDOWN_SCHED`, so "the row is gone" could mean "the machine is about
  to power off". The CLI now sends a request id (`schedule-remove:<id>:<reqid>`)
  and waits up to 2 s for a result from the daemon: `removed`, `not-found`,
  `already-fired` or `error`. No answer is an error, never a success. The old
  two-field command still works for scripts that do not wait.
  `daemon.sh` writes the result atomically in `$STATE_DIR/results/` and answers
  every return path of the removal branch, including a bad/empty id, a missing
  file, a failed staging write and a failed replacement.
- **A fired schedule left no record.** `once` removes its row when it fires,
  which made "already fired" indistinguishable from "never existed". The
  daemon now appends `id<TAB>epoch<TAB>HH:MM` to `$STATE_DIR/fired.tsv` before
  removing the row (append under its own `flock`, trimmed to the last 50
  entries). A removal for an absent row consults `fired.tsv`: a known id is
  `already-fired`, anything else is `not-found`.
  `tests/test_schedule_remove.sh` drives the CLI: a normal removal, an
  already-fired `once` schedule, an unknown id, a stopped daemon (bounded wait,
  no false success), and no result files left behind. It fails on 3723076 at
  the fired record and passes here.

## 3.0.14 — a schedule removal that lied

- **Removing a schedule could report success and leave it armed.** The removal
  staged through the fixed `schedules.tsv.tmp` name with `>`, ignored a failed
  staging write (`|| true`), ignored a failed `mv`, and logged `schedule
  removed` unconditionally. A planted symlink at that fixed name was also
  followed, so the staged write could land in another file. The daemon now
  stages in a fresh private `mktemp` file, checks both the staging write
  (`grep` exit 2 is an error; 1 just means the file becomes empty) and the
  `mv -fT`, and logs "removed" only after the replacement succeeds. An id that
  is not in the file is reported as not removed.
  `control.sh schedule remove` now checks the row before submitting and after,
  so the CLI no longer prints "removed" for a removal that failed.
  `tests/test_schedule_remove.sh` fails on 637245a at the failed-replacement
  check.

## 3.0.13 — two reviewer findings on b52c113

- **The settings payload travelled in argv.** `write-settings.sh` took the JSON
  as an argument, and `/proc/<pid>/cmdline` is world-readable — a webhook URL can
  carry an access token. The payload now goes over stdin, and the writer reads a
  single line: bounded, so it returns at the newline even though Quickshell keeps
  the pipe open (reading until EOF was the original hang). The QML writer sends
  the payload with `write()` and never puts it in the command.
  `tests/test_settings_writer.sh` checks both.
- **A directory at the destination counted as a successful write.** `mv` without
  `-T` moves the temp file *into* a directory named `settings.json` and returns
  0, so the write looked committed while nothing was replaced. `write-settings.sh`
  and every commit point in `daemon.sh` (state, pending, history, schedules) now
  use `mv -T`, which replaces the exact destination or fails.
  `tests/test_settings_writer.sh` and `tests/test_state_files.sh` cover it.

## 3.0.12 — three reviewer findings on 0f74a45

Found by the reviewer on the 3.0.11 target. Each is reproduced by a test that
fails on 0f74a45.

- **A spent `once` schedule fired again.** A `once` row whose removal failed
  kept its stamp, and the day check compared the stamp with today: on the next
  day the row looked fresh and fired again. A `once` row with any firing stamp
  is now spent, whatever the date. `tests/test_once_stale.sh` reproduces the
  second firing on 0f74a45 and passes now.
- **An older command could override a newer one.** A command whose request was
  not durable was kept, but the queue kept draining behind it, so a newer
  command could be applied before it: an older arm then landed after a newer
  cancel. The queue now stops at the first command that is not durable. The
  journal is also loaded before the queue at startup, so a journalled request
  is in place before anything from the queue is replayed.
  `tests/test_retained_order.sh` fails 2 checks on 0f74a45 (scenario A). The
  restart scenario (B) passes on both versions; it is kept as a regression
  check, not as proof of the bug.
- **Settings were silently lost.** Quickshell keeps a Process's stdin open, and
  the settings writer read stdin until EOF: it never finished, so no settings
  were written and no error was shown. The payload now travels as an argument
  to `write-settings.sh`, which commits atomically. Failed writes retry at most
  five times and then set `settingsFailed`. `tests/test_settings_writer.sh`
  reproduces the hang with stdin held open.
- **The minute box stopped at 12 hours.** The dial, the presets and the daemon
  accept up to 1440 minutes (24 h), but the popup's minute box capped typing at
  720 and accepted only three digits, so 1440 could not be entered at all
  (`PopupContent.qml`, and the panel's typed-minutes path in `Panel.qml`).
  Both now allow four digits and clamp at 1440. `tests/test_exact_fields.sh`
  checks that 1440 is reachable and that 1500 is refused.

## 3.0.11 — the audit round: no lost command, no silent deadline

Six independent reviewers audited 3.0.10 (state machine, security/IPC, QML,
tests, packaging/docs, red-team). This release closes every finding that can
change a power action, plus the user-visible UI defects. Each fix has a test
that fails on 3.0.10.

- **Command channel.** A single `control` file is one slot: two commands 20 ms
  apart lost one (12 concurrent commands: only 2 delivered). Commands are now
  published as one file per command in `control.d` (unique name, written
  outside, moved in atomically); the daemon claims each by rename. The old
  `control` path is still read for external scripts. `tests/test_command_race.sh`
  delivers 12 of 12.
- **Unsaved requests are not consumed.** If both the pending journal and the
  state write fail, the queued command is kept and replayed by the next daemon;
  the in-memory hold alone dies with the process, and a replacement would fire
  the old timer. The CLI now exits non-zero instead of printing a success when
  the queue file cannot be published. `tests/test_pending_retention.sh`.
- **Schedules.** A schedule due in the first 30 s after a start, or while the
  daemon was not IDLE, was skipped for the day; `8:30` never matched the
  zero-padded clock; `once` was mapped to a weekday and repeated weekly. The
  check now runs every tick, catches up for two minutes, normalises the time,
  and `once` removes its row after firing. `tests/test_schedule_grace.sh`.
- **Leading zeros.** `set:010` armed 8 minutes (octal), `snooze:08` and
  `set-secs:08` killed the daemon mid-command, settings such as `08` broke the
  countdown comparison. Every digit field is normalised with `10#` before
  arithmetic. `tests/test_octal.sh`.
- **Pending requests.** A pending set whose deadline passed while the write was
  blocked fired ~1 s after recovery with no window; derived commands (snooze,
  pause, reset) were computed from the superseded `state.json`, discarding the
  newer pending deadline. An overdue pending now opens the normal countdown
  window, and commands build on the pending view. `tests/test_pending_request.sh`
  (21 checks, including both cases).
- **Removal/disable.** `disarm_now` ignored its state write; with an unwritable
  dir a removed plugin left `ACTIVE` behind and a re-install fired it. Disarm
  retries, the startup refusal path now runs the same disarm (clears pending and
  restores the fade), and cleanup makes a last attempt. `reset` on a PAUSED
  timer restarts the frozen remainder, not 1800 s.
- **Process identity and lock.** `daemon-stop` accepted any cmdline containing
  `daemon.sh` (a `tail -f daemon.sh` could be killed); it now requires
  `bash <path>/daemon.sh`. Long-running children no longer inherit lock fd 200,
  so a replacement daemon can take over after a kill during a fire. `uninstall`
  still stops the daemon when the cancel cannot be published.
- **File handling.** State, pending, history, schedules, settings and override
  writes no longer follow a planted symlink at the fixed temp path; `reason` is
  JSON-escaped; inhibitor reasons read the WHY column instead of the user name.
- **UI.** Commands from a burst (wheel, pause+cancel, Esc+Enter) are queued in
  Service and Overlay instead of being dropped by Quickshell's one-command
  Process; the overlay resets its status on close and stays open when a cancel
  fails; the ring drag starts from the real remainder; 12 h+ timers are no longer
  halved; IPC `seconds` is honoured; an empty minutes box means zero; the
  overlay uses `snoozeMins`; `reducedMotion` accepts the stored string; a dead
  daemon is restarted and shown as urgent instead of painting a stale countdown.
- **Tests.** The webhook test's third phase was vacuous (unset cap, recorder
  deleted by teardown) and is now real; `run_all` counts skips and fails on a
  red; the live layout test no longer leaves the dry-run switch on. New tests:
  command race, schedule grace, octal, reset-on-paused, pending overdue/derived.

## 3.0.10 — a pending request is a file, not a variable

- The pending cancel/pause/snooze hold lived only in daemon memory: a restart
  (update, crash, SIGKILL) lost it, and the previous timer fired from the state
  on disk. The control file had already been consumed, so nothing was left to
  retry. The request is now written to `pending.transition` before the state
  attempt and removed only after the replacement state is committed; the daemon
  loads it on startup and refuses to fire until it lands.
- A later timer command cleared the in-memory hold before its own state was
  committed. A failed write then left no hold and the old deadline fired. Every
  state-changing command (`set`, `set-secs`, `set-abs`, `reset`, `resume`,
  `snooze`, `cancel`, `pause`) now replaces the pending file instead of
  clearing it, so the hold survives until the new intent is on disk. A corrupt
  pending file is ignored and removed. `disarm_now` (plugin removed/disabled)
  still drops it: a pending set must not re-arm for a plugin that is gone.
- `tests/test_pending_request.sh` grew two scenarios: a restart while the state
  is blocked (on `eeae5a6` the hold is gone and the previous timer fires; on
  3.0.10 the request is restored from disk and lands after the unblock), and a
  later `set` while the state is still blocked (on `eeae5a6` the old deadline
  fires; on 3.0.10 the new 30 s timer is the one on disk and nothing fires
  early). 18/18 on 3.0.10; 11/18 on `eeae5a6`.

## 3.0.9 — a request that is not on disk is not a request that happened

- A scheduled countdown was armed before the last-fired stamp was saved, and
  the result of that write was ignored. On a read-only or full state dir the
  occurrence stayed unmarked, so after the first countdown was consumed the
  next IDLE tick re-armed the same occurrence and fired it again. The stamp is
  now required before arming: if it cannot be written the daemon logs and
  skips the occurrence (a later tick retries), and if the stamp is saved but
  the countdown cannot be, the occurrence stays consumed — at-most-once.
- Cancel, pause and snooze wrote the new state and then closed the overlay
  without checking the write. A failed write left the previous timer armed, so
  the user saw the overlay go away and the machine still powered off. These
  requests are now pending: the overlay closes, the fade is restored and the
  history is written only after the new state is committed; while a request is
  pending the final gate refuses to fire, and the request is retried on every
  tick until it lands. A new timer command supersedes a pending request, so the
  user's last intent wins.
- `tests/test_schedule_persist.sh` blocks the stamp write with a directory at
  `schedules.tsv.tmp`: on `662da67` the schedule arms and fires without a stamp
  (state `COUNTDOWN_SCHED`); on 3.0.9 no countdown while blocked, one arming
  after the blocker is removed, exactly one fire and no re-arm (8 checks).
- `tests/test_pending_request.sh` blocks `state.json.tmp` and sends cancel or
  pause: on `662da67` there is no refusal line, the cancel is lost and the
  previous timer fires (5 passed, 8 failed); on 3.0.9 the request stays pending,
  nothing fires, it lands once the write works, and a restart stays `IDLE`
  (12/12). Both tests run against an isolated `XDG_STATE_HOME` with
  `ACTION_OVERRIDE=echo`, so no real power action can run.

## 3.0.8 — no state on disk, no power action

- `write_state` updated its cache (`state_line`) before the temp write and the
  rename, and returned the status of the last command while callers ignored it.
  Two consequences: a failed write still dispatched the power action, leaving
  the old timer on disk for the next boot to fire; and a retry then matched the
  stale cache and reported success without writing anything. The cache is now
  updated only after a committed rename, `write_state` returns non-zero on
  failure, and both firing branches go through `consume_one_shot`: the action
  runs only once the consumed state is on disk, otherwise the daemon logs once
  a minute and retries on the next tick.
- `tests/test_persist_failure.sh` makes the state directory read-only just
  before the deadline, then writable again. On `2c02d97` it fails 5 checks —
  the action fires while the state cannot be persisted, the state is left
  `COUNTDOWN`, and a restart fires 4 times; on 3.0.8 no action until the write
  commits, then exactly one, `IDLE` on disk, no second fire (9 checks).

## 3.0.7 — a one-shot fires once

- A power action was dispatched before the state recorded that the timer was
  consumed. A shutdown or reboot stops the daemon inside `do_action`, so the
  state on disk was still `ACTIVE`/`COUNTDOWN` with a target in the past; the
  next boot restored it and fired again — a reboot loop, for reboot. The state
  now says `IDLE` before dispatch, in both the ACTIVE and the COUNTDOWN
  branches: at-most-once, which is the right trade for a power action.
- `tests/test_fire_once.sh` reproduces it the hard way: an override records the
  action and SIGKILLs the daemon inside `do_action` (no cleanup trap at all),
  for both branches. On `7a59de4` it fails 7 checks — state `COUNTDOWN`/`ACTIVE`
  after the kill, a second fire after restart, two `executed` history lines; on
  3.0.7 one dispatch, `IDLE` on disk, nothing restored, one history line
  (11 checks).

## 3.0.6 — an updated build, and a disabled widget

- `omarchy plugin update` changes the files in place, but the running daemon
  kept executing the build it was started from: an upgrade from the previously
  listed version could leave an armed timer guarded by code that predates the
  removal check. The daemon now writes a build fingerprint and `control.sh
  ensure` replaces a daemon whose fingerprint does not match the file on disk,
  or whose fingerprint is missing (anything older than 3.0.6). The timer
  survives: the new process restores the state.
- `omarchy plugin disable` removed the widget and the overlay but could not
  stop the daemon, which then fired with nothing on screen to cancel from. A
  daemon launched by the widget now carries `SHUTDOWN_TIMER_UI=1` and refuses
  to fire once its plugin id is no longer referenced in `shell.json` — the same
  fact the shell uses to decide "enabled". It disarms, closes the overlay and
  exits; the last-moment gate checks it too. A daemon started from a terminal
  has no widget whose disappearance could be observed and keeps working as a
  headless timer.
- A widget that finds a terminal-started daemon takes it over (restarts it in
  UI mode), and a restart never downgrades UI checks back to CLI mode.
- The wheel kept its accumulated value for only 1.5 s: a third notch after that
  window recomputed from the daemon's polled (stale) `timeLeft`, so 40 -> -15
  gave 20 instead of 25. The freshness test now accepts either proof that the
  value is still ours — the daemon's target matches the one the wheel set, or
  the notch is younger than one poll — instead of requiring the time window.
  A slow third notch keeps the value, and a fast second notch still adds up.
- `tests/test_update_disable.sh` covers all of it: an in-place build change
  replaces the daemon and keeps the armed timer; removing the id from
  `shell.json` disarms and stops a widget daemon without firing; a CLI timer
  with the plugin not referenced still fires; the handover works (18 checks).
- README (all four languages): `disable` now disarms, and `update` replaces the
  running daemon with the installed build.

## 3.0.5 — removal takes the daemon with it

- `omarchy plugin remove` deletes the plugin directory and has no hook into the
  plugin, so the detached daemon kept its armed timer after the widget was
  gone: the machine could power off minutes after the user removed the thing
  that asked it to. The daemon now checks its own directory on every pass, and
  once the files are gone it cancels the timer and exits instead of acting.
  The last-moment gate checks it too, so a removal that lands while the final
  guards are running cannot be outrun by the action either.
  `tests/test_remove.sh` deletes a scratch copy with 120 s left and again from
  inside the final checks: no action fires, the state ends IDLE, the lock is
  released.
- `control.sh uninstall` (alias `disarm`) is the clean path before `disable` or
  `remove`: it cancels through the daemon, stops it, and waits for the process
  to disappear and the lock to be free. `daemon-stop` no longer reports
  success before the daemon has exited — SIGTERM is confirmed, SIGKILL after
  5 s, then the lock is checked.
- `control.sh ensure` no longer treats a daemon started from a deleted copy as
  the live one: when the script it was started from is gone, it is stopped and
  this installation gets its own daemon. The idle tick is a minute instead of
  ten, so a removed daemon notices its directory disappearing promptly.
- `control.sh send` ensures the daemon first: the widget talks to the daemon
  through `send`, and after a `daemon-stop` (or a crash) it used to arm timers
  into a channel nobody read until the next shell restart. `control.sh status`
  now exits 0 when there are no schedules, instead of returning the status of
  its last arithmetic test.
- `tests/test_state_files.sh` waited only for the word COUNTDOWN after a
  simulated wake, which the test's own `targetTime` rewrite had already put in
  the file; on a loaded machine it read the stale window and could fail with a
  negative delta. It now waits for the window the daemon actually opens.
- `tests/test_gestures.sh` slept a fixed 1 s after `control.sh set 30` before
  the "wheel while running" notch — exactly the widget's poll interval — so on
  a loaded machine the wheel computed from the previous timer's base (35
  instead of 40, two runs in three here). It now waits for the widget's own
  reported `timeLeft`, the same way `test_absolute.sh` waits for the daemon's
  target. `tests/run_all.sh` also takes a lock now: two suites at once drive
  the same live widget and produce reds that are not defects.
- README (all four languages): the removal section now says to run
  `control.sh uninstall` first, that `disable` keeps an armed daemon, and what
  the daemon does if the files are removed without the disarm step.

## 3.0.4 — the last second, and the token

- A pause written while the daemon was inside its final checks was recorded as
  PAUSED and then outrun by the action: the last-moment gate only knew cancel
  (IDLE) and a re-armed timer (ACTIVE with a future target), so a PAUSED state
  fell through to `do_action`. A pause now stops the firing the same way a
  cancel does, in both the ACTIVE and the COUNTDOWN branch, and says so in the
  log. `tests/test_pause_final_gate.sh` holds the daemon inside the checks with
  a slow `pgrep` and fails on the old code (`IDLE` instead of `PAUSED`).
- The webhook URL never becomes a command-line argument. It usually carries the
  token of the service it posts to, and `/proc/<pid>/cmdline` is world-readable
  on a stock Linux desktop, so `curl` now reads its whole request from a config
  on stdin (`-K -`). A URL carrying a newline or another control character is
  refused instead of being pasted into that config, where it would add
  directives of its own. `tests/test_webhook_args.sh` reproduces the leak on the
  old code and checks a real POST against a local server.
- The settings writer in `Service.qml` no longer puts the settings JSON into
  `bash -c`: the payload goes to the writer's stdin, and the write lands on a
  temporary file that is renamed over `settings.json`, so a change during a
  slider drag can neither leak the URL through argv nor leave the daemon
  reading half a file.
- The mm/ss boxes are read-only to Qt for life and take their digits from a key
  handler. A writable `QQuickTextInput` makes Qt pull the *whole* clipboard on
  every clipboard change (QTBUG-149610, fixed in Qt 6.12.1), and on 6.12 even
  `setReadOnly(false)` performs that read — so a field that turns editable when
  the panel opens still pays. Measured here on Qt 6.12.0 with a 100 MB
  clipboard: writable field 407 MB peak RSS, read-only field 111 MB, and
  "read-only until the panel opens" 409 MB, i.e. no better at the moment it
  matters. Read-only for life: zero reads, and typing, the 720-minute clamp,
  Tab and Backspace now live in `typeInto()`.
  `tests/test_exact_fields.sh` drives the live panel with `wtype` and checks
  all four, plus that both fields really are read-only.
- `tools/acceptance.sh` disarms its own dry run. The checks arm
  `override echo`, and an exiting run used to leave it behind: the next real
  timer would only write a line to the log instead of powering off. A trap now
  cancels the timer and turns the override off on every exit path.

## 3.0.3 — the wheel keeps up

- Two quick notches of the wheel while a timer ran were counted from the same
  stale remaining time, so the second one changed nothing: 30 -> 35 -> 35. The
  wheel now continues from the value the widget itself set, as long as that
  value is fresh and the daemon's target still matches it — a timer re-armed
  elsewhere (a preset, the field, another widget) drops the fresh base and the
  daemon is asked again. Found by the gesture test, which failed one run in
  three on a loaded machine.
- `tests/test_absolute.sh` waited a fixed 0.4 s for the daemon to apply a
  command and then read the state; under load it read the previous target and
  called a working daemon broken. It now waits for the effect.
- `tools/acceptance.sh` kept only the last line of a failing test, which is not
  enough to tell a defect from a flake — every test's full output now goes to
  `/tmp/shutdown-timer-acceptance-tests.log`. Its QML check also matched
  Omarchy's own `network/Panel.qml` binding loop; it is scoped to this plugin's
  files now.


## 3.0.2 — the cancel that arrives last

- The countdown honoured a cancel only up to the control file's last read.
  Between that read and the power action the daemon spends real time on the
  battery, process and inhibitor guards, so a cancel written in that window sat
  unread while the shutdown, reboot or suspend still ran. The channel and the
  state are now read once more immediately before the action: a cancel makes the
  daemon stay IDLE, and a re-armed timer makes it re-evaluate instead of firing.
  `tests/test_cancel.sh` still passes, including the last-second case.

## 3.0.1 — the lock decides

- `daemon-stop` no longer trusts the pid file. A daemon killed with SIGKILL
  leaves its number behind, and the kernel eventually hands that number to
  another program of the same user — which `daemon-stop` then signalled. Now
  the process that holds the daemon's `flock` is the only one that gets a
  signal; a stale or missing pid file is repaired from the lock holder instead
  of being believed. `tests/test_stale_pid.sh` reproduces the old kill and
  fails on the old code.

## 3.0.0 — the dial

The popup is an instrument now: a ring you drag, scroll or type into, with the
presets around it and seconds on the menu.

**Time input**
- Wheel anywhere in the popup: ±1 minute a notch, ±5 with Shift. On the bar
  icon: ±5 and ±15 without opening anything.
- The ring drags relatively — one turn is an hour, Shift is the fine gear —
  and no longer jumps to where the press landed.
- Two boxes for minutes and seconds with the colon printed between them;
  `0` + `40` is forty seconds, and the daemon learned `set-secs` for it.
- Six presets around the dial, three a side.

**Look**
- The aperture is gone; the dial carries a metal knob, a two-tone arc, a
  minute scale and a figure that fits by construction.
- Caption inside the ring, two lines, demi-bold; the hint names the gestures.
- Every colour from the theme; nothing literal.

**Under the hood**
- `Panel.qml` split: the popup body lives in `PopupContent.qml`.
- Tests: 19 gesture checks, 9 layout checks, 17 suite files, 27 acceptance
  checks — all green. The layout gate compares coordinates, so an off-centre
  element fails the build instead of shipping.
- Audit fixes: a dead ring drag, a settings heredoc that a webhook URL could
  break, an unrotated log, world-readable state files.

## v3 stage 14 — the wheel is the fast path

- Wheel over the dial: a notch is a minute, Shift is five. `WheelHandler`
  never received a single event in this window (proven: 431 events logged,
  all from the bubbling path), so the wheel rides on a handler over the whole
  popup, which catches what bubbles up from whatever is under the pointer.
  The count is reported by `debugWheelCount()`.
- When the popup has to scroll (a long tray), that handler steps aside and
  the wheel scrolls the list again.
- The wheel already worked on the bar icon (±5, Shift ±15) without opening
  the popup — that stays.
- `+`/`-` (and `=`/`_`) on the keyboard do the same as a notch, next to the
  existing "type the minutes" path.
- The hints now name the wheel first (en/ru), in both IDLE and ACTIVE.
- `debugWheelCount()` reports how many wheel events the dial has seen, so the
  gesture can be proven without guessing.

## v3 stage 13 — the audit pass

- **The ring drag was dead**: the handler read `root.value` (a property that
  does not exist) and then used an `m` it never computed, so every drag threw
  a ReferenceError and the value never moved. Drag state now lives on the
  root (`dragBegin`/`dragTo`), and three tests drive the same code.
- Hover indent read `parent.hot` on a MouseArea (no such property): the 2 px
  shift never happened. Ids now.
- The pause glyph sized itself from `parent.barW` inside a Repeater — fragile
  scope; it reads `root.iconSize` and is a touch thicker.
- The `service` id shadowed a member property: renamed `timerService`.
- `root.tick` stood alone as a dependency statement (no effect): a real `if`.
- `var` in block scope (hoisted) became `let`/`const`.
- The log had no rotation (it would grow for months): 256 KB, one previous.
- State files were world-readable: `umask 077` and 0600 on the files.
- Settings were written through a heredoc with raw JSON, so a webhook URL
  containing a quote, a newline or `SETTINGSEOF` could corrupt the file. Now
  base64 (`Qt.btoa` → `base64 -d`); verified with
  `http://x/a'b"c SETTINGSEOF\nline2`.
- The card-shot check was an inline Python heredoc that failed spuriously
  (PIL's `_imaging` import broke intermittently in the venv). Replaced with
  `tools/card_check.sh` (ImageMagick): centre against all four corners,
  prints the delta (27.2 / 68.7 / 22.3 / 71.4 of 255).
- acceptance: 27 checks, 0 failed.

## v3 stage 12 — everything on the dial's axis

- The exact input is centred: the row sized itself to 62 % of the plate and
  packed its children to the left, which put the boxes 14 px off the dial.
  It now takes its own width and sits on the axis (measured: cx 199 of 199).
- The action row was 4 px wider than the column: the close key is 34 px and
  the segments were computed against 30. The segments now take what the row
  has left, so the row ends exactly at the edge.
- The layout walker allows 4 px of paint slack: a key's halo is drawn 3 px
  outside its box, which is glow, not overflow.
- `debugGeom()` reports the dial, the input, the hint and both preset
  columns in the column's own coordinates, so an off-centre element is a
  number, not an opinion.
- `tests/test_layout.sh`: 9 checks — dial/input/hint on the axis, presets
  mirrored, and no overflow in idle, active, repeat, more and history.
  Wired into acceptance (24 checks).
- The hint now says what the ring does (en/ru).

## v3 stage 11 — no colon to type, a ring that does not jump

- The exact input is two boxes, minutes and seconds, with the separator
  printed between them: Tab or a click moves across, ↑/↓ steps a value,
  Enter or ▶ starts. Nothing to remember, no colon to hunt for.
- The ring drags **relatively**: the value moves with the hand from where the
  press landed instead of jumping to the cursor. One turn is 60 minutes
  (6° a minute), Shift is the fine gear at 12 minutes a turn.
- The wheel over the ring is ±1 minute, Shift ±5 — the keyboard-free way to
  nudge when the hand is already on the mouse.
- The hint says what the ring does: "Drag the ring · Shift for fine · wheel
  ±1 min" (en/ru).

## v3 stage 10 — exact time, finer dial

- The caption inside the ring wraps to two lines inside 74 % of the dial, at
  body size and demi-bold, so "Power off on a timer" no longer crosses the arc.
- The figure is demi-bold at 26 % of the dial and still fits by construction:
  `11:59:58` shrinks instead of spilling out.
- Dragging the ring now covers 0–120 min instead of 0–720: one minute per
  three degrees, which is what a hand can actually aim at. Longer times come
  from the wheel (Shift ±15) and the presets.
- New exact field under the dial: `1` is a minute, `1:30` and `30s` are
  seconds, Enter or ▶ starts. Backed by a new `set-secs:` daemon command
  (5 s – 24 h) and `control.sh set-seconds`, so a 30-second timer is real.
- The aperture is gone; 15/30/45/60/90/120 sit around the dial, three a side.

# Changelog

All notable changes to this plugin are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/), and the
project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased] — 3.0 «Свеча», stage 1

The spec lives in `TZ-v3.md`; it was assembled from five independent reviews
(design, architecture, ideas, critique, second opinion) and the measurements in
`tools/acceptance.sh`.

### Added — stage 4: the HUD dial and smart conditions

- **The ring is a HUD now.** Its colour is interpolated from `accent` to
  `urgent` by how much time is left, the bloom is stronger, and inside the last
  minute the whole dial breathes (1.2 %, 1 s) unless reduced motion is on. The
  centre carries the action's own glyph above the figure, and the candle is a
  burnt stump in IDLE instead of a whole unlit candle.
- **Dragging while a timer runs is a delta**, not an absolute angle: the
  caption says `+20 мин к выключению` and the deadline moves instead of the
  countdown restarting from a new value.
- **The preset row, the number field and the relative/absolute switch are
  gone.** The dial covers 1–720 in one gesture, the wheel covers ±5 from the
  bar, and digits typed on the popup set the minutes directly (`4` `5` → 45).
- **Hold the bar icon for 500 ms to cancel**: an arc fills around the mark
  while the hold lasts, and a short click still opens the popup. Right-click
  opens it too (the old right-click-cancel was invisible and conflicted).
- **`waitForProcesses`** — the action waits up to 10 minutes while any named
  process runs (exact names; the daemon's own loop sleep is excluded), and the
  state carries `waiting for: <name>`.
- **`webhookUrl`** — a POST with `{"plugin","action","at"}` after the action,
  capped at 5 seconds, in the background.
- **`ambientFade`** (off by default) — in the last `fadeMinutes` the screen
  dims to 55 % and the sink volume drops to 60 %, both restored on cancel or
  pause; the original values are saved first, so a crash still leaves a file
  to restore from.

### Verified

- `waitForProcesses`: with a `sleep` running, a 1-minute timer stayed
  `ACTIVE` / `waiting for: sleep` past its deadline and fired once the process
  ended.
- Webhook: a local HTTP server received
  `{"plugin":"shutdown-timer","action":"poweroff","at":…}`.
- Ambient fade: brightness 96000 → 52800 during the window, back to 96000 on
  cancel.
- Digits: `4` `5` → `customMinutes: 45`; `tools/acceptance.sh` 22/22.

### Added — stage 3: two gestures the ecosystem does not have

- **A wheel on the bar icon sets the time without opening the popup.** ±5
  minutes, ±15 with Shift. In IDLE it stages the value and the tooltip says
  what the click will start; while a timer runs it moves the deadline and the
  bar shows the new figure. No other bar widget in Omarchy answers the wheel.
- **A click on the dial starts the timer** when nothing is staged. The ring's
  `MouseArea` used to swallow that click silently.
- `debugWheel "±n"` — the same code path the handler calls, provable from a
  script (`30 → 35 → 20`, and `30 → 40` while running).

### Added — stage 2: the focus dial, merged

- `HeroRing.qml` — the dial from the focus (pomodoro) plugin: a sixty-tick
  minute scale, a bloom, a lit head that pips outward on start and pause, and
  the ring itself as an input. Dragging around the dial sets the minutes
  (drag, not click — a click stays with the owner). All colours are tokens;
  the plugin it came from hard-codes violet.
- The hero is a lit plate: a surface gradient, an accent wash, one pixel of
  specular on the top edge, the dial with the figure on its axis and the
  candle standing under the figure.
- The overlay speaks the same language: the same plate, a gauge with a lit
  head instead of a hairline, Cancel as a filled urgent key, `+5` as a quiet
  pill. It no longer draws `00:00` — the figure reads the real remainder for
  `ACTIVE`/`PAUSED`, the card waits for the first state, and a window summoned
  with nothing to count down closes itself.
- `debugDial "x,y"` — the scrub's angle math, provable from a script
  (top 0, right 180, bottom 360, left 540 of 720).

### Added — stage 1

- `CandleTimer.qml` — the countdown drawn as a candle: wax shrinks with the
  time left, the flame shortens, a halo makes it read as a light source, and
  `blowOut()` kills the flame in 200 ms. Shapes and theme tokens only, no
  effects module, no literal colour.
- `Key.qml` — one machined key with four roles (`primary`, `selected`,
  `ghost`, `danger`), a one-pixel light edge on top and a shade below, a
  90 ms press, and a cursor outline that does not repaint the key.
- `TZ-v3.md` — the v3 spec: measured problems, the «Свеча» direction, the
  visual system, the popup composition, acceptance criteria and the stages.

### Changed

- **The bar mark closes its ring as the timer runs.** The canonical 70°
  opening narrows to 8° with the remaining fraction, so the mark itself is
  the progress indicator at 16 px — one parameter, no extra element.
- **The popup is a hierarchy, not a form.** Action is a row of four segments
  instead of a dropdown, the hero (candle + figure) is the largest object,
  the three escape hatches are worded keys, presets are one row of chips,
  the time is one field with a mode switch, and schedule/more/history live in
  a tray that opens in place. The launch key is always above the fold:
  `contentHeight` 387 px against 720 before, `scrolls: false`.
- The figure in the popup is `max(44, width × 0.15)` px — it used to be
  31 px of ink while the decorative icon was 46.
- The bar figure is 11 px (`bodySmall`) instead of the 10 px caption, which
  was below the plugin's own minimum.
- Right-click cancels `COUNTDOWN_SCHED` too, not only `ACTIVE`, `COUNTDOWN`
  and `PAUSED`.
- `tools/acceptance.sh` accepts the 11 px label width and any bar section.

### Verified

- `tools/acceptance.sh`: 22 passed, 0 failed.
- `debugOverflow`: `count: 0`; `debugLayout`: `scrolls: false`.
- Screenshots of IDLE and ACTIVE at 2×, bar mark at half a timer.

## [2.2.1] — 2026-10-29

### Fixed

- **A damaged `settings.json` no longer kills the daemon.** Numeric settings
  land straight in `$(( ))`, and a bare name there is fatal under `set -u`: a
  hand-written `"notifyEarlyMins": "abc"` ended the process on the next reload
  (`abc: unbound variable`), and the widget restarted it straight into the same
  crash — with a pending shutdown lost. Every numeric setting is now validated
  and clamped to the range the manifest and `Service.qml` already document
  (early warning, overlay seconds, snooze step, snooze limit, battery
  threshold): a string falls back to the default, an absurd number is clamped
  instead of obeyed. `tests/test_state_files.sh` damages all three state files
  (settings, state, schedules) and proves the daemon survives the damage, keeps
  its documented ranges, and still arms, snoozes and cancels afterwards.
- `suspend`/`hibernate` no longer fail silently: if neither `systemctl` nor the
  Omarchy helper works (no resume device, no logind seat), the log says so
  instead of the timer just going back to IDLE.

## [2.2.0] — 2026-10-29

Hardening pass after the review: the daemon can no longer be killed by a
malformed command, and the bar mark is optically matched to its neighbours.

### Added

- **The README screenshots are generated, not hand-made.** `tools/screenshots.sh`
  captures every surface (five bar states, popup, overlay, vertical bar) live on
  both themes and builds `states.gif` from them. `tools/card_bbox.py` finds a
  card by its own frame, and `tools/frame_check.py` proves the finished crop
  really frames it — a capture in the wrong coordinate space still looks fine
  and was shipping the desktop behind the popup. One capture is cut, never two,
  so the measured box and the pixels cannot drift apart mid-shot.
  `tools/acceptance.sh` runs the same check on the committed images.

### Fixed

- **A malformed control line no longer kills the daemon.** The control channel
  is a plain file any process in the session can write, and the daemon used to
  evaluate it unchecked: `set:abc:poweroff` reached `$((abc * 60))` and, under
  `set -u`, ended the process — taking the user's scheduled shutdown with it.
  The daemon now validates every command (minutes 1..1440, action whitelist,
  `HH:MM` range, snooze count, schedule id charset and weekday 1..7) and logs
  the rejection instead of dying. Covered by `tests/test_input.sh`.
- **A schedule id with a regex metacharacter** (`.*`) was used as a `grep`
  pattern on removal and deleted every schedule; ids are now plain
  `[0-9A-Za-z]+`.
- **The state badge cut itself out in black**, which read as dirt around the
  mark on a light bar. The badge is now outlined in the surface it is painted
  on (bar or popup background), so it reads as a clean notch on both themes.
- Deprecated QML signal-handler parameters (`onChanged:`/`onModified:` using
  the injected `value`/`code`) replaced with formal parameters; the Dropdown
  used a non-existent `onValueChanged` and is now on its real `changed`.

### Changed

- **Bar mark sized by painted ink, not by box.** The Nerd Font glyphs beside
  the widget paint 11–12 px inside the 16 px icon canvas; the mark now uses the
  same canvas and paints ~12 px, so it no longer overpowers the row. The stroke
  and the state badge scale with the slot, and the widget takes exactly one
  27 px icon slot when idle (the label gutter only exists while the countdown
  is on screen).
- `Shape.CurveRenderer` for the mark: the ring is anti-aliased instead of
  stair-stepped at bar size.

## [2.1.0] — 2026-10-28

Icon pass: the mark is rebuilt as a stroked path and the store icons get proper
corners.

### Changed

- **Bar mark** is a single stroked ring + stem with round caps instead of four
  stacked copies (shadow, two bevels, gradient body). The copies blurred into
  each other at a 14 px slot — the ring's counter closed up and the mark read as
  a smudge next to the crisp glyphs either side of it. One draw per state now,
  and the stroke weight scales with the slot so it never goes hairline or fat.
- **Store icons**: squircle corners (30 % of the side) instead of a nearly
  square 8 %, a brighter three-stop gradient and a rounded, thicker power mark,
  so the tile still reads at the ~48 px the store renders it at.
- Icons moved out of the fully dimmed state: the mark draws at full strength,
  which is what made it look washed out beside its neighbours.

## [2.0.0] — 2026-10-28

Reliability release: the timer can now always be cancelled, state survives
restarts, and the whole plugin speaks two languages.

### Added

- **Cancel from anywhere**: `Esc` or the button on the full-screen countdown,
  right-click on the bar widget, and the `control.sh cancel` CLI — all take
  effect even in the last second, and the overlay closes itself.
- **Countdown overlay**: large monospace countdown, progress bar, **Cancel**
  and **+5 minutes**; `Enter` postpones, `Esc` cancels.
- **Snooze limit**: a timer cannot be pushed back forever (default 3 times).
- **Pause / resume** that keeps the exact remainder.
- **Absolute time** (`HH:MM`) and **repeating schedules** per weekday
  (`once` / `daily` / `weekdays` / `weekends`), manageable from the popup and
  from the CLI.
- **Conditions**: low-battery guard (switch to a safer action instead of
  powering off) and wait-for-inhibitors before firing.
- **History** of the last runs with the outcome (`executed` / `cancelled`).
- **Languages**: `auto` (system locale), `en`, `ru` — applied to the popup,
  the overlay, notifications and the CLI.
- `control.sh status --json` and `control.sh get-state` for scripting.
- Keyboard navigation of the popup (arrows + Enter + shortcuts) and a
  `debugCursor` IPC probe for it.
- Contrast guard: popup/overlay text auto-clears 4.5:1 on any theme.
- `reducedMotion` setting for the pulsing icon and progress easing.
- **Dry run / override**: a live switch (`control.sh override`, or the popup
  toggle) that logs the action instead of running it, so an end-to-end firing
  no longer powers the machine off. Covered by `tests/test_override.sh`.
- Test suite in `tests/` (state machine, cancel paths, absolute time,
  schedules, daemon recovery, performance budgets).

### Changed

- The daemon is now the single source of truth for time; the widget only
  reads `state.json` and writes commands to `control`.
- A new timer always overwrites the previous one, without a dialog.
- Icon is drawn with four contours instead of a drop-shadow shader: exact
  bounds, no bleed into neighbouring widgets.
- Idle wakeups dropped from 1/s to ≤ 2/min (FIFO wakeup + `read -t`).

### Fixed

- A deadline that passes while the machine is suspended now opens the
  countdown window on wake instead of firing into a black screen.

- State is restored after `kill -9` — an overdue timer opens the countdown
  window instead of firing silently.
- `TERM` now actually terminates the daemon (the handler used to fall back
  into the main loop).
- `HH:MM` in CLI/schedules is no longer split on its own colon.
- Weekday codes outside 1–7 no longer abort `schedule list`.

## [1.0.0] — 2026-10-27

- First working plugin: presets, custom minutes, four actions, live bar
  label, early notification.
