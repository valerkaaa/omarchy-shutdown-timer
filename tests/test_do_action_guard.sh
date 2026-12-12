#!/usr/bin/env bash
# test_do_action_guard.sh — a disable that lands after `final_gate()` has
# approved the fire, and after the one-shot has been consumed, must still stop
# the power action.
#
# The window is between the consumed state and `do_action()`. It is held open
# deterministically: `append_history("executed")` runs `tail` there and nothing
# else in the fire path does, so a `tail` shim on PATH is exactly that moment.
# The shim ignores the same call made while arming ("set" row) and acts only
# when the history's newest row is the "executed" one.
#
# On 3.0.17 the removal/disable check exists only in `final_gate()`: the shim
# flips the shell config after that check, and the machine powers off.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export XDG_CONFIG_HOME="$T_ROOT/config"
mkdir -p "$XDG_CONFIG_HOME/omarchy"
SHELL_CONFIG_PATH="$XDG_CONFIG_HOME/omarchy/shell.json"
SHELL_ON='{"bar":{"layout":{"left":[{"id":"honor.shutdown-timer"}]}},"plugins":[]}'
SHELL_OFF='{"bar":{"layout":{"left":[]}},"plugins":[]}'
printf '%s\n' "$SHELL_ON" > "$SHELL_CONFIG_PATH"
export SHELL_CONFIG_PATH
export TIMER_TEST_SHELL_OFF="$T_ROOT/shell-off.json"
printf '%s\n' "$SHELL_OFF" > "$TIMER_TEST_SHELL_OFF"
export TIMER_TEST_TAIL_SEEN="$T_ROOT/last-moment"
export TIMER_TEST_HISTORY="$T_STATE/history.tsv"
export FIRE_LOG="$T_ROOT/fired.log"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/tail" <<'SH'
#!/usr/bin/env bash
# append_history() runs `tail` on every row it appends. The one this test wants
# is the "executed" row, written after the one-shot is consumed and immediately
# before do_action().
if [[ ! -f "$TIMER_TEST_TAIL_SEEN" ]] \
   && grep -q $'\texecuted\t' "$TIMER_TEST_HISTORY" 2>/dev/null; then
  : > "$TIMER_TEST_TAIL_SEEN"
  cp "$TIMER_TEST_SHELL_OFF" "$SHELL_CONFIG_PATH"
fi
exec /usr/bin/tail "$@"
SH
chmod +x "$SHIM_DIR/tail"
export PATH="$SHIM_DIR:$PATH"

cat > "$T_ROOT/record-fire" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FIRE_LOG"
SH
chmod +x "$T_ROOT/record-fire"

mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":""}' > "$T_STATE/settings.json"
export SHUTDOWN_TIMER_UI=1
t_setup
trap t_teardown EXIT
printf '%s\n' "$T_ROOT/record-fire" > "$T_STATE/action-override"

t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the timer did not arm (status '$st')"
t_pass "a 6 s poweroff timer is armed ($st)"

for _ in $(seq 1 300); do
  [[ -f "$TIMER_TEST_TAIL_SEEN" ]] && break
  sleep 0.1
done
[[ -f "$TIMER_TEST_TAIL_SEEN" ]] || t_fail "the daemon never reached the moment between the consumed state and the action"
t_pass "the plugin was disabled after the one-shot was consumed"

sleep 2
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action ran after the plugin was disabled in that window ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "nothing fired after the late disable"
t_wait_log "plugin removed or disabled at the last moment" 5 \
  || t_fail "do_action() did not re-check the plugin"

echo "test_do_action_guard: all passed"
