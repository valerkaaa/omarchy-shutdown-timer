#!/usr/bin/env bash
# run_all.sh — run every test in tests/ and report a single verdict.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Two suites at once fight over the same live widget (test_gestures and
# test_exact_fields drive the running shell) and the same daemon; the result is
# a red that is not a defect. Serialize suites; a second one refuses to start.
LOCK="/tmp/shutdown-timer-run_all.$(id -u).lock"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "another test suite is running ($LOCK) — refusing to run concurrently"
  exit 1
fi

fail=0
ran=0
skipped=0

# A "test daemon" is `bash …/daemon.sh` whose XDG_STATE_HOME is a scratch
# directory. The live widget daemon (no XDG_STATE_HOME, or the real one) is not
# a test's: never reported, never killed.
#
# Everything below reads /proc directly — never `pgrep`: half of these tests put
# a `pgrep` shim on PATH on purpose (it filters, sleeps, sometimes exits early),
# and a check that asks the shim who is alive gets an empty answer and leaves the
# process running. argv decides what the process is, the environment decides
# whose it is, and /proc decides whether it is still there.
is_daemon_process() { # pid
  local -a a=()
  mapfile -d '' -t a 2>/dev/null < "/proc/$1/cmdline" || return 1
  [[ "${a[0]:-}" == "bash" || "${a[0]:-}" == "sh" ]] || return 1
  [[ "${a[1]:-}" == "daemon.sh" || "${a[1]:-}" == */daemon.sh ]] || return 1
  return 0
}

daemon_state_dir() { # pid -> XDG_STATE_HOME
  tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | sed -n 's/^XDG_STATE_HOME=//p'
}

sandbox_daemons() {
  local p pid d
  for p in /proc/[0-9]*; do
    pid="${p#/proc/}"
    [[ "$pid" == "$$" ]] && continue
    is_daemon_process "$pid" || continue
    d=$(daemon_state_dir "$pid")
    [[ -z "$d" || "$d" == "$HOME/.local/state" ]] && continue
    printf '%s\n' "$pid"
  done
  return 0
}

# The class that matters: the daemon's state directory is already gone, so the
# lock it holds is on a deleted inode and it can never be found by path again.
is_orphan_daemon() { # pid
  local d
  d=$(daemon_state_dir "$1")
  [[ -n "$d" && ! -d "$d" ]]
}

pid_alive() { # a zombie is dead: it holds no lock
  [[ -r "/proc/$1/stat" ]] && [[ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != "Z" ]]
}

# Kill and then *prove* it: a signal is not a disappearance. Survivors are
# printed so the message cannot claim a failure the machine does not show.
kill_and_verify() {
  local p i alive
  for p in "$@"; do
    if pid_alive "$p"; then kill -KILL "$p" 2>/dev/null || true; fi
  done
  for ((i = 0; i < 30; i++)); do
    alive=0
    for p in "$@"; do
      if pid_alive "$p"; then alive=1; fi
    done
    (( alive == 0 )) && return 0
    sleep 0.1
  done
  for p in "$@"; do
    if pid_alive "$p"; then printf '%s ' "$p"; fi
  done
  return 1
}

stray=$(sandbox_daemons)
if [[ -n "$stray" ]]; then
  echo "WARNING: test daemons from an earlier run were still alive: $(echo $stray | tr ' ' ',') — killed; this run is not clean"
  survivors=$(kill_and_verify $stray) || echo "WARNING: still alive after SIGKILL: $survivors"
  fail=1
fi

# Most tests finish in well under a minute. A few wait for a real firing, which
# takes a tick plus the countdown window, so they get a longer per-file limit.
# A limit is a safety net against a hang, not the expected duration.
test_limit() {
  case "$(basename "$1")" in
    test_once_stale.sh) echo 300 ;;
    *) echo 180 ;;
  esac
}
# The live-widget tests go first: the daemon/update tests later in the suite
# restart daemons and shell plugins, and a popup opened before that churn loses
# focus mid-typing (a real red that is not a defect).
files=()
for name in test_exact_fields.sh test_gestures.sh test_layout.sh; do
  [[ -f "$DIR/$name" ]] && files+=("$DIR/$name")
done
for t in "$DIR"/test_*.sh; do
  case "$(basename "$t")" in
    test_exact_fields.sh|test_gestures.sh|test_layout.sh) continue ;;
  esac
  files+=("$t")
done
for t in "${files[@]}"; do
  name=$(basename "$t")
  printf '\n===== %s =====\n' "$name"
  out=$(timeout "$(test_limit "$t")" bash "$t" 2>&1)
  rc=$?
  printf '%s\n' "$out"
  if (( rc != 0 )); then
    echo ">>> $name FAILED"
    fail=1
  elif [[ "$out" == *"SKIP:"* ]]; then
    skipped=$((skipped + 1))
  else
    ran=$((ran + 1))
  fi
  # A test that leaves a daemon behind owns it, and the name goes in the log: an
  # orphan keeps the state lock of its scratch directory, and a later run that
  # reuses that directory would inherit a foreign lock. A daemon spawned late
  # (a control.sh ensure that forked as the test exited) is caught by the second
  # look.
  left=$(sandbox_daemons)
  [[ -z "$left" ]] && { sleep 0.5; left=$(sandbox_daemons); }
  if [[ -n "$left" ]]; then
    for p in $left; do
      if is_orphan_daemon "$p"; then kind="orphan (state dir deleted)"; else kind="live"; fi
      echo ">>> $name left a daemon: pid $p state=$(daemon_state_dir "$p") kind=$kind"
    done
    survivors=$(kill_and_verify $left) || echo ">>> $name: still alive after SIGKILL: $survivors"
    fail=1
  fi
done
printf '\n'
left=$(sandbox_daemons)
if [[ -n "$left" ]]; then
  echo ">>> test daemons are still alive after the suite (a test did not clean up):"
  for p in $left; do
    if is_orphan_daemon "$p"; then kind="orphan (state dir deleted)"; else kind="live"; fi
    echo "    pid $p state=$(daemon_state_dir "$p") kind=$kind"
  done
  survivors=$(kill_and_verify $left) || echo ">>> still alive after SIGKILL: $survivors"
  fail=1
fi
if (( fail )); then
  echo "SUITE: FAILURES"
  exit 1
fi
echo "SUITE: ALL GREEN ($ran files ran, $skipped skipped)"
