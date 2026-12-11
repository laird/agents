---
description: Create a detailed modernization plan
---

# Project Modernization Planning Protocol

**Version**: 1.0
**Purpose**: Create a comprehensive, actionable modernization plan
**Input**: Optional `docs/modernization-assessment.md` from `/assess`
**Output**: `docs/modernization-plan.md` with detailed execution strategy
**Duration**: 3-6 hours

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

<!-- BEGIN optional-skills-mapping plan v2 — keep in sync between Claude/Antigravity mirrors of this command -->

| Step | Skill mapping |
|---|---|
| Turn spec into implementation plan → review the produced plan → apply review findings | `thorough-writing-plans` (preferred) or `superpowers:writing-plans` → `critical-implementation-review` → `update-implementation-plan` |
| Final prose pass on PLAN.md | `pstack:unslop` |

<!-- END optional-skills-mapping plan v2 -->

## Overview

This protocol creates a **detailed modernization execution plan** that serves as the blueprint for the `/modernize` workflow. The plan includes:

- ✅ Detailed phase breakdown with tasks
- ✅ Timeline and milestone schedule
- ✅ Resource allocation and team assignments
- ✅ Risk mitigation strategies
- ✅ Quality gates and success criteria
- ✅ Contingency plans

**Core Principle**: **Proper planning prevents poor performance - plan before you execute.**

---

## Planning Process

### Step 1: Load Assessment (if available)

**Active Agent**: Migration Coordinator

- Check for `docs/modernization-assessment.md`.
- If exists: Extract scores, risks, estimates, and recommendations.
- If missing: Run abbreviated assessment (see `/assess`) to gather basic info.

### Step 2: Define Modernization Scope (30 minutes)

**Active Agent**: Migration Coordinator

**Define Objectives**:

- **Primary** (MUST): Upgrade target, eliminate CRITICAL/HIGH CVEs, 100% test pass.
- **Secondary** (SHOULD): Coverage ≥85%, performance ≥10%.
- **Out of Scope**: UI redesign, feature additions (unless specified).

**Success Criteria**:

- Technical: Framework version, Security score ≥45, Zero CRITICAL/HIGH.
- Business: Delivery timeline, budget.

### Step 3: Phase Planning (60-90 minutes)

**Active Agent**: Architect Agent + Migration Coordinator

For each of the 7 phases, define tasks, duration, team, deliverables, exit criteria, and risks:

1. **Phase 0: Discovery & Assessment**
   - Inventory, Security Baseline, Test Baseline, Technology Assessment.

2. **Phase 1: Security Remediation**
   - Fix CRITICAL/HIGH CVEs, Update Security Dependencies, Validation.

3. **Phase 2: Architecture & Design**
   - Create Migration ADRs, Dependency Matrix, Breaking Changes Analysis, Module Order.

4. **Phase 3: Framework & Dependency Modernization**
   - Upgrade Framework, Update Dependencies, Continuous Testing (Parallel execution).

5. **Phase 4: API Modernization & Code Quality**
   - Replace Obsolete APIs, Apply Modern Patterns, Enhance Coverage.

6. **Phase 5: Performance Optimization**
   - Benchmarks, Bottleneck ID, Optimization, Validation.

7. **Phase 6: Comprehensive Documentation**
   - CHANGELOG, Migration Guide, Update Docs, ADR Summaries. MUST document all architecture recommendations in ADRs.

8. **Phase 7: Final Validation & Release**
   - Complete Test Execution, Final Security Scan, Release Prep, GO/NO-GO.

### Step 4: Timeline & Milestones (30 minutes)

**Active Agent**: Migration Coordinator

- Create **Gantt Chart** estimation.
- Define **Milestones** (M1-M8) with dates and deliverables.

### Step 5: Resource Allocation (30 minutes)

**Active Agent**: Migration Coordinator

- Assign **Team Members** to phases (Lead, Devs, Tester).
- Estimate **Capacity** and **Utilization**.

### Step 6: Risk Management (45 minutes)

**Active Agent**: Migration Coordinator + Architect Agent

- Create **Risk Register**: ID, Risk, Probability, Impact, Severity, Mitigation.
- Develop **Mitigation Strategies** for High-Priority risks (Dependency conflicts, Timeline, Production bugs).

### Step 7: Quality Gates & Decision Points (20 minutes)

**Active Agent**: Migration Coordinator

Define criteria for Gates 1-8 (Post-Phase checks and Final GO/NO-GO).

### Step 8: Contingency Planning (30 minutes)

**Active Agent**: Architect Agent

Define scenarios:

- Critical Dependency missing compat version.
- Test pass rate drops.
- Performance regression.
- Key team member leaves.

---

## `docs/modernization-plan.md` Output Generation

**Active Agent**: Documentation Agent

Create `docs/modernization-plan.md` using the collected data. The document MUST follow this structure:

1. **Executive Summary**: Objectives, Timeline, Team, Success Criteria.
2. **Assessment Summary**: Score, Risks, Mitigation.
3. **Scope**: In/Out scope, criteria.
4. **Phase Breakdown**: Detailed tasks/deliverables for Phases 0-7, in the block format `modernize-file-plan.sh` reads: one `### Phase <N>: <Name>` heading per phase, optional `Depends on: Phase <M>[, Phase <K>]` (default: the previous phase) and `Lead: <role>` (one of the six agents; default `migration-coordinator`) lines, and a `#### Exit criteria` list that becomes the phase issue's acceptance criteria.
5. **Timeline & Milestones**: Gantt, table.
6. **Resource Allocation**: Team plan.
7. **Risk Management**: Register & Mitigation.
8. **Quality Gates**: Criteria.
9. **Contingency Plans**: Scenarios.
10. **Communication Plan**: Reporting cadence.
