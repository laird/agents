#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_optional_skills_semantics.sh — guards what the drift check cannot.
#
# WHY THIS EXISTS:
#   scripts/check-optional-skills-drift.sh proves the optional-skills blocks are
#   byte-identical across 16 files and both platform mirrors. It says nothing
#   about whether they are CORRECT. Every one of these defects shipped with a
#   fully green drift run, and was caught only by human/agent review:
#
#     - `completion-review` was routed to `ce-code-review`, pointing a diff
#       reviewer at /retro's markdown report.
#     - `ce-work` was substituted bare, so it owned its own shipping tail and
#       bypassed the branch-finishing and Merge Mode exclusions that the very
#       same section declares.
#     - Worker dispatch lists named CE skills bare (`ce-plan`) while the manifest
#       instructs exact-string matching against a list where Claude Code shows
#       them qualified (`compound-engineering:ce-plan`) — so six of seven were
#       silently dropped from every worker prompt.
#     - The manifest asserted role precedence without shipping the role
#       pairings, and workers never see the prelude's table.
#
#   Each assertion below pins one of those. This is a semantic guard, not a
#   parity guard; run it alongside the drift check, not instead of it.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

CANON="plugins/shared/optional-skills-prelude.md"
PRELUDE="$(awk '/BEGIN optional-skills-prelude v[0-9]+/,/END optional-skills-prelude v[0-9]+/' "$CANON")"
MANIFEST="$(awk '/BEGIN optional-skills-manifest v[0-9]+/,/END optional-skills-manifest v[0-9]+/' "$CANON")"

[ -n "$PRELUDE" ] || { echo "FAIL: no prelude block in $CANON"; exit 1; }
[ -n "$MANIFEST" ] || { echo "FAIL: no manifest block in $CANON"; exit 1; }

# The precedence table's "In place of" column. Everything the table claims to
# replace must be a skill some mapping table actually names, or the row is dead.
PRECEDENCE_TABLE="$(echo "$PRELUDE" | grep '^| ' | grep -v '^|---' | grep -v 'Use when installed')"

# ── Skills that must NEVER be substituted ─────────────────────────────────
# Substituting any of these re-introduces a defect the review caught.
for skill in "completion-review" "superpowers:using-git-worktrees" "superpowers:finishing-a-development-branch"; do
  if echo "$PRECEDENCE_TABLE" | grep -q "\`$skill\`"; then
    bad "$skill appears in the precedence table — it must never be substituted"
  else
    ok "$skill is not substituted"
  fi
done

# ── ce-work must never be substituted bare ────────────────────────────────
# Bare ce-work owns its shipping tail: commit, push, PR. That bypasses the
# inline protocol's worktree naming, issue-claim sequence, and Merge Mode.
if echo "$PRECEDENCE_TABLE" | grep 'ce-work' | grep -q 'mode:return-to-caller'; then
  ok "ce-work row requires mode:return-to-caller"
else
  bad "ce-work is substituted without mode:return-to-caller — it would own the shipping tail"
fi

# ── The exclusions must name the CE skills, not just the superpowers ones ──
# "superpowers:using-git-worktrees is not substituted" does not tell an agent
# holding ce-worktree that ce-worktree is the thing not to reach for.
for ce in "ce-worktree" "ce-commit-push-pr"; do
  if echo "$PRELUDE" | grep -q "$ce"; then
    ok "exclusion names $ce explicitly"
  else
    bad "exclusion never names $ce — an agent holding it has no instruction"
  fi
done

# ── Worker dispatch lists must fully qualify every CE name ────────────────
# The manifest instructs exact-string matching; Claude Code lists CE skills
# qualified, so a bare name matches nothing on the platform CE ships to most.
for f in plugins/autocoder/commands/fix-loop.md .agent/workflows/fix-loop.md \
         plugins/modernize/commands/modernize.md .agent/workflows/modernize.md; do
  dispatch="$(grep -F 'Worker dispatch' "$f")"
  # Find ce-* names in the dispatch paragraph that are NOT preceded by the
  # plugin prefix. `[^-]` avoids matching the tail of compound-engineering:ce-x.
  unqualified="$(echo "$dispatch" | grep -oE '`ce-[a-z-]+`' || true)"
  if [ -n "$unqualified" ]; then
    bad "$f dispatch list has unqualified CE names: $(echo "$unqualified" | tr '\n' ' ')"
  else
    ok "$f dispatch list fully qualifies CE names"
  fi
