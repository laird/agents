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

echo "Whole-file parity (#665)"
# The Antigravity copy may differ from the Claude copy only by these platform
# substitutions. Map each Antigravity form back to the Claude form and the two
# files must then be identical; any other difference is drift.
WHOLE_DIFF=$(python3 - "$CLAUDE" "$AG" <<'PY2'
import difflib, sys
claude = open(sys.argv[1]).read()
ag = open(sys.argv[2]).read()
subs = [
    (".agent/shared/", "autocoder:references/"),
    ("$HOME/.agent/plugins/cache", "$HOME/.claude/plugins/cache"),
    # Antigravity's script tree need not ship fix-loop-gate.sh, so its resolver
    # probes issue-fns.sh alone (tests/test_script_dir_resolver.sh case 2).
    ('if [ -f "$d/issue-fns.sh" ]; then echo "$d"', 'if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"'),
    ("GEMINI.md", "CLAUDE.md"),
    ('fix-config.sh" --platform gemini --out', 'fix-config.sh" --out'),
    ("using the platform's question tool", "using AskUserQuestion"),
    ("Run `/code-review` on the branch where your platform provides it (or", "Run `/code-review` on the branch (or"),
    ("running Gemini/Antigravity session", "running Claude Code session"),
    ("**Antigravity:** run `/compact`", "**Claude Code:** run `/compact`"),
    ("Run `/compact` (Antigravity)", "Run `/compact` (Claude Code)"),
    ("Generated with [Antigravity]", "Generated with [Claude Code]"),
    ("Co-Authored-By: Antigravity <noreply@antigravity.ai>", "Co-Authored-By: Claude <noreply@anthropic.com>"),
    ("| Tier | Default (Gemini/Antigravity) | Used for |\n|------|-----------------------------|---------|",
     "| Tier | Default (Claude Code) | Used for |\n|------|-----------------------|---------|"),
    ("| `pro` | P0/P1", "| `opus` | P0/P1"),
    ("| **Balanced** (`$WORKER_MODEL`) | `flash` |", "| **Balanced** (`$WORKER_MODEL`) | `sonnet` |"),
    ("| **Fast** (`$FAST_MODEL`) | `flash` |", "| **Fast** (`$FAST_MODEL`) | `haiku` |"),
]
for a, c in subs:
    ag = ag.replace(a, c)
sys.stdout.writelines(difflib.unified_diff(claude.splitlines(True), ag.splitlines(True),
                                           "claude", "antigravity (normalised)", n=0))
PY2
)
if [ -z "$WHOLE_DIFF" ]; then
  ok "the Antigravity fix.md differs from the Claude copy only by the listed platform substitutions"
else
  bad "the Antigravity fix.md has drifted from the Claude copy. Port the change to the other copy; if the difference is genuinely platform wording, add it to the subs list in this test:"
  echo "$WHOLE_DIFF" | head -40 | sed 's/^/      /'
fi

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
