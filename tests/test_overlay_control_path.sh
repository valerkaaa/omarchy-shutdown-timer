#!/usr/bin/env bash
# test_overlay_control_path.sh — every path the plugin derives from a `file://`
# URL must be absolute and must exist, and the confirmed snooze path must
# actually reach the daemon.
#
# The class of defect: `String(Qt.resolvedUrl("control.sh")).replace(/^file:\/\/+/, "")`
# strips *all* leading slashes, so `file:///home/…` becomes `home/…`. The live
# shell runs from /home/honor, so `bash home/honor/…/control.sh …` exits 127 and
# the button does nothing. The old queue-only `send` path hid it: the fallback
# writes the command into control.d and the daemon still saw it.
#
# The same expression lives in two files and feeds three paths — Overlay.qml
# (controlPath) and Service.qml (controlPath, writeSettingsScript, which drive
# the panel and the settings writer). Checking one file would leave the class
# half covered, so both are resolved here.
set -u
source "$(dirname "${BASH_SOURCE[0]}")/harness.sh"

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

# What the file computes for its own plugin directory, read from the file itself
# rather than assumed: the first `.replace(/…/, "")` after resolvedUrl.
expr_plugin_dir() { # qml plugin-dir
  python3 - "$1" "$2" <<'PY'
import re, sys

src = open(sys.argv[1]).read()
anchor = src.find('Qt.resolvedUrl("control.sh")')
if anchor < 0:
    print("")
    sys.exit(0)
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
url = "file://" + sys.argv[2] + "/control.sh"   # file:///home/…/control.sh
plugin_dir = re.compile(pattern).sub("", url)
plugin_dir = re.sub(r'/control\.sh$', '', plugin_dir)
print(plugin_dir)
PY
}

# ---- both files resolve to an absolute, existing plugin directory ----------
for qml in Overlay.qml Service.qml; do
  dir=$(expr_plugin_dir "$PLUGIN_DIR/$qml" "$PLUGIN_DIR")
  if [[ "$dir" == "$PLUGIN_DIR" ]]; then
    ok "$qml resolves to the absolute $PLUGIN_DIR"
  else
    bad "$qml resolves to '$dir', want '$PLUGIN_DIR' (a relative path makes the live shell exit 127)"
  fi
  for f in control.sh write-settings.sh; do
    [[ "$qml" == Overlay.qml && "$f" == write-settings.sh ]] && continue
    if [[ -f "$dir/$f" ]]; then
      ok "$qml -> $f exists"
    else
      bad "$qml -> $f does not exist ('$dir/$f')"
    fi
  done
done

# ---- the same expression on a path with a space and non-ASCII --------------
# Qt.resolvedUrl() returns a URL, and the worry was that a plugin directory with
# a space or non-ASCII characters would come back percent-encoded, so the path
# after stripping the prefix would not exist. Measured on this machine (Qt
# 6.12.1, qml6): the resolved URL is raw — no %20, no %D0%9C — so the
# transformation must carry such a path through unchanged.
odd_dir="$T_ROOT/Мой каталог"
mkdir -p "$odd_dir" || t_fail "could not create the odd directory"
printf '#!/usr/bin/env bash\necho probe\n' > "$odd_dir/control.sh"
printf '#!/usr/bin/env bash\necho probe\n' > "$odd_dir/write-settings.sh"
for qml in Overlay.qml Service.qml; do
  dir=$(expr_plugin_dir "$PLUGIN_DIR/$qml" "$odd_dir")
  if [[ "$dir" == "$odd_dir" && -f "$dir/control.sh" ]]; then
    ok "$qml carries a path with a space and non-ASCII through unchanged"
  else
    bad "$qml mangled a path with a space/non-ASCII: '$dir' (want '$odd_dir')"
  fi
done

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
    11|13) bad "Qt.resolvedUrl now percent-encodes the path (exit $code) — the QML must decode it before use" ;;
    *) echo "  note   the qml6 probe did not run (exit $code) — skipped" ;;
  esac
else
  echo "  note   qml6 is not installed — the engine measurement was skipped"
fi

# ---- both computed paths run from /home/honor ------------------------------
mkdir -p "$T_STATE"
printf '%s\n' '{"overlaySeconds":5,"waitForProcesses":"","webhookUrl":"","snoozeLimit":3,"snoozeMins":5}' > "$T_STATE/settings.json"
t_setup
trap t_teardown EXIT
printf '%s\n' "echo" > "$T_STATE/action-override"

overlay_ctl="$(expr_plugin_dir "$PLUGIN_DIR/Overlay.qml" "$PLUGIN_DIR")/control.sh"
service_ctl="$(expr_plugin_dir "$PLUGIN_DIR/Service.qml" "$PLUGIN_DIR")/control.sh"
for pair in "overlay:$overlay_ctl" "service:$service_ctl"; do
  label="${pair%%:*}"; path="${pair#*:}"
  out=$(cd /home/honor && bash "$path" status 2>"$T_ROOT/err"); rc=$?
  err=$(<"$T_ROOT/err")
  if (( rc == 127 )) || [[ "$err" == *"Нет такого файла"* || "$err" == *"No such file"* ]]; then
    bad "the $label path does not run from /home/honor (rc=$rc): $err"
  else
    ok "the $label path runs from /home/honor (rc=$rc)"
  fi
done

# ---- the confirmed snooze reaches the daemon, not just the queue -----------
t_send "set-secs:120:poweroff"
t_wait_for status ACTIVE 6 || t_fail "the timer did not arm (status $(t_state status))"
before=$(t_state targetTime)
out=$(cd /home/honor && bash "$overlay_ctl" snooze 5 2>"$T_ROOT/err"); rc=$?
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