done

# ── The manifest must carry the role pairings, not just the rule ──────────
# Dispatched workers receive the manifest and never the prelude. Without the
# pairings they cannot derive ce-work <-> executing-plans from names alone.
for pair in "ce-brainstorm" "ce-plan" "ce-work" "ce-debug" "ce-doc-review" "ce-code-review" "ce-resolve-pr-feedback"; do
  if echo "$MANIFEST" | grep -q "$pair"; then
    ok "manifest names $pair"
  else
    bad "manifest omits $pair — workers cannot apply precedence for it"
  fi
done

if echo "$MANIFEST" | grep -q "replaces"; then
  ok "manifest states what each CE skill replaces"
else
  bad "manifest asserts precedence without saying what is replaced"
fi

# ── pstack orchestrators must never be substituted or entered ─────────────
# Each owns a playbook, dispatch loop, implementation phase, or PR tail. As a
# substitution they would bypass worktree naming, the issue-claim sequence, and
# Merge Mode exactly as bare ce-work did. architect is here because its Phase B
# runs arena and its default Phase C implements with no checkpoint.
ORCHESTRATORS="poteto-mode figure-it-out swarm arena architect babysit make-pr-easy-to-review"
for name in $ORCHESTRATORS; do
  skill="pstack:$name"
  if echo "$PRECEDENCE_TABLE" | grep -q "\`$skill\`"; then
    bad "$skill appears in the precedence table — pstack orchestrators must never be substituted"
  else
    ok "$skill is not substituted"
  fi
  for block in PRELUDE MANIFEST; do
    if echo "${!block}" | grep -q "\`$skill\`"; then
      ok "$block excludes $skill by name"
    else
      bad "$block never names $skill — an agent holding it has no instruction not to enter it"
    fi
  done
done

