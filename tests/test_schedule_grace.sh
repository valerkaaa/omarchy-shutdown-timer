#!/usr/bin/env bash
# A schedule due in the minute the daemon starts (or up to two minutes before
# its first IDLE check) must still fire; one ten minutes late must not.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT

mkdir -p "$T_STATE"
printf '{"overlaySeconds":5}\n' > "$T_STATE/settings.json"
t_setup
SCHED="$T_STATE/schedules.tsv"
today=$(date +%u)

# One minute ago: within the catch-up window.
printf 'g1\t%s\t%s\tpoweroff\t-\n' "$(date -d '1 minute ago' +%H:%M)" "$today" > "$SCHED"
t_send "ping"
t_wait_for status COUNTDOWN_SCHED 6 || t_fail "a schedule one minute late did not fire (st=$(t_state status))"
t_pass "a schedule due one minute ago is caught up"
t_send "cancel"
t_wait_for status IDLE 4 || t_fail "cancel failed"

# Ten minutes ago: far outside the window, must stay idle.
printf 'g2\t%s\t%s\tpoweroff\t-\n' "$(date -d '10 minutes ago' +%H:%M)" "$today" > "$SCHED"
t_send "ping"
sleep 1.2
[[ "$(t_state status)" == "IDLE" ]] || t_fail "a schedule ten minutes late fired (st=$(t_state status))"
t_pass "a schedule ten minutes late stays idle"

echo "test_schedule_grace: all passed"
