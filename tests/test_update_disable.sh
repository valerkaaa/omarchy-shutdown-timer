#!/usr/bin/env bash
# Update and disable:
#
# 1. `omarchy plugin update` changes the files in place. A daemon started by the
#    previous build must be replaced, not reused — otherwise an armed timer is
#    run by code that predates the removal/disable checks.
# 2. `omarchy plugin disable` unloads the widget and the overlay but cannot call
#    into the plugin. A daemon started by the widget must notice that the plugin
#    is no longer enabled in shell.json and disarm instead of firing unseen.
# 3. A daemon started from a terminal is a headless timer: no widget can
#    disappear, so the enabled check must not apply to it.
#
# Runs against copies in a scratch directory, an isolated XDG_STATE_HOME and a
# temporary HOME (so shell.json is ours), leaving the live widget untouched.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-upd.XXXXXX")
unset XDG_CONFIG_HOME
PIDS=()

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

cleanup() {
  local p i
  for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$TMP/p[0-9]/daemon.sh" 2>/dev/null || true
  # `kill -9` returns before the kernel reaps the process, and a daemon still
  # inside a write can recreate a file (its log, a state temp) after the first
  # `rm -rf` — the next one then reports "directory not empty". Wait for the
  # processes to be gone, then delete, retrying while something still lands.
  # A leftover directory is our own scratch space, never a test verdict.
  for ((i = 0; i < 20; i++)); do
    pkill -0 -f "$TMP/p[0-9]/daemon.sh" 2>/dev/null || break
    sleep 0.1
  done
  for ((i = 0; i < 10; i++)); do
    rm -rf "$TMP" 2>/dev/null && break
    sleep 0.2
  done
}
trap cleanup EXIT

copy_plugin() { # dir
  mkdir -p "$1"
  cp "$PLUGIN/daemon.sh" "$PLUGIN/control.sh" "$PLUGIN/manifest.json" "$1/"
  chmod +x "$1/daemon.sh" "$1/control.sh"
}

# A shell config that references the plugin by id, exactly as the shell does
# when the widget is enabled. $2 = "off" writes a config without the id.
make_shell() { # home, on|off
  local cfg="$1/.config/omarchy/shell.json"
  mkdir -p "$(dirname "$cfg")"
  if [[ "${2:-on}" == "off" ]]; then
    printf '%s\n' '{"bar":{"layout":{"left":[]}},"plugins":[]}' > "$cfg"
  else
    printf '%s\n' '{"bar":{"layout":{"left":[{"id":"honor.shutdown-timer"}]}},"plugins":[]}' > "$cfg"
  fi
}

