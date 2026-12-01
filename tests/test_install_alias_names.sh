#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_install_alias_names.sh — /install's closing summary names only shell aliases
# that an aliases file defines (#512). It used to print startt, joint, stopt, endt and
# startc, joinc, stopc, endc, none of which exist, so a user who typed them got
# "command not found". It also printed nothing at all, because it tested for an
# approval value ("yes") that the install step never sets.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
check() {  # <name> <condition>
  if eval "$2"; then echo "PASS: $1"; PASS=$((PASS + 1)); else echo "FAIL: $1"; FAIL=$((FAIL + 1)); fi
}

# Every alias any shipped aliases file defines.
DEFINED=$(cat "$ROOT"/scripts/*-shell-aliases.sh "$ROOT"/plugins/autocoder/scripts/*-shell-aliases.sh 2>/dev/null \
  | sed -nE 's/^[[:space:]]*alias ([A-Za-z0-9_-]+)=.*/\1/p' | sort -u)
check "the aliases files define some aliases" '[ -n "$DEFINED" ]'

# The names a summary line offers: "→ <label> tmux: a, b" or "... cmux: ..." (Claude command) and
# "Shortcuts: a/b (Label), c/d (Label)" (Antigravity workflow).
names_in() {
  {
    sed -nE 's/.*echo "[[:space:]]*→ [^:]*[ct]mux: ([^"]*)".*/\1/p' "$1"
    sed -nE 's/.*Shortcuts: ([^"]*)".*/\1/p' "$1" | sed -E 's/\([^)]*\)//g'
  } | tr ',/' '\n\n' | tr -d ' ' | grep -E '^[a-z]+$' | sort -u
}

for f in plugins/autocoder/commands/install.md .agent/workflows/install.md; do
  NAMES=$(names_in "$ROOT/$f")
  check "$f: the summary names at least one alias" '[ -n "$NAMES" ]'
  MISSING=""
  for n in $NAMES; do
    printf '%s\n' "$DEFINED" | grep -qx "$n" || MISSING="$MISSING $n"
  done
  check "$f: every alias the summary names is defined${MISSING:+ (missing:$MISSING)}" '[ -z "$MISSING" ]'
done

# The summary's condition must match a value the install step sets.
CMD="$ROOT/plugins/autocoder/commands/install.md"
check "install.md: the alias summary is not gated on an approval value nothing sets" \
  '! grep -q "USER_APPROVED_ALIASES\" = \"yes\"" "$CMD"'
check "install.md: the alias summary shows for the auto and all choices" \
  'grep -q "USER_APPROVED_ALIASES\" = \"auto\" ] || \[ \"\$USER_APPROVED_ALIASES\" = \"all\"" "$CMD"'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
