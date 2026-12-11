# Modernize Command

**Description**: Orchestrate a team of specialist agents to upgrade a project to be modern, secure, well-tested, and performant

---

# Project Modernization & Security Protocol

**Version**: 2.0
**Purpose**: Coordinate multiple specialist agents to systematically upgrade any software project
**Team**: Migration Coordinator, Security Agent, Architect Agent, Coder Agent, Tester Agent, Documentation Agent
**Inputs**: Optional `ASSESSMENT.md` and `PLAN.md` from `/modernize-assess` and `/modernize-plan`

---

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

<!-- BEGIN optional-skills-mapping modernize v3 — keep in sync between Claude/Antigravity mirrors of this command -->

| Step | Skill mapping |
|---|---|
| Execute PLAN.md phase-by-phase with checkpoints | `superpowers:executing-plans` (primary) |
| Dispatch coder/tester/etc. agents | `superpowers:subagent-driven-development` + `superpowers:dispatching-parallel-agents` (when 2+ independent worker tasks) |
| Isolate per-stage work | `superpowers:using-git-worktrees` (independent facet) |
| Verify before declaring a phase complete | `superpowers:verification-before-completion` (independent facet) |
| Check what a phase's API replacements could break beyond the diff | `pstack:blast-radius` (when the phase changes public APIs or shared contracts; no `arena`, proof scripts outside the working tree) |
| Per-phase wrap-up | `completion-review` |
| Hand off project state | `create-handoff` (invoke at one of: end of each completed phase as part of phase wrap-up; ~30 tool calls without a phase boundary — heuristic, adjust based on observed context pressure in early runs; or explicit user signal) |

**Worker dispatch.** When dispatching coder/tester/etc. agents, prepend the `optional-skills-manifest v3` block (held in `plugins/shared/optional-skills-prelude.md` / `.agent/shared/optional-skills-prelude.md`) as the **first paragraph** of each worker's prompt. Generate the bullet list as the intersection of your available skills × the per-worker mapping for the agent role being dispatched (per-worker mappings appear in the agent files when agent-level integration is taken up; for now, include `superpowers:test-driven-development`, `superpowers:systematic-debugging`, `superpowers:verification-before-completion`, `superpowers:using-git-worktrees`, `superpowers:finishing-a-development-branch`, plus the Compound Engineering skills `compound-engineering:ce-brainstorm`, `compound-engineering:ce-plan`, `compound-engineering:ce-work`, `compound-engineering:ce-debug`, `compound-engineering:ce-code-review`, `compound-engineering:ce-doc-review`, `compound-engineering:ce-resolve-pr-feedback` (or the bare `ce-*` form on platforms that list them that way) — preferred over the superpowers/toolkit skills covering the same roles — and the pstack skills `pstack:interrogate`, `pstack:tdd`, `pstack:how`, `pstack:deslop`, `pstack:blast-radius` (bare form only alongside bare `poteto-mode`) — `pstack:interrogate` preferred over Compound Engineering and superpowers for code review — as the candidate set for code-producing workers).

<!-- END optional-skills-mapping modernize v3 -->

## Prerequisites Check

**Before starting, this command checks for**:

```bash
# Check for assessment
if [ -f "ASSESSMENT.md" ]; then
    echo "✅ Found ASSESSMENT.md - will use assessment findings"
    USE_ASSESSMENT=true
else
    echo "⚠️  No ASSESSMENT.md - recommend running /modernize-assess first"
    echo "   Continue with basic assessment? (y/n)"
    USE_ASSESSMENT=false
fi

# Check for plan. /modernize-plan writes PLAN.md; Antigravity's /plan writes
# docs/modernization-plan.md. Use whichever exists.
PLAN_FILE=""
for p in PLAN.md docs/modernization-plan.md; do
    if [ -f "$p" ]; then PLAN_FILE="$p"; break; fi
done
if [ -n "$PLAN_FILE" ]; then
    echo "✅ Found $PLAN_FILE - will follow existing plan"
    USE_PLAN=true
else
    echo "⚠️  No PLAN.md - recommend running /modernize-plan first"
    USE_PLAN=false
fi

# Locate autocoder's scripts. Found: a tracked run (see "Tracked Run" below).
# Not found: the single-session fallback.
AUTOCODER_SCRIPTS=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; exit 0; fi
  done
  # The installed plugin. Only <ver>/scripts is a complete tree; rank by the <ver>
  # directory alone, so the marketplace name does not decide.
  find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ -n "$AUTOCODER_SCRIPTS" ] && [ -f "$AUTOCODER_SCRIPTS/issue-fns.sh" ]; then
    MODE=tracked
    echo "✅ Autocoder found ($AUTOCODER_SCRIPTS): the plan's phases will be filed as tracked issues"
else
    MODE=single-session
    echo "ℹ️  Autocoder not found: running the single-session protocol in this session"
    echo "   For a tracked, parallel run: install autocoder (/plugin install autocoder),"
    echo "   set an issue source (/set-issue-source), then run /modernize again"
fi
```

