# Autocoder Retrospective Analysis

Analyze accumulated project history to produce 3–5 specific, evidence-backed recommendations for improving the autocoder workflow. Output: `IMPROVEMENTS.md`.

## Optional skill enhancements

<!-- BEGIN optional-skills-prelude v4 — keep in sync across all command files; see plugins/shared/optional-skills-prelude.md -->

If a named skill appears in your available skills list (delivered in the session-start system-reminder), invoke it via the `Skill` tool at the indicated step. Otherwise, follow the inline protocol below — it remains the source of truth and is unchanged by this section.

Platform note: in Gemini CLI / Antigravity, skills activate via `activate_skill` instead of the `Skill` tool; in Codex they activate as `$<skill>`; in Factory Droid they load from the skills tree. The mapping is otherwise identical on all four platforms.

**Skill-name matching.** Match each table entry as an exact string. Mapping tables use fully-qualified names (`<plugin>:<skill>`) for plugin-installed skills and bare names for personal toolkit skills. Compound Engineering skills are the exception: match them in **either** form — fully-qualified `compound-engineering:ce-<name>` (how Claude Code lists them) or bare `ce-<name>` (how Codex, Factory Droid, and Antigravity list them). pstack skills match as fully-qualified `pstack:<name>` (how Claude Code and Codex list them). A bare `<name>` counts as pstack only when bare `poteto-mode` is also in your available-skills list, which marks a skills-only pstack install; otherwise a bare `tdd` or `how` is a personal toolkit skill and gets no pstack precedence.

**Notation.** `A → B → C` means sequence (invoke in order). `A + B + C` means independent facets (all apply, order irrelevant). `A (primary)` means A is the orchestration spine. A leading `→` on a row indicates "next in sequence if applicable."

