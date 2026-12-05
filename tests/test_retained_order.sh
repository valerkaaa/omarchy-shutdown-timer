#!/usr/bin/env bash
# Retained commands keep their order, and a journal left by a failed write is
# applied before the queue at startup.
#
# Fault injection, not a real full disk: a PATH shim fails the commit points on
# demand. The mode is read from $TMP/fault at every write:
#   off   — nothing fails
#   arm   — only writes that arm a timer (ACTIVE/COUNTDOWN, `set` journal)
#   state — state.json only; the journal still commits
#   all   — both commit points
# Runs against a copy and an isolated XDG_STATE_HOME; the live widget is not touched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-order.XXXXXX")
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p/daemon.sh" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

export XDG_STATE_HOME="$TMP/s"
S="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
D="$S/control.d"
F="$TMP/fire.log"
mkdir -p "$S" "$TMP/bin" "$TMP/p" "$TMP/h"
cp "$PLUGIN/daemon.sh" "$PLUGIN/control.sh" "$PLUGIN/manifest.json" "$TMP/p/"
echo off > "$TMP/fault"
printf '%s\n' "$TMP/record" > "$S/action-override"
cat > "$TMP/record" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F"
SH
chmod +x "$TMP/record"

cat > "$TMP/bin/mv" <<SH
#!/usr/bin/env bash
dst="\${!#}"; src="\${@: -2:1}"
mode=\$(cat "$TMP/fault" 2>/dev/null || echo off)
fail=0
case "\$dst" in
  "$S/state.json")
    case "\$mode" in
      all|state) fail=1 ;;
      arm) grep -qE '"status":"(ACTIVE|COUNTDOWN)' "\$src" 2>/dev/null && fail=1 ;;
    esac ;;
  "$S/pending.transition")
    case "\$mode" in
      all) fail=1 ;;
      arm) grep -q '^set' "\$src" 2>/dev/null && fail=1 ;;
    esac ;;
esac
(( fail )) && exit 1
exec /usr/bin/mv "\$@"
SH
chmod +x "$TMP/bin/mv"

alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }

state_of() {
  local raw=""
  [[ -f "$S/state.json" ]] && raw=$(<"$S/state.json")
  if [[ $raw =~ \"$1\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$1\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; fi
}

count_files() { find "$D" -type f 2>/dev/null | wc -l; }
fires() { if [[ -s "$F" ]]; then grep -c . "$F"; else echo 0; fi; }

wait_log() { # pattern deciseconds
  local i
  for i in $(seq 1 "$2"); do
    grep -q -- "$1" "$S/daemon.log" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

wait_pid() {
  local i p
  for i in $(seq 1 60); do
    p=$(cat "$S/daemon.pid" 2>/dev/null || true)
    if alive "$p"; then printf '%s\n' "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}

start_daemon() {
  PATH="$TMP/bin:$PATH" HOME="$TMP/h" setsid bash "$TMP/p/daemon.sh" >/dev/null 2>&1 </dev/null &
  disown 2>/dev/null || true
}

poke() { exec 3<>"$S/wake"; printf '\n' >&3; exec 3>&-; }

publish() { # command: one file in control.d, moved in whole, then poke
  local t name
  mkdir -p "$D"
  t=$(mktemp "$S/.ctl.XXXXXX") || return 1
  printf '%s\n' "$1" > "$t"
  name="${EPOCHREALTIME//[.,]/}-$$-${RANDOM}"
  /usr/bin/mv -f "$t" "$D/$name"
  poke
}

# ------------------------------------------------------------------ A
echo "== A: a retained arm blocks a newer cancel behind it =="
start_daemon
pid=$(wait_pid) || { bad "daemon did not start (A)"; exit 1; }
PIDS+=("$pid")

echo arm > "$TMP/fault"
publish "set-secs:30:poweroff"
if wait_log "keeping the control command for retry" 40; then
  ok "the arm is kept while its writes fail"
else
  bad "the arm was not kept for retry"
fi
publish "cancel"
sleep 1.5
if [[ "$(count_files)" == "2" ]]; then
  ok "the cancel waits in the queue behind the older arm"
else
  bad "the cancel was consumed ahead of the older arm (files left: $(count_files))"
fi

echo off > "$TMP/fault"
sleep 3
if [[ "$(state_of status)" == "IDLE" ]]; then
  ok "after recovery the arm and then the cancel leave IDLE"
else
  bad "final status is $(state_of status), want IDLE: an older arm landed after the newer cancel"
fi
[[ "$(count_files)" == "0" ]] && ok "the queue is empty" || bad "queue not empty: $(count_files) file(s)"
[[ "$(fires)" == "0" ]] && ok "nothing fired" || bad "a timer fired: $(cat "$F")"

kill -9 "$pid" 2>/dev/null || true
sleep 0.3

# ------------------------------------------------------------------ B
echo "== B: a journal from a failed write is applied before the queue at restart =="
rm -rf "$D" "$S/pending.transition" "$S/pending.transition.tmp"
: > "$S/daemon.log"
echo off > "$TMP/fault"
start_daemon
pid=$(wait_pid) || { bad "daemon did not start (B)"; exit 1; }
PIDS+=("$pid")

publish "set-secs:300:poweroff"
for _ in $(seq 1 40); do [[ "$(state_of status)" == "ACTIVE" ]] && break; sleep 0.1; done
[[ "$(state_of status)" == "ACTIVE" ]] && ok "a 300 s timer is armed" || bad "the timer did not arm"

# The cancel reaches the journal but not state.json: it is durable, not applied.
echo state > "$TMP/fault"
publish "cancel"
if wait_log "user request 'cancel' could not be persisted" 40; then
  ok "the cancel is journalled, state.json still ACTIVE"
else
  bad "the cancel was not journalled"
fi

# A newer set now fails both writes and must stay in the queue. 600 s keeps the
# outcome unambiguous: a 30 s timer would legitimately become COUNTDOWN (it is
# inside the overlay window), which cannot be told apart from a cancel.
echo all > "$TMP/fault"
publish "set-secs:600:poweroff"
if wait_log "keeping the control command for retry" 40; then
  ok "the newer set is kept in the queue"
else
  bad "the newer set was not kept"
fi

kill -9 "$pid" 2>/dev/null || true
sleep 0.3
[[ -f "$S/pending.transition" ]] && ok "the cancel journal survived the crash" || bad "no journal on disk after the crash"
[[ "$(count_files)" == "1" ]] && ok "the newer set is still queued" || bad "queue has $(count_files) file(s), want 1"

echo off > "$TMP/fault"
start_daemon
pid=$(wait_pid) || { bad "replacement daemon did not start (B)"; exit 1; }
PIDS+=("$pid")
sleep 2.5
st=$(state_of status); left=$(state_of timeLeft)
# The journal (an older cancel) must be applied BEFORE the queue (a newer set):
# the newer intent wins, so the timer stays armed. If the order is reversed the
# cancel lands last and the result is IDLE.
if [[ "$st" == "ACTIVE" && "${left:-0}" -gt 560 ]]; then
  ok "restart applies the journalled cancel first, then the newer set (ACTIVE, ${left}s)"
else
  bad "restart ended in '$st' (left=${left:-none}): the older cancel won over the newer set"
fi
[[ "$(fires)" == "0" ]] && ok "nothing fired" || bad "a timer fired: $(cat "$F")"

echo "  -- retained-order: $pass passed, $fail failed"
(( fail == 0 ))
