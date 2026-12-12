#!/usr/bin/env bash
# test_flock_missing.sh — `flock` is a hard dependency, and a missing one must
# be a loud, non-zero failure, not an "exit 0" that stops the timer for good.
#
# The daemon is started with a PATH that holds only the tools it needs before
# the dependency check (mkdir, date, stat, mv, rm) and no `flock`. On 3.0.18 the
# first `flock -n 200` failed as "command not found", the `if !` read that as
# "another instance holds the lock", and the process exited 0 with a wrong
# reason — the callers see a healthy start and no timer.
set -u

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-noflock.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/bin"
mkdir -p "$BIN"
for c in bash mkdir date stat mv rm cat; do
  ln -s "$(command -v "$c")" "$BIN/$c"
done
[[ ! -e "$BIN/flock" ]] || { echo "FAIL: the test bin dir already has flock" >&2; exit 1; }

export HOME="$TMP/h"
export XDG_STATE_HOME="$TMP/state"
S="$XDG_STATE_HOME/omarchy/plugins/shutdown-timer"
mkdir -p "$S"

TIMEOUT="$(command -v timeout)"
out=$(PATH="$BIN" "$TIMEOUT" 20 "$BIN/bash" "$PLUGIN/daemon.sh" 2>&1)
rc=$?

if (( rc == 0 )); then
  echo "FAIL: the daemon exited 0 without flock (it reported a healthy start); output: $out" >&2
  exit 1
fi
echo "ok - the daemon exits non-zero without flock (rc=$rc)"

if ! grep -qs "flock (util-linux) is missing" "$S/daemon.log" && [[ "$out" != *"flock (util-linux) is missing"* ]]; then
  echo "FAIL: nothing said why the daemon refused to start (output: $out)" >&2
  exit 1
fi
echo "ok - the reason is named"

if [[ ! -s "$S/daemon.log" ]]; then
  echo "FAIL: the diagnostic did not reach the log" >&2
  exit 1
fi
echo "ok - the diagnostic is in the log"

echo "test_flock_missing: all passed"
