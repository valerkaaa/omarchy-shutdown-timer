#!/usr/bin/env bash
# A schedule arms only after its last-fired stamp is committed. The stamp write
# is blocked with a directory at schedules.tsv.tmp; the schedule must stay
# unarmed (no countdown, no fire). Once the stamp can be written it arms once,
# and the saved stamp keeps it from re-arming the same occurrence.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT

mkdir -p "$T_STATE"
printf '{"overlaySeconds":5}\n' > "$T_STATE/settings.json"
t_setup

SCHED="$T_STATE/schedules.tsv"
LOG="$T_STATE/daemon.log"
fires() { local n; n=$(grep -c "executed via override" "$LOG" 2>/dev/null || true); echo "${n:-0}"; }

# Keep the whole test inside one minute: the schedule matches HH:MM, and a
# minute rollover mid-test would make the retry legitimately not match.
while (( $(date +%S) > 45 )); do sleep 1; done
now_hm=$(date +%H:%M)
printf 'id1\t%s\t%s\tpoweroff\t-\n' "$now_hm" "$(date +%u)" > "$SCHED"

# Only the stamp write fails: a directory at the temp path makes the redirect
# fail while state.json, the control file and the log keep working.
mkdir "$SCHED.tmp"

t_send "ping"
sleep 2
st=$(t_state status)
[[ "$st" == "IDLE" ]] || t_fail "schedule armed without a saved stamp (status $st)"
t_pass "no countdown while the stamp cannot be written"
[[ "$(fires)" == "0" ]] || t_fail "the action fired without a saved stamp"
t_pass "no fire while the stamp cannot be written"
grep -q "could not write the last-fired stamp" "$LOG" \
  || t_fail "the refusal is not logged"
t_pass "the refusal is logged"

rmdir "$SCHED.tmp"
t_send "ping"
t_wait_for status COUNTDOWN_SCHED 5 || t_fail "schedule did not arm after the stamp could be written (st=$(t_state status))"
t_pass "schedule arms once the stamp is saved"
last=$(awk -F'\t' '$1=="id1"{print $5}' "$SCHED")
[[ "$last" == "$(date +%F)" ]] || t_fail "stamp not saved for today (got '$last')"
t_pass "stamp saved for today"

t_wait_for status IDLE 10 || t_fail "scheduled countdown did not complete (st=$(t_state status))"
# The state is written IDLE *before* the action is dispatched (at-most-once), so
# a check right after IDLE races the dispatch. Wait for the fire itself.
for _ in $(seq 1 60); do [[ "$(fires)" == "1" ]] && break; sleep 0.1; done
[[ "$(fires)" == "1" ]] || t_fail "expected exactly one fire after arming, got $(fires)"
t_pass "the occurrence fired exactly once"

# A second IDLE tick must not re-arm the same occurrence.
t_send "ping"
sleep 1.2
st=$(t_state status)
[[ "$st" == "IDLE" ]] || t_fail "the same occurrence re-armed (status $st)"
t_pass "no re-arm of the same occurrence"
[[ "$(fires)" == "1" ]] || t_fail "a second fire happened, got $(fires)"
t_pass "still exactly one fire"

echo "test_schedule_persist: all passed"
