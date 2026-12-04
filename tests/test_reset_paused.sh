#!/usr/bin/env bash
# Reset on a paused timer restarts the frozen remainder, not a hardcoded 30 min
# (a paused state carries targetTime 0, so targetTime - startTime went negative).
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"
trap t_teardown EXIT
t_setup

t_send "set:120:poweroff"
t_wait_for status ACTIVE 4 || t_fail "timer did not arm"
t_send "pause"
t_wait_for status PAUSED 4 || t_fail "timer did not pause"
frozen=$(t_state timeLeft)
t_send "reset"
t_wait_for status ACTIVE 4 || t_fail "reset did not re-arm"
after=$(t_state timeLeft)
# The frozen remainder is ~7199 s; a hardcoded 1800 is the bug.
(( after >= frozen - 5 && after <= frozen + 5 )) || t_fail "reset armed ${after}s, frozen was ${frozen}s"
t_pass "reset on PAUSED restarts the frozen remainder (${after}s)"

echo "test_reset_paused: all passed"
