#!/usr/bin/env bash
# A request that reached neither the pending journal nor the state must not be
# consumed. The original 3.0.10 deleted the queued command and kept the hold
# only in memory: a replacement daemon recovered the old timer and fired it.
#
# Fault injection, not a real full disk: a PATH shim makes `mv` fail only when
# the destination is state.json or pending.transition. The rest of the daemon
# works normally. Runs against a copy and an isolated XDG_STATE_HOME.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-retain.XXXXXX")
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
wait_log() { # log pattern deciseconds
  local i
  for i in $(seq 1 "${3:-60}"); do
    grep -q "$2" "$1" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
fires() { [[ -s "$1" ]] && grep -c . "$1" 2>/dev/null || echo 0; }

export XDG_STATE_HOME="$TMP/s"
S="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
F="$TMP/fire.log"
SHIM="$TMP/bin"
copy_plugin "$TMP/p"
mkdir -p "$S" "$SHIM"
cat > "$TMP/record-fire" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F"
SH
chmod +x "$TMP/record-fire"
printf '%s\n' "$TMP/record-fire" > "$S/action-override"
# 30 s overlay is the default; this timer is in COUNTDOWN, so it can fire at
# the target. The recorder is the only thing that would run.
now=$(date +%s)
printf '{"status":"COUNTDOWN","action":"poweroff","timeLeft":5,"targetTime":%d,"mode":"relative","startTime":%d,"snoozeCount":0,"reason":"","scheduleCount":0,"dnd":false,"pid":0}\n' \
  "$((now + 5))" "$now" > "$S/state.json"

# mv fails only for the two commit points, and only in this daemon's PATH.
cat > "$SHIM/mv" <<SH2
#!/usr/bin/env bash
target="\${@: -1}"
case "\$target" in
  "$S/state.json"|"$S/pending.transition") exit 1 ;;
esac
exec /usr/bin/mv "\$@"
SH2
chmod +x "$SHIM/mv"

PATH="$SHIM:$PATH" HOME="$TMP/h" setsid bash "$TMP/p/daemon.sh" >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
pid=$(wait_pid "$S" 60) || { bad "daemon did not start"; exit 1; }
PIDS+=("$pid")
sleep 0.4

# Publish a real cancel while both commit points are failing.
d="$S/control.d"; mkdir -p "$d"
t=$(mktemp "$S/.ctl.XXXXXX") || { bad "could not stage the cancel"; exit 1; }
printf 'cancel\n' > "$t"
name="${EPOCHREALTIME//[.,]/}-$$-${RANDOM}"
/usr/bin/mv -f "$t" "$d/$name" || { bad "could not publish the cancel"; exit 1; }
exec 3<>"$S/wake"; printf '\n' >&3; exec 3>&-

if wait_log "$S/daemon.log" "keeping the control command for retry" 40; then
  ok "a command that cannot be persisted is kept for retry"
else
  bad "the command was not retained (log has no retry line)"
fi
sleep 0.5
[[ -n "$(find "$d" -type f -print -quit 2>/dev/null)" ]] \
  && ok "the cancel is still in control.d" || bad "control.d is empty: the command was consumed"

# Let the original deadline pass. The in-memory hold must still stop the fire.
sleep 6
[[ "$(fires "$F")" == "0" ]] && ok "the old timer did not fire while the command was unsaved" \
  || bad "the old timer fired without a durable cancel ($(cat "$F"))"
[[ "$(state_of "$S" status)" == "COUNTDOWN" ]] && ok "the timer is still COUNTDOWN on disk" \
  || bad "state changed unexpectedly: $(state_of "$S" status)"

# A replacement daemon must see the retained command before it can recover the
# old timer. Remove the fault and restart normally.
kill -9 "$pid" 2>/dev/null || true
rm -rf "$SHIM"
HOME="$TMP/h" setsid bash "$TMP/p/daemon.sh" >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
pid2=$(wait_pid "$S" 60) || { bad "replacement daemon did not start"; exit 1; }
PIDS+=("$pid2")
sleep 1.5
[[ "$(state_of "$S" status)" == "IDLE" ]] && ok "the replacement daemon applied the retained cancel" \
  || bad "the retained cancel was not applied (status $(state_of "$S" status))"
[[ "$(fires "$F")" == "0" ]] && ok "the replacement daemon did not fire the old timer" \
  || bad "the replacement daemon fired the old timer ($(cat "$F"))"
[[ -z "$(find "$d" -type f -print -quit 2>/dev/null)" ]] \
  && ok "the consumed cancel left control.d" || bad "control.d still holds the cancel"

# Submission failures must be reported, not printed as success.
chmod 500 "$S"
out=$(HOME="$TMP/h" bash "$TMP/p/control.sh" cancel 2>&1); rc=$?
chmod 700 "$S"
(( rc != 0 )) && ok "a failed submission exits non-zero" || bad "failed submission exited 0"
case "$out" in
  *ERROR*could\ not\ submit*) ok "the failure names the unwritable state directory" ;;
  *) bad "the failure was not reported: $out" ;;
esac

HOME="$TMP/h" bash "$TMP/p/control.sh" cancel >/dev/null 2>&1 || true

echo "  -- pending-retention: $pass passed, $fail failed"
(( fail == 0 ))