# ── No mapping block, on any platform, may route into an orchestrator ─────
orch_fail_before=$FAIL
# The precedence-table check above cannot see a per-command row such as
# "Feature | pstack:architect". architect was mapped into /plan and
# /brainstorm-issue this way, where it would have written and committed code.
for f in plugins/*/commands/*.md .agent/workflows/*.md .pi/prompts/*.md; do
  mapping="$(awk '/BEGIN optional-skills-mapping/,/END optional-skills-mapping/' "$f")"
  [ -n "$mapping" ] || continue
  for name in $ORCHESTRATORS; do
    if echo "$mapping" | grep -q "\`pstack:$name\`"; then
      bad "$f mapping block routes into orchestrator pstack:$name"
    fi
  done
done
[ "$FAIL" -eq "$orch_fail_before" ] && ok "no mapping block routes into a pstack orchestrator"

# ── pstack:tdd is a bug regression-test skill, not general TDD ────────────
# Its description says "use only when ... a regression test"; its guardrails
# forbid coverage expansion. Substituting it for superpowers TDD globally would
# land it on the feature, refactor, and coverage rows it contradicts.
if echo "$PRECEDENCE_TABLE" | grep -q '`pstack:tdd`'; then
  bad "pstack:tdd is in the precedence table — it would replace TDD on non-bug rows"
else
  ok "pstack:tdd is not globally substituted"
fi
FIX_MAP="$(awk '/BEGIN optional-skills-mapping fix /,/END optional-skills-mapping fix /' plugins/autocoder/commands/fix.md)"
if [ "$(echo "$FIX_MAP" | grep -c '`pstack:tdd`')" -eq 1 ] && echo "$FIX_MAP" | grep '`pstack:tdd`' | grep -q '^| Bug'; then
  ok "/fix names pstack:tdd on the Bug row only"
else
  bad "/fix names pstack:tdd somewhere other than the Bug row"
fi

# ── deslop edits code, so verification must follow it ─────────────────────
if echo "$FIX_MAP" | grep '^| \*\*Branch\*\* | ' | grep -q '`pstack:deslop` → `superpowers:verification-before-completion`'; then
  ok "/fix runs deslop before verification"
else
  bad "/fix does not order deslop before verification — committed code could be unverified"
fi
if echo "$FIX_MAP" | grep -q 'INTEGRATION_BRANCH'; then
  ok "/fix scopes deslop to the integration branch, not main"
else
  bad "/fix leaves deslop diffing against its hard-coded main"
fi

# ── pstack's SessionStart routing must be explicitly overridden ───────────
# The hook injects "invoke poteto-mode for multi-file tasks" at startup and
# after every compaction. Nearly every /fix task is multi-file.
for block in PRELUDE MANIFEST; do
  if echo "${!block}" | grep -qiE "pstack's (SessionStart|session-start)" && echo "${!block}" | grep -qi "compaction"; then
    ok "$block overrides pstack's SessionStart routing, including after compaction"
  else
    bad "$block does not override pstack's SessionStart routing through compaction"
  fi
done
if echo "$PRELUDE" | grep -q 'session hook: off'; then
  ok "prelude names pstack's structural off switch"
else
  bad "prelude relies on text alone to beat the SessionStart hook"
fi

# ── Bare pstack names need a provenance marker ────────────────────────────
# Bare tdd/how would otherwise match any personal skill of that name and hand
# it precedence over Compound Engineering and superpowers.
if echo "$PRELUDE" | grep -q 'bare `poteto-mode`' && echo "$MANIFEST" | grep -q 'bare `poteto-mode`'; then
  ok "bare pstack names require the poteto-mode marker"
else
  bad "bare pstack names are matched without a provenance marker"
fi

# ── The manifest must carry the pstack pairing, not just the rule ─────────
if echo "$MANIFEST" | grep -q '`pstack:interrogate` replaces'; then
  ok "manifest states what pstack:interrogate replaces"
else
  bad "manifest omits what pstack:interrogate replaces — workers cannot apply pstack precedence"
fi

# ── Worker dispatch lists must fully qualify every pstack name ────────────
for f in plugins/autocoder/commands/fix-loop.md .agent/workflows/fix-loop.md \
         plugins/modernize/commands/modernize.md .agent/workflows/modernize.md; do
  dispatch="$(grep -F 'Worker dispatch' "$f")"
  if ! echo "$dispatch" | grep -q '`pstack:'; then
    bad "$f dispatch list names no pstack skills"
    continue
  fi
  bare="$(echo "$dispatch" | grep -oE '`(tdd|interrogate|how|why|architect|deslop|blast-radius|unslop)`' || true)"
  if [ -n "$bare" ]; then
    bad "$f dispatch list has unqualified pstack names: $(echo "$bare" | tr '\n' ' ')"
  else
    ok "$f dispatch list fully qualifies pstack names"
  fi
done

# ── .pi prompt copies must match the plugin blocks ────────────────────────
# The drift check discovers only plugins/ and .agent/; .pi/prompts embeds the
# same blocks and would otherwise diverge silently on the next bump.
for f in .pi/prompts/*.md; do
  base="$(basename "$f")"
  src="$(ls plugins/*/commands/"$base" 2>/dev/null | head -1)"
  [ -n "$src" ] || continue
  blocks() { awk '/BEGIN optional-skills-(prelude|mapping)/,/END optional-skills-(prelude|mapping)/' "$1"; }
  [ -n "$(blocks "$f")" ] || continue
  if [ "$(blocks "$f")" = "$(blocks "$src")" ]; then
    ok "$f optional-skills blocks match $src"
  else
    bad "$f optional-skills blocks drifted from $src"
  fi
done

# ── Every pstack skill named anywhere must exist upstream ─────────────────
# Names are matched as exact strings; a typo is a silent no-op forever. Prefer
# the installed plugin's tree when present so an upstream rename is caught.
PSTACK_SKILLS="architect arena automate-me babysit blast-radius bro create-verification-skill deslop figure-it-out fix-ci fix-merge-conflicts get-pr-comments how interrogate maintain-verification-skill make-pr-easy-to-review no-comments poteto-mode recall reflect setup-pstack show-me-your-work swarm tdd teach technical-writing thermo-nuclear-code-quality-review typescript-best-practices unslop what-did-i-get-done why"
cache="$(ls -d "${TEST_REAL_CLAUDE_CONFIG_DIR:-$HOME/.claude}"/plugins/cache/pstack-claude/pstack/*/skills 2>/dev/null | sort -V | tail -1)"
if [ -n "$cache" ]; then
  PSTACK_SKILLS="$(ls "$cache" | tr '\n' ' ')"
fi
named="$(grep -rhoE '`pstack:[a-z-]+`' plugins/*/commands/*.md plugins/shared/optional-skills-prelude.md .agent/workflows/*.md .pi/prompts/*.md | tr -d '`' | sed 's/^pstack://' | sort -u)"
for skill in $named; do
  if echo " $PSTACK_SKILLS " | grep -q " $skill "; then
    ok "pstack:$skill is a real pstack skill"
  else
    bad "pstack:$skill is named but pstack ships no such skill"
  fi
