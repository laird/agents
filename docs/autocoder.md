# Autocoder: How It Works and How to Use It

*Analyzed against `laird/agents` at `origin/master` commit `63b2a9d7` (`63b2a9d7b08bc7efd657b971ae3482c313c840d9`).*

Autocoder is an autonomous issue-resolution plugin and swarm runtime for AI coding agents. It takes a backlog of software issues—bugs, security findings, dependency updates, and approved enhancements—and drives them from triage through implementation, automated testing, adversarial code review, and landing on your integration branch. Humans stay in control of direction through explicit blocking labels, design gates, and post-merge spot-checks.

---

## 1. Start Here: The Simplest Way to Use Autocoder

You do not need a multi-worker swarm, a merge train, or a custom configuration file to use Autocoder. The smallest working setup is one developer, one repository, and one agent session.

### Minimal Setup (3 Steps)

1. **Install the plugin** (example for Claude Code, the primary platform; Codex, Gemini/Antigravity, Droid, Pi, and Grok are also supported):

   ```bash
   /plugin add-registry https://github.com/laird/agents
   /plugin install autocoder
   /install
   ```

   `/install` walks through installing the project-local stop hook (used by `/fix-loop`) and global parallel-agent helper scripts, asking for approval at each step.

2. **Choose an issue backend** inside your repository:

   ```bash
   /autocoder:set-issue-source
   ```

   Pick **`file`** if you want zero external dependencies (issues live as Markdown files under `.issues/` in the repo) or **`github`** to use GitHub Issues via `gh`. (Jira and Azure DevOps backends also exist in `issues-jira.sh` and `issues-ado.sh`.)

3. **Run your first fix**:

   ```bash
   /autocoder:fix
   ```

   On the very first run, if no merge mode is configured yet, Autocoder prompts you once to choose between **`merge`** (auto-merge verified work to your integration branch and push) or **`pr`** (push the feature branch and open a pull request for human review) and saves that choice to `CLAUDE.md` (or `AGENTS.md`).

### What You Get for Free Out of the Box

With no custom `.autocoder.json` tuning, a single `/autocoder:fix` run gives you the full safety and quality pipeline:

- **Automatic triage and 3-tier priority ordering.** Unprioritized issues get `P0`–`P3` labels before implementation starts. Work is picked in three tiers: operational (`hotfix` or `P0`), then security and currency (`security` or `dependencies`), then everything else—sorted by `P0` → `P3` within each tier (`claim_tiers.py`).
- **Dependency gating and decomposition.** Issues with open `blockedBy` dependencies are skipped until their blockers close (`issue-deps.sh`). Issues too large for one clean attempt are decomposed into 3–8 `subtask` issues with `decomposed` on the parent before any code is written.
- **Branch and worktree isolation.** Each issue runs on its own `feature/issue-<N>` branch. In `merge` mode, landing runs inside a throwaway `git worktree` keyed to the issue so it never clobbers your active working tree (`merge-to-integration.sh`).
- **Mandatory verification and adversarial pre-landing review.** Nothing lands until the regression suite passes on the branch (`BEHAVIOR.md` rule `B01`) and a pre-landing review of the exact rebased `HEAD` records a `pass` with no open `Important` findings (`B05`, `B06`). If review does not converge in 3 rounds, the worker pushes the work to `escalated/review-<N>` and parks it for a human.
- **Explicit human gates instead of silent guessing.** Ambiguous requirements, unsettled designs, architectural risks, or external prerequisites are labeled (`needs-clarification`, `needs-design`, `needs-approval`, `too-complex`, `blocked-external`) with a concrete explanation and parked for you.
- **Built-in model tiering with auto-escalation.** On Claude Code, Autocoder defaults to **Deep** (`opus`) for manager/complex work, **Balanced** (`sonnet`) for standard fixes, and **Fast** (`haiku`) for labels and comments (`pro` / `flash` on Gemini). Workers start at Balanced and escalate to Deep on `P0`/`P1` issues, 5+ file root causes, or after 2 failed attempts.
- **Safe landing with rebase-and-fast-forward and post-merge spot-checks.** `merge-to-integration.sh` takes a per-host lock, rebases onto `origin/<integration>`, gates the combined tree, and pushes. Closed `merge`-mode issues are automatically evaluated by `spot-check-select.sh` (always sampling `P0`/`P1` and security-path changes) so humans can audit a slice after the fact via `/spot-check`.

---

## 2. Goals and Design Philosophy: Why Autocoder Works This Way

### What Autocoder Optimizes For

Autocoder is built around four engineering goals:

1. **Continuous, verified throughput on real backlogs.** Clear bugs, security findings, dependency updates, and well-defined enhancements without requiring a human to shepherd every ticket.
2. **Keep the integration branch green.** Never trade test rigor for speed. Every landed tree must pass the project's verification gate on the exact commit being published.
3. **Human authority without human bottlenecks.** Humans decide product direction, design tradeoffs, and risky changes; agents handle deterministic implementation, testing, rebasing, and landing.
4. **Zero-spend idleness and self-healing operations.** Burn zero LLM tokens when there is no claimable work, and recover mechanically from usage limits, wedged panes, and host reboots.

### Why It Works the Way It Does

Every major architectural pattern in Autocoder traces back to a failure mode observed in real multi-agent runs:

