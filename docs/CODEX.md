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
- `scripts/codex-fix-loop.sh` - the headless worker loop (`worker-loop.sh --agent codex`)
- `scripts/codex-manage-workers-loop.sh` - repeat manager coordination
- `scripts/codex-monitor-workers.sh` - inspect Codex worker status
- `scripts/codex-monitor-loop.sh` - repeat worker monitoring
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
`codex-monitor-workers.sh`) therefore run
`codex --ask-for-approval never exec --sandbox workspace-write ...`: Codex may
edit files inside the repo, still inside its sandbox, and never waits on an
approval prompt. The approval flag goes before `exec`: codex-cli 0.179 rejects it
after the subcommand (`unexpected argument '--ask-for-approval'`). Nothing passes
`--dangerously-bypass-approvals-and-sandbox`. (The wrappers used to pass
`--full-auto`, which current Codex rejects as an unknown argument.)

The wrappers also pass `--add-dir <common git dir>`, and in a linked worktree a
second `--add-dir <the worktree's own git dir>`. A linked worktree keeps its
index and branch metadata in the main repository's git dir
(`<main>/.git/worktrees/<name>/`), outside the worktree, and `workspace-write`
cannot write there. Codex keeps that per-worktree dir read-only even when the
common git dir is granted, so it needs its own grant, by its exact path
(`git rev-parse --absolute-git-dir`). Without both, `git switch -c` and
`git commit` fail (`Unable to create .../HEAD.lock: Read-only file system`), so a
worker cannot create its issue branch. The interactive launch
(`worker-launch-lib.sh`) passes the same two grants for the git dirs of the
project the swarm works on (the directory you launch from), not the autocoder
plugin's own tree. Its `/goal` names `start-issue-work.sh` and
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

With the file issue backend, both launch paths add one more grant: the issue
directory, when it lies outside the worktree. A linked worktree shares the main
checkout's `.issues/`, and without the grant every claim fails with `could not be
claimed; another worker may own it` (#652).
Only the main checkout's own `.issues/` is granted automatically. `issueDir` in
`.autocoder.json` is the single source of truth for the file backend's
directory (#718), but naming one there does not by itself grant Codex access
to it: the file can come from the repository, so it does not get to choose
what the sandbox may write. To let Codex claim issues in a directory other
than `.issues/`, set `AUTOCODER_CODEX_ISSUE_DIR` to that directory. That
records it in `~/.local/state/autocoder/codex-issue-dirs`, so workers you
restart or add later get it too; delete the line there to withdraw it.

To choose your own flags, set `AUTOCODER_CODEX_FLAGS`. It replaces the default
and is split on whitespace. An approval flag in it (`--ask-for-approval`, `-a`)
is moved before `exec`. The `--add-dir` grants are still appended,
unless your flags already contain `--add-dir` or turn the sandbox off
(`--sandbox danger-full-access`, or the bypass flag). Set it to an empty string
to pass no flags at all, so `~/.codex/config.toml` decides. In a linked
worktree, that file must then make both git dirs, and the file backend's issue
directory, writable itself
(`writable_roots` under `[sandbox_workspace_write]`):

```bash
AUTOCODER_CODEX_FLAGS="--sandbox read-only" bash scripts/codex-autocoder.sh review-blocked
AUTOCODER_CODEX_FLAGS="" bash scripts/codex-fix-loop.sh   # use config.toml
```

### Continuous fix loop

```bash
bash scripts/codex-fix-loop.sh
```

This is `worker-loop.sh --agent codex`. Each tick runs the fix-loop gate in shell, so
a tick with no work to do makes no model call. When the gate claims an issue, the loop
puts the worktree on the issue's branch and runs one fresh `codex exec` for it. A
failed pass backs off, from 60 s up to the `--sleep` minutes (default 4).
`--issue N` runs that issue once and stops. `--model` picks the Codex model.

Control the loop with files in `.autocoder/loops/` in the worktree:
`codex-fix-loop.stop` ends it after the current pass, `codex-fix-loop.pause` skips
ticks while it exists, and `codex-fix-loop.dispatch` holds an issue number to run
next. The loop writes its state to `codex-fix-loop.status`. The old
`.codex/loops/fix-loop.*` files are no longer read.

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

From the worktree's root, create the stop file the running loop watches:

```bash
touch .codex/loops/fix-loop.stop       # ends scripts/codex-fix-loop.sh
touch .codex/loops/monitor-loop.stop   # ends scripts/codex-monitor-loop.sh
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
