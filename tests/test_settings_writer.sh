#!/usr/bin/env bash
# The settings writer must commit with its payload passed as an argument.
# Quickshell's Process keeps its stdin open, so a writer that reads stdin until
# EOF never finishes: the rename never happens and the settings are silently
# lost. The first check reproduces that cause; the rest pin the fixed writer.
set -uo pipefail

PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/st-settings.XXXXXX")
trap 'chmod 700 "$TMP/ro" 2>/dev/null; rm -rf "$TMP"' EXIT

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

W="$PLUGIN/write-settings.sh"

# ---- 0. the cause: the stdin pattern cannot finish while stdin stays open
mkdir -p "$TMP/old"
timeout 3 bash -c "umask 077 && t=\$(mktemp '$TMP/old/settings.json.XXXXXX') && { cat > \"\$t\" && mv -f \"\$t\" '$TMP/old/settings.json'; }" < <(sleep 8)
rc=$?
if [[ $rc -eq 124 && ! -f "$TMP/old/settings.json" ]]; then
  ok "the stdin pattern hangs with stdin held open and commits nothing (the old writer)"
else
  bad "stdin pattern: rc=$rc, file present: $([[ -f $TMP/old/settings.json ]] && echo yes || echo no)"
fi

if [[ ! -f "$W" ]]; then
  bad "write-settings.sh is missing"
  echo "  -- settings-writer: $pass passed, $fail failed"
  exit 1
fi

# ---- 1. commits while stdin stays open
json='{"overlaySeconds":25,"language":"ru"}'
timeout 5 bash "$W" "$TMP/s1" "$json" < <(sleep 8)
rc=$?
if [[ $rc -eq 0 && "$(cat "$TMP/s1/settings.json" 2>/dev/null)" == "$json" ]]; then
  ok "the writer commits with stdin held open"
else
  bad "writer rc=$rc with stdin held open; settings.json: '$(cat "$TMP/s1/settings.json" 2>/dev/null)'"
fi

# ---- 2. the payload arrives byte for byte: quotes, backslashes, $, backticks, spaces
payload='{"webhookUrl":"https://h.example/a?x=1\"q\" $HOME `id`","reason":"two  spaces"}'
timeout 5 bash "$W" "$TMP/s2" "$payload" < /dev/null
if [[ "$(cat "$TMP/s2/settings.json" 2>/dev/null)" == "$payload" ]]; then
  ok "the payload arrives intact (quotes, \$, backticks, spaces)"
else
  bad "payload changed on the way: '$(cat "$TMP/s2/settings.json" 2>/dev/null)'"
fi

# ---- 3. an unwritable state dir fails loudly and leaves nothing behind
mkdir -p "$TMP/ro"; chmod 500 "$TMP/ro"
timeout 5 bash "$W" "$TMP/ro/state" '{"a":1}' < /dev/null
rc=$?
if [[ $rc -ne 0 ]]; then
  ok "an unwritable state dir exits non-zero (the caller can retry)"
else
  bad "an unwritable state dir exited 0"
fi
[[ ! -e "$TMP/ro/state/settings.json" ]] && ok "nothing was committed there" || bad "a settings file appeared in an unwritable dir"
chmod 700 "$TMP/ro"

# ---- 4. no temp files after a successful write
if [[ -z "$(find "$TMP/s1" -name 'settings.json.*' 2>/dev/null | head -1)" ]]; then
  ok "no temp file is left behind"
else
  bad "temp file left behind"
fi

# ---- 5. the QML writer block calls the script and does not hold stdin
block=$(awk '/id: writeSettingsProc/{f=1} f{print} f && /^  }/{exit}' "$PLUGIN/Service.qml")
if grep -q 'write-settings.sh' "$PLUGIN/Service.qml"; then
  ok "Service.qml runs write-settings.sh"
else
  bad "Service.qml does not run write-settings.sh"
fi
if [[ -n "$block" ]] && ! grep -q 'stdinEnabled: true' <<<"$block" && ! grep -q '\.write(' <<<"$block"; then
  ok "the writer Process no longer holds stdin"
else
  bad "the writer Process still uses stdin"
fi

echo "  -- settings-writer: $pass passed, $fail failed"
(( fail == 0 ))
