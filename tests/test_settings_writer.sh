#!/usr/bin/env bash
# The settings writer must commit with its payload on stdin, read as ONE line.
#
# Two properties, both from reviewer findings on b52c113:
#  - the payload must not travel in argv (/proc/<pid>/cmdline is world-readable
#    and a webhook URL can carry a token), so it goes over the pipe;
#  - the read must be bounded (one line), because Quickshell keeps a Process's
#    stdin open — reading until EOF never finishes.
#
# And the commit must replace the exact destination: `mv` without -T moves the
# temp file *into* a directory named settings.json and still reports success.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-settings.XXXXXX")
trap 'chmod 700 "$TMP/ro" 2>/dev/null; rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

W="$PLUGIN/write-settings.sh"

# ---- 0. the cause: an EOF read cannot finish while stdin stays open
mkdir -p "$TMP/old"
timeout 3 bash -c "umask 077 && t=\$(mktemp '$TMP/old/settings.json.XXXXXX') && { cat > \"\$t\" && mv -f \"\$t\" '$TMP/old/settings.json'; }" < <(sleep 8)
rc=$?
if [[ $rc -eq 124 && ! -f "$TMP/old/settings.json" ]]; then
  ok "the EOF pattern hangs with stdin held open and commits nothing (the old writer)"
else
  bad "EOF pattern: rc=$rc, file present: $([[ -f $TMP/old/settings.json ]] && echo yes || echo no)"
fi

if [[ ! -f "$W" ]]; then
  bad "write-settings.sh is missing"
  echo "  -- settings-writer: $pass passed, $fail failed"
  exit 1
fi

# ---- 1. commits with stdin held open, reading one line
json='{"overlaySeconds":25,"language":"ru"}'
timeout 5 bash "$W" "$TMP/s1" < <(printf '%s\n' "$json"; sleep 8)
rc=$?
if [[ $rc -eq 0 && "$(cat "$TMP/s1/settings.json" 2>/dev/null)" == "$json" ]]; then
  ok "the writer commits with stdin held open (one-line read)"
else
  bad "writer rc=$rc with stdin held open; settings.json: '$(cat "$TMP/s1/settings.json" 2>/dev/null)'"
fi

# ---- 2. the payload arrives byte for byte: quotes, backslashes, $, backticks, spaces
payload='{"webhookUrl":"https://h.example/a?x=1\"q\" $HOME `id`","reason":"two  spaces"}'
printf '%s\n' "$payload" | timeout 5 bash "$W" "$TMP/s2"
if [[ "$(cat "$TMP/s2/settings.json" 2>/dev/null)" == "$payload" ]]; then
  ok "the payload arrives intact (quotes, \$, backticks, spaces)"
else
  bad "payload changed on the way: '$(cat "$TMP/s2/settings.json" 2>/dev/null)'"
fi

# ---- 3. an unwritable state dir fails loudly and leaves nothing behind
mkdir -p "$TMP/ro"; chmod 500 "$TMP/ro"
printf '{"a":1}\n' | timeout 5 bash "$W" "$TMP/ro/state"
rc=$?
if [[ $rc -ne 0 ]]; then
  ok "an unwritable state dir exits non-zero (the caller can retry)"
else
  bad "an unwritable state dir exited 0"
fi
[[ ! -e "$TMP/ro/state/settings.json" ]] && ok "nothing was committed there" || bad "a settings file appeared in an unwritable dir"
chmod 700 "$TMP/ro"

# ---- 4. a directory at settings.json is not a successful replacement
mkdir -p "$TMP/dir/state/settings.json"
printf '{"a":1}\n' | timeout 5 bash "$W" "$TMP/dir/state"
rc=$?
if [[ $rc -ne 0 ]]; then
  ok "a directory at settings.json is reported as a failure"
else
  bad "a directory at settings.json was reported as success"
fi
if [[ -z "$(ls -A "$TMP/dir/state/settings.json" 2>/dev/null)" ]]; then
  ok "nothing was moved into the directory"
else
  bad "the temp file was moved into the directory: $(ls -A "$TMP/dir/state/settings.json")"
fi

# ---- 5. a regular file at settings.json is replaced
mkdir -p "$TMP/rep/state"
printf 'old\n' > "$TMP/rep/state/settings.json"
printf '%s\n' '{"new":true}' | timeout 5 bash "$W" "$TMP/rep/state"
if [[ "$(cat "$TMP/rep/state/settings.json" 2>/dev/null)" == '{"new":true}' ]]; then
  ok "an existing settings.json is replaced"
else
  bad "an existing settings.json was not replaced: '$(cat "$TMP/rep/state/settings.json" 2>/dev/null)'"
fi

# ---- 6. no temp files after a successful write
if [[ -z "$(find "$TMP/s1" -name 'settings.json.*' 2>/dev/null | head -1)" ]]; then
  ok "no temp file is left behind"
else
  bad "temp file left behind"
fi

# ---- 7. the QML writer sends the payload over stdin, never in argv
if grep -q 'write-settings.sh' "$PLUGIN/Service.qml"; then
  ok "Service.qml runs write-settings.sh"
else
  bad "Service.qml does not run write-settings.sh"
fi
block=$(awk '/id: writeSettingsProc/{f=1} f{print} f && /^  }/{exit}' "$PLUGIN/Service.qml")
if [[ -n "$block" ]] && grep -q 'stdinEnabled: true' <<<"$block" && grep -q 'write(pendingPayload' <<<"$block"; then
  ok "the writer Process sends the payload over stdin"
else
  bad "the writer Process does not use stdin"
fi
if grep -qE 'command = \["bash", writeSettingsScript, stateDir\]' "$PLUGIN/Service.qml"; then
  ok "the payload is not passed as an argument"
else
  bad "the payload may still be passed as an argument"
fi

echo "  -- settings-writer: $pass passed, $fail failed"
(( fail == 0 ))