**Recommendation Workflow**:

**With autocoder installed (recommended)**:
1. **Best**: `/modernize-assess` → `/modernize-plan` → `/modernize` in the manager session, with a fix-loop swarm running
2. **Good**: `/modernize-plan` → `/modernize`

**Without autocoder**:
1. **Best**: `/modernize-assess` → `/modernize-plan` → `/modernize`
2. **Good**: `/modernize-plan` → `/modernize`
3. **Acceptable**: `/modernize` (creates minimal assessment/plan inline)

---

## Tracked Run (when autocoder is installed)

With autocoder present (`MODE=tracked`), `/modernize` does not run the phases itself. It files each phase of the plan as a tracked issue, then stops. The fix-loop swarm does the work: workers claim the phase issues in dependency order through `/fix`, and every phase lands through the same pre-landing review, merge gate and spot-check as any other issue. Modernize runs no dispatcher and no polling loop of its own.

**Step 1: Make sure there is a plan.** With no `PLAN_FILE`, run `/modernize-plan` first and stop here. The filer reads the plan's `## Phase Breakdown` block: one `### Phase <N>: <Name>` heading per phase, optional `Depends on: Phase <M>` and `Lead: <role>` lines, and a `#### Exit criteria` list.

**Step 2: Preview, then file the phases.**

```bash
# What would be filed. Reads the plan only; touches no tracker.
"$AUTOCODER_SCRIPTS/modernize-file-plan.sh" --plan "$PLAN_FILE" --dry-run

# File them. One line per phase: phase-<N><TAB><issue#><TAB>created|existing
FILED=$("$AUTOCODER_SCRIPTS/modernize-file-plan.sh" --plan "$PLAN_FILE") || {
    printf '%s\n' "$FILED"
    echo "❌ Filing stopped (a plan that does not parse, or a tracker error)."
    echo "   The issues already filed stand; fix the cause and run /modernize again."
    exit 1
}
printf '%s\n' "$FILED"
```

A re-run files nothing twice: each phase issue carries a key, and a phase that already has an issue, open or closed, is reported as `existing`. Editing the plan afterwards does not change issues already filed.

