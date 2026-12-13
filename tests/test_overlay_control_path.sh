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

# ---- the same expression on a path with a space and non-ASCII --------------
# Qt.resolvedUrl() returns a URL, and the worry was that a plugin directory with
# a space or non-ASCII characters would come back percent-encoded, so the path
# after stripping the prefix would not exist. Measured on this machine (Qt
# 6.12.1, qml6): the resolved URL is raw — no %20, no %D0%9C — so the
# transformation must carry such a path through unchanged, and a real file with
# that name must come out of it.
odd_dir="$T_ROOT/Мой каталог"
mkdir -p "$odd_dir" || t_fail "could not create the odd directory"
odd_ctl="$odd_dir/control.sh"
printf '#!/usr/bin/env bash\necho probe\n' > "$odd_ctl"
odd_computed=$(python3 - "$PLUGIN_DIR/Overlay.qml" "$odd_ctl" <<'PYODD' || true
import re, sys
src = open(sys.argv[1]).read()
anchor = src.find('Qt.resolvedUrl("control.sh")')
if anchor < 0:
    sys.exit("no resolvedUrl")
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
url = "file://" + sys.argv[2]
plugin_dir = re.compile(pattern).sub("", url)
plugin_dir = re.sub(r'/control\.sh$', '', plugin_dir)
print(plugin_dir + "/control.sh")
PYODD
)
if [[ "$odd_computed" == "$odd_ctl" && -f "$odd_computed" ]]; then
  ok "a path with a space and non-ASCII characters survives the expression unchanged"
else
  bad "the expression mangled a path with a space/non-ASCII: '$odd_computed' (want '$odd_ctl')"
fi

# ---- and the engine itself does not percent-encode it ----------------------
if command -v qml6 >/dev/null 2>&1; then
  probe_dir="$T_ROOT/url probe"
  mkdir -p "$probe_dir"
  cat > "$probe_dir/probe.qml" <<'QML'
import QtQuick
Item {
  width: 1; height: 1
  Component.onCompleted: {
    var u = String(Qt.resolvedUrl("control.sh"))
    Qt.exit(10 + (u.indexOf("%") >= 0 ? 1 : 0) + (u.indexOf(" ") >= 0 ? 2 : 0))
  }
}
QML
  QT_QPA_PLATFORM=offscreen timeout 20 qml6 "$probe_dir/probe.qml" >/dev/null 2>&1
  code=$?
  case "$code" in
    12) ok "Qt.resolvedUrl keeps the path raw (exit 12: a space, no percent-encoding)" ;;
    10) ok "Qt.resolvedUrl keeps the path raw (exit 10: no percent-encoding)" ;;
    11|13) bad "Qt.resolvedUrl now percent-encodes the path (exit $code) — controlPath must decode it before use" ;;
    *) echo "  note   the qml6 probe did not run (exit $code) — skipped" ;;
  esac
else
  echo "  note   qml6 is not installed — the engine measurement was skipped"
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
