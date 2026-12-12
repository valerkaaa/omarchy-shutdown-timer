#!/usr/bin/env bash
# test_lock_late_swap.sh — the lock object must not be a pathname another
# process can replace under us.
#
# 3.0.19 locked `state.lock` and re-checked its owner/device/inode right before
# writing the state. A swap that lands after that last check still splits the
# lock: the daemon writes under the inode it holds while a second process locks
# the fresh one at the path. The check can only narrow that window, never close
# it.
#
# Here the lock is the state *directory*, so the swap has nothing to split: a
# `flock` shim replaces `state.lock` on every fire attempt, and the timer must
# still fire exactly once, with no refusal. On 3.0.19 the same shim made the
# daemon refuse forever — a safe but stuck timer, which is also a defect.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export TIMER_TEST_STATE_DIR="$T_STATE"
export TIMER_TEST_SWAP_LOG="$T_ROOT/swaps"
export FIRE_LOG="$T_ROOT/fired.log"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/flock" <<'SH'
#!/usr/bin/env bash
# The fire path locks the state on fd 7; replace the legacy lock *file* with a
# fresh inode on every attempt. With a directory lock this changes nothing.
if [[ "$*" == "-x -w 2 7" ]]; then
  printf 'x\n' > "$TIMER_TEST_STATE_DIR/.lock-replacement"
  mv -fT "$TIMER_TEST_STATE_DIR/.lock-replacement" "$TIMER_TEST_STATE_DIR/state.lock"
  printf 'swap\n' >> "$TIMER_TEST_SWAP_LOG"
fi
exec /usr/bin/flock "$@"
SH
chmod +x "$SHIM_DIR/flock"
export PATH="$SHIM_DIR:$PATH"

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

t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the timer did not arm (status '$st')"
t_pass "a 6 s poweroff timer is armed ($st)"

for _ in $(seq 1 300); do
  [[ -s "$TIMER_TEST_SWAP_LOG" ]] && break
  sleep 0.1
done
[[ -s "$TIMER_TEST_SWAP_LOG" ]] || t_fail "the daemon never took the state lock, so nothing was swapped"
t_pass "the legacy lock file was replaced while the lock was being taken"

fired=""
for _ in $(seq 1 200); do
  [[ -s "$FIRE_LOG" ]] && fired=$(tr '\n' ' ' < "$FIRE_LOG") && break
  sleep 0.1
done
[[ "$fired" == "poweroff " ]] || t_fail "the timer did not fire although the lock object is the directory, not the swapped file (fired: '${fired:-nothing}')"
t_pass "the timer fired exactly once despite the swap ($fired)"

if grep -q "was replaced while the lock was being taken" "$T_STATE/daemon.log" 2>/dev/null; then
  t_fail "the daemon still refuses on a swapped lock file — the lock object is still a pathname"
fi
t_pass "no refusal: the lock can no longer be split by replacing a file"

echo "test_lock_late_swap: all passed"
