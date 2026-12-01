# Retro Command

**Description**: Review a modernization's history and produce 3-5 specific, evidence-backed process improvements in IMPROVEMENTS.md, using autocoder's retrospective data scoped to the `modernize` label

---

# Modernization Retrospective

**Purpose**: Learn from a finished or in-flight modernization and turn what went wrong into protocol changes
**Output**: `IMPROVEMENTS.md`, in the same shape autocoder's `/retro` writes, titled so `/retro-apply` routes it to modernize's protocols
**Team**: the six specialist agents (Migration Coordinator, Security, Architect, Coder, Tester, Documentation) contribute observations in Phase 3

## One self-improvement loop (#494, #483)

Modernize works its phases as tracked issues through autocoder's swarm, so the evidence of
what happened already lives where autocoder's `/retro` reads it: the history log, the issue
and merge event logs, sentinel reverts and blocked-issue counts. This command does not
re-analyse HISTORY.md or git itself. It runs autocoder's retro data collection scoped to the
`modernize` label (`/retro --label modernize`, #492), then adds the two kinds of evidence
only a modernization has:

- **ADR outcomes**: the architectural decisions recorded during the migration, and which held.
- **Phase gate results**: each phase issue filed by `modernize-file-plan.sh` (#491), its
  state, its acceptance-criteria gates, and anything that blocked it.

It writes `IMPROVEMENTS.md` with the title `# Modernize Process Improvement Recommendations`.
The shared `/retro-apply` sends any title that does not start with `# Autocoder` to
modernize's protocols (`plugins/modernize/commands/`, `plugins/modernize/agents/`).

**User corrections are the strongest signal.** Every place a person stopped, corrected or
reverted an agent should be considered for a recommendation.

---

## Phase 1: Autocoder's retro data, scoped to `modernize` (~15 min)

Autocoder provides the shared data collection. Locate its scripts and its `/retro` command,
check that the command supports `--label`, and run its data-collection steps (its Phase 1)
with `--label modernize`. Only Phase 1 runs: this command does its own analysis and writes
its own IMPROVEMENTS.md.

```bash
# Resolve autocoder's SCRIPT_DIR — see autocoder's scripts/README.md#script-dir
SCRIPT_DIR=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/retro-scope.sh" ]; then echo "$d"; exit 0; fi
  done
  # Fallback: the installed autocoder plugin. Rank by the <ver> directory alone (#201).
  find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/retro-scope.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)

# Autocoder's /retro command: next to its scripts in a plugin, or, when the scripts are this
# repo's own, the repo's copies (never a different version from the scripts in use).
AUTOCODER_RETRO=""
RETRO_CANDIDATES=("${SCRIPT_DIR:+$SCRIPT_DIR/../commands/retro.md}")
case "$SCRIPT_DIR" in
  "$(pwd)"/*) RETRO_CANDIDATES+=("$(pwd)/plugins/autocoder/commands/retro.md" "$(pwd)/.agent/workflows/retro.md") ;;
esac
for f in "${RETRO_CANDIDATES[@]}"; do
  # Only a /retro that knows --label (#492) can scope its data.
  if [ -n "$f" ] && [ -f "$f" ] && grep -q 'RETRO_LABEL' "$f"; then AUTOCODER_RETRO="$f"; break; fi
done

if [ -z "$SCRIPT_DIR" ] || [ -z "$AUTOCODER_RETRO" ]; then
  echo "⚠️  Autocoder's /retro with --label support was not found."
  echo "   Install or update the autocoder plugin (/plugin install autocoder) for the history,"
  echo "   revert, blocked-issue and event data. Continuing with the modernize-only evidence."
else
  echo "📊 Autocoder retro data for label 'modernize' (from $AUTOCODER_RETRO)"
  # This checkout's issue backend (file, github, jira, ado), as autocoder resolves it.
  RETRO_SOURCE=$(bash -c 'source "$1/issue-fns.sh" >/dev/null 2>&1; printf %s "${ISSUE_SOURCE:-}"' _ "$SCRIPT_DIR")
  RETRO_STEPS=$(mktemp "${TMPDIR:-/tmp}/modernize-retro.XXXXXX")
  RETRO_OUT=$(mktemp "${TMPDIR:-/tmp}/modernize-retro-out.XXXXXX")
  # Its Phase 1 bash blocks, in order: everything between "## Instructions" and "### Phase 2".
  # Step 1.1 has one history block per backend, picked by the prose line before it: keep
  # the GitHub one only on the GitHub backend and the file one everywhere else.
  awk -v gh="$([ "$RETRO_SOURCE" = github ] && echo 1 || echo 0)" '
    /^## Instructions/{f=1} /^### Phase 2/{f=0}
    f && /^For GitHub backend/ {want = gh} f && /^For file backend/ {want = !gh}
    f && /^\*\*1\.2 /{want = 1}
    f && /^```bash/ {g = 1; if (want == "") want = 1; next}
    g && /^```/ {g = 0; next}
    f && g && want' "$AUTOCODER_RETRO" > "$RETRO_STEPS"
  if [ -s "$RETRO_STEPS" ]; then
    bash "$RETRO_STEPS" --label modernize > "$RETRO_OUT" 2>&1; RETRO_RC=$?
    cat "$RETRO_OUT"
  else
    RETRO_RC=1
  fi
  # A renamed heading in autocoder's retro would extract nothing or the wrong blocks: check
  # that its banner and its scope line both came out, so a silent gap is reported.
  if [ "$RETRO_RC" -ne 0 ] || ! grep -q "Autocoder Retrospective Analysis" "$RETRO_OUT" \
     || ! grep -q "Scoped to label 'modernize'" "$RETRO_OUT"; then
    echo "⚠️  Autocoder's scoped data collection did not run cleanly from $AUTOCODER_RETRO;"
    echo "   the analysis below lacks it. Update the autocoder plugin, or run its /retro --label modernize by hand."
  fi
  rm -f "$RETRO_STEPS" "$RETRO_OUT"
fi
```

Read its output as the primary evidence: the history entries of modernize issues, the
revert rate of their landings, human corrections, issues that took several attempts,
blocked modernize issues by blocking label, and their issue and merge events (gate
failures, conflicts, escalations).

## Phase 2: Modernize-only evidence (~15 min)

### 2.1 ADR outcomes

```bash
echo ""
echo "📐 Architectural decisions"
echo "=========================="
ADR_FILES=$(find . \( -name .git -o -name node_modules -o -name vendor -o -name .issues \) -prune \
  -o \( -ipath '*/adr/*.md' -o -ipath '*/adrs/*.md' -o -iname 'ADR-*.md' \) -print 2>/dev/null | sort)
if [ -z "$ADR_FILES" ]; then
  echo "(no ADRs found)"
else
  while IFS= read -r adr; do
    # "Status: X" / "**Status**: X" on one line, or a "## Status" heading (Nygard, MADR)
    # with the value on the next non-blank line.
    status=$(awk '
      tolower($0) ~ /^[*[:space:]]*status[*[:space:]]*:/ {
        sub(/^[^:]*:[*[:space:]]*/, ""); print; exit }
      tolower($0) ~ /^#+[[:space:]]*status[[:space:]]*$/ { h = 1; next }
      h && NF { print; exit }' "$adr")
    title=$(grep -m1 '^# ' "$adr" | sed 's/^# //')
    printf '%s\t%s\t%s\n' "${status:-unknown}" "$adr" "$title"
  done <<< "$ADR_FILES"
fi
```

An ADR that was **superseded or reversed** during the migration is evidence that the
decision was made too early or on too little information. Look for its reason.

### 2.2 Phase gate results

Each phase is an issue carrying `<!-- modernize-phase key=<slug>:phase-<N> -->` and its
exit criteria as `## Acceptance Criteria` checkboxes. List them with their state, how many
gates are ticked, and any blocking label.

```bash
echo ""
echo "🚦 Phase gate results"
echo "====================="
if [ -n "$SCRIPT_DIR" ]; then
  # shellcheck source=/dev/null
  source "${SCRIPT_DIR}/issue-fns.sh"
  # Capture first: a failed listing must say so, not print an empty section.
  if PHASES_JSON=$(issue_list --state all --label modernize --limit 1000 2>/dev/null) \
     && printf '%s' "$PHASES_JSON" | jq -e 'type == "array"' >/dev/null 2>&1; then
  printf '%s' "$PHASES_JSON" | jq -r '
    [ .[] | select((.body // "") | test("<!-- modernize-phase key=[^ ]*:phase-[0-9]+ -->")) ]
    | sort_by((.body | capture("<!-- modernize-phase key=[^ ]*:phase-(?<n>[0-9]+) -->").n | tonumber))
    | .[]
    | ((.body // "") | [scan("(?m)^- \\[[xX]\\] ")] | length) as $done
    | ((.body // "") | [scan("(?m)^- \\[[ xX]\\] ")] | length) as $all
    | [(.labels // [])[] | if type == "object" then .name else . end
       | select(. == "needs-design" or . == "needs-clarification" or . == "needs-approval"
                or . == "too-complex" or . == "future" or . == "awaiting-integration")] as $blocked
    | "#\(.number)\t\(.state)\tgates \($done)/\($all)\t\(.title)"
      + (if ($blocked | length) > 0 then "\tblocked: \($blocked | join(","))" else "" end)'
  else
    echo "(could not list the modernize phase issues)"
  fi
else
  echo "(needs autocoder's issue layer; see Phase 1)"
fi
```

A closed phase with unticked gates shipped without meeting its exit criteria. A phase that
sat blocked, or whose merge events show repeated gate failures, points at the plan or the
protocol for that phase.

## Phase 3: Identify patterns (~10 min)

Ask each specialist agent that led a phase (the `Agent:` line of its issue) for what went
well and what did not, citing issue numbers. Then cluster every signal from Phases 1-3 and
score each cluster by frequency x impact (both 1-10):

- **Agent behavior**: wrong tool, skipped reading, misunderstood requirement, wasted effort, user corrections
- **Protocol gaps**: a phase's exit criteria missed a failure class, a gate came too late, a dependency edge was missing
- **Plan quality**: phases that were split mid-flight, ADRs reversed, estimates far off
- **Automation**: manual steps repeated across phases that a script or check could do

Pick the 3-5 highest-scoring clusters. Each must have at least two pieces of evidence.

## Phase 4: Write IMPROVEMENTS.md (~10 min)

Write `IMPROVEMENTS.md` to the project root in the shared shape. **The first line must be
`# Modernize Process Improvement Recommendations`**: `/retro-apply` routes a title that
starts with `# Autocoder` to autocoder's protocols and every other title to modernize's.

```markdown
# Modernize Process Improvement Recommendations

**Date**: YYYY-MM-DD
**Status**: Proposed
**Retrospective Period**: [start date] – [end date or "present"]
**Scope**: issues labelled `modernize`

---

## Context

Following [N] phases ([N] closed, [N] blocked), [N] landings and [N] reverts,
the modernization was reviewed to identify process improvements.

**Analysis Sources**:
- Autocoder retro data scoped to `modernize`: [N] history entries, [N] events
- ADRs: [N] reviewed ([N] superseded or reversed)
- Phase issues: [N], gates ticked [N]/[N]

---

## Recommendations

### Recommendation 1: [Title]

**Problem**: [What went wrong, with frequency]

**Evidence**:
- [Issue number, ADR, commit or history entry]
- [Second piece of evidence]

**Proposed Change**: [Exact change — name the file and section to modify]

**Change Type**: Protocol Update | Agent Behavior | Automation | New Script

**Expected Impact**: [Quantified where possible]

**Affected Components**:
- `plugins/modernize/commands/modernize.md` — [which section]
- `plugins/modernize/agents/<role>.md` — [which section]

---

[Repeat for each recommendation, separated by `---`]

---

## Summary

| # | Recommendation | Impact | Effort | Priority |
|---|---|---|---|---|
| 1 | [title] | High | Low | P0 |

---

## Next Steps

1. Review each recommendation above
2. Run `/retro-apply` to apply the approved recommendations to modernize's protocols
3. Run `/retro` again after the next modernization to measure the change

---
*Generated by modernize `/retro` — autocoder retro data scoped to `modernize`, plus ADRs and phase gates*
```

A recommendation whose fix belongs in autocoder (the merge gate, the claim scripts, `/fix`)
does not go here: file it as an autocoder issue instead, so it is built and reviewed on its
own branch.

After writing the file, print:

```
✅ IMPROVEMENTS.md written (modernize recommendations).
Next: review it, then run /retro-apply.
```

---

## Example recommendations

These held across past modernizations; use them as patterns, not as answers.

- **Front-load dependency analysis.** Phase 3 framework upgrades repeatedly hit transitive
  conflicts found only at build time. Change: make a full dependency-graph check an exit
  criterion of the assessment phase. Affected: `commands/assess.md`, `commands/plan.md`.
- **Security scanning as a gate, not a phase.** Vulnerabilities fixed in Phase 1 came back
  through later dependency bumps. Change: every phase's exit criteria include a clean scan.
  Affected: `commands/plan.md` (the phase template), `agents/security.md`.
- **Read before write.** User corrections clustered on edits made to files the agent had not
  read. Change: the coder agent reads the target and its callers before editing.
  Affected: `agents/coder.md`.

## Success criteria

- Every recommendation cites at least two pieces of evidence from Phases 1-2
- Each names the exact files and sections to change
- `IMPROVEMENTS.md` starts with `# Modernize Process Improvement Recommendations`
- Nothing in it targets autocoder's merge or claim machinery (those are filed as issues)
