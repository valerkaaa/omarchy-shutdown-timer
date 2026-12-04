# Review response — removal left the daemon armed (004310f)

**Finding (4 Dec 2026):** Medium — `control.sh:89–99`, `Service.qml:332–352`,
`README.md:160–168` at `004310fbf0212587566db3296a3193b14795c717`: normal
removal can leave the detached daemon and an armed shutdown or reboot running
after the widget disappears.

**Confirmed.** Reproduced on the reviewed tree before any change: a scratch copy
of `004310f` was started, a poweroff was armed for 8 s, the plugin directory was
deleted one second later. Eight seconds after the deletion the daemon logged
`firing poweroff`, ran the action through the test override, and recorded
`executed poweroff` in `history.tsv`. The daemon was still alive after its files
were gone. On a real install that is a poweroff with no widget, no overlay and
no obvious way to cancel.

**Why it happened.** `omarchy-plugin-remove` (lines 95–115 of the installed
script) only disables the plugin in the shell and then deletes the directory
(`rm -rf` for a git-managed plugin). The plugin manifest schema has no
`pre-remove` or lifecycle key, and `omarchy-shell` merely unloads the QML. The
daemon is started detached on purpose — `nohup bash daemon.sh &` in
`ensure_daemon` — so it survives the shell reload that follows a removal, holds
the lock, and keeps counting down against the state file. Nothing in the daemon
ever checked whether the plugin it belongs to still exists, and `README.md`
described removal as safe while its runtime state was "left behind on purpose".

**Fix — the guarantee lives where the evidence is, not in a hook that does not
exist:**

1. `daemon.sh` resolves its own directory at startup (`PLUGIN_DIR`) and checks
   it (a) at startup, (b) on every pass of the main loop, (c) as the first
   check in `final_gate()`, i.e. after the battery/process/inhibitor guards and
   immediately before `do_action`. Once the directory is gone the daemon writes
   `IDLE`, closes the overlay, restores the ambient fade and exits. An armed
   timer is noticed within a second (the loop wakes every second while a timer
   runs); an idle daemon now wakes every 60 s instead of 600 s, which also caps
   how long a removed daemon can hold the lock.
2. `control.sh uninstall` (alias `disarm`) is the documented clean path before
   `disable` or `remove`: it sends `cancel` through the daemon, waits for the
   state to become `IDLE`, stops the daemon, and only reports success when the
   lock is free. If the daemon refuses to die, it is killed and the command
   still verifies the lock before returning 0.
3. `daemon-stop` no longer prints `daemon stopped` before the process is gone:
   SIGTERM, up to 5 s of confirmation, SIGKILL as a fallback, then a lock check.
   `ensure` replaces a daemon whose script path no longer exists (a copy removed
   and re-installed elsewhere) instead of treating it as this installation's
   daemon. `send` ensures the daemon first, so a widget that talks through the
   raw channel cannot arm a timer into a dead daemon after a stop.

**Why not QML.** `Service.qml:332–352` starts the daemon in
`Component.onCompleted`. A matching `Component.onDestruction` would look like a
removal hook but is not one: the shell destroys and recreates every plugin
object on each `omarchy-shell` restart or reload, and the daemon exists
specifically so a timer survives that. Killing the daemon there would disarm
real timers on every UI restart. The QML file therefore documents the contract
instead of pretending to implement it.

**Proof.** `tests/test_remove.sh` (isolated `XDG_STATE_HOME`, copies of the
plugin in a scratch dir, `ACTION_OVERRIDE=echo`):

```
ok   timer armed for 120 s
ok   daemon exited after its plugin directory was removed
ok   timer disarmed to IDLE
ok   the log says why the daemon left
ok   no power action fired after removal
ok   daemon lock released
ok   daemon reached the final checks
ok   daemon exited after a removal inside the final checks
ok   the final gate refused to fire a removed plugin
ok   the log names the removal as the reason
ok   state is IDLE after the gate refused
ok   a re-installed copy got a daemon of its own
ok   the daemon runs the re-installed copy, not the removed one
ok   uninstall reports a disarmed timer and a stopped daemon
ok   uninstall stopped the daemon
ok   uninstall left the state IDLE
ok   lock is free after uninstall
-- removal: 17 passed, 0 failed
```

The second scenario widens the last-moment window deterministically with a
`pgrep` shim that sleeps only while the daemon reports `COUNTDOWN` (the same
technique as `test_pause_final_gate.sh`), deletes the directory inside that
window, and asserts that neither the log nor the override file records a fire.

**Also fixed while verifying:** `tests/test_state_files.sh` waited only for the
word `COUNTDOWN` after a SIGSTOP/SIGCONT wake. The test itself had already put
`COUNTDOWN` into `state.json` by rewriting `targetTime` to two seconds ahead,
so on a loaded machine it read the old window and failed with a negative delta
(one run in three here). It now waits for the window the daemon actually opens
(status and a target in the documented range), which is what the assertion
always meant. `tests/test_gestures.sh` had the same class of race in the
"wheel while running" check: a fixed 1 s sleep after `control.sh set 30` (the
widget's poll interval) let the wheel read the previous timer's base — 35
instead of 40 on two runs in three. It now waits for the widget's own
`timeLeft`. `tests/run_all.sh` refuses to start a second concurrent suite,
because two suites drive the same live widget and produce reds that are not
defects.

**Files:** `daemon.sh`, `control.sh`, `Service.qml` (comment only),
`README.md`, `README.ru.md`, `README.ja.md`, `README.zh.md`, `CHANGELOG.md`,
`manifest.json` (3.0.5), `tests/test_remove.sh` (new),
`tests/test_state_files.sh`, `docs/review-004310f-removal.md` (this file).
