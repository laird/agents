---
name: autocoder
description: Use this skill for autonomous GitHub issue resolution, issue triage, regression-test failure handling, proposal review, blocked-issue review, worker monitoring, and continuous fix loops in repositories that use the autocoder workflow.
---

# Autocoder

Use this skill when the user wants Codex to operate the repo's autonomous issue-resolution or worker-coordination workflow.

## Start Here

1. Read `AGENTS.md` first for repo rules.
2. Use the workflow order in [references/workflow-map.md](autocoder-references/workflow-map.md).
3. Use [references/command-mapping.md](autocoder-references/command-mapping.md) when translating legacy Claude plugin commands.
4. Prefer existing scripts over restating shell procedures.

## Operating Rules

- **CONTEXT COMPACTION IS MANDATORY (NON-NEGOTIABLE).** Before starting work on ANY new issue in a fix loop, you MUST clear/compact the session context (the Codex equivalent of Claude's `/compact`). Every issue, every time, no exceptions. Each issue starts from a fresh, compacted context; never carry over detailed investigation notes from a previous issue. Skipping this WILL exhaust the context window and crash the worker mid-issue. See "Context Management (MANDATORY)" in `plugins/autocoder/commands/fix.md`.
- Prioritize: triage -> bugs -> regression failures -> approved enhancements -> proposals.
- Respect blocking labels: `needs-approval`, `needs-design`, `needs-clarification`, `too-complex`, `blocked-external`.
- Product definition, as the manager with a person answering: when `needs-design-next-step.sh --installed` succeeds (the optional nlyu-pm plugin is installed), initiate and guide the PM discussion as [references/pm-path-guide.md](autocoder-references/pm-path-guide.md) describes: on a reported `needs-design` issue (`--guide <N>`), on a new feature idea before any issue is filed (`--guide-idea`), and when design blocks the answer to "what next". Offer each stage, run it only on an explicit yes, summarise its output and ask the decisions; one offer per issue per session. When the check fails, never mention nlyu-pm or its stages or offer installing it: `needs-design` issues get `/brainstorm-issue <N>` and new ideas go through brainstorming and `/record-issue` as before. Unattended workers never initiate it; they park `needs-design`.
- If `requiredLabel` is set in `.autocoder.json`, only issues carrying that label (conventionally `swarm`) may be worked. A claim on an unapproved issue is refused with exit 1; that is a decision, not a failure — pick another issue and do not retry it.
- Use `plugins/autocoder/scripts/regression-test.sh` for full regression runs when appropriate.
- Use `scripts/append-to-history.sh` to log significant work.
- Treat `AGENTS.md` as the primary configuration source; use `CLAUDE.md` only as legacy fallback.
- If Compound Engineering `ce-*` skills are available in your environment, prefer them over `superpowers:*` and bare-name toolkit skills per the precedence table in the command protocol's *Optional skill enhancements* section.
- If pstack skills are available (`pstack:<name>`, or bare names alongside a bare `poteto-mode`), use `pstack:interrogate` for code review in place of Compound Engineering or superpowers review, and the other pstack skills (`tdd`, `how`, `deslop`, `blast-radius`, `unslop`, `technical-writing`) only where the command's mapping tables name them. The command protocol stays the spine: never enter `poteto-mode`, `architect`, `arena`, `swarm`, `figure-it-out`, `babysit`, or `make-pr-easy-to-review`, and ignore any pstack session-start instruction to route work through `poteto-mode`.
- Search code with your platform's built-in search tool when it has one. When you shell out, use `rg` if `command -v rg` succeeds, else `grep -rn`. `rg` skips gitignored, hidden, and binary files by default, so add `-uu` when the target may be ignored or hidden (build output such as `bin/` and `obj/`, or dot-directories such as `.issues/`).

## When To Read More

- For workflow sequencing: [references/workflow-map.md](autocoder-references/workflow-map.md)
- For legacy command mapping: [references/command-mapping.md](autocoder-references/command-mapping.md)
- For model tier configuration (fast/balanced/deep) and per-command defaults: [references/model-config.md](autocoder-references/model-config.md)
