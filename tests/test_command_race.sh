#!/usr/bin/env bash
# A burst of commands (wheel notches, two clicks, a script loop) must not lose
# any of them: the control file is published by rename and claimed by rename,
# not read-and-unlink in place.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT
t_setup

N=12
i=0
# Publish exactly like control.sh does (unique temp + rename + poke), without
# ensure: concurrent `ensure` calls fight over the lock and are a different
# concern. This isolates the queue contract.
send_raw() {
  local t name
  mkdir -p "$T_STATE/control.d" || return 1
  t=$(mktemp "$T_STATE/.control.XXXXXX") || return 1
  printf 'set-secs:300:poweroff\n' > "$t" || { rm -f "$t"; return 1; }
  name="${EPOCHREALTIME//[.,]/}-$$-${RANDOM}"
  mv -f "$t" "$T_STATE/control.d/$name" || return 1
  exec 4<>"$T_STATE/wake"
  printf '\n' >&4
  exec 4>&-
}
pids=()
while (( i < N )); do
  send_raw &
  pids+=($!)
  i=$((i + 1))
done
wait "${pids[@]}"

# The daemon applies them in order; the history row is written per `set` after
# the state commits, so its count is the number of delivered commands.
for _ in $(seq 1 80); do
  [[ "$(grep -c $'\tset\t' "$T_STATE/history.tsv" 2>/dev/null || echo 0)" -ge "$N" ]] && break
  sleep 0.1
done
delivered=$(grep -c $'\tset\t' "$T_STATE/history.tsv" 2>/dev/null || true)
[[ "${delivered:-0}" -ge "$N" ]] || t_fail "only $delivered of $N commands reached the daemon"

t_assert_eq "$(t_state status)" "ACTIVE" "the last command left the timer ACTIVE"
left=$(t_state timeLeft)
(( left >= 295 && left <= 300 )) || t_fail "wrong deadline after the burst: ${left}s"
t_pass "the last command's deadline is on disk (${left}s)"

echo "test_command_race: all passed"
