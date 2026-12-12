#!/usr/bin/env bash
# test_consume_atomic.sh — the check that decides to fire and the write that
# consumes the timer must be one step, and the removal/disable check must run
# again after `final_gate()`.
#
# Both defects live in the same window: between the gate's approval and the
# write of IDLE. That window is a few instructions wide, so nothing is left to
# luck: the fire path takes the state lock at exactly that point, and a `flock`
# shim on PATH plays the second writer that reached the lock first. That writer
# either re-arms the timer with a different action or disables the plugin.
#
# Case 1 — a replacement installed at that instant must not be erased, and the
#          action captured for the old timer must not run.
# Case 2 — a disable that lands at that instant must still stop the action.
#
# On 3.0.17 there is no lock and no second check in `consume_one_shot`: the
# shim never runs (no `flock` call in the fire path), so both cases fire the
# old action and this file fails.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export XDG_CONFIG_HOME="$T_ROOT/config"
mkdir -p "$XDG_CONFIG_HOME/omarchy"
SHELL_ON='{"bar":{"layout":{"left":[{"id":"honor.shutdown-timer"}]}},"plugins":[]}'
SHELL_OFF='{"bar":{"layout":{"left":[]}},"plugins":[]}'
printf '%s\n' "$SHELL_ON" > "$XDG_CONFIG_HOME/omarchy/shell.json"
printf '%s\n' "$SHELL_OFF" > "$T_ROOT/shell-off.json"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
export TIMER_TEST_STATE_DIR="$T_STATE"
export TIMER_TEST_MODE_FILE="$T_ROOT/lock-mode"
printf '%s\n' '' > "$TIMER_TEST_MODE_FILE"
export TIMER_TEST_LOCK_SEEN="$T_ROOT/consume-lock-taken"
export TIMER_TEST_REPLACEMENT="$T_ROOT/replacement.json"
export TIMER_TEST_SHELL_OFF="$T_ROOT/shell-off.json"
cat > "$SHIM_DIR/flock" <<'SH'
#!/usr/bin/env bash
# The fire path locks the state on fd 7 (`-x -w 2 7`); no other call uses that
# fd. Act once, before taking the lock ourselves: this is the writer that got
# there first.
if [[ "$*" == "-x -w 2 7" && ! -f "$TIMER_TEST_LOCK_SEEN" ]]; then
  : > "$TIMER_TEST_LOCK_SEEN"
  case "$(cat "$TIMER_TEST_MODE_FILE" 2>/dev/null)" in
    replace) mv -fT "$TIMER_TEST_REPLACEMENT" "$TIMER_TEST_STATE_DIR/state.json" ;;
    disable) cp "$TIMER_TEST_SHELL_OFF" "$SHELL_CONFIG_PATH" ;;
  esac
fi
exec /usr/bin/flock "$@"
SH
chmod +x "$SHIM_DIR/flock"
export PATH="$SHIM_DIR:$PATH"
export SHELL_CONFIG_PATH="$XDG_CONFIG_HOME/omarchy/shell.json"

export FIRE_LOG="$T_ROOT/fired.log"
cat > "$T_ROOT/record-fire" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FIRE_LOG"
SH
chmod +x "$T_ROOT/record-fire"

mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":""}' > "$T_STATE/settings.json"
export SHUTDOWN_TIMER_UI=1   # a widget-managed daemon is the one that can be disabled
t_setup
trap t_teardown EXIT
printf '%s\n' "$T_ROOT/record-fire" > "$T_STATE/action-override"

wait_for_lock_seen() { # timeout_s
  local limit=$(( $1 * 10 )) i
  for ((i = 0; i < limit; i++)); do
    [[ -f "$TIMER_TEST_LOCK_SEEN" ]] && return 0
    sleep 0.1
  done
  return 1
}

# ---------------------------------------------------------------- case 1
target=$(( $(date +%s) + 300 ))
printf '%s\n' "{\"status\":\"ACTIVE\",\"action\":\"hibernate\",\"timeLeft\":300,\"targetTime\":$target,\"mode\":\"\",\"startTime\":0,\"snoozeCount\":0,\"reason\":\"\",\"scheduleCount\":0,\"dnd\":false,\"pid\":0}" \
  > "$TIMER_TEST_REPLACEMENT"
printf '%s\n' replace > "$TIMER_TEST_MODE_FILE"
rm -f "$TIMER_TEST_LOCK_SEEN"

t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the timer did not arm (status '$st')"
t_pass "a 6 s poweroff timer is armed ($st)"

if ! wait_for_lock_seen 30; then
  t_fail "the fire path never took the state lock — the identity check is still a check-then-write, not a compare-and-swap"
fi
t_pass "the fire path takes the state lock at the check-and-consume step"

sleep 3
[[ ! -s "$FIRE_LOG" ]] || t_fail "the previous timer's action fired ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "nothing fired after the replacement landed inside the window"

t_assert_eq "$(t_state status)" "ACTIVE" "the replacement timer is still on disk"
t_assert_eq "$(t_state action)" "hibernate" "the replacement was not overwritten with IDLE"
t_assert_eq "$(t_state targetTime)" "$target" "the replacement kept its own deadline"
t_wait_log "the timer changed after the final checks" 5 \
  || t_fail "the consume step did not report the replaced identity"
t_pass "the consume step refused the replaced timer"

# ---------------------------------------------------------------- case 2
t_send "cancel"
t_wait_for status IDLE 5 || t_fail "the cancel did not land (status $(t_state status))"
printf '%s\n' disable > "$TIMER_TEST_MODE_FILE"
rm -f "$TIMER_TEST_LOCK_SEEN"
printf '%s\n' "$SHELL_ON" > "$SHELL_CONFIG_PATH"

t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the second timer did not arm (status '$st')"
t_pass "a second 6 s poweroff timer is armed ($st)"

if ! wait_for_lock_seen 30; then
  t_fail "the fire path never re-checked the plugin at the consume step"
fi
sleep 3
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action fired after the plugin was disabled at the consume step ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "a disable inside the window stopped the action"
t_wait_log "plugin disabled before the one-shot was consumed" 5 \
  || t_fail "the consume step did not re-check the plugin"

echo "test_consume_atomic: all passed"