done

# ── Load-bearing prelude paragraphs must survive compaction ───────────────
# A previous refactor squashed the prelude and dropped both of these. They
# define what an agent does when an installed skill errors mid-run, and that
# skills are matched by name with no version pinning.
for para in "Failure semantics" "Version trust"; do
  if echo "$PRELUDE" | grep -q "\*\*$para\.\*\*"; then
    ok "$para paragraph present"
  else
    bad "$para paragraph missing from the prelude"
  fi
done

# ── Every skill the precedence table replaces is actually used somewhere ──
# A row replacing a skill no mapping table names is dead text that will rot.
replaced="$(echo "$PRECEDENCE_TABLE" | awk -F'|' '{print $4}' | grep -oE '`[a-z:-]+`' | tr -d '`' | sort -u)"
for skill in $replaced; do
  if grep -rqF "\`$skill\`" plugins/*/commands/*.md; then
    ok "replaced skill $skill is named by a mapping table"
  else
    bad "precedence table replaces $skill, but no mapping table names it"
  fi
done

# ── nlyu-pm: product definition, offered, staged, never unattended ───────
# nlyu-pm's skills are user-invoked commands: the agent cannot start them and
# may not even see them listed. Each check pins a property that, if lost,
# would either start a person-driven tool in an unattended worker or route
# product definition back to brainstorming without telling anyone.
NLYU_PM_SKILLS="scout prototype prd log weekly create-skill"
nlyu_cache="$(ls -d "${TEST_REAL_CLAUDE_CONFIG_DIR:-$HOME/.claude}"/plugins/cache/nlyu-pm/nlyu-pm/*/skills 2>/dev/null | sort -V | tail -1)"
if [ -n "$nlyu_cache" ]; then
  NLYU_PM_SKILLS="$(ls "$nlyu_cache" | tr '\n' ' ')"
fi

if echo "$PRELUDE" | grep -q '\*\*nlyu-pm precedence\.\*\*'; then
  ok "prelude carries the nlyu-pm precedence paragraph"
else
  bad "prelude has no nlyu-pm precedence paragraph"
fi
NLYU_PARA="$(echo "$PRELUDE" | grep '\*\*nlyu-pm precedence\.\*\*')"
for replaced in ce-brainstorm thorough-brainstorming superpowers:brainstorming; do
  if echo "$NLYU_PARA" | grep -q "\`$replaced\`"; then
    ok "nlyu-pm precedence names $replaced as what it comes ahead of"
  else
    bad "nlyu-pm precedence never names $replaced"
  fi
done
if echo "$NLYU_PARA" | grep -q 'unattended run .* never runs or offers it' && echo "$NLYU_PARA" | grep -q 'needs-design'; then
  ok "nlyu-pm is barred from unattended runs, which leave needs-design"
else
  bad "nlyu-pm precedence does not bar unattended runs or name needs-design"
fi
if echo "$NLYU_PARA" | grep -q 'initiates and guides' && echo "$NLYU_PARA" | grep -qF 'Shall I run scout now?' \
   && echo "$NLYU_PARA" | grep -q "runs a stage only on the person's explicit yes" && echo "$NLYU_PARA" | grep -q 'nlyu-pm:prd-reviewer'; then
  ok "nlyu-pm is initiated and guided, run only on an explicit yes, and detected without the skills list"
else
  bad "nlyu-pm precedence lacks initiate-and-guide, the explicit-yes rule, or the agent-type detection"
fi
if echo "$NLYU_PARA" | grep -q 'needs-design-next-step.sh --installed' && echo "$NLYU_PARA" | grep -q 'never mention nlyu-pm or its stages and never offer or advertise installing it'; then
  ok "one shared check gates nlyu-pm, and its absence silences every mention"
else
  bad "nlyu-pm precedence lacks the shared --installed gate or the silent-when-absent rule"
fi
if echo "$NLYU_PARA" | grep -q "runs a stage only on the person's explicit yes by invoking the skill" \
   && echo "$NLYU_PARA" | grep -q 'never skip one of its decision points'; then
  ok "a stage is invoked only after an explicit yes, and the skill's own decision points stand"
else
  bad "nlyu-pm precedence lacks invoke-on-yes or the decision-point rule"
