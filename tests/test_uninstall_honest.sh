#!/usr/bin/env bash
# test_uninstall_honest.sh — `control.sh uninstall` must not claim the timer is
# disarmed when the disarm did not happen.
#
# The reviewer's finding: the success line was unconditional, both direct state
# writes ignored their result, and the post-stop check fell through silently.
# A busy or unwritable state lock then left an ACTIVE timer on disk behind a
# "timer disarmed" message, and the daemon restores an ACTIVE timer on the next
# start — the machine powers off after a "successful" removal.
#
# Scenarios, each with its own scratch state dir and a seeded ACTIVE timer:
#   a) another process holds the state directory lock;
#   b) the state directory is read-only;
#   c) another uninstall already holds the uninstall lock;
#   d) nothing is in the way — the success line is allowed and the state is IDLE.
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-uninstall.XXXXXX")
pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }
cleanup() { chmod 700 "$TMP"/s*/omarchy/plugins/shutdown-timer 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

# A scratch state dir with an armed timer and no daemon.
seed() { # dir-tag
  local s="$TMP/$1/omarchy/plugins/shutdown-timer"
  mkdir -p "$s"
  printf '%s\n' '{"status":"ACTIVE","action":"poweroff","timeLeft":300,"targetTime":9999999999,"mode":"","startTime":0,"snoozeCount":0,"reason":"","scheduleCount":0,"dnd":false,"pid":0}' > "$s/state.json"
  printf '%s\n' "$s"
}

run_uninstall() { # state dir -> writes out/err/rc globals
  OUT="$("$@" 2>"$TMP/stderr")"
  RC=$?
  ERR=$(cat "$TMP/stderr")
}

check_refused() { # tag state-file
  local tag="$1" state="$2"
  if (( RC == 0 )); then bad "$tag: uninstall reported success (rc=0)"; return; fi
  ok "$tag: uninstall fails (rc=$RC)"
  if [[ "$OUT" == *"timer disarmed"* ]]; then bad "$tag: stdout still claims 'timer disarmed'"; else ok "$tag: no success line on stdout"; fi
  if [[ "$ERR" != *"could not disarm"* && "$ERR" != *"another uninstall"* ]]; then bad "$tag: the reason is not on stderr: $ERR"; else ok "$tag: the reason is on stderr"; fi
  if [[ "$(sed -n 's/.*"status": *"\([A-Z_]*\)".*/\1/p' "$state")" == "ACTIVE" ]]; then ok "$tag: the timer is untouched"; else bad "$tag: state.json was rewritten"; fi
}

# ---- a) another process holds the state directory lock ---------------------
S=$(seed a)
export XDG_STATE_HOME="$TMP/a"
( exec 6<"$S"; flock -x 6; sleep 8 ) &
HOLDER=$!
sleep 0.3
run_uninstall bash "$PLUGIN/control.sh" uninstall
check_refused "lock held" "$S/state.json"
kill "$HOLDER" 2>/dev/null || true
wait "$HOLDER" 2>/dev/null || true

# ---- b) the state directory is read-only -----------------------------------
S=$(seed b)
export XDG_STATE_HOME="$TMP/b"
chmod 500 "$S"
run_uninstall bash "$PLUGIN/control.sh" uninstall
chmod 700 "$S"
check_refused "read-only" "$S/state.json"

# ---- c) another uninstall holds the uninstall lock -------------------------
S=$(seed c)
export XDG_STATE_HOME="$TMP/c"
: >> "$S/uninstall.lock"
( exec 6>>"$S/uninstall.lock"; flock -x 6; sleep 8 ) &
HOLDER=$!
sleep 0.3
run_uninstall bash "$PLUGIN/control.sh" uninstall
if (( RC == 0 )); then bad "second uninstall reported success (rc=0)"; else ok "second uninstall fails (rc=$RC)"; fi
if [[ "$OUT" == *"timer disarmed"* ]]; then bad "second uninstall printed the success line"; else ok "second uninstall prints no success line"; fi
if [[ "$ERR" == *"another uninstall is already running"* ]]; then ok "second uninstall says why"; else bad "second uninstall reason: $ERR"; fi
if [[ "$(sed -n 's/.*"status": *"\([A-Z_]*\)".*/\1/p' "$S/state.json")" == "ACTIVE" ]]; then ok "the second uninstall did not touch the timer"; else bad "state.json was rewritten by the second call"; fi
kill "$HOLDER" 2>/dev/null || true
wait "$HOLDER" 2>/dev/null || true

# ---- d) control: nothing in the way ----------------------------------------
S=$(seed d)
export XDG_STATE_HOME="$TMP/d"
run_uninstall bash "$PLUGIN/control.sh" uninstall
if (( RC == 0 )); then ok "a clean uninstall succeeds (rc=0)"; else bad "a clean uninstall failed (rc=$RC): $ERR"; fi
if [[ "$OUT" == *"timer disarmed"* ]]; then ok "a clean uninstall prints the success line"; else bad "a clean uninstall printed no success line: $OUT"; fi
if [[ "$(sed -n 's/.*"status": *"\([A-Z_]*\)".*/\1/p' "$S/state.json")" == "IDLE" ]]; then ok "the state is IDLE on disk"; else bad "state after a clean uninstall: $(cat "$S/state.json")"; fi

echo "  -- uninstall honesty: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
echo "test_uninstall_honest: all passed"
