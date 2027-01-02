# Swarm Quickstart: Grok CLI

Run an autonomous multi-agent swarm using the Grok CLI (`grok`, Grok Build).

## Prerequisites

- [`grok`](https://docs.x.ai/build) CLI installed and authenticated (`grok models` reports the login)
- [`tmux`](https://github.com/tmux/tmux/wiki/Installing) or [herdr](https://herdr.dev/) installed
- GitHub CLI (`gh`) installed and authenticated
- autocoder plugin installed in Grok (`docs/GROK.md`)

> **macOS:** [`cmux`](https://github.com/nicholasgasior/cmux) is also supported. Pass `--mux cmux` to `start-parallel` if you prefer it.

---

## Install

**In your terminal:**

```bash
grok plugin marketplace add laird/agents
grok plugin install autocoder --trust
```

`--trust` is required. Start a new Grok session afterwards, then run `/install` so `start-parallel` is on `PATH`. Optional aliases:

```bash
bash /path/to/agents/scripts/install-shell-aliases.sh --grok
source ~/.zshrc    # or ~/.bashrc
```

---

## Quick Start

**In your terminal:**

```bash
cd /path/to/your-project
start-parallel 3 --agent grok --mux herdr --issue-source github
# or: startgrh 3
```

tmux:

```bash
start-parallel 3 --agent grok --mux tmux --issue-source github
# or: startgrt 3
tmux attach -t grok-<project-name>
```

Each worker is an interactive Grok session started as `grok --trust --always-approve`. The launcher then types the bare command `/fix-loop`. The manager gets `/monitor-loop`. Grok lists this plugin's commands without the `autocoder:` prefix.

Headless workers (no pane) use `scripts/grok-fix-loop.sh`.

---

## What You'll See

herdr lists one named agent per pane (`--kind grok`). tmux uses two windows: workers, then the manager.

Grok workers take:

| Role | Command |
|---|---|
| Worker loop | `/fix-loop` |
| One issue | `/fix N` |
| Manager loop | `/monitor-loop` |
| After a reset | `/manager-resume --non-interactive`, then `/monitor-loop` |

---

## Stop

```bash
stop-parallel
```

---

## Grok Bot

A Grok Bot does not sit in a pane. It can start and watch this swarm from outside herdr with `grok-bot-swarm.sh`. See [GROK-BOT.md](GROK-BOT.md).

---

## See Also

- [Grok platform guide](GROK.md)
- [Claude quickstart](swarm-quickstart-claude.md)
- [Codex quickstart](swarm-quickstart-codex.md)
- [Gemini quickstart](swarm-quickstart-gemini.md)
- [Droid quickstart](swarm-quickstart-droid.md)
