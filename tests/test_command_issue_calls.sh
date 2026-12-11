#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_command_issue_calls.sh — issue-layer calls in the command docs must
# match issue-fns.sh (#591).
#
# Every backend's `comment` verb takes its text as `--body`; a bare positional
# body is dropped (GitHub fails "Body cannot be blank", the file backend fails
# argparse, Jira and ADO post an empty comment). And an agent that copies a call
# to an issue_* function issue-fns.sh does not define gets "command not found".

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# Command docs, their shared references, and the skills that quote them.
DOCS=$(find plugins/*/commands .agent/workflows .agent/shared skills plugins/*/skills \
  -name '*.md' -type f 2>/dev/null)

# 1. issue_comment always passes --body.
missing=$(grep -nE '(^|[^_[:alnum:]])issue_comment [^|]*$' $DOCS \
  | grep -v -- '--body' || true)
if [ -z "$missing" ]; then
  ok "every issue_comment call in the command docs passes --body"
else
  bad "issue_comment without --body:"; echo "$missing"
fi

# 2. Every issue_* call names a function issue-fns.sh defines.
defined=$(grep -oE '^issue_[a-z_]+ *\(\)' plugins/autocoder/scripts/issue-fns.sh | tr -d '() ' | sort -u)
# Command position only: line start, or after ; & | ( ` or `then`/`do`, so a
# variable such as `read -r issue_num` is not taken for a call.
used=$(grep -ohE '(^[[:space:]]*|[;&|(`][[:space:]]*|(then|do|else)[[:space:]]+)issue_[a-z_]+ ' $DOCS \
  | grep -oE 'issue_[a-z_]+ $' | tr -d ' ' | sort -u)
unknown=""
for fn in $used; do
  echo "$defined" | grep -qx "$fn" || unknown="$unknown $fn"
done
if [ -z "$unknown" ]; then
  ok "every issue_* call in the command docs is defined in issue-fns.sh"
else
  bad "issue_* calls with no definition in issue-fns.sh:$unknown"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
