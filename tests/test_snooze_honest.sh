#!/usr/bin/env bash
# test_snooze_honest.sh — a snooze must be confirmed by the daemon before
# anything is allowed to look like it happened.
#
# The reviewer's finding: the overlay closed on `control.sh send snooze:N`, which
# exits 0 as soon as the command is queued, while the daemon can refuse (limit
# reached, state lock busy). The window with the Cancel button went away and the
# timer stayed armed.
#
# The confirmed path is `control.sh snooze N`: the CLI gives the request an id,
# the daemon answers by that id — `ok` only after the new deadline is on disk,
# `refused <reason>` on every refusal — and no answer is a failure. The overlay
# uses that path and stays open on a non-zero exit.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

CTL=(bash "$PLUGIN_DIR/control.sh")
pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

state_field() { # key
  local raw=""
  [[ -f "$T_STATE/state.json" ]] && raw=$(<"$T_STATE/state.json")
  if [[ $raw =~ \"$1\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$1\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  echo ""
}

mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":"","snoozeLimit":0,"snoozeMins":5}' > "$T_STATE/settings.json"
t_setup
trap t_teardown EXIT
printf '%s\n' "echo" > "$T_STATE/action-override"

t_send "set-secs:120:poweroff"
t_wait_for status ACTIVE 6 || t_fail "the timer did not arm (status $(state_field status))"
before=$(state_field targetTime)

# ---- a) the limit is reached: a refusal, and the timer is still armed --------
out=$("${CTL[@]}" snooze 5 2>"$T_ROOT/err"); rc=$?
err=$(<"$T_ROOT/err")
if (( rc != 0 )); then ok "a refused snooze exits non-zero (rc=$rc)"; else bad "a refused snooze returned 0: $out"; fi
if [[ "$out" != *"Timer snoozed"* ]]; then ok "a refused snooze prints no success line"; else bad "a refused snooze printed success: $out"; fi
if [[ "$err" == *"snooze limit is reached"* ]]; then ok "the reason names the limit"; else bad "the reason is not the limit: '$err'"; fi
if [[ "$(state_field targetTime)" == "$before" ]]; then ok "the deadline did not move"; else bad "the deadline moved on a refusal"; fi
if [[ "$(state_field status)" != "IDLE" ]]; then ok "the timer is still armed"; else bad "the timer was disarmed by a refused snooze"; fi

# ---- b) the daemon cannot commit: no answer is a failure, not a success ------
# A busy *state lock* does not block a snooze: the daemon is the only writer of
# state.json in normal operation and writes it directly — the lock guards the
# fire path and control.sh's own write, not this one. The write can still fail,
# and then the request stays pending and nothing answers.
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":"","snoozeLimit":3,"snoozeMins":5}' > "$T_STATE/settings.json"
# The daemon re-reads settings at the top of each tick; the timer is armed, so
# one second is a full iteration.
sleep 1.5
before_b=$(state_field targetTime)
# A directory where write_state() wants its temp file: every state write fails,
# while the command queue and results/ stay writable — the daemon accepts the
# request, cannot commit it, and answers nothing.
mkdir "$T_STATE/state.json.tmp" || t_fail "could not block the state write"
out=$("${CTL[@]}" snooze 5 2>"$T_ROOT/err"); rc=$?
err=$(<"$T_ROOT/err")
rmdir "$T_STATE/state.json.tmp" 2>/dev/null || true
if (( rc != 0 )); then ok "a snooze the daemon cannot commit exits non-zero (rc=$rc)"; else bad "it returned 0 although the state could not be written: $out"; fi
if [[ "$out" != *"Timer snoozed"* ]]; then ok "no success line when the commit could not happen"; else bad "success printed without a commit: $out"; fi
if [[ "$err" == *"did not answer"* || "$err" == *"deadline did not move"* ]]; then ok "the failure says the commit was not confirmed"; else bad "the failure does not explain itself: '$err'"; fi
if [[ "$(state_field targetTime)" == "$before_b" ]]; then ok "the deadline did not move"; else bad "the deadline moved without a commit"; fi
if [[ "$(state_field status)" != "IDLE" ]]; then ok "the timer is still armed after an unconfirmed snooze"; else bad "the timer was disarmed by an unconfirmed snooze"; fi

# ---- c) control: a snooze that the daemon accepts ---------------------------
out=$("${CTL[@]}" snooze 5 2>"$T_ROOT/err"); rc=$?
err=$(<"$T_ROOT/err")
if (( rc == 0 )); then ok "an accepted snooze exits 0"; else bad "an accepted snooze failed (rc=$rc): $err"; fi
if [[ "$out" == *"Timer snoozed by 5 min"* ]]; then ok "an accepted snooze prints the success line"; else bad "no success line: '$out'"; fi
after=$(state_field targetTime)
if [[ -n "$after" && -n "$before" ]] && (( after > before )); then ok "the deadline moved ($((after - before))s)"; else bad "the deadline did not move (before=$before after=$after)"; fi

# ---- d) the overlay must use the confirmed path ----------------------------
if grep -q 'sendCli(\["snooze"' "$PLUGIN_DIR/Overlay.qml"; then
  ok "the overlay runs the confirmed snooze path, not the queue-only send"
else
  bad "the overlay still queues the snooze through send"
fi
if grep -q 'exitCode !== 0' "$PLUGIN_DIR/Overlay.qml"; then
  ok "the overlay keeps the window open on a non-zero exit"
else
  bad "the overlay does not check the exit code"
fi

echo "  -- snooze honesty: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
echo "test_snooze_honest: all passed"
