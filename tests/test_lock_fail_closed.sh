#!/usr/bin/env bash
# test_lock_fail_closed.sh — a state lock that cannot be taken must refuse the
# fire loudly, not turn the timer into "the machine does not power off" in
# silence.
#
# The lock is broken deterministically by taking away read permission on the
# state directory (mode 300): opening the directory for the lock fails, while
# appending to the existing log and writing state.json through `mv` still work —
# which is what makes the refusal observable at all.
#
# The refusal must be rate-limited: one line, not one per tick. And the timer
# must fire once the lock works again — a refusal is not a cancel.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export FIRE_LOG="$T_ROOT/fired.log"
cat > "$T_ROOT/record-fire" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FIRE_LOG"
SH
chmod +x "$T_ROOT/record-fire"

mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":""}' > "$T_STATE/settings.json"
t_setup
trap t_teardown EXIT
printf '%s\n' "$T_ROOT/record-fire" > "$T_STATE/action-override"

LOG="$T_STATE/daemon.log"
t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the timer did not arm (status '$st')"
t_pass "a 6 s poweroff timer is armed ($st)"

# Break the lock while the timer is still counting down: the directory can no
# longer be opened for reading, so the lock fd cannot be taken.
chmod 300 "$T_STATE" || t_fail "could not make the state directory unreadable"

sleep 9
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action fired without the state lock ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "no fire while the state lock cannot be taken"

refusals=$(grep -c "could not be taken" "$LOG" 2>/dev/null || true)
[[ "$refusals" == "1" ]] || t_fail "the refusal was logged $refusals times; it must be rate-limited to one line a minute"
t_pass "the refusal is logged once, not once per tick"

# Repair the lock: the same timer must still fire. A refusal is not a cancel.
chmod 700 "$T_STATE" || t_fail "could not repair the state directory"
fired=""
for _ in $(seq 1 150); do
  [[ -s "$FIRE_LOG" ]] && fired=$(tr '\n' ' ' < "$FIRE_LOG") && break
  sleep 0.1
done
[[ "$fired" == "poweroff " ]] || t_fail "the timer did not fire after the lock was repaired (fired: '${fired:-nothing}')"
t_pass "the timer fired once the lock worked again ($fired)"

echo "test_lock_fail_closed: all passed"
