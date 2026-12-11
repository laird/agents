---
description: Orchestrate a team of specialist agents to upgrade a project to be modern, secure, well-tested, and performant
---

# Project Modernization & Security Protocol

**Version**: 2.0
**Purpose**: Coordinate multiple specialist agents to systematically upgrade any software project
**Team**: Migration Coordinator, Security Agent, Architect Agent, Coder Agent, Tester Agent, Documentation Agent
**Inputs**: Optional `docs/modernization-assessment.md` and `docs/modernization-plan.md` from `/assess` and `/plan`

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

**Before starting, check for**:

1. **Test Environment Setup** (MANDATORY FIRST)
   - Verify build succeeds: `dotnet build` (establish baseline)
   - Verify tests run: `dotnet test` (establish pass rate baseline)
   - Run vulnerability scan: `dotnet list package --vulnerable --include-transitive`

2. **Assessment & Plan**
   - Check if `docs/modernization-assessment.md` exists. If not, consider running `/assess`.
   - Find the plan: `PLAN.md` or `docs/modernization-plan.md` (what `/plan` writes). If neither exists, consider running `/plan`.

3. **Autocoder Detection** (decides between a tracked run and the single-session fallback)

```bash
# Locate the plan
PLAN_FILE=""
for p in PLAN.md docs/modernization-plan.md; do
    if [ -f "$p" ]; then PLAN_FILE="$p"; break; fi
done

# Locate autocoder's scripts. Found: a tracked run. Not found: the single-session fallback.
AUTOCODER_SCRIPTS=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; exit 0; fi
  done
)
if [ -n "$AUTOCODER_SCRIPTS" ] && [ -f "$AUTOCODER_SCRIPTS/issue-fns.sh" ]; then
    MODE=tracked
    echo "✅ Autocoder found ($AUTOCODER_SCRIPTS): the plan's phases will be filed as tracked issues"
else
    MODE=single-session
    echo "ℹ️  Autocoder not found: running the single-session protocol in this session"
    echo "   For a tracked, parallel run: install autocoder, set an issue source (/set-issue-source), then run /modernize again"
fi
```

### Tracked Run (`MODE=tracked`)

`/modernize` does not run the phases itself. It files each phase of the plan as a tracked issue, then stops. The fix-loop swarm does the work: workers claim the phase issues in dependency order through `/fix`, and every phase lands through the pre-landing review, merge gate and spot-check like any other issue. Modernize runs no dispatcher and no polling loop of its own.

1. **Plan**: with no `PLAN_FILE`, run `/plan` first and stop. The filer reads the plan's `## Phase Breakdown` block (`### Phase <N>: <Name>` headings, optional `Depends on: Phase <M>` and `Lead: <role>` lines, a `#### Exit criteria` list).
2. **Preview, then file**:

```bash
"$AUTOCODER_SCRIPTS/modernize-file-plan.sh" --plan "$PLAN_FILE" --dry-run   # reads the plan only
FILED=$("$AUTOCODER_SCRIPTS/modernize-file-plan.sh" --plan "$PLAN_FILE") || {
    printf '%s\n' "$FILED"
    echo "❌ Filing stopped (a plan that does not parse, or a tracker error); the issues filed stand. Fix it and run /modernize again."
    exit 1
}
printf '%s\n' "$FILED"   # phase-<N><TAB><issue#><TAB>created|existing
```

   A re-run files nothing twice: a phase that already has an issue, open or closed, is reported as `existing`.
3. **What each phase issue carries**: `Depends on: #<n>` lines for the phases it follows; `Agent: <role>` (the `/fix` worker dispatches that specialist); `## Acceptance Criteria` from the phase's exit criteria; labels `modernize`, `P1` (Phases 0-1) or `P2`, plus `security` on Phase 1 and `dependencies` on Phase 3 so the claim order takes them first.
4. **Quality gates are acceptance criteria**: write each phase's blocking gates into its `#### Exit criteria` list in the plan. The worker must meet them, and the merge gate runs the full test suite before the phase lands.
5. **Log the hand-off and stop**:

