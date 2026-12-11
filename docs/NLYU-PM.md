# nlyu-pm integration

[nlyu-pm](https://github.com/niancilyu-2/nlyu-pm) (PM Toolkit, MIT) is an optional plugin for Claude Code and Codex that takes a product idea from public evidence to a reviewed PRD. When it is installed, autocoder offers it for product and feature definition in place of brainstorming, and turns the approved PRD into implementation issues. Without it, autocoder behaves exactly as before. It is not vendored into this repository; install it from its own source.

## Where autocoder uses it

The rule lives in the optional-skills prelude (`plugins/shared/optional-skills-prelude.md`, mirrored in `.agent/shared/`) as **nlyu-pm precedence**, and the procedure in `/brainstorm-issue` (Step 2a and Step 5).

| Role | Use when installed and accepted | In place of |
|---|---|---|
| Product / feature definition | `nlyu-pm:scout` → `nlyu-pm:prototype` → `nlyu-pm:prd` | `ce-brainstorm`, `thorough-brainstorming`, `superpowers:brainstorming` |

Engineering design and planning are unchanged: `ce-plan`, `thorough-writing-plans` or `superpowers:writing-plans` still run per implementation issue when `/fix` picks it up.

## The flow in `/brainstorm-issue`

On a feature issue, or one labelled `needs-design` because the product is undefined, with a person answering:

1. autocoder says nlyu-pm is installed and offers its path. Declining runs the usual brainstorming.
2. It asks at each stage, and each answer is the person's:
   - **Run scout?** Recommended when the problem, the users, or how much it matters is unclear; skippable when the issue already states the problem and evidence. Writes `outputs/01-discovery.md` and evidence under `.pm/`.
   - **Build a prototype?** Optional, mainly for user-facing flows. Writes `outputs/02-prototype.md` and `outputs/prototype/index.html`.
   - **Write the PRD?** Writes `outputs/03-prd.md` and, after nlyu-pm's independent `prd-reviewer`, `outputs/03-prd-review.md`. It can start from a short intake when the earlier stages were skipped.
3. After each stage autocoder comments on the issue with the files written and their status. The issue keeps `needs-design` until the work is filed.
4. With an approved PRD (its `Status` row begins `ready-for-engineering-review`), autocoder proposes implementation issues: one per requirement (`REQ-###`) or per small group that changes the same files, each with its acceptance criteria (`AC-###`) copied in verbatim, the PRD path and revision, and a `Sub-task of #<parent>` line. They follow the decomposition rules in `fix-decomposition.md` (one agent session each, no file overlap between siblings unless chained with `Depends on:`). The person sees the list first and approves what gets created.
5. The parent gets a parent design note, the decomposition checklist, the `decomposed` label, and loses `needs-design`. It closes when its sub-tasks do.

The acceptance criteria are copied into each issue because `outputs/` and `.pm/` may be untracked or listed in `.gitignore`, and a worker in another worktree cannot read them. autocoder never commits those folders.

nlyu-pm uses `pm-outputs/` instead of `outputs/` when `outputs/` already holds other files, and a PM who ran it in a separate folder gives autocoder the path.

## How autocoder knows it is installed

nlyu-pm's skills are user-invoked commands: they may not appear in the agent's available-skills list, and the agent cannot start them itself. autocoder treats nlyu-pm as present when any of these holds:

- `nlyu-pm:scout`, `nlyu-pm:prototype` or `nlyu-pm:prd` (Codex: `$scout`, `$prototype`, `$prd`) appears among its skills or commands;
- `nlyu-pm:prd-reviewer` or `nlyu-pm:discovery-reviewer` is among its agent types (Claude Code lists the plugin's reviewers there);
- the person says it is installed.

A PRD nlyu-pm already wrote in the repository is used even when none of these holds.

The first check is `needs-design-next-step.sh --installed`, the one shared helper (in the plugin's scripts) that looks for nlyu-pm in the Claude Code and Codex plugin caches. `AUTOCODER_NLYU_PM=on` or `off` overrides it.

## The next step on every needs-design issue

Wherever autocoder parks or lists a `needs-design` issue, it names what to run next, from `needs-design-next-step.sh <number> [--stage scout|prototype|prd]`:

- nlyu-pm installed: the stage that fits the issue, by name: `nlyu-pm:scout` when the problem or its evidence is unclear, `nlyu-pm:prototype` when the problem is chosen but the user flow is unsettled, `nlyu-pm:prd` when it is ready to specify; and `/brainstorm-issue <number>`, which runs them with you. With no stage given it lists all three with their conditions.
- Not installed: `/brainstorm-issue <number>`.

The surfaces are the comment `add-blocking-label.sh` posts when `/fix` or a `/fix-loop` worker parks an issue, `/list-needs-design`, `/review-blocked` (Explore further), `/brainstorm-issue` when it picks the next issue itself, and `/autocoder-help`. Workers only print the line for the manager; they never run a stage.

So autocoder asks, and the person types the command (`/nlyu-pm:scout` in Claude Code, `$scout` in Codex). The stage runs as its own interactive discussion; autocoder picks up the file it wrote.

## Never unattended

nlyu-pm needs a person for every decision. `/fix` and `/fix-loop` workers, and any dispatched agent, never run or offer it. A feature issue whose product is undefined gets `needs-design` and waits for an interactive `/brainstorm-issue`.

No install tip is printed when nlyu-pm is missing.

## Install

| Platform | Install | How commands are named |
|---|---|---|
| Claude Code | `/plugin install nlyu-pm --marketplace niancilyu-2/nlyu-pm` | `/nlyu-pm:<name>` |
| Codex | `codex plugin marketplace add niancilyu-2/nlyu-pm`, then install **nlyu-pm** from `/plugins` | `$<name>` |

nlyu-pm does not ship for Droid, Antigravity, Gemini CLI or pi. There, `/brainstorm-issue` can still file an approved PRD that nlyu-pm wrote elsewhere into the repository.

## Maintenance

`tests/test_optional_skills_semantics.sh` checks the nlyu-pm rules:

- The prelude carries the precedence paragraph, the unattended ban, and the detection rule.
- `/brainstorm-issue` offers scout, prototype and PRD in order and files the PRD through the decomposition path.
- `/fix` never runs nlyu-pm and blocks with `needs-design`.
- No worker dispatch list or worker manifest names nlyu-pm.
- Every nlyu-pm skill a command names exists.

`tests/test_needs_design_next_step.sh` checks the helper's output with and without nlyu-pm, that every needs-design surface calls it, and that a parked issue's comment carries the line.

When nlyu-pm adds or renames a stage, update `NLYU_PM_SKILLS` in that test. The integration matches skills by name and does not pin a version; if nlyu-pm moves its output files (`outputs/0N-*.md`) or its PRD status values, update `/brainstorm-issue` Step 2a.