| Design Choice | Why Autocoder Does It This Way |
|---|---|
| **Issue tracker as shared state (no central orchestrator DB)** | Agents run in separate terminal panes, separate worktrees, and sometimes across different CLI providers (Claude, Codex, Grok, Gemini). Storing claims (`working`), merge handoffs (`merging`), holds (`awaiting-integration`), and human gates on the issue tracker means state survives process crashes and host reboots, and humans can inspect or override state directly in GitHub or `.issues/`. |
| **Git worktrees per worker + throwaway worktrees for gates** | Git forbids checking out the same branch in two worktrees at once. Giving each worker a linked worktree (`<repo>-wt-<N>`) isolates edits, while running `merge-to-integration.sh` in a throwaway worktree prevents a detached merge job from colliding with the next issue the worker starts in its own checkout. |
| **Direct landing via host queue or merge train (instead of manual PRs)** | In a multi-worker swarm, opening PRs for every routine fix turns the human into a merge bottleneck. Per-branch solo pushes also race each other (in 938 measured runs, 41% of pushes lost the race and had to re-gate). Serializing landings via a per-host queue—and batching them in a merge train—eliminates push starvation and reduces redundant full-suite gates. Risky paths (`risk.high`) still route to PRs, and `spot-check` samples landed commits for human review. |
| **Pre-LLM shell gate (`/autocoder:gate`) and idle sentinel (`idle-sentinel.sh`)** | Running an LLM prompt every 10–15 minutes just to discover an empty queue wastes tokens and hits usage limits. Pushing queue checks, lock checks, and wake predicates into shell and Python scripts keeps idle cost near zero. |
| **Explicit blocking labels with placeholder rejection** | Agents left alone on ambiguous tickets invent requirements. `add-blocking-label.sh` forces workers to park ambiguous work under a specific label and rejects template strings containing unfilled `[brackets]`, guaranteeing humans get concrete questions rather than vague handoffs. |
| **Formal behavioral spec (`BEHAVIOR.md`) + trace-driven evals** | Prompt-only rules drift as models and harnesses change. Recording 14 numbered behavioral rules (`B01`–`B14`), grading real attempt traces against them, and gating harness edits on both dev and held-out sandbox evals turns prompt engineering into a measurable loop. |
| **Multi-provider and multi-mux portability** | Usage quotas and provider outages happen. Decoupling the workflow from any single CLI or terminal multiplexer lets `quota-failover.sh` swap a rate-limited Claude worker to Codex or Grok on the exact same worktree, branch, and `working` claim. |

---

## 3. Capabilities at a Glance

Autocoder scales smoothly across six layers of capability:

1. **Single-Agent Resolution & Continuous Loops.** One-shot fixes (`/fix`), infinite loops (`/fix-loop`), token-efficient pre-LLM gates (`/gate`, `/dispatch`), and automatic stop-hook fallback for older CLI versions.
2. **Parallel Swarms & Manager Orchestration.** Launch N isolated worktree workers plus a coordinator pane via `start-parallel-agents.sh` across `tmux`, `cmux`, or `herdr`, using Claude, Codex, Gemini, Droid, Pi, or Grok. Supports both `self`-claiming workers and `manager`-routed dispatch, a JSON control plane (`autocoder-ctl.sh`) for external UIs, and an event-driven manager inbox (`manager-watch.sh`, `manager-signal.sh`, `manager-pr-events.sh`).
3. **Serialized Landing & Autonomous Merge Train.** Per-host queued rebase-and-fast-forward (`merge-to-integration.sh`) or a full batching merge-train daemon (`merge-train.py`, `merge-train-run.py`) with `keepReady` optimization (`train_keep.py`), Dependabot/Renovate PR intake (`train_depbot.py`), halving/serial regeneration attribution, binary bisection on red batches, and multi-strategy `landing_proof`.
4. **Security & Dependency Currency.** Multi-ecosystem security scanners (`security-scan.sh` covering GitHub Dependabot, code scanning, secret scanning, npm/pnpm, cargo, pip) and outdated-dependency scanners (`dependency-currency.sh`), prioritized ahead of feature work by `claim_tiers.py`.
5. **Zero-Touch Resilience.** Zero-spend `idle-sentinel.sh` with cross-OS scheduler installation (`crontab`, `systemd --user` timer, macOS `launchd`), `quota-failover.sh` with stale-banner filtering and a 3-switches/hour circuit breaker, `reboot-recover.sh` for post-reboot swarm adoption, plus auth, verdict, progress, and revert watchdogs.
6. **Self-Improvement & Harness Evals.** History retrospectives (`/retro`, `/retro-apply`) and a closed-loop trace-to-eval pipeline (`/analyze-traces` → `/author-evals` → `/run-evals` → `/propose-fix`).

---

## 4. Practical Progression: How to Use Autocoder

### Stage 1: Single-Issue Mode

Start with one issue to verify your test suite, issue backend, and merge mode:

```bash
/autocoder:fix           # Pick the highest-priority claimable issue
/autocoder:fix 42        # Work on a specific issue (#42)
```

### Stage 2: Continuous Single-Worker Loop

Once single-issue runs land cleanly, let one agent work through the queue continuously:

```bash
/autocoder:fix-loop      # Schedules /autocoder:gate on a loop (or uses stop-hook fallback)
/autocoder:stop-loop     # Stops the loop cleanly
```

