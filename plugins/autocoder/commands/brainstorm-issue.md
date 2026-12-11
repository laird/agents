# Brainstorm Issue

Use AI-powered brainstorming to explore design options, clarify requirements, and develop implementation approaches for a GitHub issue.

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

<!-- BEGIN optional-skills-mapping brainstorm-issue v3 — keep in sync between Claude/Antigravity mirrors of this command -->

| Step | Skill mapping |
|---|---|
| Ground the design in the existing code | `pstack:how` (when the issue touches an existing subsystem) |
| Product / feature definition (Step 2a: a feature or `needs-design` issue, a person answering, nlyu-pm present) | offered first, in place of the next row: `nlyu-pm:scout` (skippable when the problem and evidence are already clear) → `nlyu-pm:prototype` (optional, mainly for user-facing flows) → `nlyu-pm:prd`; each stage runs only on the person's explicit yes, and the person makes every decision |
| Design exploration / requirements dialogue (when Step 2a does not run or the person declines it) | `thorough-brainstorming` (preferred) or `superpowers:brainstorming` |
| Self-review of written spec → apply review findings | `critical-design-review` → `update-design-doc` |
| Final prose pass on the written spec | `pstack:unslop` |
| Approved PRD → implementation issues (Step 5) | inline protocol only; no skill. Engineering design and planning (`ce-plan`, `thorough-writing-plans`, `superpowers:writing-plans`) happen later, per implementation issue, in `/fix` |

The prelude's **nlyu-pm precedence** paragraph defines when nlyu-pm counts as present, how its stages are run, and why it never runs unattended.

<!-- END optional-skills-mapping brainstorm-issue v3 -->

## Usage

```bash
# Brainstorm a specific issue
/brainstorm-issue 123

# Brainstorm the next issue needing design
/brainstorm-issue
```

## What This Does

1. Fetches the specified GitHub issue (or first `needs-design` issue)
2. For a feature or product issue, with a person present and the optional `nlyu-pm` plugin installed, offers its product-definition path (scout, prototype, PRD) in place of brainstorming, asking at each stage
3. Otherwise checks for available brainstorming/design skills and uses them if present
4. Explores design alternatives, trade-offs, and implementation approaches
5. Posts brainstorming results as a comment on the issue
6. Optionally removes the `needs-design` label if design is complete
7. With an approved PRD, turns its requirements into implementation issues linked to the PRD and the parent issue

## Instructions

### Step 1: Fetch the Issue

```bash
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

ISSUE_NUM="${1:-}"

if [ -z "$ISSUE_NUM" ]; then
  echo "🔍 No issue number provided, finding first needs-design issue..."

  # Get first needs-design issue
  ISSUE_NUM=$(issue_list --state blocked --label "needs-design" | jq -r '.[0].number // empty' 2>/dev/null)

  if [ -z "$ISSUE_NUM" ] || [ "$ISSUE_NUM" = "null" ]; then
    echo "✅ No issues need design work!"
    echo ""
    echo "Use '/list-needs-design' to see all issues needing design."
    echo "Use '/update-issue <number> --add-label needs-design' to flag an issue."
    exit 0
  fi
  # Name the next step from the one shared rule (nlyu-pm stage or brainstorming).
  bash "${SCRIPT_DIR}/needs-design-next-step.sh" "$ISSUE_NUM" 2>/dev/null || true
fi

echo "🧠 Brainstorming issue #$ISSUE_NUM..."
echo ""

# Fetch issue details
issue_get "$ISSUE_NUM" > /tmp/brainstorm-issue.json

if [ $? -ne 0 ]; then
  echo "❌ Error: Could not fetch issue #$ISSUE_NUM"
  exit 1
fi

ISSUE_TITLE=$(cat /tmp/brainstorm-issue.json | jq -r '.title')
ISSUE_BODY=$(cat /tmp/brainstorm-issue.json | jq -r '.body // ""')
ISSUE_COMMENTS=$(cat /tmp/brainstorm-issue.json | jq -r '.comments // []')

echo "═══════════════════════════════════════════════════════════════"
echo "Issue #$ISSUE_NUM: $ISSUE_TITLE"
echo "═══════════════════════════════════════════════════════════════"
echo ""
echo "$ISSUE_BODY" | head -30
echo ""
echo "═══════════════════════════════════════════════════════════════"
echo ""
```

### Step 2a: Product definition with nlyu-pm (offered first when installed)

Offer this step only when all three hold. Otherwise go straight to Step 2 and say nothing about it.

