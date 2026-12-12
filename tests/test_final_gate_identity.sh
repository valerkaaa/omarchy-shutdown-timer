#!/usr/bin/env bash
# test_final_gate_identity.sh — the fire decision must still describe the timer
# that is on disk once the final checks have drained the command channel.
#
# A replacement request that lands inside the final checks can change both the
# action and the deadline. The deterministic case is the derived `snooze`:
# `process_command_impl` builds it from the pending journal (`load_view`), and a
# request whose own deadline has already passed is rewritten into a fresh
# COUNTDOWN window by `apply_pending_request`. A gate that only compares an
# ACTIVE deadline therefore dispatches the action captured before the drain and
# consumes the fresh window: the reviewer's "previous timer's action" defect.
#
# The window is held open deterministically: a pgrep shim sleeps only while
# state.json reports COUNTDOWN (i.e. the daemon is already inside the final
# checks) and only while the hold file exists. The test releases it explicitly,
# so nothing depends on a sleep landing in the right second.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
export TIMER_TEST_GATE_HOLD="$T_ROOT/final-checks-hold"
export TIMER_TEST_GATE_SEEN="$T_ROOT/final-checks-entered"
export TIMER_TEST_STATE_DIR="$T_STATE"
: > "$TIMER_TEST_GATE_HOLD"
cat > "$SHIM_DIR/pgrep" <<'SH'
#!/usr/bin/env bash
# Hold only inside the final checks, and only until the test releases it.
# Every other call (the harness's own `pgrep -f`) is instant.
if [[ -f "$TIMER_TEST_STATE_DIR/state.json" ]] \
   && grep -q '"status": *"COUNTDOWN"' "$TIMER_TEST_STATE_DIR/state.json" \
   && [[ -f "${TIMER_TEST_GATE_HOLD:-/dev/null}" ]]; then
  : > "${TIMER_TEST_GATE_SEEN:-/dev/null}"
  for ((i = 0; i < 1800; i++)); do
    [[ -f "$TIMER_TEST_GATE_HOLD" ]] || break
    sleep 0.1
  done
fi
exec /usr/bin/pgrep "$@"
SH
chmod +x "$SHIM_DIR/pgrep"
export PATH="$SHIM_DIR:$PATH"

FIRE_LOG="$T_ROOT/fired.log"
cat > "$T_ROOT/record-fire" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$FIRE_LOG"
SH
chmod +x "$T_ROOT/record-fire"

# The hold file must be gone before the harness pages through its own pgrep
# calls on the way out, or teardown would sit inside the shim.
t_release_gate() { rm -f "$TIMER_TEST_GATE_HOLD"; }
trap 't_release_gate; t_teardown' EXIT

mkdir -p "$T_STATE"
# waitForProcesses names a process that never exists: that is what makes the
# daemon call pgrep at all, and the shim needs that call to hold the window.
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"gate-identity-never","webhookUrl":""}' > "$T_STATE/settings.json"
t_setup
printf '%s\n' "$T_ROOT/record-fire" > "$T_STATE/action-override"

# `mkdir` fails while a temp file from the previous write is still there; retry
# until the temp path is a directory, so every subsequent state write fails.
block_state() {
  local d="$T_STATE/state.json.tmp" i
  for i in $(seq 1 200); do
    if mkdir "$d" 2>/dev/null; then return 0; fi
    rm -f "$d" 2>/dev/null || true
    sleep 0.02
  done
  return 1
}

# pending.transition: kind<US>status<US>action<US>left<US>target<US>...
pending_target() {
  local line kind pstatus paction pleft ptarget
  [[ -f "$T_STATE/pending.transition" ]] || return 1
  IFS=$'\x1f' read -r kind pstatus paction pleft ptarget _ < "$T_STATE/pending.transition" || true
  printf '%s\n' "${ptarget:-}"
}

t_send "set-secs:6:poweroff"
t_wait_for status COUNTDOWN 6 || t_fail "the timer did not arm (status $(t_state status))"
t_pass "the timer is counting down to a poweroff"

# Block the state write while the timer runs: the replacement below reaches the
# pending journal but cannot be committed, which is how a real delayed write
# looks from inside the daemon.
block_state || t_fail "could not block the state write"
t_send "set-secs:10:reboot"
ptarget=$(pending_target)
[[ -n "$ptarget" && "$ptarget" =~ ^[0-9]+$ ]] || t_fail "the replacement request was not journaled"
t_pass "a reboot replacement is journaled with its own deadline ($((ptarget - $(date +%s)))s from now)"

# The deadline of the *old* timer arrives; the pgrep guard is called and the
# shim holds the daemon inside the final checks.
for _ in $(seq 1 300); do
  [[ -f "$TIMER_TEST_GATE_SEEN" ]] && break
  sleep 0.1
done
[[ -f "$TIMER_TEST_GATE_SEEN" ]] || t_fail "the daemon never reached the final checks"
t_pass "the daemon is inside the final checks"

# Let the journaled replacement go stale, exactly as a blocked write does when
# the user's request sits behind a busy state file. `snooze` is computed from
# the pending view, so once that view's deadline is more than a minute in the
# past the request itself lands overdue and gets the COUNTDOWN window.
now=$(date +%s)
while (( now < ptarget + 62 )); do
  (( now > ptarget + 120 )) && t_fail "the replacement never went stale"
  sleep 1
  now=$(date +%s)
done
t_pass "the journaled replacement is now overdue ($((now - ptarget))s past its deadline)"

# Queue the derived command, unblock the state write, and release the guards:
# the drain inside the final gate is the first thing to read the queue.
t_send "snooze:1"
rmdir "$T_STATE/state.json.tmp" || t_fail "could not unblock the state write"
t_release_gate

# The fresh COUNTDOWN window the drain created is a promise: nothing may fire
# inside it. The old gate consumed it immediately with the captured action.
sleep 2
if [[ -s "$FIRE_LOG" ]]; then
  t_fail "the action fired inside the replacement's countdown window ($(tr '\n' ' ' < "$FIRE_LOG"))"
fi
t_pass "nothing fired inside the replacement's countdown window"

fired=""
for _ in $(seq 1 150); do
  [[ -s "$FIRE_LOG" ]] && fired=$(tr '\n' ' ' < "$FIRE_LOG") && break
  sleep 0.1
done
[[ -n "$fired" ]] || t_fail "the replacement never fired"
case "$fired" in
  *poweroff*) t_fail "the previous timer's action fired after the replacement landed ($fired)" ;;
esac
[[ "$fired" == "reboot " ]] || t_fail "unexpected actions dispatched: '$fired'"
t_pass "only the replacement's action fired ($fired)"

t_wait_log "timer changed during the final checks" 5 || t_fail "the final gate did not re-evaluate the replaced timer"
t_pass "the final gate logged the re-evaluation"

echo "test_final_gate_identity: all passed"
