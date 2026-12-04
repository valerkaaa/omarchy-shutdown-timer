#!/usr/bin/env bash
# A one-shot timer must fire at most once, even when the machine goes down in
# the middle of the action. The daemon used to write IDLE *after* do_action:
# a shutdown or reboot then killed it with the state still ACTIVE/COUNTDOWN,
# and the next boot saw an expired timer and fired again (a reboot loop, for
# reboot). The state now says IDLE before the action is dispatched.
#
# Reproduced with an override that records the action and SIGKILLs the daemon
# while do_action is running — the strongest version of "the machine stopped
# us in that window": no cleanup trap runs at all.
#
# Runs against a copy and an isolated XDG_STATE_HOME; the live widget is not
# touched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-once.XXXXXX")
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

alive() { # pid
  [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null \
    && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'daemon\.sh'
}

state_of() { # state-dir key
  local raw=""
  [[ -f "$1/state.json" ]] && raw=$(<"$1/state.json")
  if [[ $raw =~ \"$2\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$2\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
}

wait_pid() { # state-dir deciseconds
  local i p
  for i in $(seq 1 "${2:-60}"); do
    p=$(cat "$1/daemon.pid" 2>/dev/null || true)
    if alive "$p"; then printf '%s\n' "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}

wait_fire() { # fire-log lines timeout_deciseconds
  local i
  for i in $(seq 1 "${2:-80}"); do
    [[ -f "$1" ]] && (( $(grep -c . "$1" 2>/dev/null || echo 0) >= ${3:-1} )) && return 0
    sleep 0.1
  done
  return 1
}

wait_gone() { # pid deciseconds
  local i
  for i in $(seq 1 "${2:-60}"); do
    alive "$1" || return 0
    sleep 0.1
  done
  return 1
}

fire_count() { [[ -f "$1" ]] && grep -c . "$1" 2>/dev/null || echo 0; }

# ---------------------------------------------------------------- 1. COUNTDOWN
# A 6 s timer opens the countdown window immediately; the override records the
# action and SIGKILLs the daemon inside do_action.
export XDG_STATE_HOME="$TMP/s1"
S1="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
F1="$TMP/fire1.log"
copy_plugin "$TMP/p1"
mkdir -p "$S1"
cat > "$TMP/kill-fire-1" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F1"
kill -9 "\$PPID" 2>/dev/null
SH
chmod +x "$TMP/kill-fire-1"
printf '%s\n' "$TMP/kill-fire-1" > "$S1/action-override"

HOME="$TMP/h1" setsid bash "$TMP/p1/daemon.sh" >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
pid1=$(wait_pid "$S1" 60) || { bad "daemon did not start (scenario 1)"; exit 1; }
PIDS+=("$pid1")
HOME="$TMP/h1" bash "$TMP/p1/control.sh" set-seconds 6 poweroff >/dev/null 2>&1

if wait_fire "$F1" 80 1 && wait_gone "$pid1" 40; then
  ok "the action was dispatched and the daemon was killed inside it"
else
  bad "the action never dispatched (fire=$(fire_count "$F1"))"
fi
[[ "$(state_of "$S1" status)" == "IDLE" ]] && ok "consumption is on disk before the action (IDLE)" || bad "state after the kill is '$(state_of "$S1" status)', not IDLE"
[[ "$(fire_count "$F1")" == "1" ]] && ok "exactly one action dispatched" || bad "action dispatched $(fire_count "$F1") times"

# Restart on the same state: an expired timer must not fire again.
HOME="$TMP/h1" bash "$TMP/p1/control.sh" ensure >/dev/null 2>&1
pid2=$(wait_pid "$S1" 60) || { bad "daemon did not restart (scenario 1)"; exit 1; }
PIDS+=("$pid2")
sleep 2
[[ "$(fire_count "$F1")" == "1" ]] && ok "no second fire after restart" || bad "the expired timer fired again on restart ($(fire_count "$F1") actions)"
[[ "$(state_of "$S1" status)" == "IDLE" ]] && ok "the restarted daemon stays IDLE" || bad "the restarted daemon is '$(state_of "$S1" status)'"
grep -qE "restored (overdue ACTIVE as COUNTDOWN|COUNTDOWN|ACTIVE|PAUSED)" "$S1/daemon.log" 2>/dev/null && bad "the restart restored an expired timer" || ok "nothing expired was restored"
grep -c "executed" "$S1/history.tsv" 2>/dev/null | grep -qx 1 && ok "history records the one execution" || bad "history has $(grep -c executed "$S1/history.tsv" 2>/dev/null || echo 0) executions"

# ---------------------------------------------------------------- 2. ACTIVE
# The same rule in the ACTIVE branch: inject an ACTIVE whose target has just
# passed, let the daemon dispatch it, and kill it inside the action.
export XDG_STATE_HOME="$TMP/s2"
S2="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
F2="$TMP/fire2.log"
copy_plugin "$TMP/p2"
mkdir -p "$S2"
cat > "$TMP/kill-fire-2" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F2"
kill -9 "\$PPID" 2>/dev/null
SH
chmod +x "$TMP/kill-fire-2"
printf '%s\n' "$TMP/kill-fire-2" > "$S2/action-override"

HOME="$TMP/h2" setsid bash "$TMP/p2/daemon.sh" >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
pid3=$(wait_pid "$S2" 60) || { bad "daemon did not start (scenario 2)"; exit 1; }
PIDS+=("$pid3")

fired=0
for _ in $(seq 1 8); do
  now=$(date +%s)
  printf '{"status":"ACTIVE","action":"poweroff","timeLeft":0,"targetTime":%d,"mode":"relative","startTime":%d,"snoozeCount":0,"reason":"","scheduleCount":0,"dnd":false,"pid":0}\n' \
    "$((now - 1))" "$((now - 60))" > "$S2/state.json"
  exec 4<>"$S2/wake"; printf '\n' >&4; exec 4>&-
  if wait_fire "$F2" 15 1; then fired=1; break; fi
done
if (( fired )); then ok "the ACTIVE branch dispatched the expired timer"; else bad "the ACTIVE branch never fired"; fi
wait_gone "$pid3" 30 || true
[[ "$(state_of "$S2" status)" == "IDLE" ]] && ok "ACTIVE consumption is on disk before the action" || bad "state after the ACTIVE kill is '$(state_of "$S2" status)'"

HOME="$TMP/h2" bash "$TMP/p2/control.sh" ensure >/dev/null 2>&1
pid4=$(wait_pid "$S2" 60) || { bad "daemon did not restart (scenario 2)"; exit 1; }
PIDS+=("$pid4")
sleep 2
[[ "$(fire_count "$F2")" == "1" ]] && ok "the ACTIVE timer does not fire again after restart" || bad "the ACTIVE timer fired again ($(fire_count "$F2") actions)"
[[ "$(state_of "$S2" status)" == "IDLE" ]] && ok "the restarted ACTIVE timer stays IDLE" || bad "the restarted ACTIVE timer is '$(state_of "$S2" status)'"

echo "  -- fire-once: $pass passed, $fail failed"
(( fail == 0 ))
