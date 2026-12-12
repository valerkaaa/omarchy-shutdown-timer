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


# Typing with fixed sleeps loses keys under load: the suite once turned `1440`
# into `10` because another test was running next to it. Every keystroke is
# confirmed against the box text instead, and a lost one is sent again — the
# loop always decides from what the box actually shows.
box_value() { # box -> current text of that box
  local t
  t=$(texts)
  if [[ $t =~ \"$1\":\"([^\"]*)\" ]]; then printf '%s' "${BASH_REMATCH[1]}"; fi
}

box_settle() { # box value [attempts of 50 ms]
  local i
  for ((i = 0; i < ${3:-40}; i++)); do
    [[ "$(box_value "$1")" == "$2" ]] && return 0
    sleep 0.05
  done
  return 1
}

clear_box() { # box
  local i
  for ((i = 0; i < 8; i++)); do
    [[ -z "$(box_value "$1")" ]] && return 0
    wtype -k BackSpace
    sleep 0.1
  done
}

type_into() { # box digits [attempts]
  local box="$1" digits="$2" cur i
  for ((i = 0; i < ${3:-40}; i++)); do
    cur=$(box_value "$box")
    [[ "$cur" == "$digits" ]] && return 0
    if [[ "$digits" == "$cur"* && ${#cur} -lt ${#digits} ]]; then
      wtype "${digits:${#cur}:1}"
    else
      # The box shows something that is not a prefix of what we want (a stale
      # digit, or a keystroke that landed twice): start that box over.
      clear_box "$box"
    fi
    sleep 0.15
  done
  return 1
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
type_into mm 7
case "$(texts)" in *'"mm":"7"'*) ok "a typed digit lands in the box" ;; *) bad "typed digit lost: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 420 "7 minutes starts 420 s"

# --- range clamp: 1440 (24 h) is reachable, and a fourth digit past it is refused
reset_panel; open_focus
type_into mm 1440
case "$(texts)" in *'"mm":"1440"'*) ok "1440 minutes can be typed (the ceiling is reachable)" ;; *) bad "1440 was not accepted: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 86400 "1440 minutes starts 86400 s"

reset_panel; open_focus
# The box clamps, so it never reaches 1500 and type_into gives up — that is the
# expected outcome here, not an error.
type_into mm 1500 12 || true
case "$(texts)" in *'"mm":"1500"'*) bad "1500 is above the ceiling and was accepted" ;; *) ok "a value above 1440 is refused" ;; esac
wtype -k Return; sleep 1.2

# --- Tab reaches the seconds box ------------------------------------------
reset_panel; open_focus
type_into mm 1
wtype -k Tab
# Tab is a keystroke like any other: wait for the focus flag, and press it once
# more if the first one was lost, instead of sleeping and hoping.
for _ in 1 2 3; do
  case "$(texts)" in *'"ssFocus":true'*) break ;; esac
  sleep 0.3
  case "$(texts)" in *'"ssFocus":true'*) break ;; esac
  wtype -k Tab
done
type_into ss 30
case "$(texts)" in
  *'"mm":"1","ss":"30"'*) ok "Tab moves into the seconds box" ;;
  *) bad "Tab did not reach the seconds box: $(texts)" ;;
esac
wtype -k Return; sleep 1.2
expect_state 90 "1:30 starts 90 s"

# --- Backspace ------------------------------------------------------------
reset_panel; open_focus
type_into mm 459
wtype -k BackSpace
box_settle mm 45 40 || true
case "$(texts)" in *'"mm":"45"'*) ok "Backspace removes the last digit" ;; *) bad "Backspace failed: $(texts)" ;; esac
wtype -k Return; sleep 1.2
expect_state 2700 "45 minutes starts 2700 s"

reset_panel
echo "  -- exact fields: $pass passed, $fail failed"
(( fail == 0 )) || exit 1