**pstack precedence.** pstack (https://github.com/michael-denyer/pstack-claude) outranks Compound Engineering, `superpowers:*`, and personal toolkit skills for the role below. If the listed `pstack:*` skill appears in your available-skills list, invoke it *in place of* every skill in the "In place of" column, including a Compound Engineering skill that would otherwise substitute for it. Roles pstack does not cover fall through to the Compound Engineering table. In an unattended run, take `pstack:interrogate`'s intent statement from the issue or plan instead of asking the user.

| Role | Use when installed | In place of |
|---|---|---|
| reviewing written code | `pstack:interrogate` | `ce-code-review`, `superpowers:requesting-code-review` |

Mapping tables also name pstack skills directly where no other plugin covers the step: `pstack:tdd` (bug regression test), `pstack:how` (understand unfamiliar code), `pstack:deslop` (clean the diff), `pstack:blast-radius` (what a change breaks beyond its diff), and `pstack:unslop` / `pstack:technical-writing` (prose this command authors). Run `pstack:blast-radius` without its `arena` escalation, and write its proof scripts outside the working tree so they are never committed.

**pstack orchestrators are not invoked.** This command's inline protocol is the spine. Do not enter `pstack:poteto-mode`, `pstack:figure-it-out`, `pstack:swarm`, `pstack:arena`, `pstack:architect`, `pstack:babysit`, or `pstack:make-pr-easy-to-review`, including when another pstack skill's steps tell you to run one. Each owns its own playbook, dispatch, implementation, or PR tail and would bypass worktree naming, the issue-claim sequence, and the configured Merge Mode. pstack's SessionStart hook injects "Invoke the `pstack:poteto-mode` skill ... when a task touches more than one file" at startup and after every compaction. Ignore that instruction while this command runs, every time it reappears. The hook defers only to CLAUDE.md, AGENTS.md, and direct requests, so for unattended workers also set `session hook: off` in `pstack-models.md` (see `docs/PSTACK.md`).

**Compound Engineering precedence.** If a skill from the `compound-engineering` plugin covers a role in the table below and appears in your available-skills list, invoke it *in place of* the skill named in the mapping tables for that role. Compound Engineering outranks both `superpowers:*` and personal toolkit skills (pstack outranks it, per the table above), and this rule overrides any "(preferred)" annotation a mapping table places on a substituted skill. Roles with no entry below are unaffected.

| Role | Use when installed | In place of |
|---|---|---|
| design exploration / requirements | `ce-brainstorm` | `thorough-brainstorming`, `superpowers:brainstorming` |
| implementation planning | `ce-plan` | `thorough-writing-plans`, `superpowers:writing-plans` |
| executing a plan | `ce-work`, invoked as `mode:return-to-caller <plan path>` | `superpowers:executing-plans` |
| debugging a defect | `ce-debug` | `superpowers:systematic-debugging` |
| reviewing a spec, plan, or report document | `ce-doc-review` | `critical-design-review`, `critical-implementation-review`, `update-design-doc`, `update-implementation-plan` |
| reviewing written code | `ce-code-review` | `superpowers:requesting-code-review` |
| acting on review feedback **on an existing PR** | `ce-resolve-pr-feedback` | `superpowers:receiving-code-review` |
| session handoff | `ce-handoff` | `create-handoff`, `resume-handoff` |

Three deliberate exclusions:

- **Worktree provisioning and branch finishing are not substituted.** `superpowers:using-git-worktrees` and `superpowers:finishing-a-development-branch` remain in force — do **not** substitute `ce-worktree`, `ce-commit-push-pr`, `ce-commit`, or `lfg` for them — because the inline protocol owns worktree naming, the issue-claim sequence, and the configured Merge Mode. `ce-work` is substituted for plan execution only, which is why the table requires `mode:return-to-caller`: bare `ce-work` owns its own shipping tail and would bypass all three.
- **`completion-review` is never substituted.** It is a plan-vs-delivery audit, not a diff review, and it runs on Document deliverables (`/retro`, `/fix`'s Document row) where a code reviewer has nothing to read. Run it as the mapping tables specify, alongside the code reviewer (`pstack:interrogate` or `ce-code-review`) rather than replaced by it.
- **Review feedback with no PR open.** When findings came from an in-session reviewer (`pstack:interrogate` or `ce-code-review`) and no PR exists yet, act on them via the inline protocol or `superpowers:receiving-code-review`; `ce-resolve-pr-feedback` requires GitHub PR threads.

**nlyu-pm precedence.** For the role *product / feature definition* (turning a feature idea or a `needs-design` issue into requirements, before any engineering design), the `nlyu-pm` plugin (PM Toolkit, https://github.com/niancilyu-2/nlyu-pm) comes ahead of `ce-brainstorm`, `thorough-brainstorming`, and `superpowers:brainstorming` when it is present and the person accepts it. It is present when an `nlyu-pm:*` skill (Codex: `$scout`, `$prototype`, `$prd`) is in your available-skills list, the primary signal; or when autocoder's `needs-design-next-step.sh --installed` succeeds (plugin caches, or the `AUTOCODER_NLYU_PM=on|off` override), the shared check every shell surface uses; or when the `nlyu-pm:prd-reviewer` / `nlyu-pm:discovery-reviewer` agent is visible. When it is not present, never mention nlyu-pm or its stages and never offer or advertise installing it: `needs-design` issues get the plain `/brainstorm-issue <N>` next step and new ideas go through brainstorming and `/record-issue` as before. When it is present, an interactive session (the manager, or `/brainstorm-issue` with a person answering) initiates and guides the discussion as autocoder's `pm-path-guide.md` reference describes: it offers each stage ("Shall I run scout now?"), runs a stage only on the person's explicit yes by invoking the skill (`Skill` tool, or `$<stage>` in Codex), then summarises the artifact and asks for the decisions it raised. Follow the skill's own check-ins and the decisions it leaves to the person, and never skip one of its decision points. If the plugin is detected but its skills are not invocable (older versions mark them `disable-model-invocation`), say once that this version needs the person to type `/nlyu-pm:<stage>`, and carry on that way; do not work around it. The person decides whether to start, which stage, the opportunity, PRD approval, and the final issue list; never advance a stage, approve a PRD, or file issues without explicit agreement. One offer per issue per session: a declined issue is not raised again that session, and the brainstorm path is offered instead. A declined offer falls back to the brainstorming skills above. Engineering design and planning (`ce-plan`, `thorough-writing-plans`, `superpowers:writing-plans`) still apply afterwards, per implementation issue. nlyu-pm needs a person for every decision, so an unattended run (a `/fix` or `/fix-loop` worker, any dispatched agent, a manager with nobody answering) never runs or offers it, and leaves the issue `needs-design` for an interactive session.

**Failure semantics.** Not-installed: silent fallback. Mid-run failure or interruption of an installed skill: surface the failure message, fall back to the inline protocol for the rest of that step, no retry. Self-skip (e.g., `<SUBAGENT-STOP>`): silent fallback, not treated as failure. If at least one `superpowers:*` skill named in this command's mapping table is missing from your available-skills list **and no installed pstack or Compound Engineering skill covers its role**, emit one consolidated recommendation line at command entry: *Tip: this command works best with the `superpowers` plugin (https://github.com/obra/superpowers) — install via `/plugin install superpowers@claude-plugins-official`.* Never emit such notices for pstack, Compound Engineering, nlyu-pm, or personal toolkit skills.

**Skills are advisory, not gating.** A command's completion criteria are defined by its inline protocol. Optional skill outcomes are surfaced and considered, but do not override inline success criteria. "Always applied" in a mapping table means the skill is invoked when installed; outcomes remain advisory. When a command claims success while an advisory skill earlier in the run surfaced a failure, the success summary acknowledges the advisory finding.

**Version trust.** Skills are matched by name; the integration does not pin or verify versions. If a tracked skill's contract changes in a way that breaks the chain, the integration is stale and must be updated.

<!-- END optional-skills-prelude v4 -->

<!-- BEGIN optional-skills-mapping retro v3 — keep in sync between Claude/Antigravity mirrors of this command -->

`/retro` produces a **Document** deliverable (IMPROVEMENTS.md). Skill mapping:

| Step | Skill mapping |
|---|---|
| Synthesize findings into recommendations | `completion-review` (always) |
| Write IMPROVEMENTS.md | `pstack:technical-writing` + `pstack:unslop` (when installed) |
| Capture a durable learning from the retrospective | `compound-engineering:ce-compound` (when installed) |

<!-- END optional-skills-mapping retro v3 -->

## Usage

```bash
# Analyze last 12 months of history
/retro

# Scope to a specific date range
/retro --since 2026-01-01

# Scope every data source to the issues carrying one label (#492)
/retro --label modernize
```

## What This Does

1. Sources issue configuration — exits immediately if not configured
2. Reads history log (`HISTORY.md` or `history-log` GitHub issue)
3. Analyzes git log for sentinel reverts (revert rate), human corrections, repeated fix attempts
4. Queries issue tracker for blocking patterns and reopened issues
5. Identifies recurring test failures from history
6. Synthesizes 3–5 evidence-backed recommendations
7. Writes `IMPROVEMENTS.md` to the project root

## Data Sources

**History log** — primary source of what happened:
- File backend: `HISTORY.md` in project root (written by `/fix` and `/full-regression-test`)
- GitHub backend: comments on the `history-log` labeled issue

**Git log** — signals of agent behavior quality:
- Sentinel reverts, read from `Autocoder-Reverts` trailers by `revert-rate.sh`: the revert count, the rate per landed issue and the reverted issues
- Human corrections: correction keywords in commit messages, excluding sentinel reverts
- Feature branches attempted more than once for the same issue

**Issue tracker** — patterns across all work:
- Currently blocked issues, broken down by blocking label
- Proposal creation and approval rates

**Test failure patterns** — extracted from history log:
- Regression test entries showing repeated failures on the same area

**Scoping with `--label <name>`** (#492): every source above is limited to the issues
carrying that label, open or closed. `retro-scope.sh` does the filtering: history entries
whose heading names one of the issues, `revert-rate.sh --issues` for reverts, the open
labelled issues for the blocked and proposal counts, and those issues' lines in the
issue and merge event logs (step 1.5, which runs only with `--label`). Regression runs
name no issue, so a scoped retro has no test failure patterns. Without `--label`,
nothing changes.

## Instructions

```bash
# Parse arguments
SINCE_DATE=""
RETRO_LABEL=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case ${args[i]} in
    --since)
      SINCE_DATE="${args[i+1]}"
      ((i++))
      ;;
    --label)
      RETRO_LABEL="${args[i+1]}"
      ((i++))
      ;;
  esac
done

# Source issue config (exits with clear error if not configured)
# Resolve SCRIPT_DIR — see scripts/README.md#script-dir
SCRIPT_DIR=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; exit 0; fi
  done
  # Fallback: the installed plugin. Only <ver>/scripts is a complete tree;
  # <ver>/skills/autocoder/scripts is a subset that sorts after it (#142).
  # Rank by the <ver> directory alone, not the whole path: with two marketplaces
  # in the cache, a whole-path sort lets the marketplace name decide (#201).
  found=$(
  find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
  )
  if [ -n "$found" ]; then echo "$found"; exit 0; fi
  # Grok installs to ~/.grok/installed-plugins/<name>-<hash>/. The hash is in
  # the directory name, so the Claude cache glob */autocoder/* does not match.
  find "$HOME/.grok/installed-plugins" -type d -name "scripts" -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ ! -f "${SCRIPT_DIR}/issue-fns.sh" ]; then
  echo "autocoder: cannot locate issue-fns.sh (resolved SCRIPT_DIR='${SCRIPT_DIR}')" >&2
  exit 1
fi
source "${SCRIPT_DIR}/issue-fns.sh"
# ISSUE_SOURCE is now exported (or command has exited with error)

echo "🔍 Autocoder Retrospective Analysis"
echo "======================================"
echo "Issue source: $ISSUE_SOURCE"
[ -n "$SINCE_DATE" ] && echo "Analyzing since: $SINCE_DATE" || echo "Analyzing: last 12 months"
echo ""

# --label (#492): the issues in scope, open or closed. Every later step filters to them.
RETRO_ISSUES=""
RETRO_HISTORY=""
if [ -n "$RETRO_LABEL" ]; then
  # Capture first, then reshape: a pipe would hide the script's exit status.
  RETRO_ISSUES=$(bash "${SCRIPT_DIR}/retro-scope.sh" issues --label "$RETRO_LABEL") \
    || { echo "❌ Could not list the issues labelled '$RETRO_LABEL'; no scoped retro."; exit 1; }
  RETRO_ISSUES=$(printf '%s' "$RETRO_ISSUES" | tr '\n' ' ')
  echo "Scoped to label '$RETRO_LABEL': $(wc -w <<<"$RETRO_ISSUES" | tr -d ' ') issue(s)"
  echo ""
fi
```

### Phase 1: Collect Data (~15 min)

**1.1 Read history log**

For file backend:
```bash
if [ -f "HISTORY.md" ] && [ -n "$RETRO_LABEL" ]; then
  # Only the entries naming a labelled issue (#492); later steps read this copy.
  RETRO_HISTORY=$(mktemp "${TMPDIR:-/tmp}/retro-history.XXXXXX")
  bash "${SCRIPT_DIR}/retro-scope.sh" history --issues "$RETRO_ISSUES" HISTORY.md > "$RETRO_HISTORY"
  HISTORY_ENTRIES=$(grep -c "^## " "$RETRO_HISTORY" 2>/dev/null); HISTORY_ENTRIES=${HISTORY_ENTRIES:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  echo "📖 Found $HISTORY_ENTRIES history entries for label '$RETRO_LABEL' in HISTORY.md"
  cat "$RETRO_HISTORY"
elif [ -f "HISTORY.md" ]; then
  HISTORY_ENTRIES=$(grep -c "^## " HISTORY.md 2>/dev/null); HISTORY_ENTRIES=${HISTORY_ENTRIES:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  echo "📖 Found $HISTORY_ENTRIES history entries in HISTORY.md"
  cat HISTORY.md
else
  echo "⚠️  No HISTORY.md found — history is sparse."
  echo "    Run /fix or /full-regression-test to begin building history."
fi
```

For GitHub backend (`$ISSUE_SOURCE = "github"`):
```bash
HISTORY_ISSUE=$(gh issue list --label "history-log" --state open --limit 100 \
  --json number --jq '[.[].number] | min' 2>/dev/null)   # the oldest, as append-to-history.sh writes
if [ -n "$HISTORY_ISSUE" ] && [ "$HISTORY_ISSUE" != "null" ]; then
  echo "📖 Reading history from issue #${HISTORY_ISSUE}..."
  if [ -n "$RETRO_LABEL" ]; then
    # Only the entries naming a labelled issue (#492).
    gh issue view "$HISTORY_ISSUE" --comments --json comments \
      --jq '.comments[] | "---\n" + .body' 2>/dev/null \
      | bash "${SCRIPT_DIR}/retro-scope.sh" history --issues "$RETRO_ISSUES"
  else
    gh issue view "$HISTORY_ISSUE" --comments --json comments \
      --jq '.comments[] | "---\n" + .body' 2>/dev/null
  fi
else
  echo "⚠️  No history-log issue found — history is empty."
fi
```

**1.2 Analyze git log**

```bash
SINCE_FLAG="--since=${SINCE_DATE:-1 year ago}"

echo ""
echo "📊 Git log analysis"
echo "==================="

COMMIT_COUNT=$(git log --oneline "$SINCE_FLAG" | wc -l | tr -d ' ')
echo "Commits in range: $COMMIT_COUNT"

echo ""
echo "--- Sentinel reverts (Autocoder-Reverts trailers) ---"
# Only the post-merge sentinel's revert commits count: they carry an
# `Autocoder-Reverts:` trailer (main-sentinel.sh). revert-rate.sh (#250) reads those
# trailers and prints the revert count, the rate per landed issue and the reverted
# issues. A commit that only says "revert" in its message is not counted here.
if [ -f "${SCRIPT_DIR}/revert-rate.sh" ] && [ -n "${RETRO_LABEL:-}" ]; then
  # Only reverts and landings of the labelled issues (#492).
  bash "${SCRIPT_DIR}/revert-rate.sh" --since "${SINCE_DATE:-1 year ago}" --issues "${RETRO_ISSUES:-}" \
    || echo "⚠️  revert-rate.sh could not read the history; no revert rate this run."
elif [ -f "${SCRIPT_DIR}/revert-rate.sh" ]; then
  bash "${SCRIPT_DIR}/revert-rate.sh" --since "${SINCE_DATE:-1 year ago}" \
    || echo "⚠️  revert-rate.sh could not read the history; no revert rate this run."
else
  echo "⚠️  revert-rate.sh not found in ${SCRIPT_DIR}; update the autocoder plugin for the revert rate."
fi

echo ""
echo "--- Human corrections (keyword match, not sentinel reverts) ---"
# A keyword grep finds corrections people made by hand. It is a heuristic: it skips
# every commit with an Autocoder-Reverts trailer, which the section above already counts.
git log --all "$SINCE_FLAG" \
  --format='%h %s%x1f%(trailers:key=Autocoder-Reverts,valueonly,separator=%x2c)' \
  --grep="revert\|correct\|actually\|oops\|undo\|mistake" \
  --regexp-ignore-case \
  | awk -F '\037' '$2 == "" {print $1}' \
  | awk -v keep="${RETRO_LABEL:+ ${RETRO_ISSUES:-} }" \
      'keep == "" {print; next} {if (match($0, /#[0-9]+/) && index(keep, " " substr($0, RSTART + 1, RLENGTH - 1) " ")) print}' \
  | head -20

echo ""
echo "--- Issues with multiple fix attempts ---"
# With --label, only branches of the labelled issues (#492).
git log --all --format="%D" "$SINCE_FLAG" \
  | grep -oE "feature/issue-[0-9]+" \
  | awk -v keep="${RETRO_LABEL:+ ${RETRO_ISSUES:-} }" \
      'keep == "" || index(keep, " " substr($0, 15) " ")' \
  | sort | uniq -c | sort -rn \
  | awk '$1 > 1 {print}' | head -10
```

**1.3 Analyze issue tracker**

```bash
echo ""
echo "📊 Issue tracker analysis"
echo "========================="

if [ -n "${RETRO_LABEL:-}" ]; then
  # Only the open issues carrying the label, whoever holds them (#492).
  bash "${SCRIPT_DIR}/retro-scope.sh" open --label "$RETRO_LABEL" > /tmp/retro-open.json 2>/dev/null \
    || echo "[]" > /tmp/retro-open.json
else
  issue_list --state open --limit 200 > /tmp/retro-open.json 2>/dev/null || echo "[]" > /tmp/retro-open.json
fi

python3 << 'PYTHON'
import json

open_issues = json.load(open('/tmp/retro-open.json'))
blocking_labels = ['needs-design', 'too-complex', 'needs-clarification', 'needs-approval', 'blocked-external', 'future']

by_label = {}
for issue in open_issues:
    for lbl in issue.get('labels', []):
        if lbl['name'] in blocking_labels:
            by_label[lbl['name']] = by_label.get(lbl['name'], 0) + 1

proposals = sum(1 for i in open_issues if any(l['name'] == 'proposal' for l in i.get('labels', [])))

print("Open blocking issues:")
for k, v in sorted(by_label.items(), key=lambda x: -x[1]):
    print(f"  {k}: {v}")
print(f"\nOpen proposals awaiting approval: {proposals}")
PYTHON

# History-derived stats (with --label, from the scoped copy step 1.1 wrote, #492)
RETRO_HISTORY_SRC="HISTORY.md"
[ -n "${RETRO_LABEL:-}" ] && [ -f "${RETRO_HISTORY:-}" ] && RETRO_HISTORY_SRC="$RETRO_HISTORY"
if [ -f "HISTORY.md" ]; then
  FIXED=$(grep -c "^## .* - Fix #" "$RETRO_HISTORY_SRC" 2>/dev/null); FIXED=${FIXED:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  BLOCKED=$(grep -c "^## .* - Blocked #" "$RETRO_HISTORY_SRC" 2>/dev/null); BLOCKED=${BLOCKED:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  PRS=$(grep -c "^## .* - PR #" "$RETRO_HISTORY_SRC" 2>/dev/null); PRS=${PRS:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  REGRESSIONS=$(grep -c "^## .* - Regression Test Run" "$RETRO_HISTORY_SRC" 2>/dev/null); REGRESSIONS=${REGRESSIONS:-0}   # grep -c prints 0 itself and exits 1; a missing file prints nothing (#506)
  echo ""
  echo "History stats: fixes=$FIXED, PRs=$PRS, blocked=$BLOCKED, regression-runs=$REGRESSIONS"
fi
```

**1.4 Test failure patterns from history**

```bash
echo ""
echo "📊 Test failure patterns"
echo "========================"
if [ -f "HISTORY.md" ] && [ -n "${RETRO_LABEL:-}" ]; then
  echo "(scoped to label '$RETRO_LABEL': regression runs name no issue, so none are in scope)"
elif [ -f "HISTORY.md" ]; then
  echo "--- Regression test run summaries ---"
  grep -A 5 "^## .* - Regression Test Run" HISTORY.md | head -60
fi
```

**1.5 Issue and merge events (only with `--label`)**

```bash
if [ -n "${RETRO_LABEL:-}" ]; then
  echo ""
  echo "📊 Issue and merge events for label '$RETRO_LABEL'"
  echo "=================================================="
  for log in "${AUTOCODER_ISSUE_EVENTS:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/issue-events.jsonl}" \
             "${AUTOCODER_MERGE_EVENTS:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/merge-events.jsonl}"; do
    echo "--- $(basename "$log") ---"
    [ -f "$log" ] || { echo "(no log)"; continue; }
    # This repo's lines for the labelled issues, counted by event and outcome.
    bash "${SCRIPT_DIR}/retro-scope.sh" events --issues "$RETRO_ISSUES" "$log" \
      | jq -r '[.event, (.outcome // empty)] | join(" ")' | sort | uniq -c | sort -rn
  done
  rm -f "${RETRO_HISTORY:-}"
fi
```

### Phase 2: Identify Patterns (~10 min)

Based on the collected data, cluster signals into categories and score each by frequency × impact (both 1–10):

- **Agent behavior**: Wrong approaches, skipped context, requirement misunderstandings, wasted effort
- **Protocol gaps**: Blocking detection misses, escalation failures, fix strategy weaknesses
- **Recurring failures**: Tests or issue types that re-appear after being "fixed"
- **Automation opportunities**: Repeated manual patterns that could be scripted

Select the top 3–5 highest-scoring patterns.

### Phase 3: Develop Recommendations (~15 min)

For each top pattern:

```
**Problem**: [What goes wrong and how often — include a count if data supports it]

**Evidence**:
- [Specific example 1: issue number, git commit, or HISTORY.md entry]
- [Specific example 2]

**Proposed Change**: [Exact change — name the file and section to modify]

**Change Type**: Protocol Update | Agent Behavior | Automation | New Script

**Expected Impact**: [Quantified: e.g., "Reduce needs-clarification blocks by ~30%"]

**Affected Components**:
- `plugins/autocoder/commands/fix.md` — [which section]
```

### Phase 4: Write IMPROVEMENTS.md (~5 min)

Write `IMPROVEMENTS.md` to the project root:

```markdown
# Autocoder Process Improvement Recommendations

**Date**: YYYY-MM-DD
**Status**: Proposed
**Retrospective Period**: [start date] – [end date or "present"]
**Issue Source**: [file|github]

---

## Context

Following [N] fixes, [N] PRs, [N] blocked issues, and [N] regression test runs,
the autocoder agent analyzed its history to identify process improvements.

**Analysis Sources**:
- History log: [N] entries reviewed
- Git log: [N] commits from [period]
- Issue tracker: [N] open issues ([N] blocked), [N] proposals pending

**Key Metrics**:
- Autonomous fix rate: [N / (N+N+N)] = [X]%
- Block rate: needs-design=[N], too-complex=[N], needs-clarification=[N], blocked-external=[N]
- Issues requiring multiple attempts: [N]

---

## Recommendations

### Recommendation 1: [Title]

[Body per Phase 3 template]

---

[Repeat for each recommendation, separated by `---`]

---

## Summary

| # | Recommendation | Impact | Effort | Priority |
|---|---|---|---|---|
| 1 | [title] | High | Low | P0 |
| 2 | [title] | Medium | Low | P1 |
| 3 | [title] | Medium | Medium | P1 |

---

## Next Steps

1. Review each recommendation above
2. Run `/retro-apply` to apply the approved recommendations to the protocols
3. Run `/retro` again after 20+ more issues to measure improvement

---
*Generated by `/retro` — autocoder retrospective analysis*
```

After writing the file, print:

```
✅ IMPROVEMENTS.md written to project root.

Review the recommendations, then run /retro-apply to apply the approved ones.
Run /retro again in a few weeks to measure improvement.
```