In Claude Code, `/fix-loop` schedules the slim `/autocoder:gate` command via `/loop` (CronCreate). On each tick, `fix-loop-gate.sh` checks for work in shell/Python; if nothing is claimable, the agent emits `IDLE_NO_WORK_AVAILABLE` and stops immediately without extra tool calls.

### Stage 3: Scaling Up to a Managed Swarm

Run parallel workers in isolated git worktrees alongside a manager pane from your terminal:

```bash
# 3 workers + 1 manager in herdr (or --mux tmux / --mux cmux)
start-parallel-agents.sh 3 --mux herdr --agent claude

# Optional: manager-routed mode (workers idle until manager dispatches /fix <N>)
start-parallel-agents.sh 5 --mux tmux --agent claude --route manager

# Start paused (creates worktrees & panes without pulling issues yet)
start-parallel-agents.sh 3 --mux herdr --agent codex --issue-source github --paused
```

Day-to-day swarm commands:

- `add-worker.sh` / `remove-worker.sh` — scale workers up or down dynamically.
- `join-parallel-agents.sh` — attach to a running tmux swarm.
- `stop-parallel-agents.sh` — kill sessions while keeping worktrees on disk.
- `end-parallel-agents.sh` — tear down sessions and clean up worktrees.
- `/autocoder:monitor-loop` — run `/autocoder:monitor-workers` on a 15-minute cadence in the manager pane.

### Stage 4: Triaging Human Gates and Auditing Landed Work

Run these in a separate session alongside your workers:

