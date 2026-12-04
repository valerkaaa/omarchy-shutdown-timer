#!/usr/bin/env bash
# Removal: `omarchy plugin remove` deletes the plugin directory while the
# detached daemon keeps running. A daemon whose files are gone must never fire
# the power action the user armed before removing the widget: it disarms and
# exits. `control.sh uninstall` is the clean path — it cancels through the
# daemon, stops it, and verifies that it is really gone.
#
# Runs against copies of the plugin in a scratch directory (and an isolated
# XDG_STATE_HOME), so the live widget and this repository are untouched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-rm.XXXXXX")
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p[0-9]/daemon.sh" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

copy_plugin() { # dir
  mkdir -p "$1"
  cp "$PLUGIN/daemon.sh" "$PLUGIN/control.sh" "$PLUGIN/manifest.json" "$1/"
  chmod +x "$1/daemon.sh" "$1/control.sh"
}

alive() { # pid — is this still the daemon (an exited child may linger as a zombie)
  [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null \
    && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'daemon\.sh'
}

state_of() { # state-dir key
  local raw=""
  [[ -f "$1/state.json" ]] && raw=$(<"$1/state.json")
  if [[ $raw =~ \"$2\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$2\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
}

start_daemon() { # plugin-dir state-root → pid
  local pdir="$1" sroot="$2" p i
  local sdir="$sroot/omarchy/plugins/shutdown-timer"
  export XDG_STATE_HOME="$sroot"
  mkdir -p "$sdir"
  ACTION_OVERRIDE=echo setsid bash "$pdir/daemon.sh" >/dev/null 2>&1 </dev/null &
  for i in $(seq 1 60); do
    p=$(cat "$sdir/daemon.pid" 2>/dev/null || true)
    if alive "$p"; then PIDS+=("$p"); printf '%s\n' "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}

wait_gone() { # pid deciseconds
  local i
  for i in $(seq 1 "${2:-40}"); do
    alive "$1" || return 0
    sleep 0.1
  done
  return 1
}

lock_free() { # state-dir
  flock -n "$1/daemon.lock" -c true 2>/dev/null
}

# ---------------------------------------------------------------- 1. removal
# A 120 s timer is armed, then the directory is deleted. The daemon must notice,
# write IDLE, exit, release the lock and not fire.
export XDG_STATE_HOME="$TMP/s1"
S1="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
copy_plugin "$TMP/p1"
pid1=$(start_daemon "$TMP/p1" "$TMP/s1") || { bad "daemon did not start (scenario 1)"; exit 1; }

bash "$TMP/p1/control.sh" set-seconds 120 poweroff >/dev/null 2>&1
sleep 0.5
if [[ "$(state_of "$S1" status)" == "ACTIVE" ]]; then
  ok "timer armed for 120 s"
else
  bad "timer did not arm (status $(state_of "$S1" status))"
fi

rm -rf "$TMP/p1"
if wait_gone "$pid1" 40; then
  ok "daemon exited after its plugin directory was removed"
else
  bad "daemon still running after the plugin directory was removed"
fi

if [[ "$(state_of "$S1" status)" == "IDLE" ]]; then
  ok "timer disarmed to IDLE"
else
  bad "timer left in '$(state_of "$S1" status)' after removal"
fi

if grep -q "plugin removed" "$S1/daemon.log" 2>/dev/null; then
  ok "the log says why the daemon left"
else
  bad "no 'plugin removed' line in the daemon log"
fi

if grep -q "firing" "$S1/daemon.log" 2>/dev/null; then
  bad "a removed plugin still fired: $(grep 'firing' "$S1/daemon.log" | tail -1)"
else
  ok "no power action fired after removal"
fi

if lock_free "$S1"; then
  ok "daemon lock released"
else
  bad "daemon lock still held after removal"
fi

# ------------------------------------------------- 2. removal inside the gate
# The window is widened deterministically: a `pgrep` shim sleeps only while the
# daemon reports COUNTDOWN, i.e. inside the final checks, and marks that moment.
# The directory is deleted there — the last-moment gate must refuse to fire.
export XDG_STATE_HOME="$TMP/s2"
S2="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
copy_plugin "$TMP/p2"
mkdir -p "$S2" "$TMP/bin"
MARK="$TMP/gate-mark"
export TIMER_TEST_STATE_DIR="$S2" TIMER_TEST_GATE_MARK="$MARK"
cat > "$TMP/bin/pgrep" <<'SH'
#!/usr/bin/env bash
if [[ -f "$TIMER_TEST_STATE_DIR/state.json" ]] \
   && grep -q '"status": *"COUNTDOWN"' "$TIMER_TEST_STATE_DIR/state.json"; then
  : > "${TIMER_TEST_GATE_MARK:-/dev/null}"
  sleep 2
fi
exec /usr/bin/pgrep "$@"
SH
chmod +x "$TMP/bin/pgrep"
export PATH="$TMP/bin:$PATH"

FIRE_LOG="$TMP/fired.log"
cat > "$TMP/record-fire" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$FIRE_LOG"
SH
chmod +x "$TMP/record-fire"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"gate-test-never","webhookUrl":""}' > "$S2/settings.json"
printf '%s\n' "$TMP/record-fire" > "$S2/action-override"

pid2=$(start_daemon "$TMP/p2" "$TMP/s2") || { bad "daemon did not start (scenario 2)"; exit 1; }
bash "$TMP/p2/control.sh" set-seconds 6 poweroff >/dev/null 2>&1

for _ in $(seq 1 150); do [[ -f "$MARK" ]] && break; sleep 0.1; done
if [[ ! -f "$MARK" ]]; then
  bad "daemon never reached the final checks"
else
  ok "daemon reached the final checks"
fi

rm -rf "$TMP/p2"
sleep 3.5
if wait_gone "$pid2" 30; then
  ok "daemon exited after a removal inside the final checks"
else
  bad "daemon survived a removal inside the final checks"
fi

if [[ -s "$FIRE_LOG" ]]; then
  bad "the action fired after a removal inside the final checks ($(cat "$FIRE_LOG"))"
else
  ok "the final gate refused to fire a removed plugin"
fi

if grep -q "plugin removed during the final checks" "$S2/daemon.log" 2>/dev/null \
   || grep -q "plugin removed while the daemon was running" "$S2/daemon.log" 2>/dev/null; then
  ok "the log names the removal as the reason"
else
  bad "the removal is missing from the daemon log"
fi

if [[ "$(state_of "$S2" status)" == "IDLE" ]]; then
  ok "state is IDLE after the gate refused"
else
  bad "state is '$(state_of "$S2" status)' after the gate refused"
fi

# --------------------------------------- 3. re-install, then the clean uninstall
# A new copy must not be held hostage by the old daemon, and `uninstall` must
# cancel an armed timer and confirm the daemon is gone.
export XDG_STATE_HOME="$TMP/s3"
S3="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
copy_plugin "$TMP/p3"
pid3=$(start_daemon "$TMP/p3" "$TMP/s3") || { bad "daemon did not start (scenario 3)"; exit 1; }
rm -rf "$TMP/p3"
copy_plugin "$TMP/p4"
bash "$TMP/p4/control.sh" ensure >/dev/null 2>&1

pid4=$(cat "$S3/daemon.pid" 2>/dev/null || true)
if alive "$pid4"; then
  ok "a re-installed copy got a daemon of its own (pid $pid4)"
else
  bad "no daemon after re-install"
fi
if [[ "$(tr '\0' '\n' < "/proc/$pid4/cmdline" 2>/dev/null | grep -m1 'daemon\.sh$')" == "$TMP/p4/daemon.sh" ]]; then
  ok "the daemon runs the re-installed copy, not the removed one"
else
  bad "the daemon still runs the removed copy"
fi

bash "$TMP/p4/control.sh" set-seconds 900 reboot >/dev/null 2>&1
sleep 0.5
out=$(bash "$TMP/p4/control.sh" uninstall 2>&1)
if grep -q "timer disarmed" <<<"$out" && grep -q "daemon stopped" <<<"$out"; then
  ok "uninstall reports a disarmed timer and a stopped daemon"
else
  bad "uninstall output: $out"
fi
if alive "$pid4"; then
  bad "uninstall left the daemon running"
else
  ok "uninstall stopped the daemon"
fi
if [[ "$(state_of "$S3" status)" == "IDLE" ]]; then
  ok "uninstall left the state IDLE"
else
  bad "uninstall left the state '$(state_of "$S3" status)'"
fi
if lock_free "$S3"; then
  ok "lock is free after uninstall"
else
  bad "lock is still held after uninstall"
fi

echo "  -- removal: $pass passed, $fail failed"
(( fail == 0 ))