fi
if echo "$NLYU_PARA" | grep -q 'disable-model-invocation' && echo "$NLYU_PARA" | grep -q 'needs the person to type `/nlyu-pm:<stage>`' \
   && echo "$NLYU_PARA" | grep -q 'do not work around it'; then
  ok "an older, non-invocable nlyu-pm falls back to the person typing the command"
else
  bad "nlyu-pm precedence lacks the type-the-command fallback for older versions"
fi
if echo "$NLYU_PARA" | grep -q 'skill-path\|SKILL.md'; then
  bad "nlyu-pm precedence still reads SKILL.md itself — that fallback was dropped"
else
  ok "nlyu-pm precedence does not read SKILL.md itself"
fi
if echo "$NLYU_PARA" | grep -q 'never advance a stage, approve a PRD, or file issues without explicit agreement' && echo "$NLYU_PARA" | grep -q 'One offer per issue per session'; then
  ok "nlyu-pm never advances without agreement and offers once per issue per session"
else
  bad "nlyu-pm precedence lacks the no-advance or once-per-issue rule"
fi

# ── The manager guide: offer, then run on yes, then summarise and ask ─────
GUIDE="skills/autocoder/references/pm-path-guide.md"
if [ -f "$GUIDE" ]; then
  offer_ln=$(grep -nF 'Shall I run scout now?' "$GUIDE" | head -1 | cut -d: -f1)
  run_ln=$(grep -n 'On an explicit yes, invoke it' "$GUIDE" | head -1 | cut -d: -f1)
  sum_ln=$(grep -n 'read the artifact and summarise it' "$GUIDE" | head -1 | cut -d: -f1)
  ask_ln=$(grep -n 'Ask for the decision' "$GUIDE" | head -1 | cut -d: -f1)
  if [ -n "$offer_ln" ] && [ -n "$run_ln" ] && [ -n "$sum_ln" ] && [ -n "$ask_ln" ] \
     && [ "$offer_ln" -lt "$run_ln" ] && [ "$run_ln" -lt "$sum_ln" ] && [ "$sum_ln" -lt "$ask_ln" ]; then
    ok "guide orders offer → invoke on an explicit yes → summarise → ask for the decision"
  else
    bad "guide does not order offer → run on yes → summarise → ask (lines: $offer_ln $run_ln $sum_ln $ask_ln)"
  fi
  for phrase in 'never invoke a stage without' 'needs the person to type the command' 'Do not work around it.' \
                'Never skip one of its decision points' 'Never advance a stage, treat a PRD as approved, or file' \
                'One offer per issue per session' 'do not mention nlyu-pm' 'never initiate it'; do
    if grep -qF "$phrase" "$GUIDE"; then ok "guide states: $phrase"; else bad "guide lost: $phrase"; fi
  done
  for copy in plugins/autocoder/skills/autocoder/references/pm-path-guide.md \
              .factory/skills/autocoder/references/pm-path-guide.md \
              codex-plugins/autocoder/skills/autocoder/references/pm-path-guide.md \
              .agent/shared/pm-path-guide.md; do
    if cmp -s "$GUIDE" "$copy"; then ok "$copy matches the guide"; else bad "$copy drifted from the guide"; fi
  done
else
  bad "$GUIDE is missing"
fi

# ── Every manager surface carries the gated initiate-and-guide rule ───────
if grep -q 'skill-path' "$GUIDE"; then bad "guide still uses the dropped --skill-path fallback"; else ok "guide has no SKILL.md-reading fallback"; fi

for f in plugins/autocoder/commands/manager-resume.md .agent/workflows/manager-resume.md \
         plugins/autocoder/commands/monitor-workers.md .agent/workflows/monitor-workers.md .pi/prompts/monitor-workers.md \
         skills/autocoder/SKILL.md plugins/autocoder/skills/autocoder/SKILL.md \
         .factory/skills/autocoder/SKILL.md codex-plugins/autocoder/skills/autocoder/SKILL.md \
         skills/autocoder/references/workflow-map.md; do
  if grep -q 'initiate and guide' "$f" && grep -qF 'needs-design-next-step.sh --installed' "$f" \
     && grep -q 'pm-path-guide.md' "$f" && grep -q 'never mention nlyu-pm' "$f"; then
    ok "$f initiates and guides only behind the shared gate"
  else
    bad "$f lacks the gated initiate-and-guide rule"
  fi
done
for f in plugins/autocoder/commands/manager-resume.md .agent/workflows/manager-resume.md \
         skills/autocoder/SKILL.md skills/autocoder/references/workflow-map.md; do
  if grep -qF -- '--guide-idea' "$f"; then ok "$f opens on a new idea before filing"; else bad "$f never opens on a new idea"; fi
