# Review response — the fire decision and the lock (e7f6a82 → 3.0.20)

Two rounds of findings, all reproduced and closed:

1. the identity check before firing was a **check-then-write** (redteam, on `1f71582`);
2. a **disable/removal after `final_gate()`** could still run the power action
   (redteam, on `1f71582`);
3. `flock` was an **undeclared hard dependency**, and its absence looked like a
   healthy start (redteam, on `e7f6a82`);
4. `flock` locks **inodes, not pathnames**, so a replaced `state.lock` could let
   two processes hold "the" lock (redteam, on `e7f6a82`);
5. the state **directory could be moved** between the last check and the write,
   so the consumed state landed in the replacement (redteam, on `eb150ef`);
6. **`uninstall` printed "timer disarmed" without confirming it** (maintainer,
   comment 7656256167, on `eb150ef`);
7. **the overlay closed on a snooze the daemon could refuse** (maintainer,
   19:21, on `333c1cf`);
8. **the overlay's `control.sh` path was relative**, so the confirmed snooze
   path exited 127 in a live shell (verifier, on `29d2c24`).

Findings 1 and 2 are shipped in **3.0.18** (`1ff3dd3` + `e7f6a82`); finding 3 in
**3.0.19** (`8d11dca`); finding 4 in **3.0.20** — 3.0.19 attacked it with a file
lock, which only narrowed the window; findings 5 and 6 in **3.0.21**, held
locally while #18043 waits for the maintainer.

## 1. Check-then-write around the timer identity

**Broken (3.0.17).** `consume_one_shot()` read `state_identity()`
(`status|action|targetTime`) and wrote `IDLE` a few instructions later
(`daemon.sh:429–446` on `1f71582`). Any writer of `state.json` in that gap had
its timer erased, and the action captured for the *old* timer was dispatched.

**Reachable writer.** In normal operation the daemon is the only writer. The one
exception is `control.sh write_idle_state()` (the `uninstall` path, used when
`daemon_pid` found no daemon); the daemon can start between that liveness check
and the write, which is the race.

**Fix.** The read, the comparison and the write happen under the state lock
(`daemon.sh:477–527`), and both writers take it: the daemon's
`consume_one_shot()` and `control.sh write_idle_state()` (fd 8 there). A writer
that does not cooperate — a hand edit — is still refused by the identity check;
no file protocol can lock a text editor out, and the CHANGELOG says so.

## 2. Removal/disable after the gate

**Broken (3.0.17).** `plugin_removed`/`plugin_disabled` existed only in
`final_gate()`. Between the gate's approval and `do_action()` sit
`consume_one_shot()`, `append_history()` (a `tail` fork and a possible `mv`) and
the log line — the window was the whole history path, not "a few syscalls".

**Fix.** Both checks are repeated inside the locked step (`daemon.sh:542–551`)
and once more at the top of `do_action()` (`daemon.sh:972`). The honest claim is
a gap of a few syscalls between the last check and the power call: a filesystem
fact cannot be made atomic with the action itself.

**Not claimed:** zero window. If the plugin directory is removed in the
microseconds between the last check and `exec`, the action still runs.

## 3. `flock` as a hard dependency (3.0.19)

**Broken (`e7f6a82`).** With no `flock` on PATH the first `flock -n 200` exits
127 as "command not found"; `if ! flock -n 200` reads that as "another instance
holds the lock", logs a wrong reason and `exit 0`. The caller sees a healthy
start and no timer is served — a silent refusal. README claimed "nothing beyond
a stock Omarchy" without listing the package.

**Fix.** `daemon.sh:139` checks `command -v flock` before the singleton lock,
then **probes** it (`flock -n` on an fd on `/dev/null`), because a present but
broken binary fails the singleton lock exactly like a held one. Either failure
names the reason on stderr and in the log and exits 1. README (en/ru) lists
`flock`/`util-linux` as required.

