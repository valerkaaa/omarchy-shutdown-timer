#!/usr/bin/env bash
# Removing a schedule must report success only after the daemon says it removed
# this request's row. Two older designs were wrong:
#   - success was inferred from the row disappearing after `sleep 0.3`. A
#     one-shot row also disappears when it fires, and firing arms a countdown:
#     the CLI printed "removed" while a shutdown was being counted down;
#   - the daemon's only answer was a log line, so a failed staging/replacement
#     was invisible to the caller.
#
# The first half drives raw commands (the old two-field form must keep working
# without a result). The second half drives control.sh and checks the result
# specific to its reqid.
#
# Fault injection: a PATH `mv` shim fails only when the destination is
# schedules.tsv, so the replacement step can be made to fail on demand.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT

S="$T_STATE/schedules.tsv"
RESULTS="$T_STATE/results"
shim="$T_ROOT/bin"
mkdir -p "$shim"

cat > "$shim/mv" <<SH
#!/usr/bin/env bash
dst="\${!#}"
if [[ "\$dst" == "$S" && -f "$T_ROOT/fail-mv" ]]; then exit 1; fi
exec /usr/bin/mv "\$@"
SH
chmod +x "$shim/mv"
export PATH="$shim:$PATH"

cli_remove() { # id — stdout+stderr of the CLI, rc in $?
  bash "$PLUGIN_DIR/control.sh" schedule remove "$1" 2>&1
}

t_setup

# ---- 1. a real removal removes the row and logs it
t_send "schedule-add:5001:23:30:1,2,3:poweroff"
[[ -f "$S" ]] || t_fail "the schedule file was not created"
grep -q '^5001'$'\t' "$S" || t_fail "the schedule was not added"
t_send "schedule-remove:5001"
grep -q '^5001'$'\t' "$S" && t_fail "the schedule was not removed"
t_wait_log "schedule removed: 5001" 3 || t_fail "no 'removed' line for a real removal"
t_pass "a real removal removes the row and logs it"

# ---- 2. a failed replacement keeps the schedule and must not claim success
t_send "schedule-add:5002:23:30:1,2,3:poweroff"
grep -q '^5002'$'\t' "$S" || t_fail "the second schedule was not added"
: > "$T_ROOT/fail-mv"
t_send "schedule-remove:5002"
rm -f "$T_ROOT/fail-mv"
grep -q '^5002'$'\t' "$S" || t_fail "the schedule disappeared even though the replacement failed"
t_wait_log "schedule 5002 not removed" 3 || t_fail "a failed replacement was not logged as a failure"
grep -q "schedule removed: 5002" "$T_STATE/daemon.log" \
  && t_fail "a failed removal was logged as success" \
  || t_pass "a failed replacement keeps the schedule and is reported as a failure"

# ---- 3. a symlink at the old fixed staging name is not followed
canary="$T_ROOT/canary"
printf 'untouched\n' > "$canary"
ln -sf "$canary" "$S.tmp"
t_send "schedule-remove:5002"
[[ "$(cat "$canary")" == "untouched" ]] || t_fail "the staging write followed a planted symlink"
grep -q '^5002'$'\t' "$S" && t_fail "the schedule was not removed with the symlink present"
t_pass "a planted symlink at schedules.tsv.tmp is not followed"

# ---- 4. removing an id that is not there is not reported as a removal
t_send "schedule-remove:9999"
t_wait_log "schedule 9999 not removed" 3 || t_fail "a missing id was not reported"
grep -q "schedule removed: 9999" "$T_STATE/daemon.log" \
  && t_fail "a missing id was logged as removed" \
  || t_pass "a missing id is not reported as removed"

# ---- 5. no staging file is left behind
if ls "$T_STATE"/.schedules.* >/dev/null 2>&1; then
  t_fail "a staging file was left behind: $(ls "$T_STATE"/.schedules.*)"
fi
t_pass "no staging file is left behind"

# ---- 6. the CLI reports the daemon's answer for a normal removal
t_send "schedule-add:5101:23:30:1,2,3:poweroff"
grep -q '^5101'$'\t' "$S" || t_fail "the CLI-removal schedule was not added"
out=$(cli_remove 5101); rc=$?
(( rc == 0 )) || t_fail "a normal CLI removal returned $rc: $out"
[[ "$out" == *"Schedule #5101 removed"* ]] || t_fail "the CLI did not print the daemon's 'removed': $out"
grep -q '^5101'$'\t' "$S" && t_fail "the CLI claimed removed but the row is still there"
t_pass "the CLI reports the daemon's result for a normal removal"

