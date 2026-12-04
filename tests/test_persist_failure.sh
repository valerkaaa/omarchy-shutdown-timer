#!/usr/bin/env bash
# Persistence before dispatch: if the consumed state cannot be written (a full
# disk, a read-only state dir, a failed rename), the power action must not run —
# the old timer is still on disk and a restart would fire it again. And the
# write cache must only record a committed write, or a retry reports success
# without anything having reached the disk.
#
# The failure is real: the state directory is made read-only while the timer is
# counting down, then made writable again. Runs against a copy and an isolated
# XDG_STATE_HOME; the live widget is not touched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-persist.XXXXXX")
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p
  chmod 700 "$TMP/s/omarchy/plugins/shutdown-timer" 2>/dev/null || true
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p/daemon.sh" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

copy_plugin() {
  mkdir -p "$1"
  cp "$PLUGIN/daemon.sh" "$PLUGIN/control.sh" "$PLUGIN/manifest.json" "$1/"
  chmod +x "$1/daemon.sh" "$1/control.sh"
}

alive() {
  [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null \
    && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'daemon\.sh'
}

state_of() {
  local raw=""
  [[ -f "$1/state.json" ]] && raw=$(<"$1/state.json")
  if [[ $raw =~ \"$2\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$2\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
}

wait_pid() {
  local i p
  for i in $(seq 1 "${2:-60}"); do
    p=$(cat "$1/daemon.pid" 2>/dev/null || true)
    if alive "$p"; then printf '%s\n' "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}

wait_fire() { # fire-log deciseconds
  local i
  for i in $(seq 1 "${2:-50}"); do
    [[ -s "$1" ]] && return 0
    sleep 0.1
  done
  return 1
}

fire_count() { [[ -s "$1" ]] && grep -c . "$1" 2>/dev/null || echo 0; }

export XDG_STATE_HOME="$TMP/s"
S="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
F="$TMP/fire.log"
copy_plugin "$TMP/p"
mkdir -p "$S"
cat > "$TMP/record-fire" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F"
SH
chmod +x "$TMP/record-fire"
printf '%s\n' "$TMP/record-fire" > "$S/action-override"

HOME="$TMP/h" setsid bash "$TMP/p/daemon.sh" >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
pid=$(wait_pid "$S" 60) || { bad "daemon did not start"; exit 1; }
PIDS+=("$pid")
HOME="$TMP/h" bash "$TMP/p/control.sh" set-seconds 6 poweroff >/dev/null 2>&1
sleep 0.4
[[ "$(state_of "$S" status)" == "COUNTDOWN" ]] && ok "timer armed and counting down" || bad "timer did not arm (status $(state_of "$S" status))"

# Make the state directory read-only before the deadline: the temp write and
# the rename both fail. The old code dispatched anyway.
chmod 500 "$S"
sleep 6
if [[ -s "$F" ]]; then
  bad "the action fired while the state could not be persisted ($(cat "$F"))"
else
  ok "no action while the consumed state cannot be persisted"
fi
alive "$pid" && ok "the daemon is still alive and retrying" || bad "the daemon exited instead of retrying"
grep -q "could not persist the consumed state" "$S/daemon.log" 2>/dev/null \
  && ok "the refusal is in the log" || bad "no persistence-failure line in the log"

# Let it write again: the retry must commit and fire exactly once.
chmod 700 "$S"
if wait_fire "$F" 60; then
  ok "the action fired after the state could be persisted"
else
  bad "the action did not fire after the state directory became writable"
fi
[[ "$(fire_count "$F")" == "1" ]] && ok "exactly one action dispatched" || bad "action dispatched $(fire_count "$F") times"
[[ "$(state_of "$S" status)" == "IDLE" ]] && ok "state is IDLE on disk after the fire" || bad "state after the fire is '$(state_of "$S" status)'"

# And no resurrection on restart.
HOME="$TMP/h" bash "$TMP/p/control.sh" ensure >/dev/null 2>&1
pid2=$(wait_pid "$S" 60) || { bad "daemon did not restart"; exit 1; }
PIDS+=("$pid2")
sleep 2
[[ "$(fire_count "$F")" == "1" ]] && ok "no second fire after restart" || bad "the timer fired again after restart ($(fire_count "$F") actions)"
[[ "$(state_of "$S" status)" == "IDLE" ]] && ok "the restarted daemon stays IDLE" || bad "the restarted daemon is '$(state_of "$S" status)'"

echo "  -- persist-before-dispatch: $pass passed, $fail failed"
(( fail == 0 ))