## 4. Replaced `state.lock` (3.0.20)

**Broken (`e7f6a82`).** `flock` serializes inodes. A `state.lock` replaced
between the open and the lock gives two processes a lock each, on different
inodes, and both believe they own the state. A stale *file* left by `kill -9` is
not a problem — the kernel releases the lock with the process — the problem is
replacement of the pathname.

**First attempt (3.0.19, `8d11dca`) — not enough.** Compare owner, device and inode of
`fd 7` with the path after taking the lock and again immediately before the
`IDLE` write (`daemon.sh:555–562`). That narrows the window; it does not close
it. A swap landing after the last check and before `set_state` still splits the
lock — the daemon writes under the inode it holds while a second process locks
the fresh one at the path.

**Shipped fix (3.0.20).** The lock object is the **state directory**, not a file:
`exec 7<"$STATE_DIR"` + `flock -x 7` (`daemon.sh:477–527`), and `control.sh`
does the same on fd 8. A non-empty directory cannot be replaced by an atomic
rename the way a lock file can; it can only be moved, and moving it moves
`state.json` out of the agreed location for every writer at once, which
`state_lock_id_ok()` (`daemon.sh:467–474`) detects and refuses on. The window
between the last check and the write no longer exists, because the object that
is checked and the object that is locked are the same inode, and that inode
cannot be swapped by another process.

**Still open by construction:** the directory itself can be moved after the last
check and before the `mv` of the state write. That needs a trusted state
directory — `umask 077` plus the owner check — and it moves `state.json` for
everybody, so it is a different failure than a silent split lock.

## 5. The state directory moved under the lock (3.0.21)

**Broken (3.0.20).** With the lock on the directory inode, the remaining way to
split it is to move the whole directory: `mv state state.old; mkdir state`
between the last `state_lock_id_ok()` and the write. `write_state()` resolved
`state.json` by pathname, so the consumed state landed in the replacement
directory — which another process may be locking — and the action fired on a
decision taken against a directory that was no longer at the path.

**Fix.** The consumed state is written through the locked fd
(`state_io_dir="/proc/self/fd/7"`, `daemon.sh:568–583`): the write follows the
inode that was locked, not the pathname. Immediately after it,
`state_lock_id_ok()` runs again and a move refuses the action with
`the state directory was moved under the lock`. `control.sh write_idle_state()`
does the same through its own fd 8 and now checks the owner as well, so both
writers apply one criterion.

**Not claimed:** the rename still *happens* — the daemon refuses and logs; it
does not undo it. What is proven is that no power action follows a decision
taken against a directory that moved, and that the write cannot be redirected
into the replacement.

## 6. `uninstall` claimed a disarm it had not done (3.0.21)

**Broken (3.0.20).** `cmd_uninstall()` printed
`timer disarmed — nothing will fire after the plugin is removed`
unconditionally: both `write_idle_state` results were discarded (and under
`set -e` a failed one aborted the script with no message at all), and the
post-`daemon_stop` check fell through when the status was not `IDLE`. A busy
state lock or an unwritable state directory left `ACTIVE` on disk behind a
success line, and the daemon restores an `ACTIVE` timer on the next start
(`restored ACTIVE`) — the machine powers off after a "successful" removal.

**Fix.** `cmd_uninstall()` keeps the result of each attempt, re-reads the status
from the disk after `daemon_stop`, and prints the success line only when both
agree on `IDLE`; otherwise the documented `ERROR: could not disarm the timer
(state lock busy / state directory not writable) — the timer may still be armed
and will be restored if the plugin is reinstalled` goes to stderr and the
command exits 1. Nothing bypasses the lock and no state is deleted "just in
case": the refusal stays fail-closed and honest. The operation is serialized by
its own lock (`uninstall.lock`, `flock -n`), so a second concurrent call refuses
with `another uninstall is already running` instead of competing.

