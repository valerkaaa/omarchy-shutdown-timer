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
for t in "$DIR"/test_*.sh; do
  name=$(basename "$t")
  printf '\n===== %s =====\n' "$name"
  if timeout 180 bash "$t"; then
    :
  else
    echo ">>> $name FAILED"
    fail=1
  fi
done
printf '\n'
if (( fail )); then echo "SUITE: FAILURES"; exit 1; else echo "SUITE: ALL GREEN"; fi
