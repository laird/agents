#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# migrate-stage.sh runs under set -e: a history entry that cannot be written must not make a
# stage that passed validation look failed (#726). Hermetic: stubbed validators, temp repo.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
check() { if eval "$2"; then echo "PASS: $1"; PASS=$((PASS + 1)); else echo "FAIL: $1"; FAIL=$((FAIL + 1)); fi; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
unset ISSUE_SOURCE

for tree in scripts .agent/scripts; do
  D="$TMP/$(echo "$tree" | tr / _)"; mkdir -p "$D/scripts"; git init -q "$D"
  cp "$ROOT/$tree/migrate-stage.sh" "$ROOT/$tree/append-to-history.sh" "$D/scripts/"
  for v in run-stage-tests.sh validate-migration-stage.sh; do printf '#!/bin/bash\nexit 0\n' > "$D/scripts/$v"; done
  chmod +x "$D"/scripts/*.sh
  OUT=$(cd "$D" && ./scripts/migrate-stage.sh 1 Prep 2>&1); RC=$?
  check "$tree: writes the entry and completes" '[ "$RC" -eq 0 ] && grep -q "Migration Stage 1: Prep Complete" "$D/docs/HISTORY.md" && ! grep -q "^Warning: the stage passed" <<< "$OUT"'
  rm "$D/docs/HISTORY.md"; mkdir "$D/docs/HISTORY.md"   # a directory: the append fails, even as root
  OUT=$(cd "$D" && ./scripts/migrate-stage.sh 2 Core 2>&1); RC=$?
  check "$tree: an unwritable history warns and the stage still completes" \
    '[ "$RC" -eq 0 ] && grep -q "history entry was not written" <<< "$OUT" && grep -q "Stage 2: Core COMPLETE" <<< "$OUT"'
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
