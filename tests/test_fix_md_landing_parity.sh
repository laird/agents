#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_fix_md_landing_parity.sh — the Antigravity fix.md lands the way the
# Claude fix.md does (#660).
#
# .agent/workflows/fix.md had kept the old in-worker landing (checkout the parent
# branch, `git merge --no-ff`, push, verify-shipped, close) after
# plugins/autocoder/commands/fix.md moved to the detached merge job
# (`merge-launch.sh --own-issue`). An Antigravity worker then landed without the
# merge gate's integrated test run, and pushed to the per-worktree branch it had
# started from. The two "Landing the Work" sections must match, apart from the
# platform name in the PR footer, and both copies must branch from and rebase onto
# the integration branch, which is what the merge job lands on.

PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL + 1)); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE="$ROOT/plugins/autocoder/commands/fix.md"
AG="$ROOT/.agent/workflows/fix.md"

# landing_section <fix.md>: "### Landing the Work" up to the next "## " heading, with
# the one platform-specific line (the PR footer's product name) normalised.
landing_section() {
  awk '/^### Landing the Work/ { on = 1 } on && /^## / { exit } on' "$1" \
    | sed -E 's/Generated with \[(Claude Code|Antigravity)\]/Generated with [PLATFORM]/'
}

echo "Landing section parity"
C_LAND=$(landing_section "$CLAUDE"); A_LAND=$(landing_section "$AG")
if [ -z "$C_LAND" ] || [ -z "$A_LAND" ]; then
  bad "a fix.md copy has no \"### Landing the Work\" section"
elif [ "$C_LAND" = "$A_LAND" ]; then
  ok "the two Landing the Work sections match (PR footer's platform name aside)"
else
  bad "the Landing the Work sections differ:"
  diff <(echo "$C_LAND") <(echo "$A_LAND") | head -40 | sed 's/^/      /'
fi

for F in "$CLAUDE" "$AG"; do
  rel="${F#"$ROOT"/}"
  echo "$rel"
  SEC=$(landing_section "$F")
  grep -q -- '--own-issue' <<<"$SEC" \
    && ok "lands through merge-launch.sh --own-issue" || bad "does not launch the merge job with --own-issue"
  grep -qE 'git merge --no-ff|git checkout "\$PARENT_BRANCH"' <<<"$SEC" \
    && bad "still merges into the parent branch inside the worker" || ok "no in-worker merge to the parent branch"
  grep -q 'PARENT_BRANCH' <<<"$SEC" \
    && bad "Landing the Work still refers to PARENT_BRANCH" || ok "Landing the Work targets the integration branch only"
  grep -q 'claim-issue.sh" --base parent' "$F" \
    && bad "claims with --base parent (branches from the worktree's own branch)" \
    || ok "claim branches from origin/\$INTEGRATION_BRANCH"
  grep -q 'git rebase "origin/${PARENT_BRANCH}"' "$F" \
    && bad "rebases early onto the parent branch, not the integration branch" \
    || ok "rebase-early step uses the integration branch"
  grep -q -- '--size-only --base "origin/${INTEGRATION_BRANCH}"' "$F" \
    && ok "review size is measured against origin/\$INTEGRATION_BRANCH" \
    || bad "review size is not measured against origin/\$INTEGRATION_BRANCH"
done

echo "Queue filters"
C_BL=$(grep '^blocking_labels = ' "$CLAUDE"); A_BL=$(grep '^blocking_labels = ' "$AG")
[ -n "$C_BL" ] && [ "$C_BL" = "$A_BL" ] \
  && ok "the blocking_labels lists match (the merge job's 'merging' keeps a landing issue unclaimable)" \
  || bad "the blocking_labels lists differ between the copies"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
