# Review response — the fire decision and the lock (e7f6a82 → 3.0.20)

Two rounds of findings, all reproduced and closed:

1. the identity check before firing was a **check-then-write** (redteam, on `1f71582`);
2. a **disable/removal after `final_gate()`** could still run the power action
   (redteam, on `1f71582`);
3. `flock` was an **undeclared hard dependency**, and its absence looked like a
   healthy start (redteam, on `e7f6a82`);
4. `flock` locks **inodes, not pathnames**, so a replaced `state.lock` could let
   two processes hold "the" lock (redteam, on `e7f6a82`).

Findings 1 and 2 are shipped in **3.0.18** (`1ff3dd3` + `e7f6a82`); finding 3 in
**3.0.19** (`8d11dca`); finding 4 in **3.0.20** — 3.0.19 attacked it with a file
lock, which only narrowed the window.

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

## 5. Deliberately not changed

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
| `tests/test_persist_failure.sh` | 9/9 — a read-only state dir still fails closed and reports the write |
| `bash tests/run_all.sh` | `SUITE: ALL GREEN (40 files ran, 0 skipped)` |
| `bash -n daemon.sh control.sh write-settings.sh` | clean |
| `shellcheck daemon.sh control.sh write-settings.sh` | clean |
| `omarchy plugin validate .` | clean |

**Files:** `daemon.sh`, `control.sh`, `README.md`, `README.ru.md`,
`manifest.json` (3.0.20), `CHANGELOG.md`, `tests/test_consume_atomic.sh`,
`tests/test_do_action_guard.sh`, `tests/test_lock_fail_closed.sh`,
`tests/test_flock_missing.sh`, `tests/test_lock_mutual_exclusion.sh`,
`tests/test_lock_late_swap.sh`, `docs/review-e7f6a82.md` (this file).