- `/autocoder:review-blocked` — interactive CLI walkthrough of issues parked with `needs-clarification`, `needs-design`, `needs-approval`, `too-complex`, or `blocked-external`.
- `/autocoder:review-blocked-gui` — local web UI (`review-blocked-server.py` + `review-blocked-ui.html`) for reviewing blocked issues; pass `--stop` to shut down the server.
- `/autocoder:brainstorm-issue <N>` — resolve a `needs-design` issue into a concrete plan (or delegate to the optional `nlyu-pm` plugin's scout/prototype/PRD flow when installed).
- `/autocoder:spot-check [N]` — review merged commits sampled with the `spot-check` label (mark `ok`, file a follow-up, or revert).
- `/autocoder:list-proposals` and `/autocoder:approve-proposal <N>` — inspect and green-light AI-generated improvement proposals.

### Stage 5: Configuring `.autocoder.json`

`.autocoder.json` lives in the **main worktree root** (all linked worktrees read it from there via `issue-config.sh`). Every field is optional except `issueSource`:

```json
{
  "issueSource": "github",
  "workerModel": "sonnet",
  "managerModel": "opus",
  "fastModel": "haiku",
  "agentPreference": ["claude", "codex", "grok", "gemini", "droid", "pi"],
  "tiers": [
    ["hotfix", "P0"],
    ["security", "dependencies"]
  ],
  "keepOpenOnLandLabels": ["needs-followup"],
  "spotCheck": {
    "securityPaths": ["auth/**", "scripts/security-*.sh"]
  },
  "risk": {
    "high": ["infra/**", ".github/workflows/**"]
  },
  "manager": {
    "eventWatch": true,
    "wakeWindowSeconds": 60
  },
  "train": {
    "integration": "master",
    "readyTip": "named",
    "branchOwnership": "issue",
    "batchStart": 8,
    "batchMin": 2,
    "batchMax": 16,
    "attributeSearch": "halving",
    "keepReady": "on",
    "redMaster": { "label": "red-master", "prefix": "Red master:" },
    "depbot": { "authors": ["dependabot[bot]", "renovate[bot]"] },
    "hooks": {
      "preflight": "...",
      "prepareScratch": "...",
      "regenerate": "...",
      "attribute": "...",
      "selectedTests": "...",
      "readers": "...",
      "imports": "...",
      "landed": "..."
    }
  }
}
```

Precedence for model tiers is: environment variables (`MANAGER_MODEL`, `WORKER_MODEL`, `FAST_MODEL`) → `.autocoder.json` → built-in defaults. `issue-config.sh` treats `.autocoder.json` as authoritative over any inherited `ISSUE_SOURCE` env var so a stale shell variable never routes a repo to the wrong tracker.

---

## 5. Architecture Deep Dive: Repository Layout & Swarm Orchestration

### High-Level System Architecture

```mermaid
flowchart TB
    subgraph Tracker["Shared State: Issue Tracker (GitHub / .issues/ / Jira / ADO)"]
        Q["Open Queue (Tier 1 -> Tier 2 -> Tier 3)"]
        L["Locks & Gates (working, merging, ready-for-review, needs-*)"]
    end

    subgraph Swarm["Swarm on Host (herdr / tmux / cmux)"]
        W1["Worker wt1 (/autocoder:gate -> /fix)"]
        W2["Worker wt2 (/autocoder:gate -> /fix)"]
        WN["Worker wtN (/autocoder:gate -> /fix)"]
        MGR["Manager Pane (/monitor-loop + manager-watch.sh)"]
        INBOX["Manager Inbox (manager-signal.sh / manager-pr-events.sh)"]
        CTL["autocoder-ctl.sh (JSON Control Plane)"]
    end

    subgraph Landing["Serialized Landing Layer"]
        SOLO["Solo Host Queue (merge-launch.sh -> merge-to-integration.sh)"]
        TRAIN["Merge Train Daemon (merge-train-run.py daemon)"]
        SCRATCH["Isolated Scratch / Throwaway Worktree"]
    end

    subgraph Watchdogs["Zero-Spend Watchdogs (cron / systemd / launchd)"]
        IS["idle-sentinel.sh"]
        QF["quota-failover.sh"]
        RR["reboot-recover.sh"]
        AW["worker-auth / verdict / progress watchdogs"]
    end

    Q --> W1 & W2 & WN
    W1 & W2 & WN -->|claim / review / READY| L
    W1 & W2 & WN -->|signals: finished / blocked / verdict-ready| INBOX
    INBOX --> MGR
    MGR -->|nudge / dispatch / monitor| W1 & W2 & WN
    CTL -.->|status / approve / restart / start| Swarm
    L -->|solo merge mode| SOLO --> SCRATCH
    L -->|train mode READY| TRAIN --> SCRATCH
    SCRATCH -->|rebase + gate + push| REMOTE["origin/<integration>"]
    IS -->|wake on work| MGR
    QF -->|swap rate-limited agent| Swarm
    RR -->|adopt/spawn 1 manager| MGR
    AW -->|health & stuck checks| MGR
```

### Repository & Plugin Structure

Autocoder lives in two synchronized trees inside `laird/agents`:

- **`plugins/autocoder/`** — The full plugin package (Claude Code & Grok via `.grok-plugin/plugin.json`):
  - `commands/` — **34** slash-command Markdown specs (`/fix`, `/gate`, `/dispatch`, `/monitor-workers`, `/analyze-traces`, `/propose-fix`, etc.).
  - `scripts/` — **192** shell and Python modules implementing issue backends, swarm management, merge trains, watchdogs, security scans, trace analysis, and eval runners.
  - `hooks/` — `stop-hook.sh` and `stop-hook-wrapper.sh` (fallback loop driver checking task lists, transcript timestamps, and file mtimes against a 5-minute idle window).
  - `BEHAVIOR.md` — Formal 14-rule behavioral specification (`B01`–`B14`) checked by `analyze-traces.py` and verified by `tests/test_behavior_spec.py`.
  - `prompts/trace-judge.v1.md` — Judge prompt for transcript-level behavioral rules (such as `B12`).
  - `skills/autocoder/` — Embedded portable skill tree.
- **`skills/autocoder/`** — Cross-platform skill distribution (Codex, Gemini/Antigravity, Factory Droid, Pi):
  - `SKILL.md`, `GEMINI.md`, `gemini-extension.json`
  - `references/` — **12** focused reference documents moved out of `fix.md` to keep worker context small (`fix-blocking.md`, `fix-decomposition.md`, `fix-triage.md`, `fix-first-run.md`, `model-config.md`, `workflow-map.md`, etc.).
  - `scripts/` — **147** packaged runtime scripts (synced from `plugins/autocoder/scripts/` via `package-plugin-scripts.py`), plus 4 Gemini wrapper scripts (`gemini-autocoder.sh`, `gemini-fix-loop.sh`, `gemini-manage-workers-loop.sh`, `gemini-monitor-loop.sh`).

### Swarm Roles, Manifest, and Event-Driven Manager Inbox

- **Workers (`wt<N>-<project>`).** Each runs in a linked worktree `<repo>-wt-<N>`. Workers follow the **silent-worker rule**: they never send chat pings for startup, idle status, or normal completion; all state transitions go through the issue tracker and signals.
- **Manager (`manager-<project>`).** Runs in the main checkout. On a 15-minute `/monitor-loop` cadence, `/monitor-workers` checks worker health (`worker-idle.sh`, `worker-health.sh`), stale locks, gate efficiency (flagging passes >20 min, targeted selections >150 files, ≥2 re-gates, or 15 min without log writes), verdict watchdogs, and progress watchdogs (`worker-progress-watchdog.sh`).
- **Event-driven Manager Inbox (`#637`–`#641`).** When `manager.eventWatch` is `true`, workers and GitHub PR listeners push hints instead of waiting for the 15-minute poll:
  - `manager-signal.sh <issue> <kind> [detail]` appends `finished`, `blocked`, or `verdict-ready` lines to the manager's inbox.
  - `manager-pr-events.sh` runs `gh event listen --follow` per open issue PR and emits `checks`, `head-changed`, `merge-conflict`, or `state-changed` signals.
  - `manager-watch.sh` tails the inbox and emits `MANAGER_WAKE <subject> <kinds> <detail>`, waking immediately on the first signal for a subject and coalescing subsequent signals within `manager.wakeWindowSeconds` (default 60s).
- **Swarm Manifest & Registration.** `.autocoder/swarm/<session>.json` (managed under a lock by `swarm-manifest-lib.sh` and `swarm-register.sh`) is the single source of truth for which panes and PIDs belong to the swarm. `swarm-register.sh` records `pid`, `pid_start_time`, worktree, branch, and mux pane IDs (`tmuxTarget`, `herdrPane`, `cmuxWorkspace`), and carefully picks the calling agent's own PID rather than a background daemon that inherited `AUTOCODER_MANAGER` (`#534`).
- **Unified Control Plane (`autocoder-ctl.sh`).** Exposes a strict one-JSON-object-per-invocation CLI (`{"ok", "action", "target", "detail"}`) split into per-group modules (`ctl-core.sh`, `ctl-workers.sh`, `ctl-issues.sh`, `ctl-swarm.sh`, `ctl-resume.sh`, `ctl-quota.sh`) so dashboards like `agents-ui` can drive the swarm without pasting raw keystrokes into panes.

---

## 6. Issue Lifecycle, Label Taxonomy, and Backend Abstraction

### Issue & Label State Machine

```mermaid
stateDiagram-v2
    [*] --> Open: Issue created / triaged (P0-P3)
    Open --> Working: Worker claims (+working)
    Open --> Decomposed: Too large (+decomposed, creates 3-8 subtasks)

    Working --> Blocked: Ambiguous / risky / 3 failed reviews
(-working, +needs-* / too-complex / blocked-external)
    Blocked --> Open: Human resolves & removes blocking label

    Working --> Merging: Solo merge mode handoff
(-working, +merging)
    Working --> Ready: Merge train mode
(posts READY comment + branch@sha)

    Merging --> AwaitingIntegration: Parked on red base / conflict
(-merging, +awaiting-integration)
    Merging --> Closed: Gate passes & pushes
(-merging, close, spot-check-select)
    Merging --> Open: Requeued on transient/conflict failure

    Ready --> Closed: Merge train lands & proves commit
(closes issue, deletes branch)
    Ready --> Open: Partial slice (close-on-land=false)
or returned on red batch / attribution
    Ready --> AwaitingIntegration: keepOpenOnLandLabels parks after landing

    AwaitingIntegration --> Closed: main-sentinel confirms landing
    AwaitingIntegration --> Open: Requeued for worker rework
```

### Complete Label Taxonomy

| Category | Labels | Role in the Workflow |
|---|---|---|
| **Priority** | `P0`, `P1`, `P2`, `P3` | Assigned during triage phase. Within a tier, `P0` runs before `P3`. |
| **Priority Tiers** | `hotfix`, `security`, `dependencies` | `claim_tiers.py` ranks Tier 1 (`hotfix`, `P0`) ahead of Tier 2 (`security`, `dependencies`), ahead of Tier 3 (everything else). Inside a tier, an explicit tier label beats a priority-only label (so `hotfix` + `P2` beats a plain `P0`). |
| **Type** | `bug`, `enhancement`, `proposal` | Bugs rank before enhancements within the same tier. `proposal` issues are AI-generated ideas and are **never** auto-implemented until a human removes `proposal`. |
| **Lifecycle / Locks** | `working`, `merging`, `awaiting-integration`, `ready-for-review` | Concurrency locks and landing states. `working` must only be released on a terminal outcome (`B04`, `B13`). |
| **Human Gates** | `needs-clarification`, `needs-design`, `needs-approval`, `too-complex`, `blocked-external`, `future` | Excludes the issue from autonomous claiming until a human intervenes. `add-blocking-label.sh` auto-creates these labels and posts structured guidance. |
| **Decomposition** | `decomposed`, `subtask` | `issue-fns.sh` filters out `decomposed` parents from the claimable queue so workers only pick up the `subtask` children. |
| **Review & Post-Land** | `spot-check`, `needs-review-focus`, custom `keepOpenOnLandLabels` | `spot-check` marks closed commits sampled for human audit; `needs-review-focus` flags oversized finished diffs; `keepOpenOnLandLabels` parks a landed issue instead of closing it. |

### Issue Backend Abstraction

All scripts call `issue-fns.sh`, which dispatches to the configured backend:

- **GitHub (`issues-gh.sh`).** Uses `gh` CLI against GitHub Issues. Claims are label additions; because GitHub has no atomic compare-and-swap on labels, `claim-issue.sh` and `claim-takeover-fns.sh` enforce claim windows and dead-owner takeover rules.
- **Local File Backend (`issues-file.py`).** Stores issues in `.issues/{open,working,blocked,closed}/NNN.md` inside the **main worktree** (shared by all linked worktrees). Uses `fcntl.flock` on the file descriptor for read-modify-write safety and POSIX atomic `rename(2)` between bucket directories—the directory location is authoritative over frontmatter `status`. Supports native `blocked_by:` dependency links (`link`), lifecycle verbs (`handoff`, `park`, `escalate`, `requeue`), and `import-from-gh` / `export-to-gh`.
- **Jira (`issues-jira.sh`) and Azure DevOps (`issues-ado.sh`).** Implement the same `issue_*` interface with dedicated smoke-test scripts.

Two policies live centrally in `issue-fns.sh` rather than inside individual backends: filtering out issues with unmet `blockedBy` dependencies (`issue-deps.sh`) and filtering out `decomposed` parents.

---

## 7. Worker Execution & Pre-Landing Review Loop

When a worker ticks via `/autocoder:gate`, `fix-loop-gate.sh` writes a worktree-private plan JSON (path resolved by `work-plan.sh`, checked so two worktrees never share a plan file) and exits with:
- `0` (work available) with `phase` set to `triage`, `fix`, `enhance`, or `regression` (plus `resume: true` if this worktree already owns an in-flight issue).
- `1` (idle) — emits `IDLE_NO_WORK_AVAILABLE` (or `COMPACT_REQUESTED` if waiting for context compaction).
- `2` (config error) — emits `GATE_CONFIG_ERROR`.

For a `fix` or `enhance` phase, `/autocoder:fix` drives a strict sequence:

1. **Claim & Complexity Check.** Claim the issue (`+working`), create `feature/issue-<N>`, and test whether the issue fits one clean attempt. If it fails the complexity test, decompose it into 3–8 `subtask` issues, add `decomposed` to the parent, release the claim, and exit. Size splitting happens **only here**, before implementation; finished work that runs large is published with `needs-review-focus` rather than split retroactively.
2. **Touches & Implementation.** Record expected touched areas via `touches-set.sh` (so sibling workers and planners have visibility), implement the fix, and commit with `#N: ...` (never `Fix #N`, because GitHub auto-closing keywords close the issue before the merge gate reports).
3. **Verify Before Claiming (`B01`).** Run the project's regression suite on the branch.
4. **Trial Rebase (`B08`).** Rebase onto `origin/<integration>` immediately before review so the reviewer sees the exact tree that will land.
5. **Pre-Landing Review Gate (`B05`, `B06`).** Invoke the configured code review skill (with precedence: `pstack:interrogate` → `compound-engineering:ce-code-review` → `superpowers:requesting-code-review` → inline review). Every `Important` finding must be fixed or answered before landing. If the review does not converge in **3 rounds**, the worker pushes the branch to `escalated/review-<N>`, posts the open findings, parks the issue, and releases `working`.
6. **Review Digest & Landing Handoff.** Render the mandatory review digest (Intent, Where to look, Verification, Not verified / confidence, plus Why net growth if insertions exceed 3× deletions and 200 lines). If the diff touches a `risk.high` glob (or `MERGE_MODE=pr`), open a PR. Otherwise either launch a detached solo merge job (`merge-launch.sh` → `merge-to-integration.sh --own-issue`) or bank a `READY` comment naming `<branch>@<sha>` on `origin/<integration> <base-sha>` for the merge train.

---

## 8. The Merge Train & Gate

Autocoder supports two serialized landing mechanisms:

1. **Per-host queued solo landing (`merge-to-integration.sh`).** Each worker launches a detached job that acquires an `flock` (`AUTOCODER_MERGE_QUEUE=1` queues the whole gate; `push` queues only the push window; `0` disables queuing), creates a throwaway git worktree, rebases onto `origin/<integration>`, runs the regression gate, and pushes fast-forward. A first rebase conflict returns to the worker (`B02`); a repeat escalates (`B03`).
2. **The Merge Train (`merge-train.py` + `merge-train-run.py`).** Built for multi-worker swarms where per-branch landings cause constant rebase churn, generated-file conflicts, and red integration branches. Workers bank `READY` branches; the train daemon assembles up to `batchStart` (default 8, adaptive between `batchMin` 2 and `batchMax` 16) clean branches onto a single `train/<UTC>-<n>` branch, runs project regeneration once, gates the combined tree once through `merge-to-integration.sh`, and publishes once.

### Merge Train Cycle, Attribution & Bisection Flow

```mermaid
flowchart TD
    TICK["Daemon Tick (merge-train-run.py daemon)"] --> LEASE["Acquire flock Lease + Run hooks.preflight"]
    LEASE --> FETCH["Fetch origin/<integration> + Classify READY Queue"]
    FETCH --> HOLDS["Tell once-per-tip holds:
conflict (+nudge worker), train-conflict,
regenerate-only, tip-moved, foreign-branch"]
    FETCH --> PLAN["Plan up to adaptive batch limit
(real scratch merges so git merge drivers run)"]
    PLAN --> ASSEMBLE["Assemble train/<UTC>-n + Run hooks.regenerate once"]
    ASSEMBLE -->|Regen fails| REGEN_ATTR["Attribute Regen Failure
(halving ~log2(N)+2 or parallel serial)
Return culprits -> re-assemble rest"]
    ASSEMBLE -->|Regen ok| GATE["Run Gate (merge-to-integration.sh)"]

    GATE -->|Green + pushed| PROOF["Verify landing_proof per member
(ancestor / patch / content / rows / duplicate-add)"]
    PROOF --> CLOSE["Close issues (or keep open on partial-slice /
keepOpenOnLandLabels), close depbot PRs,
delete branches, run hooks.landed"]

    GATE -->|INFRASTRUCTURE / FLAKY| REGATE["Re-gate same set (no blame)
Else return all to queue unfaulted"]
    GATE -->|EMPTY landing| EMPTY["Terminal: mark 'landed nothing'
Drop at tip, no bisection"]
    GATE -->|Red gate| ATTR{"Does failure log/hook
name specific members?"}

    ATTR -->|Yes| HOLD["Return named culprits to owners
Re-gate remaining members"]
    ATTR -->|No| BISECT["Binary Bisection:
Gate first half -> green half lands immediately,
other half splits without re-gating;
red half splits, unjudged half gates"]
    BISECT -->|Single red member| RETURN["Return culprit to owner with log"]
```

### Modular Architecture of the Merge Train

The merge train is split into a clean library + runner hierarchy under `plugins/autocoder/scripts/`:

- **`train_lib.py`** (CLI: `merge-train.py`) — Queue reading, `pick-ready`, overrides, classification, branch-ownership checks, `landing_proof`, and scratch-directory security guards.
- **`train_keep.py`** — Implements `keepReady` (`#583`). Decides whether a `READY` recorded on base commit `B` is still valid after `master` advances to `M` (saving a full re-bank). All four conditions must hold: (1) `D` (files changed in `B..M`) is disjoint from `F` (branch files), `S` (selected tests), and `R` (one-hop readers/imports); (2) `D` touches no `GLOBAL_PATHS` (lockfiles, CI configs, `.autocoder.json`, test harness configs); (3) `B` is an ancestor of `M` and the remote tip still matches; (4) `M` is within `maxBehind` commits (default 200) and `maxAgeDays` (default 3). Configured hooks fail closed; `keepReady` is off unless explicitly enabled, and the train still gates the assembled tree in full.
- **`train_depbot.py`** — Scans open PRs from configured bot authors (Dependabot, Renovate), creates/tracks issues with `<!-- depbot-pr <n> -->`, posts properly formatted `READY` lines with `stack:` ownership, and closes the bot PR with the landed SHA upon landing.
- **`train_run.py`** (CLI: `merge-train-run.py`) — Composes 11 focused modules:
  - `train_run_config.py` (`RunConfig`), `train_run_core.py` (`State`, lease, `gate.pid`, signal handling, pending tracker writes), `train_run_cycle.py` (`Cycle` spine), `train_run_plan.py` (preflight, fill wait, planning, re-attach), `train_run_regen.py` (regeneration + `halving`/`serial` attribution), `train_run_gate.py` (gate execution & log judging), `train_run_attribution.py` (evidence ladder & bisection), `train_run_landing.py` (publish, close-out, `landed` hook), `train_run_notices.py` (once-per-tip tells & conflict nudges), `train_run_ci.py` (CI verdict checks), and `train_run_daemon.py` (self-launching daemon loop).

### Key Safety & Correctness Invariants in the Merge Train

- **Five-tier `landing_proof`.** Before closing a member issue, `train_lib.landing_proof` proves the member's work is in the landed commit via `ancestor`, `patch` (rebase), `content` (squash/merge-tree with merge drivers), `rows` (line-order-only differences in merge-driver-owned files), or `duplicate-add` (only at publish close-out, when two members in the same train added identical lines folded into one copy).
- **Partial slices & keep-open landings.** A `READY` containing `::autocoder::close-on-land=false::` on its own line lands the slice, removes `working`/`merging`, and leaves the issue open for the next slice (`#600`). An issue carrying any label in `keepOpenOnLandLabels` is parked instead of closed (`#532`).
- **Live-gate survival across daemon restarts (`#558`, `#559`).** `daemon --stop` waits for any in-flight gate to finish. Even on `SIGTERM`/`SIGINT`, the gate continues in its own process group (`gate.pid`), and the next daemon instance re-attaches, reads the gate's verdict from git and its log, and closes out the cycle once without double-gating.
- **Scratch & state security guards (`#592`, `#596`).** Default scratch and state directories live in per-user state storage rather than predictable `/tmp` paths. `train_lib.py` refuses any state or scratch directory that is a symlink or owned by another user, and reseeds (or fails) a seeded scratch copy if any entry inside it is not owned by the current user.

---

## 9. Resilience, Watchdogs, and Operations

Autocoder treats unattended operation as a first-class engineering problem:

- **Zero-Spend Idle Sentinel (`idle-sentinel.sh`).** Replaces the LLM manager whenever the swarm goes quiescent. Polls at zero token cost and spawns a manager only when a mechanical wake predicate fires (claimable issues, unmerged work, or a `.autocoder/wake` trigger). Uses the swarm manifest (`pid` + `pid_start_time` + `AUTOCODER_MANAGER` env marker) as the sole source of truth for manager liveness.
- **Cross-OS Idempotent Scheduling (`--ensure`).** `idle-sentinel.sh --ensure`, `quota-failover.sh --ensure`, and `worker-auth-watchdog.sh --ensure` probe the host and install exactly one scheduler without stacking duplicates:
  - `crontab` on Linux hosts with a running cron daemon;
  - `systemd --user` timers (with a `loginctl enable-linger` hint) on Linux without cron;
  - `launchd` LaunchAgents under `$HOME/Library/LaunchAgents` on macOS.
  - `--loop` refuses to start if a scheduler is already installed.
- **Quota Failover (`quota-failover.sh`).** Reads terminal pane text directly across `herdr`, `tmux`, and `cmux` to catch usage-limit banners and dialogs (ignoring GitHub API rate-limit messages). Switches workers via `restart-worker.sh` to the next usable provider in `agentPreference` order (`claude, codex, grok, gemini, droid, pi`), preserving the worktree, branch, uncommitted files, and `working` claim. Includes three hardened safeguards (`#590`, `#643`, `#644`):
  1. **Stale-banner rejection** — a dialog whose parsed reset time is already in the past is not treated as a new limit.
  2. **Once-per-limit tracking** — keyed on the reset window so an already-switched pane is never re-switched on the same banner.
  3. **Circuit breaker** — stops switching a pane after 3 switches in an hour and logs `BREAKER`.
  - Never clicks "Add funds" or auto-approves tool-permission consent dialogs.
- **Reboot Recovery (`reboot-recover.sh`).** Discovers swarms from linked `<repo>-wt-*` worktrees and restored `herdr` panes, skips swarms marked `paused` or `stopped`, and ensures **exactly one** manager wakes per swarm (prompting the restored manager pane if unambiguous, or spawning one via `idle-sentinel.sh --once` under `tmux`). The resumed manager then adopts or spawns workers for every worktree using `worktree-issue.sh`.
- **Specialized Health Watchdogs.** `worker-auth-watchdog.sh` (detects logged-out agent panes across the host), `worker-verdict-watchdog.sh` (catches workers that stopped without noticing a pre-check verdict), `worker-progress-watchdog.sh` (flags workers burning turns without forward progress), and `revert-breaker.sh` / `revert-rate.sh` (monitors landing regressions).

---

## 10. Commands, Skills, and Self-Improvement Loops

### Reference: All 34 `/autocoder:*` Commands

| Category | Commands |
|---|---|
| **Setup & Help** | `/install`, `/set-issue-source`, `/autocoder-help`, `/migrate-issues-layout` |
| **Issue Management** | `/record-issue`, `/list-issues`, `/show-issue`, `/update-issue`, `/close-issue` |
| **Worker Execution** | `/fix`, `/fix-loop`, `/gate`, `/dispatch`, `/stop-loop` |
| **Human Triage & Design** | `/review-blocked`, `/review-blocked-gui`, `/brainstorm-issue`, `/list-needs-design`, `/list-needs-feedback`, `/list-proposals`, `/approve-proposal` |
| **Swarm Management** | `/monitor-workers`, `/monitor-loop`, `/manager-handoff`, `/manager-resume` |
| **Quality & Auditing** | `/full-regression-test`, `/improve-test-coverage`, `/spot-check` |
| **Self-Improvement & Evals** | `/retro`, `/retro-apply`, `/analyze-traces`, `/author-evals`, `/run-evals`, `/propose-fix` |

### The Closed-Loop Self-Improvement Pipeline

Autocoder includes two feedback loops that improve the harness itself from real operational data:

1. **History Retrospective (`/retro` → `/retro-apply`).** Analyzes the history log, git log, and issue tracker to write 3–5 evidence-backed workflow recommendations into `IMPROVEMENTS.md`. After human approval, `/retro-apply` applies them to the protocol files.
2. **Trace-to-Eval Harness Improvement (`#395`):**
   - **`/analyze-traces [since] [until]`** — `trace-build.py` assembles one trace per issue attempt from fix-loop ledgers; `analyze-traces.py` grades each attempt against the 14 rules in `BEHAVIOR.md` (using deterministic signals plus `prompts/trace-judge.v1.md` for transcript-only rules) and writes `docs/reports/traces/<date>-findings.md`.
   - **`/author-evals [findings.json] [N]`** — `eval-author.py` scaffolds a **dev** and a **held-out** sandbox evaluation case under `.autocoder/evals/` for each of the top `N` recurring failure classes.
   - **`/run-evals [dev|heldout|all|confirm]`** — `eval-run.py` runs each case in a fresh sandbox repository with a file issue backend, grades the resulting trace, and tracks pass rates per harness commit.
   - **`/propose-fix <finding>`** — Proposes one harness change for a finding and uses `eval-decide.py` to **keep it only when both the dev and held-out evaluations improve**, preventing overfitting to individual trace bugs.

---

## 11. Architectural Tradeoffs and Known Rough Edges

An honest read of the codebase at `63b2a9d7` highlights several real tradeoffs worth knowing before operating Autocoder at scale:

- **Documentation lags rapid code evolution.** The core scripts move quickly—for example, `plugins/autocoder/README.md` still describes merge trains as an unscripted manager procedure, even though `train_lib.py`, `train_keep.py`, `train_depbot.py`, and the 11 `train_run_*.py` modules now form a full self-launching merge-train daemon documented in `scripts/README-merge-train-run.md`. When in doubt, treat `scripts/`, `BEHAVIOR.md`, and `tests/` as authoritative.
- **Large Bash + Python surface area.** `plugins/autocoder/scripts/` holds 192 scripts mixing Bash and Python, and command Markdown files repeat a `SCRIPT_DIR` discovery block so they work across repo checkouts, Claude plugin caches, and Grok plugin directories. Recent fixes (such as `jq 1.6` variable naming in `#643`, POSIX-mode terminal checks and `setsid` SSH askpass prevention in `#631`, and capturing `git worktree list` before `grep -m1` to avoid `SIGPIPE` under `set -o pipefail`) illustrate the operational care required to keep shell plumbing portable.
- **Dual-tree synchronization.** `plugins/autocoder/scripts/` (192 files) and `skills/autocoder/scripts/` (147 files) must be kept aligned through `package-plugin-scripts.py`; new scripts must be explicitly referenced or packaged so non-Claude platforms receive them (as seen in `#641`).
- **Provider sandboxes and shared git metadata.** Linked git worktrees share `.git/worktrees/` in the main repo. Sandboxed agents (such as Codex sandboxes) can sometimes update refs while being blocked from writing a linked worktree's index, causing branch creation to fail until sandbox permissions match the worktree layout.
- **Tracker eventual consistency and rate limits.** Using GitHub Issues as a state machine exposes the swarm to API rate limits and eventual-consistency lag (comments or label writes that succeed at the server but are not yet visible on the next read). The merge train mitigates this with a persistent pending-write read-back queue (`#529`), and quota failover enforces a strict per-pane circuit breaker (`#590`) so a misbehaving loop cannot spam closed issues or exhaust API quota.
