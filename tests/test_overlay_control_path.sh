#!/usr/bin/env bash
# test_overlay_control_path.sh — the path the overlay computes for control.sh
# must be absolute, and the confirmed snooze path must actually reach the daemon.
#
# The class of defect: `String(Qt.resolvedUrl("control.sh")).replace(/^file:\/\/+/, "")`
# strips *all* leading slashes, so `file:///home/…` becomes `home/…`. The live
# shell runs from /home/honor, so `bash home/honor/…/control.sh snooze 5` exits
# 127 and the button does nothing. The old queue-only `send` path hid it: the
# fallback writes the command into control.d and the daemon still saw it.
#
# Two things are therefore checked: the regex in the file resolves to an
# absolute path, and the argv the overlay builds — run from /home/honor — gets
# an answer from the daemon instead of 127 or a silent queue write.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

CTL="$PLUGIN_DIR/control.sh"
pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

# ---- the expression in the file resolves to an absolute path ----------------
computed=$(python3 - "$PLUGIN_DIR/Overlay.qml" "$CTL" <<'PY' || true
import re, sys

src = open(sys.argv[1]).read()
anchor = src.find('Qt.resolvedUrl("control.sh")')
if anchor < 0:
    sys.exit("no resolvedUrl(\"control.sh\") in the overlay")
i = src.index('.replace(/', anchor) + len('.replace(/')
k = i
while True:
    if src[k] == '\\':
        k += 2
        continue
    if src[k] == '/':
        break
    k += 1
pattern = src[i:k].replace('\\/', '/')
url = "file://" + sys.argv[2]          # file:///home/…
plugin_dir = re.compile(pattern).sub("", url)
plugin_dir = re.sub(r'/control\.sh$', '', plugin_dir)
print(plugin_dir + "/control.sh")
PY
)
if [[ "$computed" == "$CTL" ]]; then
  ok "the overlay's controlPath is the absolute $CTL"
else
  bad "the overlay's controlPath is '$computed', want '$CTL' (a relative path makes the live shell exit 127)"
fi

# ---- and running it from /home/honor does not die with 127 -----------------
mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":"","snoozeLimit":3,"snoozeMins":5}' > "$T_STATE/settings.json"
t_setup
trap t_teardown EXIT
printf '%s\n' "echo" > "$T_STATE/action-override"

out=$(cd /home/honor && bash "${computed:-$CTL}" snooze 5 2>"$T_ROOT/err"); rc=$?
err=$(<"$T_ROOT/err")
if (( rc == 127 )); then
  bad "the overlay's path exits 127 from /home/honor: $err"
else
  ok "the overlay's path is runnable from /home/honor (rc=$rc)"
fi
if [[ "$err" == *"Нет такого файла"* || "$err" == *"No such file"* ]]; then
  bad "the overlay's path does not exist from /home/honor: $err"
else
  ok "no 'no such file' from /home/honor"
fi

# ---- the confirmed path reaches the daemon, not just the queue -------------
t_send "set-secs:120:poweroff"
t_wait_for status ACTIVE 6 || t_fail "the timer did not arm (status $(t_state status))"
before=$(t_state targetTime)
out=$(cd /home/honor && bash "${computed:-$CTL}" snooze 5 2>"$T_ROOT/err"); rc=$?
err=$(<"$T_ROOT/err")
after=$(t_state targetTime)
if (( rc == 0 )) && [[ "$out" == *"Timer snoozed"* ]]; then
  ok "the snooze the overlay runs is answered by the daemon (rc=0)"
else
  bad "the snooze the overlay runs was not confirmed (rc=$rc, out='$out', err='$err')"
fi
if [[ -n "$after" && -n "$before" ]] && (( after > before )); then
  ok "the deadline moved, so the daemon applied it ($(t_state snoozeCount) snoozes)"
else
  bad "the deadline did not move (before=$before after=$after) — the command never reached the daemon"
fi

# ---- the queue-only fallback is still there for cancel ---------------------
if grep -q 'control.d' "$PLUGIN_DIR/Overlay.qml"; then
  ok "the raw send path keeps its queue fallback (cancel still works on a bad path)"
else
  bad "the raw send path lost its queue fallback — cancel would break the same way"
fi

echo "  -- overlay control path: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
echo "test_overlay_control_path: all passed"
