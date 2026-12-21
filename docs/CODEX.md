# Codex Integration

**Platform**: Codex CLI
**Directory**: `.codex-plugin/`, `codex-plugins/`, `skills/`, and `scripts/`

## Overview

Codex support in this repository is additive. It does not replace or reinterpret:

- Claude Code plugins in `plugins/`
- Antigravity / Gemini assets in `agents/`

Codex uses:

- `.codex-plugin/` and `codex-plugins/` for marketplace plugin metadata
- `skills/` for Codex-native skill entrypoints
- `scripts/` for loop wrappers and runtime helpers
- existing repo scripts where they are already platform-agnostic

## Current Codex Assets

### Marketplace Plugins

- `.agents/plugins/marketplace.json` - Codex marketplace registry (the path Codex resolves; confirm with `codex plugin list`)
- `codex-plugins/autocoder/.codex-plugin/plugin.json` - Autocoder Codex plugin manifest
- `codex-plugins/modernize/.codex-plugin/plugin.json` - Modernize Codex plugin manifest

Codex marketplace install:

```bash
/plugin add marketplace https://github.com/laird/agents
```

### Skills

- `skills/autocoder/` - autonomous GitHub issue workflow
- `skills/modernize/` - modernization assess/plan/execute workflow

### Runtime Scripts

- `scripts/codex-autocoder.sh` - run one Codex autocoder pass
- `scripts/codex-fix-loop.sh` - repeat autocoder passes using shell control
- `scripts/codex-manage-workers.sh` - one manager pass for worker coordination
- `scripts/codex-manage-workers-loop.sh` - repeat manager coordination
- `scripts/codex-monitor-workers.sh` - inspect Codex worker status
- `scripts/codex-monitor-loop.sh` - repeat worker monitoring
- `scripts/codex-stop-loop.sh` - stop Codex loop scripts
- `scripts/start-parallel-codex.sh` - backward-compatible Codex swarm launcher (defaults to tmux, supports cmux)
- `plugins/autocoder/scripts/start-parallel-agents.sh --agent codex` - shared multi-platform swarm launcher

### Shell Alias Snippet

- `scripts/codex-shell-aliases.sh` - source from `~/.zshrc` or `~/.bashrc`
- `scripts/install-codex.sh` - install Codex skills, parallel-agent commands, and alias sourcing
- `scripts/codex-start-parallel.sh` - stable Codex-specific wrapper around the shared parallel launcher

Example:

```bash
source /path/to/agents/scripts/codex-shell-aliases.sh
```

Standalone installer:

```bash
bash /path/to/agents/scripts/install-codex.sh /path/to/target-repo
```

The installer also links the `codex-*.sh` runtime wrappers into the target repo's `scripts/` directory so repo-local commands like `bash scripts/codex-fix-loop.sh` work from the main checkout.

The parallel launchers invoked by `startct` and `startcc` use the shared `agents/scripts/` runtime directly for Codex, so new worktrees can start worker and manager loops even before any repo-local wrapper symlinks are present there.

This defines:

- `startct 3` - start 1 manager + 3 Codex workers in tmux
- `startcc 3` - start 1 manager + 3 Codex workers in cmux
- `joinct` - rejoin the current repo's tmux Codex session
- `joincc` - list/select cmux workspaces

## Basic Usage

### One-pass autocoder run

```bash
bash scripts/codex-autocoder.sh fix
```

When a fix pass makes code changes, the Codex prompt instructs the agent to run the relevant tests, commit the changes, and push the current branch if the repo's git rules allow that push target.

### Sandbox and approval flags

`codex exec` runs headless, so it cannot stop to ask for approval, and its
default sandbox is read-only. The wrappers (`codex-autocoder.sh`,
`codex-monitor-workers.sh`) therefore pass `--sandbox workspace-write`: Codex
may edit files inside the repo, still inside its sandbox. Nothing passes
`--dangerously-bypass-approvals-and-sandbox`. (The wrappers used to pass
`--full-auto`, which current Codex rejects as an unknown argument.)

