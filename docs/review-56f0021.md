# Review response — an updated build, and a disabled widget (56f0021)

**Findings (4 Dec 2026):**

1. Medium — `control.sh:96–115` reuses the already running daemon on a normal
   same-path update. An upgrade from the listed version can keep the old daemon
   armed without the new removal check.
2. Medium — `README.md:179–184`, `daemon.sh:44–47,653–674`: standard disable
   hides the widget and countdown while the daemon can still fire. Require an
   enabled plugin or explicitly disarm when disable takes effect.

**Both confirmed.**

1. `ensure_daemon` only replaced a daemon whose script path no longer existed.
   `omarchy plugin update` does a `git merge --ff-only` into the same directory
   and then `omarchy-shell shell rescanPlugins`; the running process still
   executes the inode it started from, so it keeps the code it was born with.
   An upgrade from the listed version therefore left a timer guarded by the old
   build — no removal check, no final gate for it. The code was even being read
   while the file was rewritten, which is its own hazard.
2. The daemon is detached on purpose and has no hook into `disable`: the shell
   unloads the widget and the overlay, but nothing tells the daemon. A timer
   armed before `omarchy plugin disable` kept counting down with no widget and
   no countdown overlay — visible only as a notification, with no cancel button.

**Fixes (3.0.6).**

1. **A build fingerprint, checked by `ensure`.** The daemon writes
   `daemon.fingerprint` (`device:inode:size:mtime` of `daemon.sh`) next to its
   pid. `control.sh ensure` compares it with the file on disk and replaces the
   daemon when it differs — including the “fingerprint missing” case, which is
   every build older than 3.0.6, i.e. exactly an upgrade from the listed
   version. The armed timer survives: the new process restores `ACTIVE` from
   `state.json`.
2. **A widget-managed daemon requires an enabled plugin.** The QML launches the
   daemon with `SHUTDOWN_TIMER_UI=1`. Such a daemon refuses to fire when its
   plugin id is no longer referenced in `~/.config/omarchy/shell.json` — the
   same fact `PluginRegistry` uses to decide “enabled”. It disarms, closes the
   overlay, restores the fade and exits; the last-moment gate performs the same
   check after the guards and immediately before `do_action`. A daemon started
   from a terminal is a headless timer — it has no widget whose disappearance
   could be observed — and keeps working, which preserves `control.sh set …`
   from cron or SSH.
3. A widget that finds a terminal-started daemon takes it over (restarts it in
   UI mode), and a restart never downgrades UI checks back to CLI mode.

**Why `shell.json` and not QML destruction.** `Component.onDestruction` also
fires on every `omarchy-shell` restart or reload, when the daemon must survive:
a stop there would disarm real timers on every UI restart. The plugin id
disappearing from `shell.json` is the only signal that means “disabled”, not
“the shell blinked”. On a shell restart the file is unchanged, so the timer
survives.

**Timing.** With a timer armed the daemon ticks every second, so a disable is
noticed within about a second; the last-moment gate covers a disable landing
inside the guards. An idle daemon (no timer, nothing to fire) notices within a
minute.

**Proof.** `tests/test_update_disable.sh` — 18/18, run twice:

- an in-place build change replaces the running daemon (`pid` changes, the old
  one is gone), the new daemon runs in UI mode, the fingerprint matches the
  file on disk, and the 900 s `reboot` timer is still `ACTIVE`;
- removing the id from `shell.json` disarms and stops the widget daemon, state
  `IDLE`, no `firing` line, and the log names the disable;
- a CLI daemon started on a config where the plugin is not referenced stays
  alive and still fires a 5 s timer — the enabled check does not leak into
  headless mode;
- a CLI daemon is taken over by the widget (new pid, mode 1).

**Also fixed while verifying:** the wheel kept its accumulated value for only
1.5 s. A third notch after that window recomputed the base from the daemon's
polled `timeLeft`, which is up to a poll old, so 40 → −15 gave 20 instead of
25. The freshness test now accepts either proof that the value is still ours —
the daemon's target matches the one the wheel created, or the notch is younger
than one poll — instead of requiring the window. A slow third notch keeps the
value; a fast second notch still adds up. `tests/test_gestures.sh` also waits
for the wheel's asynchronous set to reach the daemon before it re-arms the
timer directly, which is the same class of race as `test_absolute.sh`.

**Files:** `daemon.sh`, `control.sh`, `Service.qml`, `Overlay.qml`, `Panel.qml`,
`README.md`, `README.ru.md`, `README.ja.md`, `README.zh.md`, `CHANGELOG.md`,
`manifest.json` (3.0.6), `tests/test_update_disable.sh` (new),
`docs/review-56f0021.md` (this file).