done
if echo "$PRELUDE" | grep 'Never emit such notices' | grep -q 'nlyu-pm'; then
  ok "no install tip is emitted for nlyu-pm"
else
  bad "the notice rule does not exclude nlyu-pm"
fi
# Engineering planning must not be swept into the product-definition role.
for kept in ce-plan thorough-writing-plans; do
  if echo "$NLYU_PARA" | grep -q "\`$kept\` .*still apply\|\`$kept\`.*still apply"; then
    ok "nlyu-pm leaves $kept in force afterwards"
  else
    bad "nlyu-pm precedence does not keep $kept for engineering planning"
  fi
done

BRAIN_MAP="$(awk '/BEGIN optional-skills-mapping brainstorm-issue /,/END optional-skills-mapping brainstorm-issue /' plugins/autocoder/commands/brainstorm-issue.md)"
if echo "$BRAIN_MAP" | grep -q '`nlyu-pm:scout`.*→.*`nlyu-pm:prototype`.*→.*`nlyu-pm:prd`'; then
  ok "/brainstorm-issue sequences scout → prototype → prd"
else
  bad "/brainstorm-issue does not sequence nlyu-pm scout → prototype → prd"
fi
BRAIN_BODY="$(sed -n '/^### Step 2a:/,/^### Step 2: /p' plugins/autocoder/commands/brainstorm-issue.md)"
for q in 'Run scout?' 'Build a prototype?' 'Write the PRD?'; do
  if echo "$BRAIN_BODY" | grep -qF "$q"; then
    ok "/brainstorm-issue Step 2a asks: $q"
  else
    bad "/brainstorm-issue Step 2a never asks: $q"
  fi
done
STEP5="$(sed -n '/^### Step 5:/,/^## /p' plugins/autocoder/commands/brainstorm-issue.md)"
if echo "$STEP5" | grep -q 'fix-decomposition.md' && echo "$STEP5" | grep -q 'Sub-task of #' \
   && echo "$STEP5" | grep -q 'verbatim' && echo "$STEP5" | grep -qi 'show the proposed issues'; then
  ok "/brainstorm-issue files the PRD through the decomposition path, ACs verbatim, after showing the list"
else
  bad "/brainstorm-issue Step 5 lost the decomposition path, the verbatim ACs, or the show-first rule"
fi

if echo "$FIX_MAP" | grep '^| New feature' | grep -q 'Never `nlyu-pm:\*`' \
   && echo "$FIX_MAP" | grep '^| New feature' | grep -q 'needs-design'; then
  ok "/fix never runs nlyu-pm and blocks with needs-design"
else
  bad "/fix does not bar nlyu-pm on the New feature row"
fi
for f in plugins/autocoder/commands/fix-loop.md .agent/workflows/fix-loop.md \
         plugins/modernize/commands/modernize.md .agent/workflows/modernize.md; do
  if grep -F 'Worker dispatch' "$f" | grep -q 'nlyu-pm'; then
    bad "$f dispatch list hands nlyu-pm to unattended workers"
  else
    ok "$f dispatch list does not hand nlyu-pm to workers"
  fi
done
if echo "$MANIFEST" | grep -q 'nlyu-pm:'; then
  bad "worker manifest names an nlyu-pm skill"
else
  ok "worker manifest names no nlyu-pm skill"
fi

named_nlyu="$(grep -rhoE '`nlyu-pm:[a-z-]+`' plugins/*/commands/*.md plugins/shared/optional-skills-prelude.md .agent/workflows/*.md | tr -d '`' | sed 's/^nlyu-pm://' | sort -u)"
for skill in $named_nlyu; do
  case "$skill" in prd-reviewer|discovery-reviewer) ok "nlyu-pm:$skill is an nlyu-pm agent type"; continue ;; esac
  if echo " $NLYU_PM_SKILLS " | grep -q " $skill "; then
    ok "nlyu-pm:$skill is a real nlyu-pm skill"
  else
    bad "nlyu-pm:$skill is named but nlyu-pm ships no such skill"
  fi
done
if [ -f docs/NLYU-PM.md ] && grep -qF 'docs/NLYU-PM.md' README.md; then
  ok "docs/NLYU-PM.md exists and README links it"
else
  bad "docs/NLYU-PM.md missing or not linked from README"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