The wrappers also pass `--add-dir <common git dir>`. A linked worktree keeps its
index and branch metadata in the main repository's git dir
(`<main>/.git/worktrees/<name>/`), outside the worktree, and `workspace-write`
cannot write there. Without `--add-dir`, `git checkout -b` and `git commit` fail,
so a worker cannot create its issue branch. The interactive launch
(`worker-launch-lib.sh`) passes the same flag for the git dir of the project
the swarm works on (the directory you launch from), not the autocoder plugin's
own tree. For a worker in a linked worktree it also passes `--add-dir` for that
worktree's own git dir (`<main>/.git/worktrees/<name>/`, where `HEAD` and the
index live): Codex keeps that dir read-only even inside a granted common git
dir, so without it `git switch -c` fails with "Unable to create .../HEAD.lock:
Read-only file system". Its `/goal` names `start-issue-work.sh` and
`merge-to-integration.sh` by the path they ship at, so it works from an
installed plugin as well as from a checkout of this repository.

This widens the sandbox: Codex can then write the whole git dir, including
`.git/hooks/` and `.git/config`, and a hook or a config setting such as
`core.fsmonitor` runs outside the sandbox the next time anyone runs git there.
A narrower grant does not work for the worker loop: creating a tracking branch
and `git push -u` both write `.git/config`. If you run untrusted issue text
through Codex, keep it in a disposable clone. For the `codex exec` wrappers
only (`codex-autocoder.sh`, `codex-monitor-workers.sh`), you can instead pass
your own `--add-dir` (see below; they then add none) and accept that the loop
cannot claim in a linked worktree. The interactive swarm launch
(`start-parallel` with Codex `/goal` support) ignores `AUTOCODER_CODEX_FLAGS`
and always grants the git dir.

To choose your own flags, set `AUTOCODER_CODEX_FLAGS`. It replaces the default
and is split on whitespace. `--add-dir <common git dir>` is still appended,
unless your flags already contain `--add-dir` or turn the sandbox off
(`--sandbox danger-full-access`, or the bypass flag). Set it to an empty string
to pass no flags at all, so `~/.codex/config.toml` decides. In a linked
worktree, that file must then make the common git dir writable itself
(`writable_roots` under `[sandbox_workspace_write]`):

```bash
AUTOCODER_CODEX_FLAGS="--sandbox read-only" bash scripts/codex-autocoder.sh review-blocked
AUTOCODER_CODEX_FLAGS="" bash scripts/codex-fix-loop.sh   # use config.toml
```

### Continuous fix loop

```bash
bash scripts/codex-fix-loop.sh
```

### Monitor worker status once

```bash
bash scripts/codex-monitor-workers.sh
```

### Continuous manager loop

```bash
bash scripts/codex-monitor-loop.sh 15
```

The manager loop dispatches specific issue numbers to idle Codex worker worktrees by writing worktree-local dispatch files. Idle workers wake early, process the assigned issue, and then return to the general fix loop automatically.

### Stop running loops

```bash
bash scripts/codex-stop-loop.sh all
```

### Start a parallel Codex swarm

```bash
startct 3
# or
startcc 3
```

## Design Notes

- Codex has no built-in equivalent to Claude Code's `/loop` command in this repo's local CLI, so loop behavior is implemented with shell scripts.
- Codex workers run `bash scripts/codex-fix-loop.sh`.
- Codex managers run `bash scripts/codex-manage-workers-loop.sh`.
- Both coordinate through GitHub issue state and labels, parallel to the Claude and Gemini flows.
- Shared scripts remain shared. New Codex scripts only cover runtime gaps that depend on Claude-specific loop or hook behavior.

## pstack skills (optional)

autocoder and modernize use [pstack](https://github.com/michael-denyer/pstack-claude) skills when they are installed. For this platform's install command and what the commands use pstack for, see [PSTACK.md](PSTACK.md).

## nlyu-pm product definition (optional)

With the [nlyu-pm](https://github.com/niancilyu-2/nlyu-pm) plugin installed, `/brainstorm-issue` offers its scout, prototype and PRD stages on a feature issue in place of brainstorming, asking at each stage, and files the approved PRD's requirements as implementation issues. Workers never run it. See [NLYU-PM.md](NLYU-PM.md).
