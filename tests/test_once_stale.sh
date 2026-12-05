#!/usr/bin/env bash
# A `once` row that has already fired must never fire again, even when its row
# could not be removed from schedules.tsv (a failed write, a crash between the
# fire and the removal). The stamp is the firing DATE. A stamp from an earlier
# day must block the row exactly as today's stamp does: the row is spent.
#
# Reproduced on 0f74a45: a row stamped yesterday, in the current minute, fires
# again on the next start (`schedule ... fired`, then `firing poweroff`).
#
# Timing: a schedule fires on the first IDLE tick inside its two-minute window
# after its minute, then the countdown window (overlaySeconds) runs. The test
# waits for the real outcome with a deadline, not fixed sleeps.
#
# Runs against a copy and an isolated XDG_STATE_HOME; the live widget is not touched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-once.XXXXXX")
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p/daemon.sh" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

export XDG_STATE_HOME="$TMP/s"
S="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
F="$TMP/fire.log"
mkdir -p "$S" "$TMP/p" "$TMP/h"
cp "$PLUGIN/daemon.sh" "$PLUGIN/control.sh" "$PLUGIN/manifest.json" "$TMP/p/"
printf '%s\n' "$TMP/record" > "$S/action-override"
cat > "$TMP/record" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$F"
SH
chmod +x "$TMP/record"
printf '{"overlaySeconds":2}\n' > "$S/settings.json"

alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }
fires() { if [[ -s "$F" ]]; then grep -c . "$F"; else echo 0; fi; }

wait_fires() { # seconds, count
  local i
  for i in $(seq 1 $(( $1 * 10 ))); do
    [[ "$(fires)" -ge "$2" ]] && return 0
    sleep 0.1
  done
  return 1
}

start() {
  # The daemon must not inherit this shell's stdout: `pid=$(start)` waits for
  # every writer of that pipe, so a daemon holding it would hang the test.
  # Its pid is read from the pid file instead of the command substitution.
  HOME="$TMP/h" setsid bash "$TMP/p/daemon.sh" >/dev/null 2>&1 </dev/null &
  disown 2>/dev/null || true
  local i p
  for i in $(seq 1 60); do
    p=$(cat "$S/daemon.pid" 2>/dev/null || true)
    if alive "$p"; then echo "$p"; return 0; fi
    sleep 0.1
  done
  return 1
}
stop() { # pid — stop this test's daemon only
  [[ -n "${1:-}" ]] && kill -9 "$1" 2>/dev/null || true
  sleep 0.3
  rm -f "$S/daemon.pid"
}

# ---- 1. a once row whose stamp is from an earlier day must not fire again
yday=$(date -d yesterday +%F)
printf 'stale1\t%s\tonce\tpoweroff\t%s\n' "$(date +%H:%M)" "$yday" > "$S/schedules.tsv"
pid=$(start) || { bad "daemon did not start"; exit 1; }
PIDS+=("$pid")
# Longest legal path is about one tick plus the countdown window. Give it
# 90 s: if the row is spent, nothing fires within that time.
if wait_fires 90 1; then
  bad "a once row stamped on an earlier day fired again: $(cat "$F")"
else
  ok "a once row stamped on an earlier day does not fire again"
fi
stop "$pid"

# ---- 2. the spent row is still on disk and still stamped: nothing consumed it
if grep -q '^stale1' "$S/schedules.tsv" 2>/dev/null; then
  ok "the spent once row is still on disk, untouched"
else
  bad "the spent once row disappeared from schedules.tsv"
fi
[[ "$(fires)" == "0" ]] && ok "still nothing fired" || bad "something fired: $(cat "$F")"

# ---- 3. a fresh once row (never fired) fires exactly once and is removed
rm -f "$F"
printf 'fresh1\t%s\tonce\treboot\t-\n' "$(date +%H:%M)" > "$S/schedules.tsv"
pid=$(start) || { bad "daemon did not start for the fresh row"; exit 1; }
PIDS+=("$pid")
if wait_fires 90 1; then
  ok "a fresh once row fires with its action"
else
  bad "a fresh once row did not fire within 90 s (state: $(cat "$S/state.json" 2>/dev/null))"
fi
sleep 3
[[ "$(fires)" == "1" ]] && ok "it fired exactly once" || bad "fired $(fires) times"
if grep -q fresh1 "$S/schedules.tsv" 2>/dev/null; then
  bad "the fired once row is still in schedules.tsv"
else
  ok "the fired once row was removed"
fi
stop "$pid"

echo "  -- once-stale: $pass passed, $fail failed"
(( fail == 0 ))
