#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_script_grep_count.sh — a script's zero count is one 0 (#508). `grep -c` prints 0 and
# exits 1 on no match, so `$(grep -c ... || echo "0")` captured "0\n0"; under set -e the fix is
# `|| true`, which keeps the script alive without a second 0.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
TMP=$(mktemp -d)
STAGE="t508-$$"
trap 'rm -rf "$TMP" "/tmp/test-failures-stage-$STAGE.txt"' EXIT

# No script appends an echo to grep -c.
offenders=$(cd "$ROOT" && grep -lE 'grep -c[^)]*\|\| *echo' plugins/autocoder/scripts/*.sh scripts/*.sh .agent/scripts/*.sh 2>/dev/null)
if [ -z "$offenders" ]; then ok "no script appends an echo to grep -c"; else bad "grep -c || echo in: $offenders"; fi

# analyze-test-failure.sh (set -e) on a passing run: one 0, and it finishes.
P="$TMP/proj"; mkdir -p "$P/bin"; echo '{}' > "$P/package.json"
printf '#!/bin/bash\necho "all 12 tests passed"\n' > "$P/bin/npm"; chmod +x "$P/bin/npm"
for copy in scripts/analyze-test-failure.sh .agent/scripts/analyze-test-failure.sh; do
  out=$(cd "$P" && PATH="$P/bin:$PATH" bash "$ROOT/$copy" "$STAGE" 2>&1); rc=$?
  line=$(printf '%s\n' "$out" | grep -A1 '^Potential failures detected:')
  if [ "$rc" -eq 0 ] && [ "$line" = "Potential failures detected: 0" ]; then
    ok "$copy: a passing run counts one 0 and finishes"
  else
    bad "$copy: rc=$rc, count line: $(printf '%s' "$line" | tr '\n' '|')"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