`tests/test_uninstall_honest.sh` covers the four cases — busy state lock,
read-only state directory, a second uninstall holding the lock, and a clean run
— and checks rc, stdout, stderr and the bytes of `state.json` in each. Red on
3.0.20 (`rc=1` with empty stderr, a raw `mktemp` error, and a second call that
printed the success line and rewrote the state).

## 7. The overlay closed on an unconfirmed snooze (3.0.22)

**Broken (3.0.21).** The overlay ran `control.sh send snooze:N`, which exits 0
as soon as the command is queued, and closed the window on that exit code. The
daemon can refuse a snooze — the limit is reached, or the state write cannot
land — so the Cancel button disappeared while the timer stayed armed.

**What was already honest.** `control.sh snooze N` itself returned non-zero on a
refusal, but by guessing: a fixed 0.4 s sleep and a comparison of `targetTime`.
That is a race, not an answer, and the overlay never called it.

**Fix.** `control.sh snooze` gives the request an id and waits for the daemon's
answer by that id; the daemon answers `ok` only after the new deadline is on
disk (the reply is sent by `apply_pending_request` after the commit, not when
the command was queued) and `refused limit` / `refused no-timer` /
`refused minutes` on every refusal; no answer is a failure. The overlay runs
that subcommand, keeps the window on a non-zero exit, shows the CLI's reason
above the buttons and leaves Cancel live.

**Not changed:** `send` stays queue-only — `cancel` uses it, and the daemon
closes the overlay itself once the cancel is committed.

`tests/test_snooze_honest.sh` (15 checks): limit reached, a state write that
cannot land (a directory where `write_state` wants its temp file), the accepted
case, and the overlay's code path. Red on `333c1cf` (3 checks: the reason is a
guess, the uncommitted case reports the limit, the overlay still uses `send`),
green here.

## 8. The overlay's control path was relative (3.0.22)

**Broken (3.0.21 and earlier).** `Overlay.qml` computed
`String(Qt.resolvedUrl("control.sh")).replace(/^file:\/\/+/, "")`: the `+` in
the regex strips *all* leading slashes, so `file:///home/…` became `home/…`. The
live shell runs from `/home/honor`, and `bash home/honor/…/control.sh snooze 5`
exits 127. It never showed before 3.0.22 because the overlay only used the
queue-only `send` path, whose fallback writes the command into `control.d` and
the daemon acts on it anyway — a wrong path was invisible.

**Fix.** The regex is `/^file:\/\//`, the same form `Service.qml` uses.
`tests/test_overlay_control_path.sh` extracts the expression from the file,
applies it to the plugin's own `file://` URL and requires an absolute path,
runs the overlay's argv from `/home/honor` (no 127, no "no such file"), and
requires the snooze to be answered by the daemon — the deadline must move, so a
silent queue write cannot satisfy it. Red on `29d2c24` (relative path, 127,
deadline unchanged), green after the fix.

## 9. Deliberately not changed

- **`generation` in `state.json`.** Two re-arms with the same status, action and
  deadline are indistinguishable, but firing either performs the same action at
  the same moment, so no wrong power action follows. The check is documented as
  "the timer the gate approved", which is what it proves.
- **All writes centralized behind one wrapper.** The daemon writes `state.json`
  from one process, one tick at a time; `control.sh write_idle_state()` is the
  documented exception and takes the same lock. The assumption is written next to
  `write_state()` (`daemon.sh:392–398`) rather than implied, so a new write path
  has to read it.

## Reproduction

Every window is held open deterministically; nothing depends on a sleep landing
in the right second.

