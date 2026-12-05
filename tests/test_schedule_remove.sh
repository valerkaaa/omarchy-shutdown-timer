#!/usr/bin/env bash
# Removing a schedule must report success only after schedules.tsv was actually
# replaced. The old code:
#   - staged through the fixed `schedules.tsv.tmp` name with `>`, so a planted
#     symlink there was followed and the write landed in another file;
#   - ignored a failed staging write (`|| true`) and a failed `mv`;
#   - logged "schedule removed" unconditionally, so a failed removal looked
#     successful while the schedule stayed armed.
#
# Fault injection: a PATH `mv` shim fails only when the destination is
# schedules.tsv, so the replacement step can be made to fail on demand.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT

S="$T_STATE/schedules.tsv"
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

echo "test_schedule_remove: all passed"
