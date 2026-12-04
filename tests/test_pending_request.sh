#!/usr/bin/env bash
# A cancel or pause is a user's request, and it must not look successful when
# the state write failed: the overlay stays up, the request stays pending, and
# the daemon refuses to fire until the new state is on disk. The state write is
# blocked with a directory at state.json.tmp (only that write fails; the
# control file, log and history keep working).
#
# Runs against a copy and an isolated XDG_STATE_HOME; the live widget is not
# touched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-pend.XXXXXX")
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p d
  for d in "$TMP"/s*/omarchy/plugins/shutdown-timer/state.json.tmp; do
    [[ -d "$d" ]] && rmdir "$d" 2>/dev/null || true
  done
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p[0-9]/daemon.sh" 2>/dev/null || true
  if [[ -n "${KEEP_TMP:-}" ]]; then echo "kept: $TMP"; else rm -rf "$TMP"; fi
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

poke() {
  exec 4<>"$1/wake"
  printf '\n' >&4
  exec 4>&-
}

send_raw() { # state-dir command
  printf '%s\n' "$2" > "$1/control"
  poke "$1"
}

# `mkdir` fails while a temp file from the previous write is still there; retry
# until the temp path is a directory, so every subsequent state write fails.
block_state() {
  local d="$1/state.json.tmp" i
  for i in $(seq 1 200); do
    if mkdir "$d" 2>/dev/null; then return 0; fi
    rm -f "$d" 2>/dev/null || true
    sleep 0.02
  done
  return 1
}

wait_status() { # state-dir value timeout_s
  local i
  for i in $(seq 1 $((${3:-6} * 20))); do
    [[ "$(state_of "$1" status)" == "$2" ]] && return 0
    sleep 0.05
  done
  return 1
}

fires() { local n; n=$(grep -c . "$1" 2>/dev/null || true); echo "${n:-0}"; }

start_with() { # plugin-dir state-root home
  local pdir="$1" sroot="$2" home="$3" sdir="$2/omarchy/plugins/shutdown-timer"
  mkdir -p "$sdir"
  # ACTION_OVERRIDE is the second safety net: even if the state-dir override
  # file is missing, the daemon must never run a real power action here.
  XDG_STATE_HOME="$sroot" HOME="$home" ACTION_OVERRIDE=echo \
    setsid bash "$pdir/daemon.sh" >/dev/null 2>&1 </dev/null &
  disown 2>/dev/null || true
  wait_pid "$sdir" 60
}

recorder() { # path -> ${path}.log
  cat > "$1" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "${1}.log"
SH
  chmod +x "$1"
}

# ---------------------------------------------------------------- 1. cancel
H1="$TMP/h1"; S1="$TMP/s1/omarchy/plugins/shutdown-timer"; F1="$TMP/record1.log"
copy_plugin "$TMP/p1"
recorder "$TMP/record1"
mkdir -p "$S1"
printf '%s\n' "$TMP/record1" > "$S1/action-override"
pid1=$(start_with "$TMP/p1" "$TMP/s1" "$H1") || { bad "daemon did not start (cancel)"; exit 1; }
PIDS+=("$pid1")
send_raw "$S1" "set-secs:6:poweroff"
wait_status "$S1" COUNTDOWN 6 || bad "timer did not arm (cancel)"
block_state "$S1" || bad "could not block the state write (cancel)"
send_raw "$S1" "cancel"
sleep 7
[[ "$(fires "$F1")" == "0" ]] && ok "a cancel that cannot be persisted does not fire" || bad "the timer fired after an unpersisted cancel"
[[ "$(state_of "$S1" status)" != "IDLE" ]] && ok "the state on disk is untouched ($(state_of "$S1" status))" || bad "the unpersisted cancel reached the disk"
grep -q "request 'cancel' could not be persisted" "$S1/daemon.log" 2>/dev/null \
  && ok "the refusal is in the log" || bad "no refusal line for the cancel"

# The hold must survive a restart: the request is a file, not a variable.
kill "$pid1" 2>/dev/null || true
sleep 0.4
pid1=$(start_with "$TMP/p1" "$TMP/s1" "$H1") || bad "daemon did not restart (cancel)"
PIDS+=("$pid1")
sleep 1
[[ "$(fires "$F1")" == "0" ]] && ok "restart with the state still blocked does not fire" || bad "restart fired through a pending cancel"
grep -q "restored pending cancel" "$S1/daemon.log" 2>/dev/null \
  && ok "the pending cancel is restored from disk" || bad "pending cancel is not durable across restart"