| test | how the window is opened | red on | green on |
| --- | --- | --- | --- |
| `tests/test_consume_atomic.sh` | `flock` shim plays the writer that reached the lock first: it re-arms the timer with another action, then disables the plugin | `1f71582` | `e7f6a82`+ |
| `tests/test_do_action_guard.sh` | `tail` shim fires on the `executed` history row — exactly between the consumed state and `do_action()` | `1f71582` | `e7f6a82`+ |
| `tests/test_lock_fail_closed.sh` | state dir chmod 300: the lock fd cannot be opened while the log and the state write still work | design test for the directory lock | `3.0.20` |
| `tests/test_flock_missing.sh` | daemon started with a PATH holding only `mkdir date stat mv rm cat` | `e7f6a82` (exit 0) | `3.0.19` |
| `tests/test_lock_mutual_exclusion.sh` | the test holds the directory lock for 9 s while the deadline passes | `8d11dca` (fires while held) | `3.0.20` |
| `tests/test_lock_late_swap.sh` | `flock` shim replaces the old lock file on every attempt | `8d11dca` (refuses forever) | `3.0.20` |
| `tests/test_lock_dir_move.sh` | `flock` shim marks the lock; `rm` shim moves the state directory right before the temp write | `eb150ef` (the daemon fires) | `3.0.21` |
| `tests/test_uninstall_honest.sh` | the state lock is held by another process / the state dir is read-only / a second uninstall holds the lock | `eb150ef` (silent rc=1, raw `mktemp` error, a second success line) | `3.0.21` |

Actual failures on the pre-fix builds:

```
FAIL: the fire path never took the state lock — the identity check is still a
      check-then-write, not a compare-and-swap          [1f71582, test_consume_atomic]
FAIL: the action ran after the plugin was disabled in that window (poweroff )
                                                        [1f71582, test_do_action_guard]
FAIL: the daemon exited 0 without flock (it reported a healthy start);
      output: …/daemon.sh: строка 135: flock: command not found
                                                        [e7f6a82, test_flock_missing]
FAIL: the action fired while another process held the state lock (poweroff )
                                                        [8d11dca, test_lock_mutual_exclusion]
FAIL: the timer did not fire although the lock object is the directory, not the
      swapped file (fired: 'nothing')                   [8d11dca, test_lock_late_swap]
FAIL: the daemon fired after the directory was moved:
      2026-12-12 20:28:51 firing poweroff (from COUNTDOWN)
                                                        [eb150ef, test_lock_dir_move]
```

## Verification

| run | result |
| --- | --- |
| `tests/test_consume_atomic.sh` | all passed (9 checks) |
| `tests/test_do_action_guard.sh` | all passed (3 checks) |
| `tests/test_lock_fail_closed.sh` | all passed (4 checks) |
| `tests/test_flock_missing.sh` | all passed (3 checks) |
| `tests/test_lock_mutual_exclusion.sh` | all passed (5 checks) |
| `tests/test_lock_late_swap.sh` | all passed (4 checks) |
| `tests/test_lock_dir_move.sh` | all passed (5 checks) |
| `tests/test_uninstall_honest.sh` | 15/15 (busy lock, read-only dir, second uninstall, clean run) |
| `tests/test_exact_fields.sh` | 10/10, and three consecutive full suite runs under background load |
| `tests/test_persist_failure.sh` | 9/9 — a read-only state dir still fails closed and reports the write |
| `bash tests/run_all.sh` | `SUITE: ALL GREEN (42 files ran, 0 skipped)` |
| `bash -n daemon.sh control.sh write-settings.sh` | clean |
| `shellcheck daemon.sh control.sh write-settings.sh` | clean |
| `omarchy plugin validate .` | clean |

**Files:** `daemon.sh`, `control.sh`, `README.md`, `README.ru.md`,
`manifest.json` (3.0.21), `CHANGELOG.md`, `tests/test_consume_atomic.sh`,
`tests/test_do_action_guard.sh`, `tests/test_lock_fail_closed.sh`,
`tests/test_flock_missing.sh`, `tests/test_lock_mutual_exclusion.sh`,
`tests/test_lock_late_swap.sh`, `tests/test_lock_dir_move.sh`,
`tests/test_uninstall_honest.sh`, `docs/review-e7f6a82.md` (this file).
