#!/usr/bin/env bash
# test_lock_inode_swap.sh — `flock` serializes inodes, not pathnames. If
# state.lock is replaced while the lock is being taken, two processes can each
# hold "the" lock on a different inode. The daemon must notice that the file it
# locked is not the file at the path, refuse the fire, and still fire once the
# path stops moving.
#
# The swap is deterministic: a `flock` shim on PATH replaces the path with a
# fresh file on every call while the test asks for it, so the fd the daemon just
# locked and the pathname always disagree. Nothing depends on a sleep landing in
# the right second.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export TIMER_TEST_STATE_DIR="$T_STATE"
export TIMER_TEST_SWAP_LOG="$T_ROOT/swaps"
export TIMER_TEST_MODE_FILE="$T_ROOT/swap-mode"
printf '%s\n' swap > "$TIMER_TEST_MODE_FILE"
export FIRE_LOG="$T_ROOT/fired.log"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/flock" <<'SH'
#!/usr/bin/env bash
# The fire path locks the state on fd 7; replace the path (a new inode) right
# before the real flock takes the old one.
if [[ "$*" == "-x -w 2 7" && "$(cat "$TIMER_TEST_MODE_FILE" 2>/dev/null)" == "swap" ]]; then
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
t_pass "the lock path was replaced while the lock was being taken"

sleep 4
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action fired although the locked inode was not the file at the path ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "no fire while the lock file keeps being replaced"
t_wait_log "was replaced while the lock was being taken" 5 \
  || t_fail "the refusal is not explained in the log"
t_pass "the refusal names the replaced lock file"

# Stop swapping: the same timer must still fire, so the refusal is not a stuck
# state that silently disables the timer.
printf '%s\n' ok > "$TIMER_TEST_MODE_FILE"
fired=""
for _ in $(seq 1 150); do
  [[ -s "$FIRE_LOG" ]] && fired=$(tr '\n' ' ' < "$FIRE_LOG") && break
  sleep 0.1
done
[[ "$fired" == "poweroff " ]] || t_fail "the timer did not fire after the lock path stopped moving (fired: '${fired:-nothing}')"
t_pass "the timer fired once the lock path was stable ($fired)"

echo "test_lock_inode_swap: all passed"
