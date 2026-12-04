# Review response — no state on disk, no power action (2c02d97)

**Finding (4 Dec 2026):** Medium — `daemon.sh:341–359,387–404,893–903,950–960`
still proceeds if the state write or rename fails. The previous timer can
survive and fire again after restart, and the cache can report success on a
retry before any write has committed. Require successful persistence before
power dispatch and update the cache only after the write succeeds.

**Confirmed.** `write_state` set `state_line="$line"` **before**
`printf > "$STATE_FILE.tmp" && mv`, so the cache described an attempt, not a
commit; and no caller checked the function's status. Consequences, both real:

- with the state directory read-only, the power action still ran and the disk
  kept the old `COUNTDOWN`/`ACTIVE` with a past target — a restart restored it
  and fired again;
- once the directory was writable again, the retry matched the stale
  `state_line` and `write_state` returned 0 without writing anything: the cache
  reported a success that never reached the disk.

Reproduction: `tests/test_persist_failure.sh` makes the state directory
read-only (`chmod 500`) 1.5 s before a 6 s deadline, then writable again. On
`2c02d97` it fails 5 checks: the action fires while the state cannot be
persisted, the state is left `COUNTDOWN`, and a restart fires 4 times. On 3.0.8
all 9 checks pass: no action until the write commits, then exactly one, `IDLE`
on disk, no second fire after restart.

**Fix.** `write_state` updates `state_line` only after the temp write **and**
the rename have succeeded, and returns non-zero otherwise. Both firing branches
call `consume_one_shot`, which writes the consumed `IDLE` state and only
returns success when that state is on disk; on failure the action does not run,
the daemon retries on the next tick, and the refusal is logged at most once a
minute. `set_state` now propagates the write status.

**Verification.** `tests/test_persist_failure.sh` 9/9 (read-only window, retry,
one fire, no resurrection), full `tests/run_all.sh` ALL GREEN (20 test files),
`tools/acceptance.sh` 28/28, `qmllint` 0 errors, `omarchy plugin validate`
clean, CI green on the release commit. README (all four languages) states that
a one-shot fires only after the consumed state is on disk.

**Files:** `daemon.sh`, `manifest.json` (3.0.8), `CHANGELOG.md`, `README.md`,
`README.ru.md`, `README.ja.md`, `README.zh.md`,
`tests/test_persist_failure.sh` (new), `docs/review-2c02d97-persist.md`
(this file).
