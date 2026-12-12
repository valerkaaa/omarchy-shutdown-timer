#!/usr/bin/env bash
# Gesture tests: the dial, the wheel, the hold and the confirm sheet.
#
# These need the running shell (they drive the widget's IPC), so unlike the
# other tests they cannot run against an isolated daemon. When no shell
# answers, the test skips instead of failing: `bash tools/acceptance.sh` is
# still the gate for the daemon side.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PLUGIN"
CTL=(bash control.sh)
IPC=(omarchy-shell honor.shutdown-timer)

pass=0; fail=0
ok()   { echo "  ok   $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL $1"; fail=$((fail + 1)); }

json() { python3 -c "import sys,json;d=json.load(sys.stdin);print(d$1)" 2>/dev/null; }

# The widget learns about a timer re-armed through `control.sh` on its next
# poll (refreshIntervalSec). Reading a fixed `sleep 1` after `set 30` is a race
# with that poll: the wheel then computes from the base of the previous timer
# (25 + 10 -> 35 instead of 30 + 10 -> 40). Wait for the widget's own reported
# timeLeft, the same way test_absolute waits for the daemon's target.
wait_time_left() { # min_seconds
  local i st act left
  for i in $(seq 1 60); do
    read -r st act left <<< "$("${IPC[@]}" status)"
    [[ "$left" =~ ^[0-9]+$ ]] && (( left >= $1 )) && return 0
    sleep 0.1
  done
  return 1
}

# The wheel's set travels through the widget's asynchronous Process. A direct
# `control.sh set` issued before it lands is overwritten by it — the test then
# reads the wheel's value and calls a working widget broken.
wait_daemon_minutes() { # min_seconds max_seconds
  local i left m s total
  for i in $(seq 1 40); do
    left=$("${CTL[@]}" status | awk '/Time left/ {print $3}')
    if [[ "$left" =~ ^([0-9]+):([0-9]{2})$ ]]; then
      total=$((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}))
      (( total >= $1 && total <= $2 )) && return 0
    fi
    sleep 0.1
  done
  return 1
}

if ! "${IPC[@]}" status >/dev/null 2>&1; then
  echo "SKIP: no running shell (gesture tests need the live widget)"
  exit 0
fi

cleanup() {
  "${CTL[@]}" cancel >/dev/null 2>&1 || true
  "${CTL[@]}" override off >/dev/null 2>&1 || true
}
trap cleanup EXIT

"${CTL[@]}" override echo >/dev/null 2>&1

# The widget's IPC answers "Target not found." while the shell is still loading
# the popup, which a loaded machine can stretch past a fixed wait. Ask again
# instead of reading the error string as a broken dial.
dial_geometry() { # -> "w h"
  local i w h out
  for i in $(seq 1 25); do
    out=$("${IPC[@]}" debugDial "0,0" 2>/dev/null | json "['w'],d['h']")
    read -r w h <<< "${out//,/ }" 2>/dev/null || true
    [[ "${w:-}" =~ ^[0-9]+$ && "${h:-}" =~ ^[0-9]+$ ]] && (( w > 0 )) && { echo "$w $h"; return 0; }
    sleep 0.2
  done
  return 1
}

dial_minutes() { # x,y
  local i got
  for i in $(seq 1 25); do
    got=$("${IPC[@]}" debugDial "$1" 2>/dev/null | json "['minutes']")
    [[ "$got" =~ ^[0-9]+$ ]] && { echo "$got"; return 0; }
    sleep 0.2
  done
  return 1
}

# ---- the dial's angle map: top 0, right 180, bottom 360, left 540 of 720
# Точки считаются от центра диска: попап бывает разной ширины, и зашитые
# координаты попадали бы в край или за него (диск тогда клампит угол).
read -r DW DH <<< "$(dial_geometry)"
CX=$((DW / 2)); CY=$((DH / 2)); R=$((DW * 45 / 100))
[[ "$DW" -gt 0 ]] && ok "dial: geometry ${DW}x${DH}" || bad "dial: geometry not reported"

# Верх — точка замыкания шкалы: 0 и 120 сходятся в одном угле, и какая из
# двух величин выйдет, решает округление на пикселе. Оба ответа верны.
got=$(dial_minutes "$CX,$((CY - R))")
[[ "$got" == "0" || "$got" == "120" ]] && ok "dial: 12 o'clock is the wrap (0/120)" || bad "dial top gave '$got'"
got=$(dial_minutes "$((CX + R)),$CY")
[[ "$got" == "30" ]] && ok "dial: 3 o'clock is 30 min of 120" || bad "dial right gave '$got'"
got=$(dial_minutes "$CX,$((CY + R))")
[[ "$got" == "60" ]] && ok "dial: 6 o'clock is 60 min of 120" || bad "dial bottom gave '$got'"

# ---- the drag is relative: a quarter turn is +15 min, Shift a quarter of 12
"${CTL[@]}" cancel >/dev/null 2>&1; sleep 0.5
before=$("${IPC[@]}" debugDrag 0 0 false | json "['minutes']")
after=$("${IPC[@]}" debugDrag 0 90 false | json "['minutes']")
[[ "$after" -eq $(( before + 15 )) ]] && ok "drag: a quarter turn adds 15 min ($before -> $after)" || bad "drag $before -> $after (want +15)"

