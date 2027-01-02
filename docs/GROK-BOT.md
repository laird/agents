# Grok Bot and the autocoder swarm

Grok CLI (`grok`, Grok Build) is a coding-agent peer of Claude Code: it occupies
a herdr, tmux, or cmux pane, runs `/fix` and `/fix-loop`, and can be the swarm
manager. See [GROK.md](GROK.md).

A **Grok Bot** is a different product. It is a persistent assistant with a cloud
computer, optional local-command execution, skills, and routines (schedule or
webhook). It does not speak the herdr agent protocol and it does not sit in a
pane. This document is the design for using a Grok Bot with the manager/worker
setup, and the slice this repo implements.

## Where herdr lives

herdr is not vendored in this repository. It is an external multiplexer
([herdr.dev](https://herdr.dev/), TUI docs at herdr.dev/tui). Autocoder talks to
the `herdr` binary:

| Piece | Role |
|---|---|
| `plugins/autocoder/scripts/start-parallel-agents.sh --mux herdr` | Creates one herdr workspace per worker plus a manager workspace |
| `mux-send-lib.sh` `launch_herdr_agent` | `herdr agent start <name> --kind <agent> --pane <id>` so each pane is a named herdr agent |
| Swarm manifest `.autocoder/swarm/<session>.json` | Records `herdrPane` for the manager and each worker |
| `/monitor-loop` in the manager pane | Watches workers, dispatches, recovers |
| `autocoder-ctl.sh` | JSON control plane for a UI **or a bot** (`docs/autocoder-ctl.md`) |
| `laird/agents-ui` | Separate TUI/GUI that also drives herdr; not required here |

A herdr swarm is one manager pane running `/monitor-loop` (bare `/monitor-loop`
on Grok CLI, `/autocoder:monitor-loop` on Claude) and N worker panes, each in
its own git worktree, claiming issues from the tracker.

## What a Grok Bot can and cannot be

| Role | Feasible? | Why |
|---|---|---|
| **Worker** in a herdr pane | No | A worker must be a coding-agent CLI that herdr can register (`--kind grok`, `--kind claude`, …). Grok Bot has no pane TUI and no `herdr agent start --kind grok-bot`. |
| **Manager** in a herdr pane | No | Same constraint. The manager is a CLI session running `/monitor-loop`. |
| **Supervisor above the manager** | Yes | The Bot can run commands on the swarm host (Settings → Computer → Execution on this computer) or over SSH, call `grok-bot-swarm.sh` / `autocoder-ctl.sh`, and talk to the person on the phone. |
| **Launcher of Grok CLI workers** | Yes | `grok-bot-swarm.sh start <repo> --agent grok --mux herdr` starts a normal Grok CLI swarm. The workers are `grok`, not the Bot. |

Putting the Bot *inside* the pane would fight `manager-guard.sh` (one manager
per repo) and herdr's agent list. The Bot belongs one layer up:

```
person  ↔  Grok Bot  ↔  grok-bot-swarm.sh / autocoder-ctl.sh
                              ↓
                     herdr manager pane (/monitor-loop)
                              ↓
                     herdr worker panes (/fix-loop)
```

That matches the supervision chain in issue #755 (worker → manager →
meta-manager → Grok Bot), without requiring the full meta-manager daemon yet.

## Implemented control surface

`plugins/autocoder/scripts/grok-bot-swarm.sh` wraps the existing control plane
and always prints one JSON object:

```bash
# On the swarm host, from the project or with --repo
bash plugins/autocoder/scripts/grok-bot-swarm.sh status --repo /path/to/project
bash plugins/autocoder/scripts/grok-bot-swarm.sh start /path/to/project --workers 3
bash plugins/autocoder/scripts/grok-bot-swarm.sh blocked --repo /path/to/project
bash plugins/autocoder/scripts/grok-bot-swarm.sh nudge /path/to/project-wt-2 "continue"
```

`start` defaults to `--mux herdr --agent grok` when those flags are omitted, so
a Bot that is asked to "start a Grok swarm" does the peer-CLI thing.

`status` adds two fields a Bot needs that `autocoder-ctl status` does not:

- `herdr.installed` / `herdr.running` — liveness, not just `command -v herdr`
- `managerHeartbeat` — `.autocoder/manager-heartbeat`, the same file the idle
  sentinel watches

`blocked` returns the same JSON as `fetch-blocked-issues.sh`, wrapped in the
ctl result shape, so the Bot can relay `needs-clarification` questions.

Set `AUTOCODER_CTL_ACTOR=grok-bot` (the script's default) so tracker comments
name the Bot.

## How to give this to a Grok Bot

1. Allow the Bot to run commands on the machine that hosts herdr, or give it
   SSH to that host (`docs/remote-swarm.md`).
2. Save a skill whose instruction is: run `grok-bot-swarm.sh`, never type into
   a pane, never answer a permission or "Add funds" dialog, and ask the person
   before `stop-swarm`, `stop`, or answering a blocked issue.
3. Optional routine: every few hours, run `status`. If `herdr.running` is
   false or `managerHeartbeat.fresh` is false, tell the person. Do not start a
   second manager.
4. Optional webhook routine: later, a host-side watcher can POST to the Bot
   when a worker blocks. That push path is designed in #755 and is not in this
   change.

Suggested skill text:

```markdown
When the user asks about the autocoder swarm, run
`grok-bot-swarm.sh status --repo <project>` on the herdr host and summarise
manager heartbeat, herdr liveness, and each worker's issue and activity.
To start work: `grok-bot-swarm.sh start <project> --workers N` (defaults to
Grok CLI workers in herdr). Relay blocked issues from `blocked`. Never occupy
a herdr pane, never start a second manager, never approve a tool dialog or
buy credits. Ask before stop-swarm or answering a human-gated issue.
```

## What is missing (recommended next steps)

These are real gaps. They are not implemented here because they need host
config, secrets, and the open questions on #755.

1. **Meta-manager daemon** (`meta-manager.sh --once` on a systemd user timer)
   that watches every swarm on the host, writes `~/.autocoder/meta-manager-heartbeat`,
   and only wakes the Bot when something needs a person.
2. **Escalation records** in `.autocoder/escalations/<id>.json` and a webhook
   POST to a Grok Bot routine, with the URL and key in
   `~/.config/autocoder/meta-manager.env` (mode 0600), never in the repo.
3. **Answer path**: the Bot writes `answer` into the record (or a marked issue
   comment); the manager applies it and sets `resolved`.
4. **herdr plugin** that emits `pane.agent_status_changed` to that webhook, so
   the Bot is pushed rather than polling. Community bridges exist; this repo
   should not vendor one until the escalation schema is settled.
5. **Grok Bot as a `herdr agent start --kind`**: only if Grok Bot ships a
   terminal agent herdr can detect. Until then, `--kind grok` means the Grok
   CLI.

Until those land, a Bot can already start a Grok CLI swarm, read status, list
blocked issues, and nudge or restart a worker, which is the feasible
manager-side integration.