rmdir "$S1/state.json.tmp"
wait_status "$S1" IDLE 4 || bad "pending cancel not applied (status $(state_of "$S1" status))"
sleep 0.4
[[ "$(state_of "$S1" status)" == "IDLE" ]] && ok "the pending cancel is applied once the write works" || bad "pending cancel not applied (status $(state_of "$S1" status))"
[[ "$(fires "$F1")" == "0" ]] && ok "still no fire after the pending cancel landed" || bad "the timer fired after the pending cancel landed"
grep -q "pending cancel persisted after a failed write" "$S1/daemon.log" 2>/dev/null \
  && ok "the retry is in the log" || bad "no retry line for the cancel"
kill "$pid1" 2>/dev/null || true
sleep 0.4
pid1=$(start_with "$TMP/p1" "$TMP/s1" "$H1") || bad "daemon did not restart (cancel)"
PIDS+=("$pid1")
sleep 1
[[ "$(fires "$F1")" == "0" ]] && ok "restart does not fire the cancelled timer" || bad "restart fired the cancelled timer"

# ---------------------------------------------------------------- 2. pause
H2="$TMP/h2"; S2="$TMP/s2/omarchy/plugins/shutdown-timer"; F2="$TMP/record2.log"
copy_plugin "$TMP/p2"
recorder "$TMP/record2"
mkdir -p "$S2"
printf '%s\n' "$TMP/record2" > "$S2/action-override"
pid2=$(start_with "$TMP/p2" "$TMP/s2" "$H2") || { bad "daemon did not start (pause)"; exit 1; }
PIDS+=("$pid2")
send_raw "$S2" "set-secs:6:poweroff"
wait_status "$S2" COUNTDOWN 6 || bad "timer did not arm (pause)"
block_state "$S2" || bad "could not block the state write (pause)"
send_raw "$S2" "pause"
sleep 7
[[ "$(fires "$F2")" == "0" ]] && ok "a pause that cannot be persisted does not fire" || bad "the timer fired after an unpersisted pause"
grep -q "request 'pause' could not be persisted" "$S2/daemon.log" 2>/dev/null \
  && ok "the pause refusal is in the log" || bad "no refusal line for the pause"
rmdir "$S2/state.json.tmp"
wait_status "$S2" PAUSED 4 || bad "pending pause not applied (status $(state_of "$S2" status))"
[[ "$(state_of "$S2" status)" == "PAUSED" ]] && ok "the pending pause is applied once the write works" || bad "pending pause not applied (status $(state_of "$S2" status))"
[[ "$(fires "$F2")" == "0" ]] && ok "the paused timer did not fire" || bad "the paused timer fired"
send_raw "$S2" "cancel"
wait_status "$S2" IDLE 4 || bad "cancel after the pause failed (status $(state_of "$S2" status))"
[[ "$(state_of "$S2" status)" == "IDLE" ]] && ok "cancel after the pause works" || bad "cancel after the pause failed (status $(state_of "$S2" status))"

# ------------------------------------------------- 3. a later command wins durably
# A new set while the state is still broken must replace the pending request,
# not clear the hold: the old deadline must not fire before the new state lands.
H3="$TMP/h3"; S3="$TMP/s3/omarchy/plugins/shutdown-timer"; F3="$TMP/record3.log"
copy_plugin "$TMP/p3"
recorder "$TMP/record3"
mkdir -p "$S3"
printf '%s\n' "$TMP/record3" > "$S3/action-override"
pid3=$(start_with "$TMP/p3" "$TMP/s3" "$H3") || { bad "daemon did not start (later set)"; exit 1; }
PIDS+=("$pid3")
send_raw "$S3" "set-secs:6:poweroff"
wait_status "$S3" COUNTDOWN 6 || bad "timer did not arm (later set)"
block_state "$S3" || bad "could not block the state write (later set)"
send_raw "$S3" "cancel"
send_raw "$S3" "set-secs:30:poweroff"
sleep 7
[[ "$(fires "$F3")" == "0" ]] && ok "the old deadline does not fire while the later set is pending" || bad "the old timer fired before the later set was committed"
rmdir "$S3/state.json.tmp"
wait_status "$S3" ACTIVE 5 || bad "the pending set was not applied (status $(state_of "$S3" status))"
[[ "$(state_of "$S3" status)" == "ACTIVE" ]] && ok "the later set lands as ACTIVE" || bad "the later set did not land (status $(state_of "$S3" status))"
left=$(state_of "$S3" timeLeft)
(( ${left:-0} > 20 )) && ok "the new 30 s timer is the one on disk (${left}s left)" || bad "wrong deadline on disk (${left:-?}s left)"
[[ "$(fires "$F3")" == "0" ]] && ok "no fire after the later set landed" || bad "the old timer fired after the later set landed"
send_raw "$S3" "cancel"
wait_status "$S3" IDLE 4 || bad "cleanup cancel failed (status $(state_of "$S3" status))"

echo "  -- pending-request: $pass passed, $fail failed"
(( fail == 0 ))
