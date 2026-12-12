#!/usr/bin/env bash
# test_lock_mutual_exclusion.sh — the state lock must actually exclude another
# process, not merely be checked by the daemon.
#
# The test holds the state directory lock itself (`flock -x` on the directory,
# the same object the daemon locks) and arms a timer whose deadline falls inside
# that hold. The daemon must refuse, say why, and fire as soon as the lock is
# released. On a build without a shared lock — 3.0.17 and earlier — the action
# fires while the test still holds it.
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

# A second writer inside its critical section, for 9 s.
( exec 6<"$T_STATE"; flock -x 6 || exit 1; touch "$T_ROOT/held"; sleep 9 ) &
HOLDER=$!
for _ in $(seq 1 100); do [[ -f "$T_ROOT/held" ]] && break; sleep 0.05; done
[[ -f "$T_ROOT/held" ]] || t_fail "the test could not take the state lock"
t_pass "another process holds the state lock"

t_send "set-secs:6:poweroff"
st=$(t_state status)
[[ "$st" == "ACTIVE" || "$st" == "COUNTDOWN" ]] || t_fail "the timer did not arm (status '$st')"
t_pass "a 6 s poweroff timer is armed ($st)"

sleep 7
[[ ! -s "$FIRE_LOG" ]] || t_fail "the action fired while another process held the state lock ($(tr '\n' ' ' < "$FIRE_LOG"))"
t_pass "no fire while the state lock is held elsewhere"
t_wait_log "could not be taken" 5 || t_fail "the refusal to wait for the lock is not in the log"
t_pass "the refusal is logged"

wait "$HOLDER" 2>/dev/null || true
fired=""
for _ in $(seq 1 200); do
  [[ -s "$FIRE_LOG" ]] && fired=$(tr '\n' ' ' < "$FIRE_LOG") && break
  sleep 0.1
done
[[ "$fired" == "poweroff " ]] || t_fail "the timer did not fire after the lock was released (fired: '${fired:-nothing}')"
t_pass "the timer fired once the lock was free ($fired)"

echo "test_lock_mutual_exclusion: all passed"