- The issue defines a feature or another change to what users get (a feature issue, or one labelled `needs-design` for that reason), not a bug, refactor, performance or security fix.
- A person is answering in this session. Never in an unattended run: a `/fix` or `/fix-loop` worker, a dispatched agent, or any run with nobody answering leaves the issue `needs-design` for an interactive session.
- nlyu-pm is present, as the prelude's **nlyu-pm precedence** paragraph defines it, or the repository already holds a PRD it wrote.

Initiate and guide the discussion as `autocoder:references/pm-path-guide.md` describes: offer each stage ("Shall I run scout now?"), run it only on the person's explicit yes by invoking the skill (`Skill` tool with `nlyu-pm:<stage>`; Codex `$<stage>`), following its own check-ins and every decision it leaves to the person, then summarise what it wrote and ask for the decisions it raised. If this nlyu-pm version's skills are not invocable, say once that the person types `/nlyu-pm:<stage>` and carry on that way. Every answer is the person's.

1. **Offer the PM path.** Offer it in place of brainstorming: evidence, an optional prototype, then a reviewed PRD that autocoder turns into implementation issues. If the person declines, go to Step 2. First look for an approved PRD for this issue: `outputs/03-prd.md`, or `pm-outputs/03-prd.md` when `outputs/` already held other files, or a path the person gives when they ran nlyu-pm in a separate folder. Approved means its `Status` row begins `ready-for-engineering-review` (it has passed nlyu-pm's `prd-reviewer`); a `draft` is not. Ask whether it is the PRD for this issue; if it is, record it as in 5 and continue below this list.
2. **Run scout?** Start from the stage that fits the issue's state, worded by the shared rule `needs-design-next-step.sh <number> --stage <stage>`: scout when the problem, the users, or the evidence for it is unclear; prototype when the problem is chosen but the user flow is unsettled; prd when it is ready to specify. Say scout can be skipped when the issue already states the problem and its evidence. On a yes, run scout as above. It writes `outputs/01-discovery.md` and the evidence under `.pm/`.
3. **Build a prototype?** Optional; recommend it mainly for a user-facing flow. On a yes, run prototype as above; it builds on the chosen opportunity and writes `outputs/02-prototype.md` and `outputs/prototype/index.html`.
4. **Write the PRD?** On a yes, run the PRD stage as above. It reads whichever earlier outputs exist and takes a short intake for any it lacks, then writes `outputs/03-prd.md` and its review, `outputs/03-prd-review.md`. If the person stops here, keep `needs-design` and say that `/brainstorm-issue <number>` resumes from the files already written.
5. **Record each artifact as it lands.** After each stage, comment on the issue with the paths it wrote (`outputs/…`, `.pm/…`) and its status line; keep `needs-design` until Step 5 files the work. Do not commit `outputs/`, `pm-outputs/` or `.pm/` as part of this command: nlyu-pm writes there and may have listed them in `.gitignore`.

With an approved PRD, skip Step 2: the PRD is the design record for this command. Post the Step 3 comment as a summary of the PRD (problem, goals, non-goals, REQ / AC counts, open engineering questions), then go to Step 5. A PRD that is still `draft` holds an open product question: keep `needs-design`, add `needs-feedback`, and stop.

### Step 2: Invoke Brainstorming

After fetching the issue, perform brainstorming. **Check for available skills first** - if a brainstorming or design-related skill is available (e.g., a brainstorming skill from any installed plugin), use it. Otherwise, perform manual brainstorming.

**Skill Discovery**: Check your available skills for any that mention:
- "brainstorm" or "brainstorming"
- "design" or "designing"
- "ideation" or "exploration"
- "creative" or "creativity"

If a relevant skill is found, invoke it with this context:

```
Context for brainstorming:
- Issue Number: #$ISSUE_NUM
- Issue Title: $ISSUE_TITLE
- Issue Description: $ISSUE_BODY
- Goal: Explore design options and implementation approaches
```

### Manual Brainstorming (if no skill available)

If no brainstorming skill is available, perform the following analysis:

1. **Explore User Intent**
   - What problem is this solving?
   - Who benefits from this?
   - What are the success criteria?

2. **Generate Design Alternatives**
   - At least 2-3 different approaches
   - Pros and cons of each
   - Complexity and effort estimates

3. **Identify Open Questions**
   - What assumptions are being made?
   - What decisions need human input?
   - What dependencies exist?

4. **Recommend an Approach**
   - Which option best balances trade-offs?
   - What's the implementation path?
   - What are the risks?

### Step 3: Post Results to GitHub

After brainstorming completes, post results as a comment:

```bash
# Post brainstorming results to the issue
issue_comment "$ISSUE_NUM" --body "$(cat <<'BRAINSTORM_BODY'
## 🧠 Brainstorming Results

### Problem Understanding

[Summary of the problem and user intent]

[With an approved PRD from Step 2a: **PRD**: <path> rev <n>, <n> REQ / <n> AC]

### Design Alternatives

#### Option A: [Name]
**Approach**: [Description]
**Pros**: [Benefits]
**Cons**: [Drawbacks]
**Effort**: [Low/Medium/High]

#### Option B: [Name]
**Approach**: [Description]
**Pros**: [Benefits]
**Cons**: [Drawbacks]
**Effort**: [Low/Medium/High]

#### Option C: [Name] (if applicable)
**Approach**: [Description]
**Pros**: [Benefits]
**Cons**: [Drawbacks]
**Effort**: [Low/Medium/High]

### Open Questions

- [ ] [Question 1 requiring human input]
- [ ] [Question 2 requiring human input]

### Recommended Approach

**Recommendation**: Option [X]

**Rationale**: [Why this option is recommended]

### Next Steps

1. [First step]
2. [Second step]
3. [Third step]

---

🤖 Brainstormed by `/brainstorm-issue`

**Actions**:
- To approve this design: `/update-issue ISSUE_NUM --remove-label "needs-design"`
- To request changes: Comment on this issue with feedback
- To brainstorm again: `/brainstorm-issue ISSUE_NUM`
BRAINSTORM_BODY
)"

echo "✅ Brainstorming results posted to issue #$ISSUE_NUM"
```

### Step 4: Update Labels (Optional)

If the design is complete and no open questions remain:

```bash
# Ask if design should be marked complete
echo ""
echo "📋 Design complete? Options:"
echo "  1. Remove 'needs-design' label (design is complete)"
echo "  2. Add 'needs-feedback' label (awaiting human input)"
echo "  3. Leave as-is (more brainstorming needed)"
```

### Step 5: Implementation Issues from an Approved PRD

Only when Step 2a produced an approved PRD. Each issue follows the sub-task rules in `autocoder:references/fix-decomposition.md`: it fits one agent session, touches files no concurrent sibling touches (overlap is chained with a `Depends on: #<n>` line), and is testable on its own.

1. **Split the requirements.** One issue per `REQ-###`, or per small group of REQs that change the same files. Every `AC-###` goes to the issue holding the REQ it verifies. A REQ the person defers gets no issue; name it in the parent comment instead.
2. **Write each body** in that file's sub-task template, starting `## Sub-task of #<number>` so the existing parent-closing check finds it. Add the PRD's path, revision and REQ ids, then copy each REQ's text and each AC's Given / When / Then verbatim. The PRD may be untracked or ignored, so a worker in another worktree cannot read it; the issue must stand alone. Take `Files Affected` and `Touches:` from the PRD's Appendix A touchpoints, checked against the code, and list any nonblocking, engineering-owned `OPEN-###` that bears on the issue.
3. **Show the proposed issues to the person** (title, REQs, ACs, Touches, dependencies) and create only the ones they approve, with `issue_create` as `/record-issue` does, labelled `enhancement`, `subtask` and the parent's priority unless the person sets another.
4. **Update the parent** as that file does: a **Parent design note** comment with the decisions every issue shares (the PRD's scope boundary, non-goals, persona and `CON-###` constraints), the **Issue Decomposed into Sub-Tasks** checklist comment, the `decomposed` label, and remove `needs-design`.

## Brainstorming Focus Areas

Depending on the issue type, the brainstorming will focus on different aspects:

| Issue Type | Focus Areas |
|------------|-------------|
| **Bug Fix** | Root cause analysis, fix strategies, regression prevention |
| **New Feature** | User stories, architecture options, API design; with nlyu-pm, its scout → prototype → PRD path in place of brainstorming (Step 2a) |
| **Refactoring** | Current pain points, target state, migration path |
| **Performance** | Bottleneck analysis, optimization strategies, trade-offs |
| **Security** | Threat model, mitigation options, implementation approach |

## Integration with Other Commands

```
┌─────────────────┐
│  Issue Created  │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│/list-needs-design
│  (find issues)  │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│/brainstorm-issue│◄───┐
│  (explore design)    │
└────────┬────────┘    │
         │             │
    ┌────┴────┐        │
    │         │        │
    ▼         ▼        │
┌───────┐ ┌───────┐    │
│Design │ │Needs  │────┘
│Complete│ │More Work│
└───┬───┘ └───────┘
    │
    ▼
┌─────────────────┐
│  Ready for      │
│  /fix    │
└─────────────────┘
```

## See Also

- `/list-needs-design` - List all issues needing design work
- `/list-needs-feedback` - List issues needing feedback
- `/fix` - Autonomous issue resolution
- `/approve-proposal` - Approve a proposal for implementation
