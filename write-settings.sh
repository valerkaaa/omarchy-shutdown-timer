#!/usr/bin/env bash
# write-settings.sh <state-dir> <json>
#
# Commit settings.json atomically. The JSON arrives as an ARGUMENT on purpose:
# Quickshell's Process keeps its stdin open, so a writer that reads stdin until
# EOF (`cat > tmp`) never finishes — the rename never runs and the settings are
# silently lost. Reading an argument has no such dependency.
#
# The temp file is created with mktemp in the target directory (a planted
# symlink at a fixed name cannot redirect the write), and the rename is the
# commit. Exit status is meaningful: the caller retries only on failure.
set -uo pipefail

state_dir="${1:?usage: write-settings.sh <state-dir> <json>}"
json="${2-}"

[[ -n "$state_dir" ]] || { echo "write-settings: empty state dir" >&2; exit 2; }

if ! mkdir -p "$state_dir" 2>/dev/null; then
  echo "write-settings: cannot create $state_dir" >&2
  exit 1
fi

tmp=$(mktemp "$state_dir/settings.json.XXXXXX" 2>/dev/null) || {
  echo "write-settings: cannot create a temp file in $state_dir" >&2
  exit 1
}

cleanup() { rm -f "$tmp" 2>/dev/null || true; }
trap cleanup EXIT

umask 077
if ! printf '%s' "$json" > "$tmp"; then
  echo "write-settings: cannot write $tmp" >&2
  exit 1
fi
if ! mv -f "$tmp" "$state_dir/settings.json"; then
  echo "write-settings: cannot replace $state_dir/settings.json" >&2
  exit 1
fi
trap - EXIT
exit 0
