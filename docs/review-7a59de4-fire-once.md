# Review response — a one-shot fires once (7a59de4)

**Finding (4 Dec 2026):** Medium — `daemon.sh:748–779,893–899,946–952`
dispatches the power action before recording that the one-shot was consumed.
Shutdown or reboot can stop the daemon in that window, leaving an expired timer
to fire again on startup. Persist consumption before dispatch.

**Confirmed.** The daemon wrote `IDLE` *after* `do_action`. A poweroff or
reboot stops the user session while the daemon is still inside `do_action`; its
trap runs `cleanup`, which keeps the state it reads (it only rewrites `IDLE`
when the state is already `IDLE`), and `state.json` still holds the past
target. On the next boot the daemon restores it — `restored overdue ACTIVE as
COUNTDOWN` — and fires again after the window. For `reboot` that is a reboot
loop; for `poweroff` a poweroff loop. The COUNTDOWN branch had the same order:
`append_history`/`do_action` before `set_state IDLE`.

Reproduction: `tests/test_fire_once.sh` on `7a59de4`. An override records the
action and SIGKILLs the daemon inside `do_action` — the strongest version of
"the machine stopped us in that window", no cleanup trap at all. On the
reviewed commit it fails 7 checks: the state after the kill is `COUNTDOWN`
(`ACTIVE` in the other branch), a restart fires a second time, and history has
two `executed` lines. On 3.0.7 the same test is 11/11: one dispatch, `IDLE` on
disk, nothing restored, one history line.

**Fix.** `set_state "IDLE" "$local_action" 0 "$target_time" …` now runs before
`append_history`/`do_action` in both branches; the COUNTDOWN branch captures
the previous status for its log line (`from $from_status`). At-most-once: if
the action itself fails, the timer is consumed and the user re-arms — the right
trade for a power action, and the only order in which a shutdown cannot
resurrect the timer.

**Verification.** `tests/test_fire_once.sh` 11/11 (both branches), full
`tests/run_all.sh` ALL GREEN (19 test files), `tools/acceptance.sh` 28/28,
`qmllint` 0 errors, `omarchy plugin validate` clean, CI green on the release
commit. README (all four languages) states the at-most-once rule in "Safety".

**Files:** `daemon.sh`, `manifest.json` (3.0.7), `CHANGELOG.md`, `README.md`,
`README.ru.md`, `README.ja.md`, `README.zh.md`, `tests/test_fire_once.sh`
(new), `docs/review-7a59de4-fire-once.md` (this file).
