#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# #682: set-issue-source and autocoder-help show "not configured", not "None",
# for {"issueSource": null}. Runs the assignment each command file really carries.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

# show FILE VAR: run the `VAR=$(python3 -c "...")` lines of FILE in $TMP, print VAR.
show() {
  awk -v start="$2=\$(python3 -c \"" '
    index($0, start) == 1 { on = 1 }
    on { print }
    on && /^".*\)$/ { exit }
  ' "$ROOT/$1" > "$TMP/snippet.sh"
  [ -s "$TMP/snippet.sh" ] || { echo "no $2 snippet"; return; }
  printf 'printf "%%s\\n" "$%s"\n' "$2" >> "$TMP/snippet.sh"
  (cd "$TMP" && AUTOCODER_JSON="$TMP/.autocoder.json" bash snippet.sh 2>&1)
}

check() {  # FILE VAR CASE EXPECTED
  local got; got=$(show "$1" "$2")
  if [ "$got" = "$4" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1)); echo "FAIL: $1, $3: expected '$4', got '$got'"
  fi
}

while read -r file var; do
  echo '{"issueSource": null}' > "$TMP/.autocoder.json"
  check "$file" "$var" "null source" "not configured"
  echo '{}' > "$TMP/.autocoder.json"
  check "$file" "$var" "missing key" "not configured"
  rm -f "$TMP/.autocoder.json"
  check "$file" "$var" "no config file" "not configured"
  echo '{"issueSource": "jira"}' > "$TMP/.autocoder.json"
  check "$file" "$var" "configured source" "jira"
done <<'FILES'
plugins/autocoder/commands/set-issue-source.md CURRENT
.agent/workflows/set-issue-source.md CURRENT
plugins/autocoder/commands/autocoder-help.md ISSUE_SOURCE
.agent/workflows/autocoder-help.md ISSUE_SOURCE
.pi/prompts/autocoder-help.md ISSUE_SOURCE
FILES

echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
