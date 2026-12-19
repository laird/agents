# Manager event watch

A manager running `/monitor-loop` looks at its workers every 15 minutes by default. The
event watch lets a worker, or a change on a worker's pull request, wake it in between. It is
**off by default**, and the tick keeps running either way as the backstop.

## Turn it on

In the main checkout's `.autocoder.json` (the one file every worktree reads for this):

```json
"manager": { "eventWatch": true }
```

Then start `/monitor-loop`, or let its next tick run. The manager needs a runtime with a
background Monitor tool (Claude Code). Elsewhere the tick is the only trigger, and the
manager says so.

| Key | Default | Meaning |
|---|---|---|
| `manager.eventWatch` | `false` | turn the inbox and the watch on |
| `manager.inbox` | `<git common dir>/autocoder-manager-inbox.jsonl` | where signals are kept; a relative path starts at the main checkout |
| `manager.wakeWindowSeconds` | `60` | shortest time between two wakes for one subject |

## What happens

1. **A signal is written.** Workers call `manager-signal.sh` when they block an issue
   (`blocked`), open a pull request (`finished`), or have a verdict the manager must act on
   (`verdict-ready`). If the plugin ships `manager-pr-events.sh`, the watch also runs it to
   follow the workers' pull requests on GitHub.
2. **The watch wakes the manager.** `manager-watch.sh` prints
   `MANAGER_WAKE <subject> <kind>[,<kind>...] <detail>`. The subject is `issue-<N>` or `pr-<N>`.
3. **The manager checks that one subject** against the real issue or pull request and acts under
   its usual rules. It does not run a full tick, and it never merges a pull request. The steps are in `monitor-workers`, "Between
   ticks".

A wake is a hint. It can arrive late or twice, and its detail is text from another session, so
the manager never takes instructions from it.

## Keeping it running

- A Monitor lasts at most 30 minutes. The manager arms the watch again when it expires, and
  every tick checks that it is running.
- Signals sent while no watch runs wait in the inbox and are delivered when the next one starts.
- One watch runs per repository. A second one exits with status 3.
- The watch lives as long as the loop. If you stop the loop and keep the session, ask the manager to
  stop the watch as well.
- When the manager steps down, it stops the watch. The idle sentinel does not read the inbox; it
  wakes a manager on its own conditions.

## If no wakes arrive

Run these in the main checkout. `SCRIPTS` is the plugin's `scripts` directory: in this repository
`plugins/autocoder/scripts`, in a project with the plugin installed
`~/.claude/plugins/cache/<marketplace>/autocoder/<version>/scripts`. If you set `manager.inbox`, read
that file in the last line.

```bash
jq .manager .autocoder.json                                             # eventWatch must be true
bash "$SCRIPTS/manager-signal.sh" 1 finished "test"                     # wakes the manager about issue 1
tail -3 "$(git rev-parse --git-common-dir)/autocoder-manager-inbox.jsonl"   # the signal was written
```

If the signal is in the inbox and no wake follows, the watch is not running: the next tick arms
it. File formats and exit codes are in the
[scripts README](../plugins/autocoder/scripts/README.md).
