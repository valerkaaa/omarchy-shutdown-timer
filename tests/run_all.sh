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
done
printf '\n'
if (( fail )); then
  echo "SUITE: FAILURES"
  exit 1
fi
echo "SUITE: ALL GREEN ($ran files ran, $skipped skipped)"
