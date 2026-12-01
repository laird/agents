#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_retro_history_stats.sh — /retro's history counts are one number each (#506).
# `grep -c` prints 0 and exits 1 when nothing matches, so `$(grep -c ... || echo "0")`
# yielded "0\n0" and split the stats line. Every count line of both copies of retro.md is
# run here against a history with no matches, with matches, and with no file at all.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

for copy in plugins/autocoder/commands/retro.md .agent/workflows/retro.md; do
  lines=$(grep -E '^[[:space:]]*[A-Z_]+=\$\(grep -c ' "$ROOT/$copy")
  [ -n "$lines" ] || { bad "$copy: no count lines found"; continue; }
  if grep -qE 'grep -c [^)]*\|\| *echo' "$ROOT/$copy"; then
    bad "$copy: a count still appends an echo to grep -c"
  else
    ok "$copy: no count appends an echo to grep -c"
  fi
  for case in none some missing; do
    d="$TMP/$case"; rm -rf "$d"; mkdir -p "$d"
    case "$case" in
      none) printf 'nothing to count here\n' > "$d/HISTORY.md" ;;
      some) printf '## 2026-01-01 - Fix #1: a\n## 2026-01-02 - PR #2: b\n## 2026-01-03 - Blocked #3: c\n## 2026-01-04 - Regression Test Run\n' > "$d/HISTORY.md" ;;
      missing) : ;;
    esac
    out=$(cd "$d" && RETRO_HISTORY="$d/HISTORY.md" RETRO_HISTORY_SRC="$d/HISTORY.md" bash -c "
      $lines
      for v in HISTORY_ENTRIES FIXED BLOCKED PRS REGRESSIONS; do
        [ -n \"\${!v+x}\" ] && printf '%s=[%s]\n' \"\$v\" \"\${!v}\"
      done")
    if [ -n "$out" ] && ! printf '%s\n' "$out" | grep -qvE '^[A-Z_]+=\[[0-9]+\]$'; then
      ok "$copy ($case): every count is one number"
    else
      bad "$copy ($case): a count is not one number: $(printf '%s' "$out" | tr '\n' ' ')"
    fi
    if [ "$case" = some ] && ! printf '%s\n' "$out" | grep -qE '^(FIXED|PRS|BLOCKED|REGRESSIONS)=\[1\]$'; then
      bad "$copy (some): the matching entries are not counted: $(printf '%s' "$out" | tr '\n' ' ')"
    fi
    if [ "$case" != some ] && printf '%s\n' "$out" | grep -qvE '=\[0\]$'; then
      bad "$copy ($case): an empty history does not count 0: $(printf '%s' "$out" | tr '\n' ' ')"
    fi
  done
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
