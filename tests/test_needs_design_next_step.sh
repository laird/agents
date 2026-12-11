#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_needs_design_next_step.sh — one rule names the next step for a
# needs-design issue, and every surface that parks or lists one prints it.
#
# WHY THIS EXISTS:
#   A needs-design issue should say what to run next: the nlyu-pm stage that
#   fits (scout, prototype, prd) when that plugin is installed, otherwise
#   /brainstorm-issue <N>. Copying that rule into five surfaces would let them
#   drift, so needs-design-next-step.sh holds it and each surface calls it.
#   This test pins the script's output and that every surface still calls it.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

S="plugins/autocoder/scripts/needs-design-next-step.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
EMPTY_HOME="$TMP/empty"; mkdir -p "$EMPTY_HOME"

run() { CLAUDE_CONFIG_DIR="$EMPTY_HOME/.claude" CODEX_HOME="$EMPTY_HOME/.codex" bash "$S" "$@"; }

# ── Without nlyu-pm: /brainstorm-issue, nothing about nlyu-pm ─────────────
out="$(AUTOCODER_NLYU_PM= run 42)"
if [ "$out" = "Next step for #42: /brainstorm-issue 42" ]; then
  ok "not installed: suggests /brainstorm-issue"
else
  bad "not installed: unexpected output: $out"
fi
if AUTOCODER_NLYU_PM= run --installed; then bad "--installed true with nothing installed"; else ok "--installed false with nothing installed"; fi
out="$(AUTOCODER_NLYU_PM=off run 42 --stage prd)"
case "$out" in *nlyu-pm*) bad "off override still names nlyu-pm: $out" ;; *) ok "AUTOCODER_NLYU_PM=off falls back" ;; esac

# ── Detected from a plugin cache, Claude Code layout ──────────────────────
FAKE="$TMP/home"
mkdir -p "$FAKE/.claude/plugins/cache/nlyu-pm/nlyu-pm/9.9.9/skills/scout"
: > "$FAKE/.claude/plugins/cache/nlyu-pm/nlyu-pm/9.9.9/skills/scout/SKILL.md"
if AUTOCODER_NLYU_PM= CLAUDE_CONFIG_DIR="$FAKE/.claude" CODEX_HOME="$EMPTY_HOME/.codex" bash "$S" --installed; then
  ok "detects nlyu-pm in the Claude Code plugin cache"
else
  bad "does not detect nlyu-pm in the Claude Code plugin cache"
fi
FAKEC="$TMP/codex"
mkdir -p "$FAKEC/plugins/cache/mkt/nlyu-pm/1.0.0/skills/scout"
: > "$FAKEC/plugins/cache/mkt/nlyu-pm/1.0.0/skills/scout/SKILL.md"
if AUTOCODER_NLYU_PM= CLAUDE_CONFIG_DIR="$EMPTY_HOME/.claude" CODEX_HOME="$FAKEC" bash "$S" --installed; then
  ok "detects nlyu-pm in the Codex plugin cache"
else
  bad "does not detect nlyu-pm in the Codex plugin cache"
fi

# ── With nlyu-pm: the stage by name, and the staged path ──────────────────
for pair in "scout:problem or its evidence is unclear" "prototype:user flow is unsettled" "prd:ready to specify"; do
  stage="${pair%%:*}"; why="${pair#*:}"
  out="$(AUTOCODER_NLYU_PM=on run 7 --stage "$stage")"
  if echo "$out" | grep -qF "Next step for #7: nlyu-pm:$stage (" && echo "$out" | grep -qF "$why" \
     && echo "$out" | grep -qF "/brainstorm-issue 7"; then
    ok "installed, --stage $stage: names nlyu-pm:$stage, why, and /brainstorm-issue"
  else
    bad "installed, --stage $stage: unexpected output: $out"
  fi
done
out="$(AUTOCODER_NLYU_PM=on run 7)"
if echo "$out" | grep -qF "nlyu-pm:scout if" && echo "$out" | grep -qF "nlyu-pm:prototype if" && echo "$out" | grep -qF "nlyu-pm:prd if"; then
  ok "installed, no stage: lists all three stages with their conditions"
else
  bad "installed, no stage: unexpected output: $out"
fi
if AUTOCODER_NLYU_PM=on run 7 --stage design >/dev/null 2>&1; then bad "accepts an unknown stage"; else ok "refuses an unknown stage"; fi
out="$(AUTOCODER_NLYU_PM= run '{num}')"
if [ "$out" = "Next step for #{num}: /brainstorm-issue {num}" ]; then ok "a {num} template passes through"; else bad "{num} template mangled: $out"; fi

# ── The manager's openings: one gate, silent without nlyu-pm ──────────────
out="$(AUTOCODER_NLYU_PM=on run --guide 9)"
if echo "$out" | grep -qF '#9 needs product definition' && echo "$out" | grep -qF 'Shall I run scout now' \
   && echo "$out" | grep -qF 'nothing moves on without your say'; then
  ok "installed: --guide opens with the offer and promises nothing moves without agreement"
else
  bad "installed: --guide unexpected: $out"
fi
out="$(AUTOCODER_NLYU_PM=on run --guide-idea)"
if echo "$out" | grep -qF 'Before we file issues' && echo "$out" | grep -qF 'Shall I run scout now'; then
  ok "installed: --guide-idea offers the PM path before anything is filed"
