# Agent Protocols

This repo gives AI coding agents (Claude Code, Codex, Gemini, Droid and others) two plugins: ready-made workflows they follow to take on larger pieces of software work with less hand-holding. You install a plugin into your agent, run one of its commands in your project, and the agent works through the job step by step, testing as it goes and leaving a record of what it did (reports, plans, commits and issue comments).

The two plugins answer different questions.

### Modernize: "This codebase is out of date. Bring it up to standard."

Use Modernize when you have software that works but has fallen behind: an old framework version, dependencies that are no longer supported, known security vulnerabilities, thin tests or missing documentation. It upgrades that software until it is well tested, secure, documented, and running on current, well-supported dependencies.

It runs as a project in four stages:

1. **Assess** (`/assess`): inspect the codebase and report what is outdated, risky or missing, and whether modernizing is worth it.
2. **Plan** (`/plan`): turn the assessment into a phased plan with estimates and risks.
3. **Modernize** (`/modernize`): carry out the plan with a team of specialist agents (architect, coder, tester, security, documentation, and a coordinator), with quality gates between phases so nothing moves on while tests fail.
4. **Retro** (`/retro`, then `/retro-apply`): review how it went and feed the lessons back into the process.

It suits teams facing a framework upgrade (such as old .NET, Node.js, Python or Java versions), a language or platform migration, or a security clean-up of an older application.

### Autocoder: "We have a backlog. Work through it."

Use Autocoder when you have a list of issues (in GitHub, Jira, Azure DevOps, or a plain file) and want agents to work through it. One agent, or a swarm of them working in parallel, picks up issues in priority order: it fixes each one, tests it, has it reviewed, and merges it. When the backlog is empty it keeps going: it runs the full test suite and files new issues for any failures, improves test coverage, and writes proposals for improvements, which wait for a human to approve before any work starts.

You stay in charge. Anything an agent cannot decide on its own, such as an unclear requirement, a design choice or a risky change, is labelled and parked for you rather than guessed at.

It suits a team or solo developer with more well-defined issues than time, who wants steady progress on bugs and small features while keeping a human in the loop on direction.

