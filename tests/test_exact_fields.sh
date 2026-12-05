#!/usr/bin/env bash
# test_exact_fields.sh — the mm/ss boxes are read-only to Qt (a writable
# QQuickTextInput pulls the whole clipboard on every change, QTBUG-149610), so
# the plugin feeds the digits itself. That makes typing, the range clamp, Tab
# and Backspace the plugin's own code and worth a test.
#
# Needs the running widget, like the layout and gesture tests: it drives the
# real panel with wtype and reads the state back from the daemon.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PLUGIN"
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}"
IPC=(omarchy-shell honor.shutdown-timer)
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/plugins/shutdown-timer/state.json"

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

if ! "${IPC[@]}" status >/dev/null 2>&1; then
  echo "SKIP: no running shell (this test drives the live panel)"
  exit 0
fi
if ! command -v wtype >/dev/null; then
  echo "SKIP: wtype is not installed"
  exit 0
fi

left() { python3 -c "import json;print(json.load(open('$STATE'))['timeLeft'])"; }
status() { python3 -c "import json;print(json.load(open('$STATE'))['status'])"; }
texts() { "${IPC[@]}" debugTexts; }

reset_panel() {
  bash control.sh cancel >/dev/null 2>&1
  "${IPC[@]}" close >/dev/null 2>&1
  sleep 0.6
}

open_focus() {
  # The panel's first window activation can drop the forced focus, and a busy
  # machine can miss the open entirely. Retry until a box really has focus
  # instead of assuming one attempt is enough (this used to flake ~half the time).
  local i
  for i in 1 2 3 4; do
    "${IPC[@]}" open >/dev/null
    sleep 1.8
    "${IPC[@]}" debugFieldFocus >/dev/null
    sleep 0.5
    case "$(texts)" in *'"mmFocus":true'*) break ;; esac
  done
  # The boxes keep their text across close/open, so a previous run's number
  # would be carried into this one ("7" after "1440" used to read as "14407").
  clear_boxes
}

clear_boxes() {
  local guard=0
  while [[ "$(texts)" =~ \"mm\":\"([^\"]*)\" ]] && [[ -n "${BASH_REMATCH[1]}" ]] && (( guard < 8 )); do
    wtype -k BackSpace; sleep 0.08
    guard=$((guard + 1))
  done
  sleep 0.2
}

expect_state() { # want_left label
  local want="$1" label="$2" got
  got="$(left)"
  if (( got <= want + 2 && got >= want - 2 )); then ok "$label (left=${got}s)"
  else bad "$label: left=${got}s, want ~${want}s"; fi
}

# A live test arms real timers on the live state. Force the dry-run override for
# the whole run: if the test is killed (SIGKILL skips the trap) the armed timer
# fires `echo` instead of powering the machine off. The 2026-12-04 incident was
# exactly this — a live test left a real timer armed. Cleared on a clean exit.
bash control.sh override echo >/dev/null 2>&1 || true
trap 'bash control.sh cancel >/dev/null 2>&1; "${IPC[@]}" close >/dev/null 2>&1 || true; bash control.sh override off >/dev/null 2>&1 || true' EXIT

# --- the security property: Qt never sees a writable field -----------------
reset_panel; open_focus
case "$(texts)" in
  *'"mmReadOnly":true'*'"ssReadOnly":true'*) ok "both boxes are read-only to Qt" ;;
  *) bad "a box is writable to Qt: $(texts)" ;;
esac

# --- digits ---------------------------------------------------------------
wtype 7; sleep 0.3
case "$(texts)" in *'"mm":"7"'*) ok "a typed digit lands in the box" ;; *) bad "typed digit lost: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 420 "7 minutes starts 420 s"

# --- range clamp: 1440 (24 h) is reachable, and a fourth digit past it is refused
reset_panel; open_focus
wtype 1; sleep 0.1; wtype 4; sleep 0.1; wtype 4; sleep 0.1; wtype 0; sleep 0.3
case "$(texts)" in *'"mm":"1440"'*) ok "1440 minutes can be typed (the ceiling is reachable)" ;; *) bad "1440 was not accepted: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 86400 "1440 minutes starts 86400 s"

reset_panel; open_focus
wtype 1; sleep 0.1; wtype 5; sleep 0.1; wtype 0; sleep 0.1; wtype 0; sleep 0.3
case "$(texts)" in *'"mm":"1500"'*) bad "1500 is above the ceiling and was accepted" ;; *) ok "a value above 1440 is refused" ;; esac
wtype -k Return; sleep 1.2

# --- Tab reaches the seconds box ------------------------------------------
reset_panel; open_focus
wtype 1; sleep 0.2; wtype -k Tab; sleep 0.4; wtype 3; sleep 0.1; wtype 0; sleep 0.3
case "$(texts)" in
  *'"mm":"1","ss":"30"'*) ok "Tab moves into the seconds box" ;;
  *) bad "Tab did not reach the seconds box: $(texts)" ;;
esac
wtype -k Return; sleep 1.2
expect_state 90 "1:30 starts 90 s"

# --- Backspace ------------------------------------------------------------
reset_panel; open_focus
wtype 4; sleep 0.1; wtype 5; sleep 0.1; wtype 9; sleep 0.2; wtype -k BackSpace; sleep 0.3
case "$(texts)" in *'"mm":"45"'*) ok "Backspace removes the last digit" ;; *) bad "Backspace failed: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 2700 "45 minutes starts 2700 s"

reset_panel
echo "  -- exact fields: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