before=$("${IPC[@]}" debugDrag 0 0 false | json "['minutes']")
after=$("${IPC[@]}" debugDrag 0 90 true | json "['minutes']")
[[ "$after" -eq $(( before + 3 )) ]] && ok "drag: Shift quarter turn adds 3, not 15 ($before -> $after)" || bad "fine drag $before -> $after (want +3)"

before=$("${IPC[@]}" debugDrag 0 0 false | json "['minutes']")
after=$("${IPC[@]}" debugDrag 0 0 false | json "['minutes']")
[[ "$after" -eq "$before" ]] && ok "drag: a press without movement changes nothing" || bad "idle drag moved $before -> $after"
"${CTL[@]}" cancel >/dev/null 2>&1; sleep 0.4

# ---- the wheel: +5 and -15 in IDLE, +10 while running
"${CTL[@]}" set 30 >/dev/null 2>&1; sleep 1
got=$("${IPC[@]}" debugWheel 5 | json "['minutes']")
[[ "$got" == "35" ]] && ok "wheel: +5 in IDLE -> 35" || bad "wheel +5 gave '$got'"
got=$("${IPC[@]}" debugWheel 5 | json "['minutes']")
[[ "$got" == "40" ]] && ok "wheel: a second quick notch adds again (35 -> 40)" || bad "wheel second notch gave '$got'"
got=$("${IPC[@]}" debugWheel -15 | json "['minutes']")
[[ "$got" == "25" ]] && ok "wheel: -15 -> 25" || bad "wheel -15 gave '$got'"
wait_daemon_minutes 1440 1500 || bad "the wheel's 25 min never reached the daemon"
"${CTL[@]}" set 30 >/dev/null 2>&1
wait_time_left 1790 || bad "widget did not see the re-armed 30 min timer"
# The wheel keeps its local base for one poll after its own notch (that is what
# makes a fast second notch add up). Give that window time to close, so this
# notch is based on the timer the test just re-armed — the case a human hits by
# clicking a preset and scrolling a moment later.
sleep 1.6
got=$("${IPC[@]}" debugWheel 10 | json "['minutes']")
[[ "$got" == "40" ]] && ok "wheel: +10 while running -> 40" || bad "wheel running gave '$got'"

# ---- exact input: minutes and seconds
"${CTL[@]}" cancel >/dev/null 2>&1; sleep 0.5
"${IPC[@]}" debugExact "1" >/dev/null; sleep 1
st=$("${CTL[@]}" status | head -1)
[[ "$st" == "Status: ACTIVE" ]] && ok "exact: '1' starts a one-minute timer" || bad "exact 1 left '$st'"
"${IPC[@]}" debugBoxes 0 40 >/dev/null; sleep 1.2
left=$("${CTL[@]}" status | awk '/Time left/ {print $3}'); left=${left#00:}
(( left >= 35 && left <= 40 )) && ok "boxes: 0 + 40 starts 40 seconds (${left}s)" || bad "boxes left=$left"

"${CTL[@]}" cancel >/dev/null 2>&1; sleep 0.5
"${IPC[@]}" debugExact "30s" >/dev/null; sleep 1.2
left=$("${CTL[@]}" status | awk '/Time left/ {print $3}')
left=${left#00:}
(( left >= 25 && left <= 30 )) && ok "exact: '30s' starts a 30 second timer (${left}s)" || bad "exact 30s left=$left"
"${CTL[@]}" cancel >/dev/null 2>&1; sleep 0.5

# ---- hold-to-cancel: a short hold must not cancel, a long one must
"${CTL[@]}" set 30 >/dev/null 2>&1; sleep 1
"${IPC[@]}" debugHoldStart >/dev/null; sleep 0.2
got=$("${IPC[@]}" debugHoldEnd | json "['fired']")
[[ "$got" == "False" ]] && ok "hold: 200 ms does not cancel" || bad "short hold fired=$got"
st=$("${CTL[@]}" status | head -1)
[[ "$st" == "Status: ACTIVE" ]] && ok "hold: timer still ACTIVE after a short hold" || bad "short hold left '$st'"

"${IPC[@]}" debugHoldStart >/dev/null; sleep 0.65
got=$("${IPC[@]}" debugHoldEnd | json "['fired']")
[[ "$got" == "True" ]] && ok "hold: 650 ms cancels" || bad "long hold fired=$got"
sleep 1
st=$("${CTL[@]}" status | head -1)
[[ "$st" == "Status: IDLE" ]] && ok "hold: timer is IDLE after a long hold" || bad "long hold left '$st'"

# ---- the confirm sheet: keep it, then cancel
"${CTL[@]}" set 30 >/dev/null 2>&1; sleep 1
got=$("${IPC[@]}" debugConfirm | json "['open']")
[[ "$got" == "True" ]] && ok "confirm: the sheet opens" || bad "confirm open=$got"
"${IPC[@]}" debugConfirmAnswer no >/dev/null; sleep 0.3
st=$("${CTL[@]}" status | head -1)
[[ "$st" == "Status: ACTIVE" ]] && ok "confirm: 'keep it' leaves the timer running" || bad "keep left '$st'"

"${IPC[@]}" debugConfirm >/dev/null; sleep 0.3
"${IPC[@]}" debugConfirmAnswer yes >/dev/null; sleep 0.8
st=$("${CTL[@]}" status | head -1)
[[ "$st" == "Status: IDLE" ]] && ok "confirm: 'cancel timer' stops it" || bad "confirm yes left '$st'"

echo "== gestures: $pass passed, $fail failed =="
(( fail == 0 ))
