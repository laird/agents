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
2. It asks at each stage ("Shall I run scout now?"), runs the stage only on an explicit yes (see "How a stage runs" below), and each answer is the person's:
   - **Run scout?** Recommended when the problem, the users, or how much it matters is unclear; skippable when the issue already states the problem and evidence. Writes `outputs/01-discovery.md` and evidence under `.pm/`.
   - **Build a prototype?** Optional, mainly for user-facing flows. Writes `outputs/02-prototype.md` and `outputs/prototype/index.html`.
   - **Write the PRD?** Writes `outputs/03-prd.md` and, after nlyu-pm's independent `prd-reviewer`, `outputs/03-prd-review.md`. It can start from a short intake when the earlier stages were skipped.
3. After each stage autocoder comments on the issue with the files written and their status. The issue keeps `needs-design` until the work is filed.
4. With an approved PRD (its `Status` row begins `ready-for-engineering-review`), autocoder proposes implementation issues: one per requirement (`REQ-###`) or per small group that changes the same files, each with its acceptance criteria (`AC-###`) copied in verbatim, the PRD path and revision, and a `Sub-task of #<parent>` line. They follow the decomposition rules in `fix-decomposition.md` (one agent session each, no file overlap between siblings unless chained with `Depends on:`). The person sees the list first and approves what gets created.
5. The parent gets a parent design note, the decomposition checklist, the `decomposed` label, and loses `needs-design`. It closes when its sub-tasks do.

The acceptance criteria are copied into each issue because `outputs/` and `.pm/` may be untracked or listed in `.gitignore`, and a worker in another worktree cannot read them. autocoder never commits those folders.

nlyu-pm uses `pm-outputs/` instead of `outputs/` when `outputs/` already holds other files, and a PM who ran it in a separate folder gives autocoder the path.

## How autocoder knows it is installed

autocoder treats nlyu-pm as present when any of these holds:

- `nlyu-pm:scout`, `nlyu-pm:prototype` or `nlyu-pm:prd` (Codex: `$scout`, `$prototype`, `$prd`) appears in its available-skills list, the primary signal, as for every other optional skill;
- `nlyu-pm:prd-reviewer` or `nlyu-pm:discovery-reviewer` is among its agent types (Claude Code lists the plugin's reviewers there);
- the person says it is installed.

A PRD nlyu-pm already wrote in the repository is used even when none of these holds.

The secondary check, which every shell surface uses because older versions hide their skills, is `needs-design-next-step.sh --installed`, the one shared helper (in the plugin's scripts) that looks for nlyu-pm in the Claude Code and Codex plugin caches. `AUTOCODER_NLYU_PM=on` or `off` overrides it.

## The next step on every needs-design issue

Wherever autocoder parks or lists a `needs-design` issue, it names what to run next, from `needs-design-next-step.sh <number> [--stage scout|prototype|prd]`:

- nlyu-pm installed: the stage that fits the issue, by name: `nlyu-pm:scout` when the problem or its evidence is unclear, `nlyu-pm:prototype` when the problem is chosen but the user flow is unsettled, `nlyu-pm:prd` when it is ready to specify; and `/brainstorm-issue <number>`, which runs them with you. With no stage given it lists all three with their conditions.
- Not installed: `/brainstorm-issue <number>`.

The surfaces are the comment `add-blocking-label.sh` posts when `/fix` or a `/fix-loop` worker parks an issue, `/list-needs-design`, `/review-blocked` (Explore further), `/brainstorm-issue` when it picks the next issue itself, and `/autocoder-help`. Workers only print the line for the manager; they never run a stage.

## The manager initiates and guides the discussion

Only when nlyu-pm is installed (`needs-design-next-step.sh --installed`) and a person is answering, the manager agent opens the product-definition discussion itself at three moments, and guides it as `skills/autocoder/references/pm-path-guide.md` describes:

- a `needs-design` issue is reported (the `/manager-resume` brief, a worker parking one during `/monitor-workers`, the handoff's blocked list): it opens with `needs-design-next-step.sh --guide <N>`, for example "#N needs product definition before it can be built. Shall I run scout now to ground the problem in evidence, or is the problem clear enough to go straight to a prototype or the PRD?";
- the person brings a new feature idea and no issue exists yet: before filing anything it opens with `--guide-idea`;
- the person asks what to do next, and design work is what blocks progress.

For each stage the manager explains what it produces and why it matters for this issue, asks "Shall I run scout now?", runs it on a yes, then reads and summarises the artifact, raises the questions it surfaced, and proposes the next stage or the breakdown into implementation issues. The person makes every decision: whether to start, which stage, the opportunity, PRD approval, and the final issue list. The manager never advances a stage, approves a PRD, or files issues without explicit agreement. One offer per issue per session: a declined issue is not raised again that session, and the manager offers `/brainstorm-issue <N>` instead.

When nlyu-pm is not installed, none of this happens: the manager never mentions nlyu-pm, its stages or installing it; `needs-design` issues get `/brainstorm-issue <N>` and new ideas go through brainstorming and `/record-issue`, exactly as before. `--guide` then prints the plain `/brainstorm-issue <N>` line and `--guide-idea` prints nothing, so the gate is the one helper.

## How a stage runs

On the person's explicit yes for a stage, autocoder invokes the skill the normal way: the `Skill` tool with `nlyu-pm:scout`, `nlyu-pm:prototype` or `nlyu-pm:prd`, or `$scout` and so on in Codex. The yes always comes first; a stage never runs without one. autocoder then follows the skill's own check-ins and leaves every decision inside it to the person; it never skips one of the skill's decision points.

Versions of nlyu-pm that still mark their skills `disable-model-invocation` hide them from the agent and refuse the call. When the plugin is detected but its skills are not invocable, autocoder says once that this version needs the person to type the command (`/nlyu-pm:scout` in Claude Code, `$scout` in Codex), asks them to type it, and carries on that way. It does not work around the flag.

The person can always run a stage themselves; the manager may mention that, but it is not required.

## Never unattended

nlyu-pm needs a person for every decision. `/fix` and `/fix-loop` workers, any dispatched agent, and a manager with nobody answering (`AUTOCODER_UNATTENDED=1`, `--non-interactive`) never run, offer or initiate it. A feature issue whose product is undefined gets `needs-design` and waits for an interactive `/brainstorm-issue`.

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

`tests/test_needs_design_next_step.sh` checks the helper's output with and without nlyu-pm (including `--guide` and `--guide-idea`, and detection from both caches), that every needs-design and manager surface calls it, that no PM wording appears in any output when nlyu-pm is absent, and that a parked issue's comment carries the line. `tests/test_optional_skills_semantics.sh` checks the guide's behaviours: offer before invoking, explicit agreement, the type-the-command fallback for older versions, summarising the artifact, asking for the decision, and never advancing without agreement.

When nlyu-pm adds or renames a stage, update `NLYU_PM_SKILLS` in that test. The integration matches skills by name and does not pin a version; if nlyu-pm moves its output files (`outputs/0N-*.md`) or its PRD status values, update `/brainstorm-issue` Step 2a.
