#!/usr/bin/env bash
# Shared harness for the plugin's tests: an isolated daemon on a scratch
# state dir with ACTION_OVERRIDE=echo so nothing ever powers the machine off.
#
# Every test sources this, then uses:
#   t_setup        start the isolated daemon
#   t_send CMD     send a raw command and wait for the daemon to apply it
#   t_state FIELD  read a field from state.json
#   t_wait_for FIELD VALUE [TIMEOUT]
#   t_teardown     kill the daemon and clean up

set -u

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T_ROOT="$(mktemp -d /tmp/shutdown-timer-test.XXXXXX)"
export XDG_STATE_HOME="$T_ROOT/state"
T_STATE="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
T_DAEMON_PID=""

t_fail() { echo "FAIL: $*" >&2; exit 1; }
t_pass() { echo "ok - $*"; }

t_setup() {
  mkdir -p "$T_STATE"
  export ACTION_OVERRIDE="${ACTION_OVERRIDE:-echo}"
  setsid bash "$PLUGIN_DIR/daemon.sh" >"$T_ROOT/daemon.log" 2>&1 </dev/null &
  # The daemon is killed by PID, not by job control; disowning it keeps bash from
  # printing a "Killed" line for every teardown into the test's own output.
  disown $! 2>/dev/null || true
  local i
  for i in $(seq 1 40); do
    sleep 0.1
    [[ -f "$T_STATE/daemon.pid" ]] && T_DAEMON_PID=$(cat "$T_STATE/daemon.pid") && kill -0 "$T_DAEMON_PID" 2>/dev/null && return 0
  done
  t_fail "daemon did not start"
}

# Opening a FIFO for writing BLOCKS while no reader exists; opening RDWR
# never does. So every poke goes through an RDWR fd.
t_poke() {
  exec 4<>"$T_STATE/wake"
  printf '\n' >&4
  exec 4>&-
}

t_send() {
  printf '%s\n' "$1" > "$T_STATE/control"
  t_poke
  sleep 0.4
}

t_state() {
  local key="$1" raw=""
  [[ -f "$T_STATE/state.json" ]] && raw=$(<"$T_STATE/state.json")
  if [[ $raw =~ \"$key\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$key\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  echo ""
}

t_wait_for() { # field value timeout_s
  local field="$1" want="$2" limit="${3:-5}" i=0
  while (( i < limit * 10 )); do
    [[ "$(t_state "$field")" == "$want" ]] && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

# A state write commits before the log line that describes it; a test that
# greps the instant state.json says IDLE can miss the line under load.
t_wait_log() { # pattern [timeout_s]
  local pat="$1" limit="${2:-5}" i=0
  while (( i < limit * 10 )); do
    grep -q -- "$pat" "$T_STATE/daemon.log" 2>/dev/null && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

t_assert_eq() { # got want label
  [[ "$1" == "$2" ]] || t_fail "$3: got '$1', want '$2'"
  t_pass "$3"
}

# Enumerate a test's daemons by reading /proc — never with `pgrep`. Half of the
# tests in this suite put a `pgrep` shim on PATH on purpose (it filters, sleeps,
# sometimes exits early), and maintenance that asks the shim who is alive gets an
# empty list and leaves the process running: that is how daemons lived for hours
# holding the state lock of a scratch directory that no longer existed.
# argv is checked by hand, and the state directory comes from the environment.
is_daemon_process() { # pid
  local -a a=()
  mapfile -d '' -t a 2>/dev/null < "/proc/$1/cmdline" || return 1
  [[ "${a[0]:-}" == "bash" || "${a[0]:-}" == "sh" ]] || return 1
  [[ "${a[1]:-}" == "daemon.sh" || "${a[1]:-}" == */daemon.sh ]] || return 1
  return 0
}

t_scan_daemons() { # state-dir -> pids (argv daemon.sh, XDG_STATE_HOME == $1)
  local p pid d
  for p in /proc/[0-9]*; do
    pid="${p#/proc/}"
    [[ "$pid" == "$$" ]] && continue
    is_daemon_process "$pid" || continue
    d=$(tr '\0' '\n' < "$p/environ" 2>/dev/null | sed -n 's/^XDG_STATE_HOME=//p')
    [[ "$d" == "$1" ]] && printf '%s\n' "$pid"
  done
  return 0
}

# Only a live process can hold the lock file, so the lock holders are the
# authority on what is still running — argv or environment can be spoofed, a
# held lock cannot.
t_lock_holders() { # lock file
  local p
  for p in $(fuser "$1" 2>/dev/null); do
    [[ "$p" =~ ^[0-9]+$ ]] && printf '%s\n' "$p"
  done
  return 0
}

t_pid_alive() { # a zombie is dead: it holds no lock
  [[ -r "/proc/$1/stat" ]] && [[ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != "Z" ]]
}

# TERM first so the daemon's own cleanup trap runs, then KILL as the backstop,
# then a repeat until the lock is free and no daemon of this state dir is left.
# Blocking on "did we send a signal" is not the same as "is it gone".
t_kill_test_daemons() {
  local round i p alive
  local -a pids=()
  for ((round = 0; round < 3; round++)); do
    pids=()
    mapfile -t pids < <(
      {
        t_scan_daemons "$XDG_STATE_HOME"
        [[ -n "${T_DAEMON_PID:-}" ]] && printf '%s\n' "$T_DAEMON_PID"
        t_lock_holders "$T_STATE/daemon.lock"
      } | sort -u
    )
    (( ${#pids[@]} == 0 )) && break
    for p in "${pids[@]}"; do
      if t_pid_alive "$p"; then kill -TERM "$p" 2>/dev/null || true; fi
    done
    for ((i = 0; i < 30; i++)); do
      alive=0
      for p in "${pids[@]}"; do
        if t_pid_alive "$p"; then alive=1; fi
      done
      (( alive == 0 )) && break
      sleep 0.1
    done
    for p in "${pids[@]}"; do
      if t_pid_alive "$p"; then kill -KILL "$p" 2>/dev/null || true; fi
    done
    for ((i = 0; i < 20; i++)); do
      alive=0
      for p in "${pids[@]}"; do
        if t_pid_alive "$p"; then alive=1; fi
      done
      (( alive == 0 )) && break
      sleep 0.1
    done
  done
  [[ -z "$(t_scan_daemons "$XDG_STATE_HOME")" ]] || return 1
  [[ -z "$(t_lock_holders "$T_STATE/daemon.lock")" ]] || return 1
  return 0
}

t_teardown() {
  # Kill first, delete the state directory second: a daemon that outlives its
  # directory keeps a lock on a deleted inode, and a later run that reuses the
  # path inherits a lock nobody can take.
  if ! t_kill_test_daemons; then
    printf 'FAIL: a test daemon still holds %s — not deleting the state dir\n' "$T_STATE" >&2
    return 1
  fi
  rm -rf "$T_ROOT"
  return 0
}
