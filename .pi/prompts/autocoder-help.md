---
description: Start by examining the environment to give contextual guidance:
---
<!-- Generated from plugins/autocoder/commands/autocoder-help.md by scripts/package-plugin-scripts.py. Edit the source. -->

# Autocoder Help

Start by examining the environment to give contextual guidance:

```bash
# Issue backend
ISSUE_SOURCE=$(python3 -c "
import json, os
d = json.load(open('.autocoder.json')) if os.path.exists('.autocoder.json') else {}
print(d.get('issueSource') or 'not configured')
" 2>/dev/null || echo "not configured")

# Installed agent CLIs
HAS_CLAUDE=$(command -v claude &>/dev/null && echo yes || echo no)
HAS_CODEX=$(command -v codex &>/dev/null && echo yes || echo no)
HAS_GEMINI=$(command -v gemini &>/dev/null && echo yes || echo no)
HAS_DROID=$(command -v droid &>/dev/null && echo yes || echo no)
HAS_GROK=$(command -v grok &>/dev/null && echo yes || echo no)

# Muxers
HAS_TMUX=$(command -v tmux &>/dev/null && echo yes || echo no)
HAS_CMUX=$(command -v cmux &>/dev/null && echo yes || echo no)

# Active sessions
ACTIVE_SESSIONS=$(tmux list-sessions 2>/dev/null | grep -c "fix-loop\|claude-\|codex-\|gemini-\|droid-\|grok-" || true); ACTIVE_SESSIONS=${ACTIVE_SESSIONS:-0}

echo "Issue backend:  $ISSUE_SOURCE"
echo "Agents:         $(echo claude=$HAS_CLAUDE codex=$HAS_CODEX gemini=$HAS_GEMINI droid=$HAS_DROID grok=$HAS_GROK)"
echo "Muxers:         tmux=$HAS_TMUX cmux=$HAS_CMUX"
echo "Active sessions: $ACTIVE_SESSIONS"
```

Based on what you find, give contextual guidance:

- **If issue source not configured**: "Run `/autocoder:set-issue-source` first to configure the issue backend (file or GitHub)."
- **If no agent CLIs detected**: List install links for claude, codex, gemini, droid, grok.
- **If no muxer**: Suggest `brew install tmux` or cmux.
- **Otherwise**: Show the most relevant next steps based on context (active sessions, issue count, etc.).

---

## Commands by Category

### Issue Backend

| Command | Purpose |
|---------|---------|
| `/set-issue-source` | Switch issue backend (file or GitHub) |
| `/record-issue` | Create a new issue in the configured backend |
| `/list-issues` | List issues in the current backend |
| `/update-issue <number>` | Update an existing issue |
| `/close-issue <number>` | Close an issue |

### Issue Resolution

| Command | Purpose |
|---------|---------|
| `/fix` | Fix highest-priority issue or a specific issue |
| `/fix-loop` | Run continuous issue resolution |
| `/review-blocked` | Interactively review blocked issues (run alongside fix-loop) |
| `/review-blocked-gui` | Review blocked issues in a local web page (`--stop` ends its server) |
| `/stop-loop` | Stop the continuous loop |
| `/retro` | Analyze the history log, git log and tracker; write `IMPROVEMENTS.md` |
| `/retro-apply` | Apply the approved recommendations in `IMPROVEMENTS.md` to the protocols |

### Design & Brainstorming

| Command | Purpose |
|---------|---------|
| `/brainstorm-issue [number]` | Brainstorm design for an issue |
| `/list-needs-design` | List issues needing design work |
| `/list-needs-feedback` | List issues needing human feedback |

With the optional `nlyu-pm` plugin installed, `/brainstorm-issue` offers its product-definition path (scout, prototype, PRD) on a feature issue in place of brainstorming, and turns the approved PRD into implementation issues. See `docs/NLYU-PM.md`.

