#!/usr/bin/env bash
# test_lock_dir_move.sh — moving the state *directory* is the last way to split
# the lock, and the fire path must survive it.
#
# `flock` locks the inode, so the daemon locks the state directory. If that
# directory is renamed away between the last check and the write, a pathname-
# based write lands in the *replacement* directory — one another process may be
# holding a lock on — and the daemon fires a decision it took against the old one.
#
# The window is opened deterministically: a `flock` shim marks the moment the
# fire path takes the lock, and an `rm` shim (write_state's first external
# command, inside the same critical section) does `mv state state.old; mkdir
# state` right before the temp file is written. Nothing depends on a sleep.
#
# Expected on a pathname-based write (3.0.20 and earlier): the action fires.
# Expected here: no action, a log line naming the move, and the consumed state
# written into the directory the daemon actually locked.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

export TIMER_TEST_STATE_DIR="$T_STATE"
export TIMER_TEST_ARMED="$T_ROOT/lock-taken"
export TIMER_TEST_MOVED="$T_ROOT/dir-moved"
export FIRE_LOG="$T_ROOT/fired.log"

SHIM_DIR="$T_ROOT/bin"
mkdir -p "$SHIM_DIR"
cat > "$SHIM_DIR/flock" <<'SH'
#!/usr/bin/env bash
# The fire path locks the state on fd 7; mark that moment, then lock for real.
if [[ "$*" == "-x -w 2 7" ]]; then : > "$TIMER_TEST_ARMED"; fi
exec /usr/bin/flock "$@"
SH
cat > "$SHIM_DIR/rm" <<'SH'
#!/usr/bin/env bash
# write_state() removes its temp path inside the critical section. Move the
# whole state directory here — after the last inode check, before the write.
if [[ -f "$TIMER_TEST_ARMED" && ! -f "$TIMER_TEST_MOVED" ]] \
   && [[ "$*" == *state.json.tmp* ]]; then
  : > "$TIMER_TEST_MOVED"
  mv "$TIMER_TEST_STATE_DIR" "$TIMER_TEST_STATE_DIR.old"
  mkdir -m 700 "$TIMER_TEST_STATE_DIR"
fi
exec /usr/bin/rm "$@"
SH
chmod +x "$SHIM_DIR/flock" "$SHIM_DIR/rm"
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
  [[ -f "$TIMER_TEST_MOVED" ]] && break
  sleep 0.1
done
[[ -f "$TIMER_TEST_MOVED" ]] || t_fail "the daemon never reached the write inside the lock"
t_pass "the state directory was moved between the last check and the write"

sleep 3
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action fired although the state directory was moved under the lock ($(tr '\n' ' ' < "$FIRE_LOG"))"
# The override file lives in the state directory, so after the move the action
# can run through the plain ACTION_OVERRIDE=echo path and never reach FIRE_LOG.
# The daemon's own log is the honest witness.
if grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} firing ' "$T_STATE/daemon.log" 2>/dev/null; then
  t_fail "the daemon fired after the directory was moved: $(grep -E ' firing ' "$T_STATE/daemon.log")"
fi
t_pass "nothing fired after the directory was moved"

t_wait_log "was moved under the lock" 5 || t_fail "the move is not named in the log"
t_pass "the refusal names the move"

# The consumed state must be in the directory the daemon locked, not in the
# replacement that took its path.
old="$T_STATE.old/state.json"
[[ -f "$old" ]] || t_fail "the consumed state is not in the locked directory"
old_status=$(sed -n 's/.*"status": *"\([A-Z_]*\)".*/\1/p' "$old")
old_action=$(sed -n 's/.*"action": *"\([a-z]*\)".*/\1/p' "$old")
[[ "$old_status" == "IDLE" ]] || t_fail "the locked directory still says '$old_status'"
[[ "$old_action" == "poweroff" ]] || t_fail "the consumed action is '$old_action'"
t_pass "the consumed state was written into the locked directory (IDLE/poweroff)"

echo "test_lock_dir_move: all passed"