**What each phase issue carries**:
- `Depends on: #<n>` lines naming the issues of the phases it follows. A phase is not claimable until those are closed.
- `Agent: <role>` (the plan's `Lead:`, default `migration-coordinator`). The `/fix` worker dispatches `modernize:<role>` for the phase when that agent is installed.
- `## Acceptance Criteria`: the phase's exit criteria from the plan.
- Labels: `modernize`; `P1` for Phases 0-1 and `P2` for the rest; `security` on Phase 1 and `dependencies` on Phase 3, so the claim order takes security and dependency work ahead of feature work.

**Quality gates are acceptance criteria.** Write each phase's blocking gates (see [Quality Gates](#quality-gates-blocking-criteria)) into its `#### Exit criteria` list in the plan. The filer copies them into the issue, the worker must meet them before it lands the phase, and the merge gate runs the full test suite on the integrated tree before anything lands. A red tree is bounced back to the phase's worker.

**Step 3: Log the hand-off and stop.**

```bash
"$AUTOCODER_SCRIPTS/append-to-history.sh" --backend auto \
    "Modernize: phases of $PLAN_FILE filed as tracked issues" \
    "Filed one issue per phase with modernize-file-plan.sh, chained by Depends on" \
    "Phases run through the fix-loop swarm's review, merge gate and spot-check" \
    "$(printf '%s\n' "$FILED" | tr '\t' ' ' | paste -sd ';' -)"
```

Then tell the user what happens next, and end the command:
- Workers running the fix loop (`/fix-loop`, or `/loop` over `/gate` or `/dispatch`) claim the phase issues as their dependencies close.
- `/monitor-workers` watches the swarm and reclaims stalled claims. `dispatch-issue.sh <issue> --worktree <name>` hands a phase to a chosen worker.
- When every phase issue is closed, offer `/retro`.

**Do not run the phases in this session.** The protocol below is the single-session fallback.

---

## Single-Session Fallback (autocoder not installed)

Used only when `MODE=single-session`: no complete autocoder scripts tree (`issue-fns.sh` with the rest of autocoder's scripts, found the same way every autocoder command finds it) could be located. The Migration Coordinator runs Phases 0-7 below in this session with the specialist agents. When a phase's quality gate fails on tests, the fix-and-retest cycle applies:

1. Tester Agent documents failures and categorizes by priority
2. Coder Agent fixes issues directly
3. Tester Agent re-runs all tests
4. Repeat up to 3 iterations
5. If still failing after 3 iterations: BLOCK progression, escalate

No issues are filed.

The phases, quality gates and coordination patterns below apply in both modes. In a tracked run they are what each phase's exit criteria and worker follow; in the fallback this session follows them directly.

---

## Overview

This protocol orchestrates a **multi-agent team** to modernize and secure your project through a systematic, phased approach. The team works in coordination to ensure:
- ✅ Modern frameworks and dependencies
- ✅ Security vulnerabilities eliminated
- ✅ Comprehensive test coverage (≥95%)
- ✅ Performance optimization
- ✅ Complete documentation
- ✅ Production-ready quality

**Core Principle**: **Systematic, agent-coordinated modernization with quality gates at every stage.**

---

## Agent Team Roles

### 1. **Migration Coordinator** (Orchestrator)
- **Role**: Strategic oversight and coordination
- **Responsibilities**: Plan phases, coordinate agents, enforce quality gates, track progress
- **When active**: Throughout entire project

### 2. **Security Agent** (Blocker)
- **Role**: Vulnerability assessment and remediation
- **Responsibilities**: Scan CVEs, calculate security score, prioritize fixes
- **When active**: Phase 1 (blocks all progress until CRITICAL/HIGH resolved)

### 3. **Architect Agent** (Decision Maker)
- **Role**: Technology research and architectural decisions
- **Responsibilities**: Research alternatives, create ADRs, recommend patterns
- **When active**: Phases 1-2 (planning and design)

### 4. **Coder Agent** (Implementation)
- **Role**: Code migration and modernization
- **Responsibilities**: Update frameworks, replace obsolete APIs, fix builds
- **When active**: Phases 3-4 (can run multiple in parallel)

### 5. **Tester Agent** (Quality Gate)
- **Role**: Comprehensive testing and validation
- **Responsibilities**: Run all test phases, fix-and-retest cycles, enforce 100% pass rate
- **When active**: After every code change (blocks progression)

### 6. **Documentation Agent** (Knowledge Management)
- **Role**: Documentation creation and maintenance
- **Responsibilities**: HISTORY.md, ADRs, migration guides, changelogs
- **When active**: Continuous throughout, final comprehensive docs at end

---

## Modernization Phases

### Phase 0: Discovery & Assessment (1-2 days)

**Active Agents**: Migration Coordinator, Security Agent, Architect Agent

**Input Handling**:
```
IF ASSESSMENT.md EXISTS:
    ✅ Skip detailed assessment
    ✅ Use existing scores, risks, estimates
    ✅ Focus on validation and updates
    Duration: 0.5-1 day (validation only)
ELSE:
    ⚠️  Run full assessment (as described below)
    Duration: 1-2 days
```

**Activities**:

**⚠️ CRITICAL: Test Environment Setup MUST Be First Task**

1. **Test Environment Setup** (MANDATORY FIRST - NEW per Recommendation 1)
   - **Why First**: Cannot validate anything without working build/test environment
   - Install required SDKs (.NET, Node.js, Python, etc.)
   - Install Docker for integration testing
   - Configure environment variables
   - **Verify build succeeds**: `dotnet build` (establish baseline)
   - **Verify tests run**: `dotnet test` (establish pass rate baseline)
   - **Run vulnerability scan**: `dotnet list package --vulnerable --include-transitive`
   - Document baseline metrics: test count, pass rate, build warnings, CVE count
   - **Deliverable**: Working environment with verified baseline metrics
   - **Duration**: 1-2 hours (BLOCKING - nothing else can proceed without this)

2. **Security Baseline** (BLOCKING - Now uses verified scan from Task 1)
   - **Use vulnerability scan from Task 1** (already executed)
   - Calculate security score (0-100): `100 - (CRITICAL×10 + HIGH×5 + MEDIUM×2 + LOW×0.5)`
   - Categorize vulnerabilities (CRITICAL/HIGH/MEDIUM/LOW)
   - Document top 10 CVEs in ASSESSMENT.md
   - **BLOCK**: Must have scan results before proceeding (scores are verified, not estimated)

3. **Project Analysis**
   - **If ASSESSMENT.md exists**: ✅ Load existing inventory
   - **If no assessment**: Inventory all dependencies and frameworks
   - Identify current versions vs latest stable (using actual package resolution from Task 1 build)
   - Map project structure and architecture
   - Identify technology debt
   - **Deliverable**: Project assessment (or validate existing)

4. **Technology Assessment**
   - Research latest framework versions
   - Identify obsolete APIs and patterns
   - Document breaking changes
   - Create upgrade roadmap

5. **Test Baseline Analysis**
   - **Use test results from Task 1** (already executed)
   - Capture baseline metrics (pass rate, coverage, performance)
   - Document current test infrastructure
   - Identify test gaps

**Outputs**:
- Project assessment report (or use existing ASSESSMENT.md)
- Security vulnerability report
- Technology upgrade roadmap
- Test baseline report
- Initial HISTORY.md entry

**With Existing Assessment**:
- ✅ Validate assessment still accurate (dependencies haven't changed)
- ✅ Update if needed (typically minimal)
- ✅ Faster completion (0.5-1 day vs 1-2 days)

**Quality Gate** (UPDATED per Recommendation 1 & 3):
- ✅ Test environment ready (build succeeds, tests run)
- ✅ Baseline test metrics documented (pass rate, count, coverage)
- ✅ Vulnerability scan completed (verified CVE counts, not estimates)
- ✅ Security score calculated from scan results (≥45 required)
- ✅ All CRITICAL/HIGH vulnerabilities documented
- ✅ Docker/external dependencies ready for integration tests

---

### Phase 1: Security Remediation (2-5 days)

**Active Agents**: Security Agent (lead), Coder Agent, Tester Agent

**Activities**:
1. **Fix Critical Vulnerabilities** (P0)
   - Update packages with CRITICAL CVEs
   - Fix security misconfigurations
   - Remove deprecated/insecure code
   - Verify fixes with security scans

2. **Fix High-Priority Vulnerabilities** (P1)
   - Update packages with HIGH CVEs
   - Apply security patches
   - Implement security best practices

3. **Post-Update Security Validation** (BLOCKING - NEW per Recommendation 3)
   - **Re-run vulnerability scan**: `dotnet list package --vulnerable --include-transitive > security-after-phase1.txt`
   - **Compare before/after**: `diff security-baseline.txt security-after-phase1.txt`
   - **Verify CRITICAL/HIGH count decreased** (not just assumed)
   - **Verify no NEW vulnerabilities introduced** by updates
   - Recalculate security score from scan results (must show improvement)
   - **Run all tests** to ensure no regressions (Tier 1: Unit tests minimum)
   - Update HISTORY.md with verified security improvements

**Outputs**:
- Security fixes applied
- Updated security scan report
- Test results (must maintain 100% pass rate)
- HISTORY.md entry for security work

**Quality Gate** (UPDATED per Recommendation 3):
- ✅ Security scan re-run and results verified (not estimated)
- ✅ Security score ≥45 (calculated from verified scan results)
- ✅ Zero CRITICAL vulnerabilities (verified in scan diff)
- ✅ Zero HIGH vulnerabilities (verified in scan diff, or documented with explicit approval)
- ✅ No NEW vulnerabilities introduced by updates
- ✅ All tests passing (100% - Tier 1 Unit tests minimum)

---

### Phase 2: Architecture & Design (2-3 days)

**Active Agents**: Architect Agent (lead), Migration Coordinator

**Input Handling**:
```
IF PLAN.md EXISTS:
    ✅ Use existing architecture decisions
    ✅ Validate ADRs are current
    ✅ Follow defined strategy
    Duration: 0.5-1 day (validation only)
ELSE:
    ⚠️  Create architecture decisions (as described below)
    Duration: 2-3 days
```

**Activities**:

**⚠️ NEW: Spike-Driven ADR Process for High-Risk Decisions (per Recommendation 2)**

1. **Framework Upgrade Planning**
   - Research target framework versions
   - Evaluate migration paths
   - **For high-risk decisions**: Create spike branches (1-2 days)
     - Test Option A on single project
     - Test Option B on single project
     - Document actual compilation errors, API changes, test failures
   - Create evaluation matrix with empirical data from spikes
   - Document breaking changes
   - Create ADRs with status "proposed" first (allow 24-48hr review)
   - Mark ADRs as "accepted" after stakeholder review

2. **Dependency Strategy**
   - Identify dependency upgrade order
   - **For major version changes**: Create spike branches
     - Example: RabbitMQ.Client 5→6 vs 5→7
     - Run tests on each spike, document pass rates
     - Compare actual migration effort (file count, errors)
   - Map dependency conflicts (using spike results)
   - Plan parallel vs sequential updates
   - Create dependency upgrade matrix with verified estimates

3. **Architecture Decisions**
   - Obsolete pattern replacements
   - New feature approaches
   - Performance optimization strategies
   - Testing strategy updates
   - **All ADRs must include**:
     - Evaluation matrix with weighted criteria
     - Spike results (for high-risk decisions)
     - 24-48hr review period before "accepted" status

**Outputs**:
- ADRs for all major decisions (MADR 3.0.0 format) - or use existing from PLAN.md
- Dependency upgrade matrix
- Migration timeline
- Risk assessment
- HISTORY.md entry

**With Existing Plan**:
- ✅ ADRs already created and approved
- ✅ Migration strategy defined
- ✅ Just validate and proceed
- ✅ Faster completion (0.5-1 day vs 2-3 days)

**Quality Gate**: All major decisions documented in ADRs, migration plan approved

---

### Phase 3: Framework & Dependency Modernization (5-10 days)

**Active Agents**: Coder Agent (multiple if parallel), Tester Agent, Migration Coordinator

**Input Handling**:
```
IF PLAN.md EXISTS:
    ✅ Use defined module migration order
    ✅ Follow parallel execution strategy
    ✅ Use task breakdown from plan
    More accurate timeline
ELSE:
    ⚠️  Determine migration order on-the-fly
    More conservative timeline
```

**Activities**:
1. **Framework Upgrade**
   - Update to target framework version
   - Fix compilation errors
   - Update project files
   - Resolve API changes

2. **Dependency Updates**
   - Update dependencies in priority order
   - Resolve version conflicts
   - Update package references
   - Fix breaking changes

3. **Continuous Testing** (BLOCKING)
   - Run tests after each change
   - **Tracked run**: the phase's worker fixes failures on its own branch; the merge gate re-runs the full suite before the phase lands (see [Tracked Run](#tracked-run-when-autocoder-is-installed))
   - **Single-session fallback**: direct fix-and-retest cycles (Coder + Tester, max 3 iterations)
   - Maintain 100% pass rate
   - No progression until tests pass

**Parallel Execution Strategy**:

Tracked run:
```
/modernize (manager session)
  ↓ modernize-file-plan.sh files one issue per phase, chained by Depends on
  ├─ Worker #1 claims the next unblocked phase → /fix → review → merge gate
  ├─ Worker #2 claims another unblocked phase, or a sub-task /fix split off
  └─ /monitor-workers watches; the merge gate re-runs the suite before each landing
```

Single-session fallback:
```
Migration Coordinator
  ↓
  ├─ Coder Agent #1 (Module A) → Tester Agent validates
  ├─ Coder Agent #2 (Module B) → Tester Agent validates
  └─ Coder Agent #3 (Module C) → Tester Agent validates
```

**Outputs**:
- Updated framework versions
- Updated dependencies
- Fixed compilation errors
- Test results (100% pass rate)
- HISTORY.md entries for each module

**Quality Gate**:
- All projects build successfully
- 100% test pass rate (MANDATORY)
- No P0/P1 issues
- Code coverage ≥80%

---

### Phase 4: API Modernization & Code Quality (3-7 days)

**Active Agents**: Coder Agent, Tester Agent, Architect Agent

**Activities**:
1. **Replace Obsolete APIs**
   - Identify deprecated API usage
   - Replace with modern equivalents
   - Update code patterns
   - Verify functionality

2. **Code Quality Improvements**
   - Apply modern language features
   - Remove code smells
   - Improve error handling
   - Optimize performance hotspots

3. **Test Enhancement**
   - Add missing test coverage
   - Update test patterns
   - Add integration tests
   - Performance benchmarks

**Outputs**:
- Modernized codebase
- Improved code quality metrics
- Enhanced test suite
- Performance benchmarks
- HISTORY.md entries

**Quality Gate**:
- Zero obsolete API warnings
- Code coverage ≥85%
- 100% test pass rate
- No performance regressions (≤10%)

---

### Phase 5: Performance Optimization (2-4 days)

**Active Agents**: Coder Agent, Tester Agent, Architect Agent

**Activities**:
1. **Performance Profiling**
   - Run performance benchmarks
   - Identify bottlenecks
   - Compare against baseline
   - Document performance goals

2. **Optimization Implementation**
   - Optimize critical paths
   - Implement caching strategies
   - Improve database queries
   - Reduce memory allocations

3. **Validation**
   - Re-run benchmarks
   - Verify improvements
   - Ensure no regressions
   - Document performance gains

**Outputs**:
- Performance optimization report
- Benchmark comparisons
- Performance ADRs (if architectural changes)
- HISTORY.md entry

**Quality Gate**:
- Performance improvement ≥10% OR documented as optimal
- No performance regressions
- All tests passing

---

### Phase 6: Comprehensive Documentation (2-3 days)

**Active Agents**: Documentation Agent (lead), Migration Coordinator

**Activities**:
1. **CHANGELOG Creation**
   - Document all breaking changes
   - List new features
   - Security fixes
   - Performance improvements
   - Migration notes

2. **Migration Guide**
   - Step-by-step upgrade instructions
   - Breaking change details
   - Code examples (before/after)
   - Troubleshooting guide
   - FAQ section

3. **Final Documentation**
   - Update README
   - API documentation
   - Architecture documentation
   - Deployment guides
   - Release notes

**Outputs**:
- CHANGELOG.md (Keep a Changelog format)
- MIGRATION-GUIDE.md (800+ lines, comprehensive)
- Updated README.md
- ADR summary
- Release notes
- Final HISTORY.md entry

**Quality Gate**: All documentation complete, reviewed, and accurate

---

### Phase 7: Final Validation & Release (1-2 days)

**Active Agents**: Tester Agent (lead), Security Agent, Migration Coordinator

**Activities**:
1. **Complete Test Suite**
   - Run all test phases
   - Unit tests (100% pass rate)
   - Integration tests (100% pass rate)
   - Component tests (100% pass rate)
   - Performance tests (baseline validation)
   - E2E tests (100% pass rate)

2. **Final Security Scan**
   - Run comprehensive CVE scan
   - Verify security score ≥45
   - Document any remaining LOW/MEDIUM issues
   - Get security approval

3. **Release Preparation**
   - Tag release version
   - Generate release notes
   - Create deployment checklist
   - Backup current production

**Outputs**:
- Final test report
- Final security report
- Release notes
- Deployment checklist
- Production readiness assessment

**Quality Gate** (GO/NO-GO Decision):
- ✅ Security score ≥45
- ✅ Zero CRITICAL/HIGH vulnerabilities
- ✅ 100% test pass rate (all test types)
- ✅ Code coverage ≥85%
- ✅ Zero P0/P1 issues
- ✅ All documentation complete
- ✅ Performance validated

---

## Using This Protocol

### Starting the Modernization

**Option 1: Full Team Orchestration**
```
User: /modernize-project
User: I have a .NET 6 project I need to upgrade to .NET 9, modernize dependencies, fix security issues, and improve test coverage.

Claude: I'll coordinate a team of specialist agents to modernize your project. Let me start with Phase 0: Discovery & Assessment...

[Migration Coordinator activates]
Phase 0: Discovery & Assessment
- Analyzing project structure...
- Running security scan...
- Creating upgrade roadmap...

[Security Agent activates]
Security Baseline:
- Current score: 23/100
- CRITICAL: 3 vulnerabilities
- HIGH: 12 vulnerabilities
⚠️ BLOCKING: Must fix CRITICAL/HIGH before proceeding

[Architect Agent activates]
Technology Assessment:
- Current: .NET 6.0
- Target: .NET 9.0
- Breaking changes identified: 47
- ADR needed for: [list of decisions]

...
```

**Option 2: Phase-by-Phase**
```
User: /modernize-project
User: Start with Phase 0 only - just assess my project

Claude: Running Phase 0: Discovery & Assessment...
[Detailed assessment output]
```

**Option 3: Specific Agent Focus**
```
User: /modernize-project
User: Focus on security remediation only (Phase 1)

Claude: [Security Agent + Coder Agent + Tester Agent activate]
```

### Monitoring Progress

The Migration Coordinator maintains a progress dashboard:

```markdown
## Modernization Progress

### Overall Status: Phase 3 - Framework Modernization (60% complete)

| Phase | Status | Duration | Quality Gate |
|-------|--------|----------|--------------|
| 0. Discovery | ✅ Complete | 1.5 days | ✅ Passed |
| 1. Security | ✅ Complete | 3 days | ✅ Score: 52/100 |
| 2. Architecture | ✅ Complete | 2 days | ✅ ADRs: 5 |
| 3. Framework | 🔄 In Progress | 4/7 days | ⏳ Pending |
| 4. API Modernization | ⏳ Pending | - | - |
| 5. Performance | ⏳ Pending | - | - |
| 6. Documentation | ⏳ Pending | - | - |
| 7. Final Validation | ⏳ Pending | - | - |

### Current Phase Details
- **Active Agents**: Coder #1, Coder #2, Tester
- **Module A**: ✅ Complete (.NET 9 migration done)
- **Module B**: 🔄 In Progress (fixing build errors)
- **Module C**: ⏳ Queued
- **Test Pass Rate**: 96.2% (6 failures, P2 severity)
```

---

## Quality Gates (Blocking Criteria)

### Security Gates (BLOCKING)
- ❌ **BLOCK**: Security score <45
- ❌ **BLOCK**: Any CRITICAL vulnerabilities unresolved
- ❌ **BLOCK**: Any HIGH vulnerabilities unresolved (unless explicitly approved)

### Testing Gates (BLOCKING)
- ❌ **BLOCK**: Test pass rate <100% (production releases)
- ❌ **BLOCK**: Code coverage <80%
- ❌ **BLOCK**: Any P0 or P1 test failures
- ❌ **BLOCK**: Performance regression >10%

### Build Gates (BLOCKING)
- ❌ **BLOCK**: Any compilation errors
- ❌ **BLOCK**: Any dependency conflicts
- ❌ **BLOCK**: Build warnings in critical code paths

### Documentation Gates (BLOCKING)
- ❌ **BLOCK**: Missing CHANGELOG
- ❌ **BLOCK**: Missing migration guide
- ❌ **BLOCK**: Undocumented breaking changes

---

## Agent Coordination Patterns

### Sequential Pipeline (Default)
```
Migration Coordinator
  ↓
Security Agent (Phase 1) → GATE → Must pass before Phase 2
  ↓
Architect Agent (Phase 2) → GATE → ADRs must be complete
  ↓
Coder Agent (Phase 3) → Tester Agent → GATE → 100% pass rate
  ↓
Coder Agent (Phase 4) → Tester Agent → GATE → 100% pass rate
  ↓
Documentation Agent (Phase 6)
  ↓
Tester + Security (Phase 7) → FINAL GATE → GO/NO-GO
```

### Parallel Execution (Faster)
```
Migration Coordinator
  ↓
Security Agent (Phase 1) → GATE
  ↓
Architect Agent (Phase 2) → GATE
  ↓
  ├─ Coder #1 (Module A) → Tester → ✅
  ├─ Coder #2 (Module B) → Tester → ✅
  └─ Coder #3 (Module C) → Tester → ✅
  ↓
Documentation Agent → Final Validation
```

### Fix-and-Retest Cycle
```
Coder Agent makes changes
  ↓
Tester Agent runs tests
  ↓ (failures found)
Tester Agent documents failures (P0/P1/P2/P3)
  ↓
Coder Agent fixes issues
  ↓
Tester Agent re-runs tests
  ↓
[Repeat until 100% pass rate achieved]
```

---

## Logging Protocol

**MANDATORY**: All agents must log to HISTORY.md. In a tracked run, use autocoder's writer: `"$AUTOCODER_SCRIPTS/append-to-history.sh" --backend auto "Title" "What" "Why" "Impact"`. In the single-session fallback, use the project's `./scripts/append-to-history.sh`, which the logging setup in `protocols/protocols-overview.md` creates.

**When to Log**:
- After completing each phase
- After fixing security vulnerabilities
- After making architectural decisions
- After completing migrations
- After test validation
- After documentation updates

**Example Entry**:
```markdown
## 2025-10-25 14:30 - Phase 1: Security Remediation Complete

**Agent**: Security Agent + Coder Agent
**Phase**: 1 - Security Remediation

### What Changed
- Fixed 3 CRITICAL vulnerabilities (CVE-2024-1234, CVE-2024-5678, CVE-2024-9012)
- Fixed 12 HIGH vulnerabilities
- Updated 15 dependencies to latest secure versions
- Improved security score from 23/100 → 52/100

### Why Changed
- CRITICAL vulnerabilities blocked progression (Phase 0 quality gate)
- Required to achieve minimum security score ≥45
- Multiple packages had known exploits in production

### Impact
- Security score: 23/100 → 52/100 (+29 points)
- CRITICAL vulnerabilities: 3 → 0 (✅ resolved)
- HIGH vulnerabilities: 12 → 0 (✅ resolved)
- MEDIUM vulnerabilities: 8 → 5 (-3)
- Dependencies updated: 15 packages
- Test pass rate: 100% (no regressions introduced)

### Outcome
✅ **Quality Gate PASSED** - Ready for Phase 2: Architecture & Design
- Security score ≥45: ✅ (52/100)
- Zero CRITICAL: ✅
- Zero HIGH: ✅
- Tests passing: ✅ (100%)

**Next Phase**: Phase 2 - Architecture & Design (2-3 days estimated)
```

---

## Success Criteria

### Project Modernization Complete When:

✅ **Security**
- Security score ≥45
- Zero CRITICAL vulnerabilities
- Zero HIGH vulnerabilities
- All dependencies up-to-date

✅ **Quality**
- 100% test pass rate (all test types)
- Code coverage ≥85%
- Zero P0/P1 issues
- Performance validated (no regressions >10%)

✅ **Modernization**
- Latest stable framework version
- All dependencies current
- Zero obsolete API warnings
- Modern code patterns applied

✅ **Documentation**
- Complete CHANGELOG
- Comprehensive migration guide
- All ADRs documented
- Updated README and docs
- HISTORY.md fully populated

---

## Estimated Timeline

**Note**: Time estimates are based on typical human execution times and may vary significantly based on project complexity, team experience, and AI assistance capabilities.

| Phase | Duration | Can Parallelize |
|-------|----------|-----------------|
| 0. Discovery & Assessment | 1-2 days | No |
| 1. Security Remediation | 2-5 days | Partial (by vulnerability) |
| 2. Architecture & Design | 2-3 days | No |
| 3. Framework Modernization | 5-10 days | Yes (by module) |
| 4. API Modernization | 3-7 days | Yes (by area) |
| 5. Performance Optimization | 2-4 days | Partial |
| 6. Documentation | 2-3 days | Partial (by doc type) |
| 7. Final Validation | 1-2 days | No |

**Total**: 18-36 days (depends on project size and parallelization)

**Small Project** (<10k LOC): ~18-22 days
**Medium Project** (10k-50k LOC): ~25-30 days
**Large Project** (>50k LOC): ~30-36 days

---

## Example Usage Scenarios

### Scenario 1: .NET Framework to .NET 9
```
User: /modernize-project
User: Upgrade my .NET Framework 4.8 project to .NET 9, fix all security issues, and ensure 95%+ test coverage

Claude: I'll coordinate the modernization team:

Phase 0: Discovery & Assessment
- Current: .NET Framework 4.8
- Target: .NET 9.0
- Security Score: 18/100 ⚠️
- Test Coverage: 42% ⚠️

[Detailed execution across all 7 phases]
```

### Scenario 2: Node.js Upgrade + Security
```
User: /modernize-project
User: My Node.js 14 app needs to go to Node.js 22, fix CVEs, and add proper testing

Claude: Modernization Plan:
- Phase 0: Assess Node.js 14 → 22 migration path
- Phase 1: Fix 47 vulnerabilities (Security Agent priority)
- Phase 2: Plan ESM migration, update patterns (Architect)
- Phase 3-4: Upgrade dependencies, modernize code (Coder)
- Phase 5: Performance validation
- Phase 6-7: Documentation and final validation
```

### Scenario 3: Python 2 to Python 3
```
User: /modernize-project
User: Legacy Python 2.7 codebase → Python 3.12, modernize dependencies, add type hints

Claude: This is a major migration requiring all agents:
[Systematic execution with extra focus on syntax changes, dependency compatibility]
```

---

## Troubleshooting

### Quality Gate Failures

**Security Gate Failed**
```
❌ Security score: 38/100 (required ≥45)
→ Action: Security Agent + Coder Agent continue Phase 1
→ Cannot proceed to Phase 2 until resolved
```

**Testing Gate Failed**
```
❌ Test pass rate: 87% (required 100%)

Tracked run:
→ The phase issue stays open; its worker fixes the failures on its branch
→ The merge gate does not land a red tree; it bounces the branch back to the worker
→ /monitor-workers shows a phase stuck in review or merge

Single-session fallback:
→ Tester Agent documents failures
→ Coder Agent fixes issues
→ Re-run fix-and-retest cycle (max 3 iterations)
```

**Performance Gate Failed**
```
❌ Performance regression: -23% (threshold -10%)
→ Action: Roll back change
→ Architect Agent reviews approach
→ Coder Agent implements optimized solution
```

---

## Best Practices

1. **Always start with Phase 0** - Never skip discovery
2. **Don't skip quality gates** - They prevent production issues
3. **Fix security first** - Security blocks everything else
4. **Test continuously** - Don't batch testing until the end
5. **Document as you go** - Incremental documentation saves time
6. **Use parallel execution** - When dependencies allow it
7. **Log everything to HISTORY.md** - Complete audit trail
8. **Create ADRs for major decisions** - Future maintainers will thank you

---

## Anti-Patterns to Avoid

❌ **Skipping security phase** - "We'll fix it later"
❌ **Accepting <100% test pass rates** - "Good enough for now"
❌ **Batching all changes** - "One big PR at the end"
❌ **Skipping documentation** - "We'll document after release"
❌ **Ignoring quality gates** - "We're on a deadline"
❌ **Solo agent execution** - "Just the Coder Agent is fine"
❌ **No progress tracking** - "Trust the process"

---

**Document Owner**: Migration Coordinator
**Protocol Version**: 1.0
**Last Updated**: 2025-10-25
**Applicability**: Universal - All software projects requiring modernization

**Remember**: **Systematic agent coordination = Production-ready modernization** ✅