# ---- 6b. a failed replacement comes back as the daemon's `error`
t_send "schedule-add:5104:23:30:1,2,3:poweroff"
grep -q '^5104'$'\t' "$S" || t_fail "the failed-removal schedule was not added"
: > "$T_ROOT/fail-mv"
out=$(cli_remove 5104); rc=$?
rm -f "$T_ROOT/fail-mv"
(( rc != 0 )) || t_fail "a failed replacement returned success: $out"
[[ "$out" == *"was not removed (the daemon could not rewrite the file)"* ]] \
  || t_fail "a failed replacement did not report the daemon's error: $out"
grep -q '^5104'$'\t' "$S" || t_fail "the failed replacement lost the row"
t_pass "a failed replacement comes back as the daemon's error"

# ---- 7. a fired once schedule is not reported as removed
# The daemon fires a due `once` row, removes the row itself and arms
# COUNTDOWN_SCHED. The CLI must say so, not print "removed".
now_hm=$(date +%H:%M)
printf '5102\t%s\tonce\tpoweroff\t-\n' "$now_hm" >> "$S"
t_poke
t_wait_for status COUNTDOWN_SCHED 8 || t_fail "the due once schedule did not arm a countdown"
grep -q '^5102'$'\t' "$S" && t_fail "the fired once row is still in schedules.tsv"
[[ -s "$T_STATE/fired.tsv" ]] || t_fail "firing a schedule left no fired.tsv record"
grep -q '^5102'$'\t' "$T_STATE/fired.tsv" || t_fail "fired.tsv does not name the fired schedule"
out=$(cli_remove 5102); rc=$?
(( rc != 0 )) || t_fail "removing an already-fired schedule returned success: $out"
[[ "$out" == *"already fired"* ]] || t_fail "the CLI did not report that the schedule already fired: $out"
[[ "$out" == *"countdown is running"* ]] || t_fail "the CLI did not warn that a countdown is running: $out"
[[ "$out" == *"Schedule #5102 removed"* ]] && t_fail "the CLI printed success for a fired schedule: $out"
t_pass "an already-fired once schedule is refused, not reported as removed"

# ---- 8. an unknown id is not-found, through the daemon's answer
out=$(cli_remove 9998); rc=$?
(( rc != 0 )) || t_fail "an unknown id returned success: $out"
[[ "$out" == *"ERROR: no schedule #9998"* ]] || t_fail "an unknown id did not say not-found: $out"
[[ "$out" == *"already fired"* ]] && t_fail "an unknown id was mistaken for a fired one: $out"
t_pass "an unknown id is reported as not-found"

# ---- 9. the CLI removes its result file; no result garbage is left
if [[ -d "$RESULTS" ]] && find "$RESULTS" -maxdepth 1 -type f -print -quit | grep -q .; then
  t_fail "result files were left behind: $(find "$RESULTS" -maxdepth 1 -type f -printf '%f ')"
fi
t_pass "no result file is left behind after the CLI reads it"

# ---- 10. a daemon that does not answer must not produce a false success
# SIGSTOP is the honest version of "the daemon is hung". The old CLI slept
# 0.3 s and guessed; the new one waits a bounded two seconds and fails.
t_send "schedule-add:5103:23:30:1,2,3:poweroff"
grep -q '^5103'$'\t' "$S" || t_fail "the timeout schedule was not added"
kill -STOP "$T_DAEMON_PID"
start=$(date +%s)
out=$(cli_remove 5103); rc=$?
elapsed=$(( $(date +%s) - start ))
(( rc != 0 )) || t_fail "a stopped daemon returned success: $out"
[[ "$out" == *"did not answer"* ]] || t_fail "a stopped daemon did not produce the timeout error: $out"
[[ "$out" == *"Schedule #5103 removed"* ]] && t_fail "a stopped daemon produced a false success: $out"
(( elapsed <= 5 )) || t_fail "the CLI waited ${elapsed}s for a stopped daemon"
t_pass "a daemon that does not answer produces an error, not a success"
# Leave the daemon stopped: t_teardown's SIGKILL reaps it, and the queued
# command never reaches a live daemon (so it cannot write a stray result).

echo "test_schedule_remove: all passed"
