#!/usr/bin/env bash
# Guards found after 3.0.15: a recurring schedule that already fired, a fired
# record that cannot be written, an old fired record mistaken for a live
# countdown, and symlinks at the result directory / fired record.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT

S="$T_STATE/schedules.tsv"
FIRED="$T_STATE/fired.tsv"
RESULTS="$T_STATE/results"

cli() { bash "$PLUGIN_DIR/control.sh" "$@" 2>&1; }

t_setup

# ---- 1. a recurring schedule that fired: removal succeeds with a warning
printf '7101\t%s\t1,2,3,4,5,6,7\tpoweroff\t-\n' "$(date +%H:%M)" >> "$S"
t_poke
t_wait_for status COUNTDOWN_SCHED 8 || t_fail "the recurring schedule did not fire"
grep -q '^7101'$'\t' "$S" || t_fail "the daily row should stay after firing"
out=$(cli schedule remove 7101); rc=$?
(( rc == 0 )) || t_fail "removing a fired recurring schedule returned $rc: $out"
[[ "$out" == *"Schedule #7101 removed"* ]] || t_fail "the removal was not reported: $out"
[[ "$out" == *"countdown"* ]] || t_fail "the running scheduled countdown was not warned about: $out"
t_pass "a fired recurring schedule is removed with a countdown warning"

# ---- 2. a user timer is not mislabelled as a schedule countdown
out=$(cli set 5 poweroff); rc=$?
(( rc == 0 )) || t_fail "arming a user timer failed: $out"
t_wait_for status ACTIVE 5 || t_fail "the user timer did not arm"
t_send "schedule-add:7102:$(date -d '+6 hours' +%H:%M):1,2,3:poweroff"
out=$(cli schedule remove 7102); rc=$?
(( rc == 0 )) || t_fail "removing a schedule under a user timer returned $rc: $out"
[[ "$out" == *"Schedule #7102 removed"* ]] || t_fail "the removal was not reported: $out"
[[ "$out" == *"countdown"* ]] && t_fail "a user timer produced a schedule warning: $out"
t_pass "a user timer does not produce a schedule countdown warning"

# ---- 3. a failed fired record keeps the once row, and remove is not not-found
cli cancel >/dev/null 2>&1 || true
t_wait_for status IDLE 5 || t_fail "the user timer did not cancel"
rm -f "$FIRED"
mkdir "$FIRED"
printf '7201\t%s\tonce\tpoweroff\t-\n' "$(date +%H:%M)" >> "$S"
t_poke
t_wait_for status COUNTDOWN_SCHED 8 || t_fail "the once schedule did not fire"
grep -q '^7201'$'\t' "$S" || t_fail "the once row was removed despite a failed fired record"
t_wait_log "fired record could not be written" 3 || t_fail "the failed fired record was not logged"
out=$(cli schedule remove 7201); rc=$?
(( rc == 0 )) || t_fail "removing the kept once row returned $rc: $out"
[[ "$out" == *"Schedule #7201 removed"* ]] || t_fail "the kept row was not removed: $out"
[[ "$out" == *"no schedule"* ]] && t_fail "remove answered not-found while a countdown is armed: $out"
[[ "$out" == *"countdown"* ]] || t_fail "remove did not warn about the armed countdown: $out"
rmdir "$FIRED"
t_pass "a failed fired record keeps the once row and remove still sees it"

# ---- 4. an old fired record in IDLE is not a running countdown
cli cancel >/dev/null 2>&1 || true
t_wait_for status IDLE 5 || t_fail "the countdown did not cancel"
printf '7301\t%s\t%s\t23:45\tpoweroff\n' "$EPOCHSECONDS" "$(date +%F)" > "$FIRED"
out=$(cli schedule remove 7301); rc=$?
(( rc != 0 )) || t_fail "a fired id at IDLE returned success: $out"
[[ "$out" == *"already fired earlier at 23:45"* ]] || t_fail "the old firing was not reported with its time: $out"
[[ "$out" == *"countdown is running"* ]] && t_fail "an IDLE state was called a running countdown: $out"
[[ "$out" == *"no schedule"* ]] && t_fail "a known fired id was called not-found: $out"
t_pass "a fired record at IDLE says nothing is armed"

# ---- 5. a symlink at results/ is refused before any write
mkdir -p "$T_ROOT/results-target"
printf 'keep\n' > "$T_ROOT/results-target/canary"
if [[ -d "$RESULTS" ]]; then
  find "$RESULTS" -maxdepth 1 -type f -delete 2>/dev/null || true
  rmdir "$RESULTS" 2>/dev/null || true
fi
ln -s "$T_ROOT/results-target" "$RESULTS"
out=$(cli schedule add "$(date -d '+6 hours' +%H:%M)" daily poweroff); rc=$?
(( rc != 0 )) || t_fail "an add through a results symlink returned success: $out"
[[ "$out" == *"Schedule added:"* ]] && t_fail "an add through a results symlink printed success: $out"
[[ "$(cat "$T_ROOT/results-target/canary")" == "keep" ]] || t_fail "the results symlink target was modified"
rm -f "$RESULTS"
t_pass "a symlink at results/ is refused"

# ---- 6. a symlink at fired.tsv is refused, not appended through
rm -f "$FIRED"
printf 'untouched\n' > "$T_ROOT/fired-canary"
ln -s "$T_ROOT/fired-canary" "$FIRED"
printf '7401\t%s\tonce\tpoweroff\t-\n' "$(date +%H:%M)" >> "$S"
t_poke
t_wait_log "fired record.*symlink" 8 || t_fail "the fired-record symlink was not refused"
grep -q '^7401'$'\t' "$S" || t_fail "the once row was removed without a fired record"
[[ "$(cat "$T_ROOT/fired-canary")" == "untouched" ]] || t_fail "the fired.tsv symlink target was modified"
rm -f "$FIRED"
t_pass "a symlink at fired.tsv is refused and its target is untouched"

echo "test_schedule_guard: all passed"