How Autocoder works and how to use it: [docs/autocoder.md](docs/autocoder.md). Interactive guide: [Autocoder Guide](https://autocoder-guide-wydk.pages.grok.bot/).

### Which one do I want?

| If you want to… | Use |
|---|---|
| Upgrade an old application to current frameworks, dependencies and security standards | **Modernize** |
| Work through an existing issue backlog, then keep finding and fixing problems | **Autocoder** |
| Both: modernize first, then keep it healthy | Modernize, then Autocoder |

Each plugin's commands and full documentation are under [Plugins](#plugins) below. The two plugins can be installed independently or together. They started as .NET migration tooling and now work with any language. The repo is mainly maintained for personal use. It is tested on Linux, macOS and WSL. Native Windows is not supported.

## Start here

Pick your platform and follow that install section.

| I'm using… | Go to |
|---|---|
| **Claude Code** (primary, most complete) | [Claude Code](#claude-code) |
| **OpenAI Codex CLI** | [Codex](#codex) |
| **Droid (Factory)** | [Droid (Factory)](#droid-factory) |
| **Gemini CLI** or **Antigravity** | [Antigravity and Gemini CLI](#antigravity-and-gemini-cli) |
| **Grok** | [Grok](docs/GROK.md) |
| **Pi** | [Directory guide](#directory-guide) and `scripts/pi-*.sh`; see [pi.dev](https://pi.dev) |
| **OpenCode** | [docs/OPENCODE.md](docs/OPENCODE.md) |

Swarm runbooks: [Claude](docs/swarm-quickstart-claude.md), [Gemini](docs/swarm-quickstart-gemini.md), [Codex](docs/swarm-quickstart-codex.md), [Droid](docs/swarm-quickstart-droid.md), [Grok](docs/swarm-quickstart-grok.md). Remote swarms: [docs/remote-swarm.md](docs/remote-swarm.md). To watch a swarm, or any other agents, as a village: [Watch your agents in the village](#watch-your-agents-in-the-village).

## Directory guide

| Platform | Directory | Documentation |
|---|---|---|
| Claude Code | `.claude-plugin/` and `plugins/` | [docs/CLAUDE-CODE.md](docs/CLAUDE-CODE.md) |
| Antigravity | `.agent/` | [docs/ANTIGRAVITY.md](docs/ANTIGRAVITY.md) |
| Gemini CLI skill extensions | `skills/` (each skill has `gemini-extension.json` and `GEMINI.md`) | [skills/autocoder/README.md](skills/autocoder/README.md), [skills/modernize/README.md](skills/modernize/README.md) |
| Codex | `.agents/plugins/`, `codex-plugins/`, `skills/`, `scripts/` | [docs/CODEX.md](docs/CODEX.md) |
| Droid (Factory) | `.factory/` and `.factory-plugin/` | [docs/DROID.md](docs/DROID.md) |
| **Grok** | the Claude marketplace, plus `plugins/*/.grok-plugin/plugin.json` | [docs/GROK.md](docs/GROK.md) |
| Pi | `.pi/` (`prompts/`, `skills/`) and `scripts/pi-*.sh` | [pi.dev](https://pi.dev) |
| OpenCode | `agents/` | [docs/OPENCODE.md](docs/OPENCODE.md) |
| Improve skill (all platforms) | `skills/improve/` | [skills/improve/SKILL.md](skills/improve/SKILL.md) |

## Installation

### Claude Code

The current Claude Code command is `/plugin marketplace add`, not `/plugin add marketplace`. Official docs: [Install plugins](https://code.claude.com/docs/en/plugins/install).

In a Claude Code session:

```text
/plugin marketplace add laird/agents
/plugin install modernize@plugin-marketplace
/plugin install autocoder@plugin-marketplace
```

`plugin-marketplace` is the `name` in `.claude-plugin/marketplace.json`. From a shell (Claude Code 2.1+):

```bash
claude plugin marketplace add laird/agents
claude plugin install modernize@plugin-marketplace
claude plugin install autocoder@plugin-marketplace
```

After install, slash commands include:

- **modernize:** `/assess`, `/plan`, `/modernize`, `/retro`, `/retro-apply`, `/modernize-help`
- **autocoder:** `/install`, `/set-issue-source`, `/fix`, `/fix-loop`, `/monitor-workers`, `/review-blocked`, `/autocoder-help`, and more: the full list, grouped by job, is under [Plugin 2: Autocoder](#plugin-2-autocoder)

Optional companions (not required):

```text
/plugin install superpowers
/plugin install quint
/plugin marketplace add michael-denyer/pstack-claude
/plugin install pstack@pstack-claude
```

When those are present, `/fix` can invoke them. When they are not, the workflow still runs. pstack install for other CLIs is in [docs/PSTACK.md](docs/PSTACK.md). With the [nlyu-pm](https://github.com/niancilyu-2/nlyu-pm) product-management plugin installed, `/brainstorm-issue` offers its scout, prototype and PRD stages on a feature issue and files the approved PRD as implementation issues: [docs/NLYU-PM.md](docs/NLYU-PM.md).

### Codex

```bash
bash scripts/install-codex.sh /path/to/target-repo

# One autocoder pass, then a continuous loop and a manager monitor
bash scripts/codex-autocoder.sh fix
bash scripts/codex-fix-loop.sh
bash scripts/codex-monitor-loop.sh 15

# Swarm (tmux by default; pass cmux to override)
bash scripts/start-parallel-codex.sh 3
```

There is no `scripts/codex-stop-loop.sh`. While a loop is running, stop it by creating the stop file it watches (each loop deletes that file on startup). Paths are relative to the git toplevel:

```bash
touch .autocoder/loops/codex-fix-loop.stop   # ends scripts/codex-fix-loop.sh
touch .codex/loops/monitor-loop.stop         # ends scripts/codex-monitor-loop.sh
```

The fix loop checks during its sleep. The monitor loop checks at the start of the next interval, so a stop file created during `sleep` waits out the current interval. Ctrl-C stops a loop in the foreground.

Codex-oriented skills live in `skills/autocoder/` and `skills/modernize/`. Shell aliases: source [scripts/codex-shell-aliases.sh](scripts/codex-shell-aliases.sh) for `startct`, `startcc`, `joinct`, and `joincc`.

A `/plugin add marketplace …` command does not apply to the Codex CLI; that was Claude Code syntax (and the old form of it).

### Droid (Factory)

```bash
droid plugin marketplace add https://github.com/laird/agents
droid plugin install modernize@plugin-marketplace
droid plugin install autocoder@plugin-marketplace

# Or copy assets into a target repo
bash scripts/install-droid.sh /path/to/target-repo

bash scripts/droid-autocoder.sh fix
bash scripts/droid-fix-loop.sh
bash scripts/droid-monitor-loop.sh 15
bash scripts/droid-start-parallel.sh tmux 3
```

There is no `scripts/droid-stop-loop.sh`. `scripts/droid-fix-loop.sh` and `scripts/droid-monitor-loop.sh` repeat until the process exits, so stop them with Ctrl-C or by killing the process. Install and command reference: [docs/DROID.md](docs/DROID.md) and [docs/DROID-INSTALL.md](docs/DROID-INSTALL.md). Aliases: [scripts/droid-shell-aliases.sh](scripts/droid-shell-aliases.sh).

### Grok

Grok CLI (Grok Build) installs this repository's Claude Code marketplace. `--trust` is required so the plugin's commands and hooks load.

```bash
grok plugin marketplace add laird/agents
grok plugin install autocoder --trust
grok plugin install modernize --trust
```

Start a new Grok session, then run `/fix`, `/fix-loop`, or `/monitor-loop` (bare names; Grok does not use the `autocoder:` prefix). Swarm:

```bash
start-parallel 3 --mux herdr --agent grok
# aliases: startgrt (tmux), startgrc (cmux), startgrh (herdr)
```

Headless loop: `bash scripts/grok-fix-loop.sh`. Full guide: [docs/GROK.md](docs/GROK.md) and [docs/swarm-quickstart-grok.md](docs/swarm-quickstart-grok.md). A Grok Bot supervises a herdr swarm from outside the panes: [docs/GROK-BOT.md](docs/GROK-BOT.md).

### Antigravity and Gemini CLI

The default git branch is `master`, not `main`. This one-liner failed with 404 when it pointed at `…/main/scripts/install.sh`:

```bash
# from your project's root; needs git
curl -sSL https://raw.githubusercontent.com/laird/agents/master/scripts/install.sh | bash
```

The script sparse-clones the repository and copies `.agent/` into the current directory. With no TTY, the idle-sentinel prompt is skipped. The overwrite prompt is not skipped: if `.agent/` already exists, `read` fails and the script exits. A safer equivalent, from a directory where a checkout named `agents` should land (`git clone` uses the repository name):

```bash
git clone https://github.com/laird/agents.git
cp -r agents/.agent /your/project/
# or: ln -s /path/to/agents/.agent /your/project/.agent
```

Gemini CLI skill packaging (not Codex-specific) is the `gemini-extension.json` and `GEMINI.md` files under `skills/autocoder/` and `skills/modernize/`.

### Shell aliases for swarms

```bash
bash /path/to/agents/scripts/install-shell-aliases.sh        # auto-detect installed CLIs
bash /path/to/agents/scripts/install-shell-aliases.sh --all
source ~/.zshrc   # or ~/.bashrc
```

| Agent | tmux | cmux | Alias file |
|---|---|---|---|
| Claude Code | `startclt` | `startclc` | [claude-shell-aliases.sh](scripts/claude-shell-aliases.sh) |
| Codex | `startct` | `startcc` | [codex-shell-aliases.sh](scripts/codex-shell-aliases.sh) |
| Gemini (Antigravity) | `startgt` | `startgc` | [gemini-shell-aliases.sh](scripts/gemini-shell-aliases.sh) |
| Droid (Factory) | `startdt` | `startdc` | [droid-shell-aliases.sh](scripts/droid-shell-aliases.sh) |
| Grok CLI | `startgrt` | `startgrc` | [grok-shell-aliases.sh](scripts/grok-shell-aliases.sh) |

Example: `startclt 3` starts one manager and three Claude workers in tmux.

Those `start*` aliases run `start-parallel`, which is `plugins/autocoder/scripts/start-parallel-agents.sh`. `/install`, `scripts/install-codex.sh`, and `scripts/install-droid.sh` symlink it to `~/.local/bin/start-parallel`. `scripts/install-shell-aliases.sh` only appends `source` lines.

## Plugins

### Plugin 1: Modernize

Complete modernization workflow with multi-agent orchestration. See the [Modernize README](plugins/modernize/README.md) for full documentation.

**Get help:** `/modernize-help`

**Commands:** `/assess`, `/plan`, `/modernize`, `/retro`, `/retro-apply`

**Quick Start:** `/assess` → `/plan` → `/modernize` → `/retro` → `/retro-apply`

---

### Plugin 2: Autocoder

Autonomous issue resolution (GitHub, Jira, Azure DevOps, or file-backed trackers) with intelligent testing, quality automation, multi-agent swarm support, and human-in-the-loop proposal system. See the [Autocoder README](plugins/autocoder/README.md) for full documentation, [docs/autocoder.md](docs/autocoder.md) for how the system works and how to use it, and the interactive [Autocoder Guide](https://autocoder-guide-wydk.pages.grok.bot/).

**Get help:** `/autocoder-help`

**Commands:**

| Job | Commands |
|---|---|
| Set up | `/install`, `/set-issue-source` (GitHub, file, Jira or Azure DevOps), `/migrate-issues-layout` (old flat `.issues/` to the four-folder layout) |
| Work issues | `/fix` (one issue by number, or the priority queue without one), `/fix-loop` and `/stop-loop` (run continuously), `/gate` and `/dispatch` (the loop's per-tick check; `/dispatch` puts the check on a cheaper model) |
| Run a swarm | `/monitor-workers`, `/monitor-loop`, `/manager-handoff`, `/manager-resume` |
| Manage issues | `/list-issues`, `/show-issue`, `/record-issue`, `/update-issue`, `/close-issue`, `/brainstorm-issue` |
| Decisions for a person | `/review-blocked`, `/review-blocked-gui` (the same review in a local web page), `/list-needs-design`, `/list-needs-feedback`, `/list-proposals`, `/approve-proposal`, `/spot-check` (look over a sample of auto-merged work) |
| Testing | `/full-regression-test`, `/improve-test-coverage` |
| Improve the agents | `/retro`, `/retro-apply`, `/analyze-traces`, `/author-evals`, `/run-evals`, `/propose-fix` (see [Self-improvement](#self-improvement)) |

**Quick Start:**
```bash
/fix              # Fix highest priority issue
/install          # One-time setup for continuous mode
/fix-loop         # Run continuously (single agent)
```

**Swarm (parallel workers):**
```bash
# 1 manager (opus) + 3 workers (sonnet), each in its own tmux pane
startclt 3

# Override models
WORKER_MODEL=claude-sonnet-5 MANAGER_MODEL=claude-opus-5 startclt 3

# Manager-routing mode (zero worker-vs-worker claim races).
# `start-parallel` is the same command after /install links it onto PATH.
bash plugins/autocoder/scripts/start-parallel-agents.sh 3 --mux tmux --agent claude --route manager
```

**Environments (gated releases):** the swarm lands on `main` fast and `main-sentinel.sh` repairs it when it goes red. Releases do not share that risk. Declare `environments` in `.autocoder.json` (`staging` → `uat` → `prod`, each a branch on origin that your deploy reads) and `promote.sh` moves each one only to a commit with proof of a full-regression pass: the sentinel's `main-green` tip, the previous environment's tip, or a tree the gate cache recorded as passing. Being on `main` is never enough. See [docs/environments.md](docs/environments.md).

**SRE Monitor (idle fallback):**

When a worker has no issues in the queue, it can fall back to monitoring production systems — scanning logs for errors, checking service health, and filing or updating GitHub issues for any problems found. This keeps workers productive during queue droughts and surfaces production incidents automatically.

Copy `agents/autocoder/workflows/sre-monitor.md` into your project and adapt the log-collection commands for your environment. The log-collection step is necessarily project-specific: it depends on your logging provider, service names, and the error patterns that matter to you. Everything else (severity triage, issue filing, sleep/wake cycle) stays the same.

**Extending the log-collection step — examples by provider:**

*GCP Cloud Run / Cloud Logging:*
```bash
export SRE_PROJECT_ID="my-gcp-project"
export SRE_SERVICE_NAME="my-api"

gcloud logging read \
  "resource.type=cloud_run_revision AND resource.labels.service_name=$SRE_SERVICE_NAME" \
  --project="$SRE_PROJECT_ID" --limit=100 --freshness=30m 2>&1 \
  | grep -iE "(error|fatal|timeout|Max restart|lock expired)" | head -40
```

*AWS CloudWatch Logs:*
```bash
aws logs filter-log-events \
  --log-group-name "/aws/ecs/my-service" \
  --start-time $(date -d '30 minutes ago' +%s000) \
  --filter-pattern "?ERROR ?FATAL ?timeout" \
  --query 'events[*].message' --output text | head -40
```

*Datadog:*
```bash
datadog-cli logs search \
  "service:my-service status:(error OR warn) @env:production" \
  --from "30 minutes ago" --limit 100 \
  | jq -r '.[].message' | head -40
```

*Kubernetes (kubectl):*
```bash
kubectl logs -n production \
  -l app=my-service \
  --since=30m --prefix \
  | grep -iE "(error|fatal|panic|OOMKilled)" | tail -40
```

*Local / file-based logs:*
```bash
grep -iE "(error|fatal|panic)" /var/log/my-service/app.log \
  | awk -v cutoff="$(date -d '30 minutes ago' '+%Y-%m-%d %H:%M')" '$0 >= cutoff' \
  | tail -40
```

Extend the `grep -iE` pattern with the error signatures that matter for your service — worker crashes, lock timeouts, queue stalls, auth failures, etc. Add a severity table mapping those patterns to P0–P3 so the agent knows when to file immediately vs. comment on an existing issue.

For each finding the monitor either files a new GitHub issue with a priority label, or comments on an existing open issue with the latest timestamp, frequency, and context.

---

### Skill: Improve

A validation and refinement loop for **stabilizing** a platform — not security hardening. Run the real end-to-end cycle, grade it against an explicit contract, root-cause fix, log findings, repeat until N consecutive clean runs.

**When to use:** After an initial modernize or migration, when you want to drive defect count to zero through repeated live runs rather than code review alone. Also useful for any system with a runnable end-to-end exercise.

**How to invoke:**
- Claude Code: load the `improve` skill via the Skill tool (or use `skills/improve/SKILL.md` directly)
- Codex / Gemini: load the `improve` skill from `skills/improve/`

**Model tiers:** Coordinator on `$MANAGER_MODEL` (`opus` / `pro`) for grading and root-cause analysis; subagent workers on `$WORKER_MODEL` (`sonnet` / `flash`) for bounded fixes. Credentials are inherited from the running session.

See [`skills/improve/SKILL.md`](skills/improve/SKILL.md) for the full loop protocol including swarm-mode cadence and cost discipline.

---

## Self-improvement

The agents get better with use. When a failure keeps happening, the goal is to turn it into something permanent, such as a test, a review rule or a protocol step, so the same mistake is caught every time after.

- **The `improve` skill** (`/autocoder:improve`): runs a platform's real end-to-end cycle again and again, grades each run against a contract, fixes the root cause of each failure, and stops after a set number of clean runs in a row.
- **`/retro`**: reads the project's history, git log and issue tracker (and the event logs, with `--label`), and recommends a few specific changes to the commands and scripts. Modernize's `/retro` runs the same collection scoped to the migration and adds ADR outcomes and phase-gate results.
- **`/retro-apply`**: applies the recommendations you accept.
- **Harness evals:** `/analyze-traces` finds failures that repeat across issue attempts. `/author-evals` and `/run-evals` turn them into test cases. `/propose-fix` tries one change to the `/fix` protocol and keeps it only if the evals improve.

Some of this happens on its own, such as the review gate on every landing. Other steps wait for a person: applying a retro, writing eval cases, merging a harness change. [How the agents improve with use](docs/self-improvement.md) explains each mechanism and which steps need a person.

---

## Watch your agents in the village

[agents-ui](https://github.com/laird/agents-ui) is a related project that draws running agents as a village: a house per worker, the manager's castle, issues as crates at the docks, and a red `!` over anything waiting on you. It is useful beside autocoder because a swarm's state is spread across tmux panes, branches and issue labels; the village shows at a glance which worker is on which issue, which is idle, and what needs a person. It finds autocoder and modernize swarms run under tmux or herdr in the `<repo>` / `<repo>-wt-<N>` layout `start-parallel` makes, with no setup beyond running it, and draws other agent frameworks through a small adapter.

Installing it, running it, and writing an adapter are covered in the [agents-ui README](https://github.com/laird/agents-ui#readme) and its [village protocol](https://github.com/laird/agents-ui/blob/master/docs/village-protocol.md).

---

## Repository Structure

Two plugins (`modernize`, `autocoder`) each with their own `commands/`, `agents/`, and `scripts/` — fully independent and separately installable. Both share the same 6 specialist agents (architect, coder, documentation, migration-coordinator, security, tester). Per-platform directories (`.agent/`, `.factory/`, `codex-plugins/`, `.agents/`) mirror the Claude Code `plugins/` content for their respective agent CLIs; `skills/improve/` is platform-neutral and ships once.

See [docs/STRUCTURE.md](docs/STRUCTURE.md) for the full annotated directory tree.

---

## Key Features

### Production-Validated Protocols

- ✅ **Proven results** - Successfully guided 32/32 project migrations
- ✅ **Universal applicability** - Works with any software project, not just .NET
- ✅ **Complete audit trail** - HISTORY.md logging for all agent activities
- ✅ **Quality gates** - Automated validation at each stage
- ✅ **Evidence-based evolution** - Protocols continuously improved through retrospective analysis

### Multi-Agent Coordination

- 🤖 **6 specialized agents** - Each with defined capabilities and responsibilities
- 🔄 **Parallel execution** - Multiple agents work independently on separate tasks
- 📊 **Enforced quality** - 100% test pass rate, security score ≥45/100
- 📝 **Systematic workflows** - 7-phase migration, 6-phase testing, 8-stage ADR lifecycle
- 🧠 **Model-tiered swarms** - Manager on `claude-opus-5` (coordination), workers on `claude-sonnet-5` (implementation); overridable via `WORKER_MODEL`/`MANAGER_MODEL`
- 🆕 **Fresh context per issue** - `claude-worker-loop.sh` restarts Claude for each issue; each worker is a visible tmux pane the user can inspect and interact with
- 🔒 **Robust issue claiming** - Atomic file-backend rename + GitHub race-detection via `[autocoder-claim]` markers; task scope gate checks CONTEXT FIT and WORKTREE INDEPENDENCE before branching
- 📐 **Worktree-safe decomposition** - Over-large issues are split into sub-tasks with "Files Affected" fields so parallel workers never collide
- 🛡️ **Swarm resilience** - Manager monitors worker health, restarts unhealthy workers, and can scale the fleet mid-run with `add-worker.sh`

### Continuous Improvement

- 🔍 **Retrospective analysis** - Analyzes git history, user corrections, agent mistakes
- 📈 **Evidence-based recommendations** - 3-5 specific improvements with quantified impact
- 🔧 **Automated application** - Updates commands, protocols, and automation
- 🎯 **Learning from mistakes** - Identifies wrong tool usage, wasted effort, requirement misunderstandings
- ♻️ **Self-improving system** - Each project makes the next one better
- ⏱️ **Measurable impact** - Recent improvements saved 27 hours per project

### Real-World Results

- **32/32 projects** migrated successfully (100% success rate)
- **100% test pass rate** (meets requirement)
- **Security improvement** from 0/100 → 45/100 (CRITICAL CVEs eliminated)
- **Zero P0/P1** blocking issues in production
- **1,500+ lines** of documentation auto-generated

### Recent Protocol Improvements (Nov 2025)

Based on retrospective analysis of RawRabbit modernization, 5 evidence-based improvements were implemented:

1. **Front-Load Test Environment Setup** ⚡
   - Phase 0 test setup now mandatory before any work begins
   - Verified baseline metrics (build, tests, vulnerability scan) replace estimates
   - Prevents "works on my machine" issues discovered too late

2. **Spike-Driven ADR Process** 🧪
   - New Stage 2.5 for high-risk architectural decisions
   - Requires empirical validation via spike branches before commitment
   - 24-48hr stakeholder review period enforced
   - Better decisions through evidence vs. desk research

3. **Shift Security Validation Left** 🔒
   - New automated security scanning protocol
   - Phase 0 baseline scan, continuous monitoring throughout project
   - Security scores calculated from actual scans, never estimated
   - Critical/High CVEs blocked earlier in workflow

4. **Continuous Testing Strategy** ✅
   - Testing after EVERY stage, not delayed until Stage 4
   - Tiered testing: Unit → Component → Integration → Performance
   - Estimated 7 hours saved per project from early issue detection
   - Issues found in Stage 1 vs Stage 4 dramatically cheaper to fix

5. **Incremental Documentation** 📝
   - Status marker system: ⚠️ In Progress → ✅ Fixed (validated) → 📝 Documented
   - "Fixed" claims only after test validation passes
   - Prevents aspirational documentation requiring corrective commits
   - Accurate HISTORY.md audit trail

**Combined Impact**: 27 hours saved per project, earlier issue detection, verified (not estimated) security posture, empirical architectural decisions, and accurate documentation.

---

## Best Practices

**Modernization Workflow:**

1. `/assess` → `/plan` → `/modernize` → `/retro` → `/retro-apply`
2. Monitor HISTORY.md for complete audit trail
3. Review `IMPROVEMENTS.md` and apply approved changes
4. Next project benefits from lessons learned

**Quality Gates:**

- Security score ≥45 before migration starts
- Build success 100% before next stage
- Test pass rate 100% before proceeding
- All P0/P1 issues resolved before release

**Autocoder Workflow:**

1. Run `/autocoder-help` to see all available commands
2. Run `/fix` to start autonomous issue resolution
3. Use `/list-needs-design` and `/brainstorm-issue` for complex issues
4. Review proposals with `/list-proposals` and approve with `/approve-proposal`
5. For continuous operation: `/install` then `/fix-loop`

---

## Use Cases

- **Framework Upgrades** - .NET, Node.js, Python, Java, etc.
- **Cloud Migrations** - AWS, Azure, GCP platform changes
- **Language Migrations** - Java to Kotlin, JavaScript to TypeScript
- **Database Migrations** - SQL to NoSQL, version upgrades
- **Legacy Modernization** - Monolith to microservices, API updates
- **Security Remediation** - CVE scanning and vulnerability fixes
- **Quality Assurance** - Comprehensive testing and validation
- **Documentation** - Technical docs, migration guides, ADRs

---

## Version History

| Version | Date | Changes |
|---------|------|---------|
| 3.89.0 | 2026-12-24 | **Autocoder v4.75.0**: the release folds the changes since 4.74.0, among them candidate-mode publishing (the gated tree is pushed to a landing ref and the integration branch is fast-forwarded only when the judge passes), merge-train hardening and quota-failover fixes. The entries are in `plugins/autocoder/CHANGELOG.md`. |
| 3.88.0 | 2026-11-28 | **Autocoder v4.74.0**: `autocoder-ctl quota` reports how much each agent provider has left, and the manager reads it every cycle. |
| 3.87.0 | 2026-11-28 | **Autocoder v4.73.0**: the launchers start a swarm on an agent that can run. |
| 3.86.0 | 2026-11-27 | **Autocoder v4.72.0**: self-improvement decisions stay inside one comparison (#434); the merge-train plan no longer drops a labelled item silently when its tracker call fails. |
| 3.85.0 | 2026-11-26 | **Autocoder v4.71.0**: the red-master hold lifts once the fix has landed green (#428); the claim race check reads the issue JSON from a file (#423). |
| 3.84.0 | 2026-11-26 | **Autocoder v4.70.0**: operational loops record each run in a ticks ledger, compiled into traces with tick classifiers that name repeated failures (#422); quota failover; the landing proof reads a re-merge that conflicts only beside another landing's edit as landed (#377). |
| 3.83.0 | 2026-11-26 | **Autocoder v4.69.0**: a documents-only move of the integration tip no longer re-syncs and re-gates a red (#390); the attribution hook refines the path scan, so a hook that names nobody no longer sends a batch to bisection. |
| 3.82.0 | 2026-11-25 | **Autocoder v4.68.0**: the fix-loop gate skips issues carrying a train READY label (#405); a visible release when `claim-issue.sh` refuses over a stale start comment (#402); eval cases can run on a fake GitHub backend (#403). |
| 3.81.0 | 2026-11-25 | **Autocoder v4.67.0**: the self-improvement loop (#395): traces per issue attempt, `BEHAVIOR.md`, `/author-evals`, `/run-evals` and `/propose-fix`, which keeps one harness change per finding only when both the dev and held-out evals improve. |
| 3.80.0 | 2026-11-25 | **Autocoder v4.66.0**: the documents fast lane lands between gate passes (#379); the train daemon runs a project command once per tick; a dependency the tracker could not read counts as unmet and says so (#380). |
| 3.79.0 | 2026-11-25 | **Autocoder v4.65.0**: a red that does not reproduce on the same tree is FLAKY and returns nobody (#378, #382); the base-alone retest measures the tree's own base (#375); the landing proof ignores a re-merge difference confined to driver-owned paths (#377). |
| 3.78.0 | 2026-11-23 | **Autocoder v4.64.0**: reboot recovery at boot waits out the multiplexer's session restore and falls back with a notification (#372). |
| 3.77.0 | 2026-11-22 – 2026-11-23 | **Autocoder v4.56.0** to **v4.63.0** (the marketplace version was not bumped for 4.57.0–4.63.0): the merge-train daemon launches the train itself when the queue holds a launchable item; the fix loop is the default, with a manager's dispatch as a file the worker's gate takes first; a failure the retest proves belongs to the integration branch never returns a member; the verdict watchdog nudges a worker idle after a pre-check verdict; a `redMaster` guard holds every READY except the red's fix; daemon ticks that raise are retried; train merges carry `AUTOCODER_TRAIN_MERGE` for merge drivers; tracker calls that die in transport are retried (#367). |
| 3.76.0 | 2026-11-22 | **Autocoder v4.55.0**: the landing proof accepts a keyed-row reorder in a driver-owned file. |
| 3.75.0 | 2026-11-22 | **Autocoder v4.54.0**: the queue skips issues already in the hotfix lane and the launcher refuses a branch a train carries; `/review-blocked-gui` (#314). |
| 3.74.0 | 2026-11-22 | **Autocoder v4.53.0**: the landing report shows the CI verdict for each landing (#331); a local review-blocked server (#311); a failing test that quotes a strerror is that test's red, not infrastructure (#319). |
| 3.73.0 | 2026-11-22 | **Autocoder v4.52.0**: the queue puts READY items first and enforces branch ownership (#323). |
| 3.72.0 | 2026-11-22 | **Autocoder v4.51.0**: landing-ledger integrity fixes (#320). |
| 3.71.0 | 2026-11-21 | **Autocoder v4.50.0**: `landing-report --week`, the weekly report, with one batch row per train gate. |
| 3.70.0 | 2026-11-21 | **Autocoder v4.49.0**: the queue follows rebased tips (#305); the red-base verdict names the integration branch, never the change (#298). |
| 3.69.0 | 2026-11-21 | **Autocoder v4.48.0**: the merge train's `readyStates`, the tracker states the queue lists for READY items. |
| 3.68.0 | 2026-11-21 | **Autocoder v4.47.0**: `anyLabels`, an "at least one of" scope beside the "all of" ready labels; the claimable queue leaves out decomposed parents (#296); the red-base retest re-runs the files that failed (#298); the merge gate runs pytest files too (#295). |
| 3.67.0 | 2026-11-21 | **Autocoder v4.46.0**: infrastructure patterns match only the shell's own lines, never a test quoting them; `/fix`'s configuration block moves into `fix-config.sh` (#293). |
| 3.66.0 | 2026-11-21 | **Autocoder v4.45.0**: reboot recovery picks the manager pane when several agents share a root (#291); `/fix`'s claim, selection and branch setup move into `claim-issue.sh` (#289). |
| 3.65.0 | 2026-11-21 | **Autocoder v4.44.0**: agents launch with no forced bypass flag or hard-coded model (#283, #286); merge-events attempt lines carry `red_base` (#285). |
| 3.64.0 | 2026-11-21 | **Autocoder v4.43.0**: the train planner merges with hooks off and records plan timing rows. |
| 3.63.0 | 2026-11-21 | **Autocoder v4.42.0**: once-per-boot reboot recovery: a host boot trigger, a shared boot stamp, a registry of swarm roots, and orphan claims released only for this host's vanished worktrees (#272–#275). |
| 3.62.0 | 2026-11-21 | **Autocoder v4.41.0**: the gate records the tree it tested correctly. |
| 3.61.0 | 2026-11-21 | **Autocoder v4.40.0**: the stage runner runs a project's independent gate stages in parallel under a memory budget, reporting peak memory over the process tree. |
| 3.60.0 | 2026-11-21 | **Autocoder v4.39.0**: the documents fast lane rides in the publisher's next batch; mirror manifests synced. |
| 3.59.0 | 2026-11-21 | **Autocoder v4.38.0**: landing timings, gate hooks and a waste-first landing report. |
| 3.58.0 | 2026-11-17 | **Autocoder v4.37.0**: the idle sentinel watches a started manager's pane for a late consent dialog (#261); shell-suite isolation fixes (#257, #259). |
| 3.57.0 | 2026-11-17 | **Autocoder v4.36.0**: a revert circuit breaker switches landing to pr mode past a revert-rate threshold (#252); close comments and PR bodies carry evidence, a risk tier and a revert path (#170); `/retro` reads revert trailers (#251); `autocoder-ctl` logs an event per command (#247). |
| 3.56.0 | 2026-11-09 | **Autocoder v4.35.0**: find merge-conflict hotspots and decompose them. |
| 3.55.0 | 2026-11-08 | **Autocoder v4.34.0**: work issues in an order their dependencies allow. |
| 3.52.0 | 2026-10-27 | **Autocoder v4.31.0**: skill integration work (recorded after 3.53.0 with a lower number). |
| 3.53.0 | 2026-10-17 | **Autocoder v4.32.0**: merge throughput for parallel swarms, a post-merge sentinel, and environments (#163); the pre-landing review gate that converges (#147, #166). |
| 3.50.2 | 2026-10-13 | **Autocoder v4.29.2**: `merge-to-integration` requires a test command. |
| 3.50.1 | 2026-09-27 | **Autocoder v4.29.1**: the worker auth watchdog no longer mistakes quoted errors for failures. |
| 3.50.0 | 2026-09-27 | **Autocoder v4.29.0**: the worker auth watchdog resumes workers stalled on expired credentials. |
| 3.49.0 | 2026-09-16 | **Autocoder v4.28.0**: manager identity on every launch path, `--manager-only`, and idle-sentinel mirror parity. |
| 3.48.0 | 2026-09-16 | **Autocoder v4.27.0**: `monitor-workers` scales the fleet, adding workers when the claimable queue outgrows them. |
| 3.47.0 | 2026-09-10 | **Autocoder v4.26.0**: session shutdown uses the installed handoff skills, then `/clear` or exit. |
| 3.46.0 | 2026-09-10 | **Autocoder v4.25.0**: `merge-to-integration` ships a complete `node_modules` and `dist` on hosts whose `/tmp` is tmpfs. |
| 3.45.0 | 2026-09-08 | **Autocoder v4.24.0**: CLI wrappers are no longer pinned to cache versions; herdr agent start hardened. |
| 3.44.0 | 2026-09-08 | **Autocoder v4.23.0**: herdr swarm agents register as named agent entries. |
| 3.43.0 | 2026-09-08 | **Autocoder v4.22.0**: herdr is supported as a third multiplexer. |
| 3.42.0 | 2026-08-31 | **Autocoder v4.21.0**: the manager no longer dies on the bypass-permissions dialog, and the status line names the repo. The manager is the only claude path that launches a REPL and then types its prompt into it, and that typed prompt went in after a fixed `sleep 5` with no readiness check — so under `--dangerously-skip-permissions`, whose consent dialog defaults to "No, exit", the trailing Enter answered the dialog instead of submitting the prompt, and the review window was left at a bare shell that reads as an unrelated login session rather than a failed manager. `MANAGER_COMMAND_MODE` (argv|agent-input|shell) puts claude on argv, appending the prompt to `MANAGER_LAUNCH_CMD` via `printf %q` and dropping the post-launch send-keys entirely, so no stray Enter exists to answer the dialog. Separately, `statusline.sh` gained a `repo` segment: a worker sits in `<repo>-wt-N`, so with several swarms running the worktree name alone is easy to misread across projects. It derives from the common git dir rather than `--show-toplevel`, which in a linked worktree is the worktree itself and would only repeat the `wt` segment. |
| 3.41.0 | 2026-08-26 | **Autocoder v4.20.0**: per-issue cost and time attribution. Workers already wrote a full stream-json transcript per session, but its `result` event — tokens, turns, wall-clock, `total_cost_usd` — was only ever read by a human doing a post-mortem, and `AUTOCODER_LOG_DIR` defaults to `/tmp`, so a reboot deleted the only record of what an issue cost. `issue-metrics.py` aggregates those transcripts per issue and renders a markdown comment; `post-issue-metrics.sh` posts it through the `issue-fns.sh` backend (so it works on GitHub/Jira/ADO/file alike), deduping on an HTML marker so re-runs update rather than pile up. `claude-worker-loop.sh` calls it after each fix session, fail-soft. Gate transcripts are deliberately excluded — gate work has no single owner and would inflate whichever issue happened to follow it — and an in-flight session (no `result` event yet) is reported separately rather than published as "$0.00, 0 turns". |
| 3.38.0 | 2026-08-16 | **Autocoder v4.17.0**: fixed manager idle detection — `monitor-workers` listed "bare prompt `❯` with no active tool calls" as an idle indicator, but the agent TUI renders an empty input box mid-turn too, so the rule was always true and managers dispatched over live work. New `worker-idle.sh` decides by double-sampling the pane (any change = busy) and excludes the manager's own pane, which was previously classified as a fourth worker. Same bug removed from `modernize`'s executable auto-dispatch (it grepped for `❯|╰|$`). **Version sync**: autocoder had drifted to 4.16.1 on Claude vs 4.15.0 on Droid/Codex, and the six `gemini-extension.json` files had never been bumped since their port — Gemini advertised autocoder 3.8.0 / modernize 3.2.0. All manifests now agree, and `test_manifest_versions.sh` covers `gemini-extension.json` so it cannot silently rot again. |
| 3.32.1 | 2026-08-07 | **Autocoder v4.10.1**: Jira backend migrated to `/rest/api/3/search/jql` (Atlassian removed the v2 search API — HTTP 410); nextPageToken pagination, explicit fields, ADF descriptions flattened to plain text. Validated LIVE against a real Jira Cloud site (full lifecycle + search); test fakes now 410 the removed endpoint so the migration can't regress. |
| 3.32.0 | 2026-08-07 | **Autocoder v4.10.0**: ship gate (`verify-shipped.sh` — issues close only when their work reaches the ship branch), claim lock held to a terminal outcome (#14), branch-claimed issues excluded from the candidate list (#48). Platform-packaging drift repaired across Claude/Codex/Gemini/Droid (drift checker now covers `retro`; Codex/Droid skill trees unified). New repo skill: **harden** — run/grade/fix/log validation loop for platform stabilization. Planning-pipeline spec/plan docs landed. |
| 3.31.0 | 2026-08-02 | **Swarm quickstart guides** — per-platform install+run docs for Claude, Gemini/Antigravity, Codex, and Droid (`docs/swarm-quickstart-*.md`). Removed all project-specific content: triage corpus rewritten with generic SaaS domain, install docs use generic paths, HISTORY.md anonymized, scripts parameterized. |
| 3.30.0 | 2026-08-02 | **Autocoder v4.9.0**: Manager context-reset commands — `/autocoder:manager-handoff` snapshots live GitHub state, worker topology, and session notes to `MANAGER-STATE.md` then guides a clean context reset; `/autocoder:manager-resume` reads the saved state, diffs against live GitHub, and emits a ready-to-act summary in the fresh session. |
| 3.29.0 | 2026-07-31 | **Autocoder v4.8.0**: Jira and Azure DevOps issue backends (parallel with file/GitHub). Fresh-context fix extended to Gemini/Antigravity workers — `gemini-fix-loop.sh` now runs as a shell subprocess per issue, matching the Claude worker pattern. cmux liveness probe in multiplexer auto-detection (prefers tmux if cmux is installed but not running). API push fallback; issues with an open PR suppressed from the claimable queue. CI shell test suite; multiple bug fixes: label reconciliation, `.autocoder.json` winning over stale env exports, portable test-stat parsing, start-issue-work.sh exit-128 fix. |
| 3.24.0 | 2026-07-24 | **Autocoder v4.5.0**: Robust issue claiming — atomic file-backend rename + GitHub race detection via `[autocoder-claim]` markers (3 s settlement, then marker-count check). Task scope gate before branch creation (CONTEXT FIT + WORKTREE INDEPENDENCE); over-large issues decomposed with "Files Affected" field for swarm-safe parallelism. `claude-worker-loop.sh` shell loop gives each issue a fresh Claude process (clean context window) in a visible tmux pane. Model tiers: manager runs `claude-opus-5`, workers run `claude-sonnet-5`; overridable via `WORKER_MODEL`/`MANAGER_MODEL`. tmux/cmux availability check with per-platform install links. |
| 3.23.0 | 2026-07-23 | **Swarm routing modes**: `--route manager` flag for `start-parallel-agents.sh` — workers idle at a ready prompt, manager dispatches `/autocoder:fix <N>` one at a time, eliminating all worker-vs-worker claim races. `--paused`/`--no-start` flag creates the swarm without launching loops (start them later with `start-workers.sh`). |
| 3.22.0 | 2026-06-20 | **Swarm resilience & hardened git workflow**: Manager agent monitors worker health and restarts unhealthy workers. `add-worker.sh` lets the manager (or user) scale the fleet mid-run without restarting. Hardened `/fix` git workflow: always creates `feature/issue-N` branch, auto-detects default branch, propagated to Codex, Droid, and OpenCode platforms. Shared integration branch (`merge-to-integration.sh`) for landing parallel worktree work. Codex and Antigravity/Gemini parity updates. |
| 3.11.1 | 2026-03-05 | **Autocoder v3.6.3**: SRE monitoring workflow as idle fallback (production log scanning, service health checks, worker heartbeats, automated issue filing). Issue decomposition for complex `/fix` issues. `/review-blocked` command for parallel review sessions (supports needs-design, too-complex, proposal, future labels). `/install` command replaces `/install-stop-hook` (now installs all plugin components). `future` blocking label for deferred issues. Stop hook path auto-detection and duplicate prevention. |
| 3.4.0 | 2026-01-24 | **Autocoder v3.0.0**: Renamed `/fix-github` → `/fix`, `/fix-github-loop` → `/fix-loop`. Added design workflow commands (`/list-needs-design`, `/list-needs-feedback`, `/brainstorm-issue`). Added help commands (`/autocoder-help`, `/modernize-help`). Updated README with workflow patterns. |
| 3.3.0 | 2025-12-29 | **Proposal system & triage**: AI-generated enhancements now require human approval via `proposal` label. Added `/list-proposals` command, unprioritized issue triage, platform documentation (CLAUDE-CODE.md, ANTIGRAVITY.md, OPENCODE.md). All platforms updated to consistent v1.5.0 |
| 3.0.0 | 2025-11-24 | **Added autocoder plugin**: Autonomous GitHub issue resolution with `/fix` command. Self-configuring via `CLAUDE.md`, works with any test framework. Includes regression-test.sh script with GitHub integration. Marketplace now contains 2 plugins (modernize + autocoder) |
| 2.6.0 | 2025-11-09 | Applied 5 evidence-based improvements from RawRabbit retrospective: front-load test setup, spike-driven ADRs, shift security left, continuous testing, incremental documentation. Impact: 27 hours saved per project |
| 2.5.0 | 2025-11-01 | Added continuous improvement workflow: `/retro` and `/retro-apply` commands for retrospective analysis and automated application of lessons learned |
| 2.4.2 | 2025-10-28 | Renamed `/modernize:project` to `/modernize`, removed agents/protocols/scripts in favor of streamlined commands |
| 2.4.1 | 2025-10-25 | Removed cost estimates, added time estimate disclaimers |
| 2.4.0 | 2025-10-25 | Added complete modernization workflow (assess → plan → execute) |
| 2.3.0 | 2025-10-25 | Added /modernize-project multi-agent orchestrator |
| 2.2.0 | 2025-10-25 | Restructured as Claude Code plugin |
| 1.0 | 2025-10-10 | Initial release with protocols and agent definitions |

---

## Issue Backends

The issue system is pluggable. Four backends ship built-in — **file**, **GitHub**, **Jira**, and **Azure DevOps** — and any executable implementing the same contract can be added as a custom backend. Select one with `/set-issue-source`.

See **[`docs/issue-backends.md`](docs/issue-backends.md)** for the full overview, and [`docs/jira-setup.md`](docs/jira-setup.md) / [`docs/ado-setup.md`](docs/ado-setup.md) for the Jira and Azure DevOps setup guides.

### Backend Contract

Every backend accepts the same 9 verbs:

| Subcommand | Args | Output |
|-----------|------|--------|
| `list` | `[--label L] [--state open\|working\|blocked\|closed\|all] [--limit N]` | JSON array — `gh issue list` schema |
| `get` | `<number>` | JSON object — `gh issue view` schema |
| `update` | `<number> [--add-label L] [--remove-label L] [--status S] [--assignee A]` | exit code |
| `comment` | `<number> --body "..."` | exit code |
| `close` | `<number> [--comment "..."]` | exit code |
| `create` | `--title "..." --body "..." [--label L] [--priority P0-P3]` (unknown flags exit 2) | `{"number": N}` |
| `claim` | `<number>` | exit code |
| `release` | `<number>` | exit code |
| `any-claimable` | — | exit `0` if claimable work exists, `1` if none |

`list` and `get` must output JSON matching `gh issue list --json number,title,body,labels,state` and `gh issue view --json number,title,body,labels,state,comments` respectively. Exit codes: `0` success/work exists, `1` clean negative, `2` usage error, `3` backend error.

Note: `--priority` is translated to `--label` by `issue-fns.sh` before reaching backends. Backends only receive `--label`.

### Restricting the Swarm to Approved Issues

Set `requiredLabel` in `.autocoder.json` and workers may only claim issues
carrying that label:

```json
{
  "issueSource": "github",
  "requiredLabel": "swarm"
}
```

Approval becomes a positive act — tag an issue `swarm` and the swarm may take
it — instead of the absence of a blocking label. The gate applies to the
claimable queue *and* to `claim` itself, so it holds for issues dispatched by
number as well (`/fix N`, a manager dispatch, a resumed loop). `working` and
`blocked` listings stay ungated so in-flight work remains visible.
`AUTOCODER_REQUIRED_LABEL` overrides it for one command; empty disables it.
Unset, nothing changes. See [docs/issue-backends.md](docs/issue-backends.md).

### Steering Workers Off Each Other's Files

An issue can declare the areas it expects to edit on one line of its body:

```
Touches: src/web/village/, src/web/server.rs, tools/**/screensaver/*
```

Entries are exact paths, directories (trailing `/`) or globs. With no
`Touches:` line, the backticked paths under a `## Files Affected` heading
count. Set `claims.avoid_overlap` in `.autocoder.json` and the fix-loop gate
checks each candidate against the issues other workers hold (`working`):

```json
{ "claims": { "avoid_overlap": "prefer" } }
```

`prefer` tries overlapping candidates only after every other one, even a
lower-priority one; `strict` skips them; `off` (the default) changes nothing.
An issue with no declared areas (or `Touches: none`) never counts as
overlapping, and a catch-all such as `**` is ignored. Bodies are read as
markdown, so on Azure DevOps, whose descriptions are HTML, nothing is declared
yet. `strict` treats every `working` issue as in flight, so an abandoned claim
on the file backend keeps blocking until it is released.

Files that conflicted recently are **hot**: the `files` of merge attempts with
`outcome: conflict` in `merge-events.jsonl` among the last
`claims.hot_window` attempts for this repo (default `50`; write `"7d"` for a
number of days). Under `prefer` and `strict` alike, at most one in-flight claim
may touch a hot file: a candidate touching a hot file that a `working` issue
also touches is skipped. With no merge-events file there are no hot files. List
them with `plugins/autocoder/scripts/touches-fns.sh hot`.

```json
{ "claims": { "avoid_overlap": "prefer", "hot_window": "7d" } }
```

### Leaving Another Host's Issues Alone

Swarms on two hosts can share one tracker. Label each issue that only one host
can do (it needs that host's credentials or hardware) with that host's label,
e.g. `host:mac`. Then, on each host, list the **other** hosts' labels in the
main worktree's `.autocoder.json`:

```json
{ "claims": { "foreignHostLabels": ["host:mac"] } }
```

An issue carrying any of them is never a candidate for this host's pick, in the
fix-loop gate or in `/fix` without an issue number. This host does not triage it
either; the host it is labelled for does. A dispatch to one is refused
by name: `dispatch-issue.sh` refuses it unless you pass `--force`, and the gate
drops a forced one. `/fix <N>` named by hand still works it. The train's
`anyLabels` (the host labels whose READYs this host's queue admits) is the
inverse list, so configure both from the same host names. Unset or empty, the
default, changes nothing.

### Your Own Blocking Labels

A label of your own that means "this waits on a named person" (a merge in a
repository the swarm may not write, a credential, a decision) can block claims
the way `needs-approval` does. List it in the main worktree's `.autocoder.json`:

```json
{ "claims": { "extraBlockingLabels": ["waits-on-operator"] } }
```

An issue carrying one is never a candidate for the fix-loop gate's pick or for
`/fix` without an issue number, the GitHub backend leaves it out of the
claimable queue, and a dispatch to it is refused with the same message as a
built-in blocking label (`dispatch-issue.sh` unless you pass `--force`; the gate
drops a forced one). `/fix <N>` named by hand still works it. Autocoder never
removes the label and `/review-blocked` does not list it: whoever set it clears
it. Unset or empty, the default, changes nothing.

### Resolving Merge Conflicts in the Merge Job

When the merge job's rebase onto the integration branch stops on a conflict,
it normally aborts and bounces the issue back to its worker. Two settings in
`.autocoder.json` let the job try first, inside its own throwaway worktree:

```json
{
  "unionMerge": ["CHANGELOG.md", "tests/*.list"],
  "conflictResolver": "claude",
  "conflictResolverTimeout": 600
}
```

`unionMerge` lists append-only files (module lists, test lists, changelog
paragraphs). A conflict in one of them is rebuilt with
`git merge-file --union`, which keeps both sides' lines. Globs are bash
patterns on the repo-relative path, and `*` also matches `/`.

`conflictResolver` gets one try per job, bounded by `conflictResolverTimeout`
seconds. `claude` runs `merge-conflict-claude.sh`, a headless session that can
read the worktree but may only edit the conflicted files. Any other value is
a shell command run in the worktree, with `AUTOCODER_CONFLICT_FILES` and
`AUTOCODER_CONFLICT_CONTEXT` (both sides' commit messages) in its
environment. It must exit 0 only when it resolved every file. The job refuses
the result if it leaves conflict markers or unmerged paths, or if it moved
`HEAD`. The default is `off`.

A resolved tree is gated like any other before it is pushed. A re-sync after
a lost push race that needed resolving is always re-gated. The close comment
names the resolved files and says the resolution was not part of the reviewed
commit. When the attempt is refused, or the resolved tree fails the gate, the
issue is bounced or escalated as before, and the comment includes the
attempted diff. `AUTOCODER_UNION_MERGE`, `AUTOCODER_CONFLICT_RESOLVER` and
`AUTOCODER_CONFLICT_RESOLVER_TIMEOUT` override these settings for one run
(`AUTOCODER_CONFLICT_RESOLVER=off` disables the resolver).

### Registering a Custom Backend

The built-in sources (`file`, `github`, `jira`, `ado`) need only `issueSource`. A custom backend additionally points `issueBackend` at an executable:

```json
{
  "issueSource": "linear",
  "issueBackend": "./scripts/backends/linear-backend.sh"
}
```

### Minimal Template

```bash
#!/bin/bash
SUBCOMMAND="$1"; shift
case "$SUBCOMMAND" in
  list)    echo "[]" ;;
  get)     echo "{}" ;;
  update)  exit 0 ;;
  comment) exit 0 ;;
  close)   exit 0 ;;
  create)  echo '{"number": 1}' ;;
  *) echo "Unknown: $SUBCOMMAND" >&2; exit 1 ;;
esac
```

### Distributed Lock Pattern

For backends that need distributed locking (multiple parallel agents claiming issues), implement `status: open|working|closed` semantics in your `update` subcommand.

The built-in `issue_claim N` wrapper in `issue-fns.sh` is the canonical way to claim an issue:
- **File backend**: performs an atomic `os.rename(open/N.md, working/N.md)` — only one worker wins
- **GitHub backend**: calls `update N --add-label working`, then posts an `[autocoder-claim]` marker comment, waits 3 seconds for concurrent workers to surface, and checks marker count — backs off if more than one marker found

Agents call `issue_release N` to unclaim (not `update N --remove-label working`); release moves the file back from `working/` to `open/` and removes the label. The `list --state open` call must exclude claimed issues.

---

## References

- **Repository**: <https://github.com/laird/agents>
- **MADR 3.0.0**: <https://adr.github.io/madr/> - ADR format specification
- **Keep a Changelog**: <https://keepachangelog.com/> - CHANGELOG format
- **Claude Code Docs**: <https://docs.claude.com/en/docs/claude-code/>

---

## License

MIT License - See repository for details

---

**Status**: Production-validated
**Applicability**: Universal (all software projects)
**Original Context**: .NET Framework Migration
**Maintained By**: AI-assisted development community