alive() { # pid
  [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null \
    && tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'daemon\.sh'
}

state_of() { # state-dir key
  local raw=""
  [[ -f "$1/state.json" ]] && raw=$(<"$1/state.json")
  if [[ $raw =~ \"$2\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$2\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
}

wait_gone() { # pid deciseconds
  local i
  for i in $(seq 1 "${2:-40}"); do
    alive "$1" || return 0
    sleep 0.1
  done
  return 1
}

fingerprint_of() { stat -Lc '%d:%i:%s:%Y' -- "$1/daemon.sh" 2>/dev/null || true; }

# ------------------------------------------------- 1. same-path update
H1="$TMP/h1"; S1="$TMP/s1/omarchy/plugins/shutdown-timer"
make_shell "$H1" on
export XDG_STATE_HOME="$TMP/s1"
mkdir -p "$S1"
copy_plugin "$TMP/p1"
out=$(HOME="$H1" bash "$TMP/p1/control.sh" ensure 2>&1)
pid1=$(cat "$S1/daemon.pid" 2>/dev/null || true)
if alive "$pid1"; then ok "daemon started from the old build (pid $pid1)"; else bad "no daemon for the update test"; exit 1; fi
if [[ "$(cat "$S1/daemon.mode" 2>/dev/null)" == "0" ]]; then ok "a terminal start is CLI mode"; else bad "terminal start was not CLI mode"; fi

HOME="$H1" bash "$TMP/p1/control.sh" set-seconds 900 reboot >/dev/null 2>&1
sleep 0.5
# The update itself: same path, new build.
printf '\n# updated build\n' >> "$TMP/p1/daemon.sh"
out=$(HOME="$H1" SHUTDOWN_TIMER_UI=1 bash "$TMP/p1/control.sh" ensure 2>&1)
pid2=$(cat "$S1/daemon.pid" 2>/dev/null || true)
if [[ -n "$pid2" ]] && alive "$pid2" && [[ "$pid2" != "$pid1" ]]; then
  ok "an in-place update replaced the running daemon ($pid1 -> $pid2)"
else
  bad "the old daemon survived an in-place update (pid1=$pid1 pid2=$pid2)"
fi
if grep -q "different build" <<<"$out"; then ok "ensure says why it replaced it"; else bad "ensure did not name the build change: $out"; fi
if [[ "$(cat "$S1/daemon.mode" 2>/dev/null)" == "1" ]]; then ok "the widget took the daemon over (UI mode)"; else bad "the new daemon is not UI mode"; fi
if [[ "$(cat "$S1/daemon.fingerprint" 2>/dev/null)" == "$(fingerprint_of "$TMP/p1")" ]]; then
  ok "fingerprint matches the build now on disk"
else
  bad "fingerprint does not match the build on disk"
fi
if [[ "$(state_of "$S1" status)" == "ACTIVE" ]] && [[ "$(state_of "$S1" action)" == "reboot" ]]; then
  ok "the armed timer survived the replacement"
else
  bad "the timer was lost across the update (status $(state_of "$S1" status))"
fi

# ------------------------------------------- 2. disable disarms the widget daemon
H2="$TMP/h2"; S2="$TMP/s2/omarchy/plugins/shutdown-timer"
make_shell "$H2" on
export XDG_STATE_HOME="$TMP/s2"
mkdir -p "$S2"
copy_plugin "$TMP/p2"
HOME="$H2" SHUTDOWN_TIMER_UI=1 bash "$TMP/p2/control.sh" ensure >/dev/null 2>&1
pid3=$(cat "$S2/daemon.pid" 2>/dev/null || true)
if alive "$pid3" && [[ "$(cat "$S2/daemon.mode" 2>/dev/null)" == "1" ]]; then
  ok "widget-managed daemon is running (pid $pid3)"
else
  bad "widget-managed daemon did not start"
fi
HOME="$H2" bash "$TMP/p2/control.sh" set-seconds 120 poweroff >/dev/null 2>&1
sleep 0.5
[[ "$(state_of "$S2" status)" == "ACTIVE" ]] && ok "timer armed for 120 s" || bad "timer did not arm"

# `omarchy plugin disable` removes the id from shell.json; the QML is unloaded.
make_shell "$H2" off
if wait_gone "$pid3" 40; then
  ok "a disabled plugin disarmed and stopped its widget daemon"
else
  bad "the widget daemon kept running after the plugin was disabled"
fi
[[ "$(state_of "$S2" status)" == "IDLE" ]] && ok "state is IDLE after disable" || bad "state is '$(state_of "$S2" status)' after disable"
if grep -q "disabled in the shell" "$S2/daemon.log" 2>/dev/null; then ok "the log names the disable"; else bad "no disable line in the log"; fi
if grep -q "firing" "$S2/daemon.log" 2>/dev/null; then bad "a disabled plugin fired"; else ok "nothing fired after disable"; fi

# ---------------------------------------- 3. a terminal daemon stays headless
H3="$TMP/h3"; S3="$TMP/s3/omarchy/plugins/shutdown-timer"
make_shell "$H3" off
export XDG_STATE_HOME="$TMP/s3"
mkdir -p "$S3"
copy_plugin "$TMP/p3"
FIRE="$TMP/fired.log"
cat > "$TMP/record-fire" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$FIRE"
SH
chmod +x "$TMP/record-fire"
printf '%s\n' "$TMP/record-fire" > "$S3/action-override"
HOME="$H3" bash "$TMP/p3/control.sh" ensure >/dev/null 2>&1
pid4=$(cat "$S3/daemon.pid" 2>/dev/null || true)
[[ "$(cat "$S3/daemon.mode" 2>/dev/null)" == "0" ]] && ok "terminal daemon is CLI mode with the plugin not referenced" || bad "terminal daemon is not CLI mode"
HOME="$H3" bash "$TMP/p3/control.sh" set-seconds 5 poweroff >/dev/null 2>&1
sleep 7
if [[ -s "$FIRE" ]] && grep -q poweroff "$FIRE"; then
  ok "a headless CLI timer still fires with the plugin not referenced in the shell"
else
  bad "a headless CLI timer did not fire (the enabled check leaked into CLI mode)"
fi
alive "$pid4" && ok "the CLI daemon is still alive after firing" || bad "the CLI daemon exited unexpectedly"

# --------------------------------------- 4. the widget takes a CLI daemon over
H4="$TMP/h4"; S4="$TMP/s4/omarchy/plugins/shutdown-timer"
make_shell "$H4" on
export XDG_STATE_HOME="$TMP/s4"
mkdir -p "$S4"
copy_plugin "$TMP/p4"
HOME="$H4" bash "$TMP/p4/control.sh" ensure >/dev/null 2>&1
pid5=$(cat "$S4/daemon.pid" 2>/dev/null || true)
out=$(HOME="$H4" SHUTDOWN_TIMER_UI=1 bash "$TMP/p4/control.sh" ensure 2>&1)
pid6=$(cat "$S4/daemon.pid" 2>/dev/null || true)
if [[ -n "$pid6" ]] && alive "$pid6" && [[ "$pid6" != "$pid5" ]] && [[ "$(cat "$S4/daemon.mode" 2>/dev/null)" == "1" ]]; then
  ok "the widget took over a CLI daemon ($pid5 -> $pid6)"
else
  bad "the widget did not take over the CLI daemon (pid5=$pid5 pid6=$pid6 mode=$(cat "$S4/daemon.mode" 2>/dev/null))"
fi
grep -q "handing the daemon over to the widget" <<<"$out" && ok "ensure says why it took over" || bad "ensure did not name the handover: $out"

echo "  -- update/disable: $pass passed, $fail failed"
(( fail == 0 ))
