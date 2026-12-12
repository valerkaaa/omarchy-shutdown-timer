#!/usr/bin/env bash
# `schedule add` must report success only after the daemon confirms the row
# reached schedules.tsv, and an orphaned result file must not live forever.
#
# The old add path was the same class as the 3.0.15 removal finding:
#   - daemon.sh appended with `>> "$SCHEDULES_FILE"` and logged "schedule
#     added" without checking the write, and a symlink there was followed;
#   - control.sh slept 0.3 s and printed "Schedule added" unconditionally.
#
# Fault injection: a PATH `mv` shim fails only when the destination is
# schedules.tsv. The durable add (mktemp + mv -fT) then fails; the old `>>`
# append does not notice.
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

cli_add() { # HH:MM days [action] — stdout+stderr, rc in $?
  bash "$PLUGIN_DIR/control.sh" schedule add "$1" "$2" "${3:-poweroff}" 2>&1
}

t_setup

# ---- 1. a failed write is an error, not "Schedule added"
: > "$T_ROOT/fail-mv"
out=$(cli_add 23:30 1,2,3 poweroff); rc=$?
rm -f "$T_ROOT/fail-mv"
(( rc != 0 )) || t_fail "a blocked write returned success: $out"
[[ "$out" == *"was not added"* ]] || t_fail "a blocked write did not report an error: $out"
[[ "$out" == *"Schedule added:"* ]] && t_fail "a blocked write printed success: $out"
[[ -f "$S" ]] && grep -q $'\t23:30\t' "$S" && t_fail "a row reached schedules.tsv despite the failed replacement"
t_pass "a blocked write fails and does not print Schedule added"

# ---- 2. a symlink at schedules.tsv is refused, and its target is untouched
canary="$T_ROOT/canary"
printf 'untouched\n' > "$canary"
rm -f "$S"
ln -s "$canary" "$S"
out=$(cli_add 23:31 daily poweroff); rc=$?
[[ "$(cat "$canary")" == "untouched" ]] || t_fail "the add wrote through a symlink at schedules.tsv"
(( rc != 0 )) || t_fail "adding through a symlink returned success: $out"
[[ "$out" == *"was not added"* ]] || t_fail "a symlink at schedules.tsv did not report an error: $out"
[[ "$out" == *"Schedule added:"* ]] && t_fail "a symlink at schedules.tsv printed success: $out"
rm -f "$S"
t_pass "a symlink at schedules.tsv is refused and its target is untouched"

# ---- 3. a normal add is confirmed by the daemon
future=$(date -d '+6 hours' +%H:%M)
out=$(cli_add "$future" daily poweroff); rc=$?
(( rc == 0 )) || t_fail "a normal add returned $rc: $out"
[[ "$out" == *"Schedule added:"* ]] || t_fail "a normal add did not print success: $out"
grep -q $'\t'"$future"$'\t.*\tpoweroff\t-' "$S" || t_fail "the confirmed add is not in schedules.tsv"
t_pass "a normal add is confirmed by the daemon and the row is on disk"

# ---- 4. an orphaned result older than the budget is cleaned up
mkdir -p "$RESULTS"
orphan="$RESULTS/6001-orphan"
printf 'late\n' > "$orphan"
touch -d '5 minutes ago' "$orphan"
out=$(cli_add "$(date -d '+7 hours' +%H:%M)" daily poweroff); rc=$?
(( rc == 0 )) || t_fail "the cleanup add returned $rc: $out"
[[ -e "$orphan" ]] && t_fail "an orphaned result file survived the cleanup"
if find "$RESULTS" -maxdepth 1 -type f -print -quit | grep -q .; then
  t_fail "result files were left behind: $(find "$RESULTS" -maxdepth 1 -type f -printf '%f ')"
fi
t_pass "an orphaned result is cleaned up and no result is left behind"

echo "test_schedule_result: all passed"
