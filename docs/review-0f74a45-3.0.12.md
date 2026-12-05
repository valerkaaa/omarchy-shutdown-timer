# Reviewer findings on 0f74a45 — fixes in 3.0.12

Three findings from the reviewer on the 3.0.11 target, plus one defect found
while verifying them, plus a test-harness safety fix. Each finding has a test
that fails on `0f74a45` and passes now.

## 1. An older shutdown could re-arm after a newer Cancel

`daemon.sh` `drain_control`, `request_state`, startup order.

`request_state` correctly kept a command whose request reached neither the
journal nor the state, but `drain_control` returned that file to the queue and
**kept draining the files behind it**. A newer command was therefore applied
first, and the older one landed last: an older arm could overwrite a newer
cancel. The startup path also called `drain_control` before `load_pending`, so
the journal was not in place during that first pass.

Fix: the queue stops at the first command that is not durable (its file is
returned and the drain returns non-zero), so order is preserved and the user's
last intent wins. `load_pending` now runs before `drain_control` at startup.

Test: `tests/test_retained_order.sh`. Scenario A (a retained arm must block a
newer cancel behind it) fails 2 checks on `0f74a45`. Scenario B (a journalled
cancel is applied before the queue at restart) passes on both versions and is
kept as a regression check, not as proof of the bug.

## 2. A spent `once` schedule could fire again

`daemon.sh` `check_schedules`.

A `once` row that fired but could not be removed keeps its stamp. The guard was
`[[ "$last" == "$today" ]] && continue`, which compares the stamp with *today*:
on the next day `last != today` and `days == once`, so the row fired again.

Fix: a `once` row with any firing stamp (`!= "-"`) is spent, whatever the date.

Test: `tests/test_once_stale.sh`. On `0f74a45` it reproduces the second firing
(`schedule stale1 fired` → `firing poweroff`); green now (6/6).

## 3. The settings writer never committed

`Service.qml` `writeSettingsProc`, new `write-settings.sh`.

Quickshell's `Process` keeps its stdin open and exposes no method to close it
(the type has `write()` only). The writer read stdin until EOF (`cat > tmp`), so
it never finished: the `mv` never ran, and `onExited` never fired — the settings
were lost silently and the retry never happened. Early write failures also
retried with no limit.

Fix: the payload travels as an argument to `write-settings.sh`, which commits
atomically (`mktemp` + rename, no stdin). Failed writes retry at most five times
and then set `settingsFailed` instead of spinning.

Test: `tests/test_settings_writer.sh` holds stdin open. The old inline command
hangs (rc=124, nothing committed); the new writer commits, preserves the payload
byte for byte, and reports an unwritable state dir with a non-zero exit.

## 4. The minute box stopped at 12 hours (found while verifying)

`PopupContent.qml`, `Panel.qml`.

The dial, the presets and the daemon accept up to 1440 minutes (24 h), but the
popup's minute box capped typing at 720 and accepted three digits, and the
panel's typed-minutes path reset on a fourth digit. `1440` could not be entered.

Fix: both paths accept four digits and clamp at 1440.

Test: `tests/test_exact_fields.sh` checks 1440 is reachable (starts 86400 s) and
that 1500 is refused.

## 5. A live test could leave a real power action armed (safety)

`tests/test_exact_fields.sh`, `test_gestures.sh`, `test_layout.sh`.

The live-widget tests arm real timers on the live state. `test_gestures` and
`test_layout` already forced `override echo`; `test_exact_fields` did not. Killed
mid-run (SIGKILL skips the trap) it left a real timer armed, which later fired —
this is what rebooted the machine on 2026-12-04 (`daemon.log`: `firing reboot
(from COUNTDOWN)`, journal: `System is rebooting`).

Fix: all three live tests force `override echo` for the whole run and clear it on
a clean exit, so a killed test can only ever fire `echo`. `open_focus` also
retries until a box really has focus (it used to flake about half the time).

## Verification

- `tests/run_all.sh`: 30 files, all green.
- `tools/acceptance.sh`: 28 passed, 0 failed.
- `omarchy plugin validate`: clean. `qmllint`: 0 errors.
- Each new test was run against `0f74a45` to confirm it fails there.