For any `needs-design` issue, `needs-design-next-step.sh <number>` (in the plugin's scripts) names what to run next: the nlyu-pm stage that fits (`nlyu-pm:scout` when the problem or evidence is unclear, `nlyu-pm:prototype` when the flow is unsettled, `nlyu-pm:prd` when it is ready to specify) when nlyu-pm is installed, otherwise `/brainstorm-issue <number>`. Parked-issue comments, `/list-needs-design` and `/review-blocked` print the same line.

### Proposal Management

| Command | Purpose |
|---------|---------|
| `/list-proposals` | List AI-generated proposals awaiting approval |
| `/approve-proposal <number>` | Approve a proposal for implementation |

### Testing & Quality

| Command | Purpose |
|---------|---------|
| `/full-regression-test` | Run comprehensive test suite |
| `/improve-test-coverage` | Analyze and improve test coverage |
| `/spot-check [number]` | Review merged work sampled for human review (ok / follow-up / revert) |
| `/analyze-traces [since] [until]` | Name the agent failures that repeat, from a trace per issue attempt |
| `/author-evals [findings.json] [N]` | Write a dev and a held-out evaluation case for each of the top N trace findings |
| `/run-evals [dev\|heldout\|all]` | Run the evaluation cases in sandboxes against a worker and report pass rates |
| `/propose-fix <finding> [harness] [repeats]` | Propose one harness change for a finding and keep it only when the dev and held-out evals both improve |

### Setup

| Command | Purpose |
|---------|---------|
| `/install` | Install stop hook and parallel scripts |
| `/set-issue-source` | Configure the issue backend |

---

## Parallel Agents

```bash
start-parallel 3 --mux tmux --agent claude
start-parallel 4 --mux cmux --agent gemini
start-parallel 5 --mux tmux --agent codex --issue-source github --paused
start-parallel 3 --mux herdr --agent grok
add-worker --agent codex
add-worker 2 --agent codex
remove-worker 2 --agent codex
```

`start-parallel` is the primary launcher. It supports `--mux tmux|cmux|herdr`, `--agent claude|gemini|codex|droid|pi|grok`, `--issue-source file|github|jira|ado`, `--paused`, and `--no-worktrees`. If `--issue-source` is omitted, it uses the project issue source from `.autocoder.json`; the file backend's directory is also set there (`issueDir`), never on the command line. Grok workers take bare `/fix`, `/fix-loop`, `/monitor-loop`, and `/manager-resume`.

Use `--paused` to create the manager session and workers without starting the monitor loop or worker ticket-pulling loops. Use `add-worker [count]` when the user asks the manager to start idle workers or add and start more workers. Use `remove-worker WORKER_NUMBER [...]` when the user asks the manager to shut down selected workers.

---

## Workflow Patterns

### Pattern 1: Single Issue Fix

```
/fix 123
```

### Pattern 2: Continuous Autonomous Mode

```
/set-issue-source   # First time: configure file or GitHub backend
/install            # First time: install stop hook + parallel scripts
/fix-loop
```

### Pattern 3: Parallel Swarm (example: 3 Claude workers in tmux)

```bash
start-parallel 3 --mux tmux --agent claude
```

### Pattern 4: Paused Parallel Swarm

```bash
start-parallel 5 --mux tmux --agent codex --issue-source github --paused
add-worker --agent codex
```

### Pattern 5: Design-First

```
/list-needs-design
/brainstorm-issue 45
/fix 45
```

### Pattern 6: Proposal Review

```
/list-proposals
/approve-proposal 67
/fix
```

### Pattern 6: Fix-Loop + Parallel Review

```
# Window 1: autonomous worker
/fix-loop

# Window 2: unblock stuck issues
/review-blocked
```

---

## Priority System

| Priority | Description |
|----------|-------------|
| **P0** | Critical — system down, data loss, security |
| **P1** | High — major feature broken, no workaround |
| **P2** | Medium — degraded, workaround exists |
| **P3** | Low — minor, cosmetic |

Unlabeled issues are triaged automatically on first `/fix`.

## Blocking Labels

| Label | Meaning |
|-------|---------|
| `needs-approval` | Architectural decision required |
| `needs-design` | Requirements unclear |
| `needs-clarification` | Missing context |
| `too-complex` | Beyond autonomous capability |
| `blocked-external` | Waits on a named prerequisite outside the repository |

## See Also

- `/autocoder:install` — full interactive setup
- `/modernize-help` — modernization workflow help
- Project `CLAUDE.md` for test command configuration
