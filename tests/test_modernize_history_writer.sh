#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_modernize_history_writer.sh — every modernize protocol that names the project's
# ./scripts/append-to-history.sh (the single-session copy) also names autocoder's writer for a
# tracked run (#513, after #493 removed modernize's own copy), in both the plugin and .agent copies.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

for dir in plugins/modernize/protocols .agent/protocols; do
  for f in "$ROOT/$dir"/*.md; do
    grep -q 'scripts/append-to-history\.sh' "$f" || continue
    rel=${f#"$ROOT/"}
    if grep -qF '$AUTOCODER_SCRIPTS/append-to-history.sh' "$f"; then
      ok "$rel names autocoder's writer for a tracked run"
    else
      bad "$rel names ./scripts/append-to-history.sh but not autocoder's writer"
    fi
  done
done

# The .agent copy of adr-lifecycle.md differs from the plugin copy only in the agent-file name:
# with GEMINI.md read as CLAUDE.md the two must be identical, so any other drift fails.
if diff -q <(sed 's/GEMINI\.md/CLAUDE.md/g' "$ROOT/.agent/protocols/adr-lifecycle.md") \
           "$ROOT/plugins/modernize/protocols/adr-lifecycle.md" >/dev/null; then
  ok "adr-lifecycle.md copies match apart from CLAUDE.md/GEMINI.md"
else
  bad "adr-lifecycle.md copies differ beyond CLAUDE.md/GEMINI.md"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
