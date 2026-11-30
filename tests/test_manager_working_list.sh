#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_manager_working_list.sh: the manager's handoff and resume list working
# claims through the issue layer, on every backend (#476). A raw
# `gh issue list --state open --label working` lists nothing on the file, Jira or
# Azure DevOps backends. Static check over the command and workflow copies.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

for f in plugins/autocoder/commands/manager-handoff.md plugins/autocoder/commands/manager-resume.md \
         .agent/workflows/manager-handoff.md .agent/workflows/manager-resume.md; do
  p="$ROOT/$f"
  # Join backslash continuations so a split `gh issue list \ --label working` is caught.
  joined=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$p")
  if printf '%s\n' "$joined" | grep -qE 'gh issue list[^|]*--label "?working'; then
    fail "$f still lists working claims with raw gh"
  else
    pass "$f: no raw gh working list"
  fi
  if grep -qE '^[^#]*issue_list --state working --label working' "$p"; then
    pass "$f: lists claims with issue_list --state working --label working"
  else
    fail "$f: no issue_list --state working --label working"
  fi
  src=$(grep -nF 'source "${SCRIPT_DIR}/issue-fns.sh"' "$p" | head -1 | cut -d: -f1)
  use=$(grep -nE '^[^#]*issue_list --state working' "$p" | head -1 | cut -d: -f1)
  if [ -n "$src" ] && [ -n "$use" ] && [ "$src" -lt "$use" ]; then
    pass "$f: sources issue-fns.sh before calling issue_list"
  else
    fail "$f: issue_list is called without issue-fns.sh sourced first (source=$src use=$use)"
  fi
  if grep -qE 'issue_list --state working[^|]*\| *jq' "$p"; then
    fail "$f: pipes issue_list into jq, so a backend failure reads as an empty list"
  else
    pass "$f: a backend failure is not hidden by a pipe"
  fi
done

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