else
  bad "installed: --guide-idea unexpected: $out"
fi
if AUTOCODER_NLYU_PM=on run --guide >/dev/null 2>&1; then bad "--guide accepts a missing issue"; else ok "--guide refuses a missing issue"; fi

# Not installed, by override or by empty caches: every output is today's output,
# with no PM wording and no install offer anywhere.
PM_WORDS='nlyu|scout|prototype|PRD|PM path|product definition|install'
for how in "AUTOCODER_NLYU_PM=off" "AUTOCODER_NLYU_PM="; do
  all=""
  for args in "11" "11 --stage scout" "11 --stage prototype" "11 --stage prd" "--guide 11" "--guide-idea"; do
    # shellcheck disable=SC2086
    o="$(env $how CLAUDE_CONFIG_DIR="$EMPTY_HOME/.claude" CODEX_HOME="$EMPTY_HOME/.codex" bash "$S" $args 2>&1)"
    all="$all$o"$'\n'
  done
  if echo "$all" | grep -qiE "$PM_WORDS"; then
    bad "not installed ($how): PM wording leaked: $(echo "$all" | grep -iE "$PM_WORDS" | head -2 | tr '\n' ' ')"
  else
    ok "not installed ($how): no PM wording or install offer in any output"
  fi
  o="$(env $how CLAUDE_CONFIG_DIR="$EMPTY_HOME/.claude" CODEX_HOME="$EMPTY_HOME/.codex" bash "$S" --guide 11)"
  [ "$o" = "Next step for #11: /brainstorm-issue 11" ] && ok "not installed ($how): --guide is the plain brainstorm line" || bad "not installed ($how): --guide printed: $o"
  o="$(env $how CLAUDE_CONFIG_DIR="$EMPTY_HOME/.claude" CODEX_HOME="$EMPTY_HOME/.codex" bash "$S" --guide-idea)"
  [ -z "$o" ] && ok "not installed ($how): --guide-idea prints nothing" || bad "not installed ($how): --guide-idea printed: $o"
done
if grep -q 'skill-path' "$S"; then bad "helper still carries the dropped --skill-path mode"; else ok "helper has no --skill-path mode"; fi

# ── Every needs-design surface calls the one rule ─────────────────────────
for f in plugins/autocoder/scripts/add-blocking-label.sh \
         plugins/autocoder/commands/list-needs-design.md .agent/workflows/list-needs-design.md \
         plugins/autocoder/commands/review-blocked.md .agent/workflows/review-blocked.md \
         plugins/autocoder/commands/brainstorm-issue.md .agent/workflows/brainstorm-issue.md \
         plugins/autocoder/commands/autocoder-help.md .agent/workflows/autocoder-help.md \
         skills/autocoder/references/fix-blocking.md .agent/shared/fix-blocking.md \
         plugins/autocoder/commands/manager-resume.md .agent/workflows/manager-resume.md \
         plugins/autocoder/commands/monitor-workers.md .agent/workflows/monitor-workers.md \
         plugins/autocoder/commands/manager-handoff.md .agent/workflows/manager-handoff.md \
         skills/autocoder/SKILL.md skills/autocoder/references/workflow-map.md; do
  if grep -qF 'needs-design-next-step.sh' "$f"; then
    ok "$f names the next step through needs-design-next-step.sh"
  else
    bad "$f handles needs-design without needs-design-next-step.sh"
  fi
done
# The needs-design comment must carry the line, not just mention the script.
if grep -A40 'if \[ "$BLOCKING_LABEL" = "needs-design" \]' plugins/autocoder/scripts/add-blocking-label.sh | grep -qF -- '- ${NEXT_STEP}'; then
  ok "add-blocking-label.sh puts the next step in the needs-design comment"
else
  bad "add-blocking-label.sh computes the next step but never posts it"
fi

# ── Parking a needs-design issue posts the line (file backend, gh stubbed) ─
mkdir -p "$TMP/bin"
printf '#!/bin/bash\ncase "$1 $2" in "label list"|"label create") exit 0 ;; esac\nexit 1\n' > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
(
  unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR AUTOCODER_REQUIRED_LABEL
  export PATH="$TMP/bin:$PATH" BASH_ENV=""
  SCRIPTS="$ROOT/plugins/autocoder/scripts"
  git init -q "$TMP/repo" && cd "$TMP/repo" || exit 3
  git config user.email t@example.com; git config user.name T
  printf '{"issueSource": "file"}\n' > .autocoder.json
  echo a > a; git add -A; git commit -qm base
  IF() { ( source "$SCRIPTS/issue-fns.sh" >/dev/null 2>&1; "$@" ); }
  n=$(IF issue_create --title "Add a dashboard" --body "No spec yet." | jq -r .number)
  [ -n "$n" ] && [ "$n" != null ] || exit 4
  AUTOCODER_NLYU_PM=on bash "$SCRIPTS/add-blocking-label.sh" "$n" needs-design "Open question: which metrics the dashboard shows." >/dev/null 2>&1 || exit 5
  IF issue_get "$n" | jq -r '[.body, (.comments[]?.body)] | join("\n")' | grep -qF "Next step for #$n: nlyu-pm:scout if" || exit 6
)
rc=$?
if [ "$rc" -eq 0 ]; then
  ok "a parked needs-design issue carries the next step in its comment"
else
  bad "parking a needs-design issue did not post the next step (rc $rc)"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