```bash
"$AUTOCODER_SCRIPTS/append-to-history.sh" --backend auto \
    "Modernize: phases of $PLAN_FILE filed as tracked issues" \
    "Filed one issue per phase with modernize-file-plan.sh, chained by Depends on" \
    "Phases run through the fix-loop swarm's review, merge gate and spot-check" \
    "$(printf '%s\n' "$FILED" | tr '\t' ' ' | paste -sd ';' -)"
```

   Tell the user that workers running the fix loop (`/fix-loop`) claim the phase issues as their dependencies close, that `/monitor-workers` watches the swarm, and that `dispatch-issue.sh <issue> --worktree <name>` hands a phase to a chosen worker. When every phase issue is closed, offer `/retro`. **Do not run the phases in this session.**

### Single-Session Fallback (`MODE=single-session`)

Used only when no complete autocoder scripts tree (`issue-fns.sh` with the rest of autocoder's scripts) can be located. The Migration Coordinator runs Phases 0-7 below in this session, with direct fix-and-retest cycles between Coder and Tester agents (max 3 iterations). No issues are filed.

The phases and quality gates below apply in both modes: in a tracked run they are what each phase's exit criteria and worker follow.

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

**Activities**:

1. **Test Environment Setup** (MANDATORY FIRST)
   - **Why First**: Cannot validate anything without working build/test environment
   - Install required SDKs (.NET, Node.js, Python, etc.)
   - Install Docker for integration testing
   - Configure environment variables
   - **Verify build succeeds**
   - **Verify tests run**
   - **Run vulnerability scan**
   - Document baseline metrics: test count, pass rate, build warnings, CVE count

2. **Security Baseline** (BLOCKING)
   - Use vulnerability scan from previous step
   - Calculate security score (0-100): `100 - (CRITICAL×10 + HIGH×5 + MEDIUM×2 + LOW×0.5)`
   - Categorize vulnerabilities
   - Document top 10 CVEs in ASSESSMENT.md

3. **Project Analysis**
   - Inventory all dependencies and frameworks
   - Identify current versions vs latest stable
   - Map project structure and architecture
   - Identify technology debt

4. **Technology Assessment**
   - Research latest framework versions
   - Identify obsolete APIs and patterns
   - Document breaking changes
   - Create upgrade roadmap

5. **Test Baseline Analysis**
   - Capture baseline metrics (pass rate, coverage, performance)
   - Document current test infrastructure
   - Identify test gaps

**Quality Gate**:

- ✅ Test environment ready (build succeeds, tests run)
- ✅ Baseline test metrics documented
- ✅ Vulnerability scan completed
- ✅ Security score calculated (≥45 required)
- ✅ All CRITICAL/HIGH vulnerabilities documented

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

3. **Post-Update Security Validation** (BLOCKING)
   - **Re-run vulnerability scan**
   - **Compare before/after**
   - **Verify CRITICAL/HIGH count decreased**
   - **Verify no NEW vulnerabilities introduced**
   - Recalculate security score
   - **Run all tests** to ensure no regressions
   - Update HISTORY.md

**Quality Gate**:

- ✅ Security scan re-run and results verified
- ✅ Security score ≥45
- ✅ Zero CRITICAL vulnerabilities
- ✅ Zero HIGH vulnerabilities
- ✅ No NEW vulnerabilities introduced
- ✅ All tests passing

---

### Phase 2: Architecture & Design (2-3 days)

**Active Agents**: Architect Agent (lead), Migration Coordinator

**Activities**:

#### Spike-Driven ADR Process for High-Risk Decisions

1. **Framework Upgrade Planning**
   - Research target framework versions
   - **For high-risk decisions**: Create spike branches
     - Test options on single project
     - Document actual compilation errors, API changes, test failures
   - Create ADRs with status "proposed" first
   - Mark ADRs as "accepted" after review

2. **Dependency Strategy**
   - Identify dependency upgrade order
   - Map dependency conflicts
   - Plan parallel vs sequential updates
   - Create dependency upgrade matrix

3. **Architecture Decisions**
   - Obsolete pattern replacements
   - New feature approaches
   - Performance optimization strategies
   - Testing strategy updates

**Quality Gate**: All major decisions documented in ADRs, migration plan approved

---

### Phase 3: Framework & Dependency Modernization (5-10 days)

**Active Agents**: Coder Agent (multiple if parallel), Tester Agent, Migration Coordinator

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
   - **Tracked run**: the phase's worker fixes failures on its own branch; the merge gate re-runs the full suite before the phase lands
   - **Single-session fallback**: direct fix-and-retest cycles (Coder + Tester, max 3 iterations)
   - Maintain 100% pass rate
   - No progression until tests pass

**Parallel Execution Strategy**:

Tracked run: `modernize-file-plan.sh` files one issue per phase → workers claim unblocked phases through `/fix` → the merge gate re-runs the suite before each landing.

Single-session fallback: Spawn multiple Coder agents for different modules if applicable, summarized by Migration Coordinator.

**Quality Gate**:

- ✅ All projects build successfully
- ✅ 100% test pass rate (MANDATORY)
- ✅ No P0/P1 issues
- ✅ Code coverage ≥80%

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
   - Add integration tests
   - Target ≥85% coverage

**Quality Gate**:

- ✅ Zero obsolete API warnings
- ✅ Code coverage ≥85%
- ✅ 100% test pass rate
- ✅ Code quality score improved

---

### Phase 5: Performance Optimization (2-4 days)

**Active Agents**: Coder Agent, Tester Agent, Architect Agent

**Activities**:

1. **Performance Profiling**
   - Run performance benchmarks
   - Identify bottlenecks
   - Compare against baseline

2. **Optimization Implementation**
   - Optimize critical paths
   - Implement caching, query improvements, etc.

3. **Validation**
   - Re-run benchmarks
   - Verify improvements
   - Ensure no regressions

**Quality Gate**:

- ✅ Performance improvement ≥10% OR documented as optimal
- ✅ No performance regressions
- ✅ All tests passing

---

### Phase 6: Comprehensive Documentation (2-3 days)

**Active Agents**: Documentation Agent (lead), Migration Coordinator

**Activities**:

1. **CHANGELOG Creation**
   - Document breaking changes, features, bug fixes, security updates

2. **MIGRATION-GUIDE.md**
   - Step-by-step upgrade instructions
   - Breaking change details
   - Code examples (before/after)

3. **Update Documentation**
   - README, API docs, Architecture docs

4. **ADR Summaries**
   - Compile all ADRs into index

**Quality Gate**: All documentation complete, reviewed, and accurate

---

### Phase 7: Final Validation & Release (1-2 days)

**Active Agents**: Tester Agent (lead), Security Agent, Migration Coordinator

**Activities**:

1. **Complete Test Execution**
   - Unit, Integration, Component, E2E tests (100% pass)
   - Performance validation

2. **Final Security Scan**
   - Run comprehensive CVE scan
   - Verify security score ≥45
   - Document any LOW/MEDIUM issues

3. **Release Preparation**
   - Tag release, notes, packaging, deployment checklist

4. **GO/NO-GO Decision**
   - Review all quality gates
   - Production readiness assessment

**Quality Gate** (GO/NO-GO Decision):

- ✅ Security score ≥45
- ✅ Zero CRITICAL/HIGH vulnerabilities
- ✅ 100% test pass rate
- ✅ Code coverage ≥85%
- ✅ Zero P0/P1 issues
- ✅ All documentation complete
- ✅ Performance validated

After modernization is complete, offer to /retro to improve the agents for future modernization projects
---

## Logging Protocol

**MANDATORY**: All agents must log to `HISTORY.md`. In a tracked run, use autocoder's writer: `"$AUTOCODER_SCRIPTS/append-to-history.sh" --backend auto "Title" "What" "Why" "Impact"`. In the single-session fallback, use the project's `./scripts/append-to-history.sh`.

**When to Log**:

- After completing each phase
- After fixing security vulnerabilities
- After making architectural decisions
- After completing migrations
- After test validation
- After documentation updates
