#!/usr/bin/env bash
# Digits with a leading zero are decimals, not octal: 08/09 used to abort the
# daemon and 010 silently armed 8 minutes instead of 10.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT
t_setup

t_send "set:010:poweroff"
left=$(t_state timeLeft)
(( left >= 595 && left <= 600 )) || t_fail "set:010 armed ${left}s, want ~600"
t_pass "set:010 is ten minutes"

t_send "set:08:poweroff"
left=$(t_state timeLeft)
(( left >= 475 && left <= 480 )) || t_fail "set:08 armed ${left}s, want ~480"
t_pass "set:08 is eight minutes"

t_send "set-secs:08:poweroff"
left=$(t_state timeLeft)
(( left >= 7 && left <= 8 )) || t_fail "set-secs:08 armed ${left}s, want ~8"
t_pass "set-secs:08 is eight seconds"

before=$(t_state targetTime)
t_send "snooze:08"
sleep 0.2
after=$(t_state targetTime)
(( after - before >= 470 && after - before <= 490 )) || t_fail "snooze:08 moved the target by $((after - before))s, want ~480"
t_pass "snooze:08 adds eight minutes"

pid=$(cat "$T_STATE/daemon.pid")
kill -0 "$pid" 2>/dev/null || t_fail "the daemon died on a leading zero"
t_pass "the daemon survived every leading-zero command"

echo "test_octal: all passed"
