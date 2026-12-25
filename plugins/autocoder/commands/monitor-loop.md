# Start Monitor Workers Loop

Run `/monitor-workers` in a continuous loop. This is the default command for the **manager session** in a parallel agent swarm.

## Usage

```bash
# Start with default 15-minute interval
/monitor-loop

# Custom interval
/monitor-loop 5
```

## What This Does

Schedules `/autocoder:monitor-workers` to run on a recurring interval using the `/loop` command. Each iteration:

1. Checks worker status via the swarm's multiplexer (tmux, cmux, or herdr)
2. Watches gate efficiency: every live or recent merge gate's duration, passes and re-gates, test-selection size and stage, with a warning and remedy for each threshold crossed (monitor-workers Step 2b)
3. Detects stale "working" labels, leaving a human-held one (a `working` label with no claim record) alone unless `assignment.sweepReleasesHumanClaims` is true
   - Runs the progress watchdog: catches a worker that is busy going nowhere (looping, a saturated context, spend past the ceiling) and acts on it one rung per tick (monitor-workers Step 3c)
4. Dispatches idle workers to unblocked issues
5. Runs `/autocoder:review-blocked` when all issues are blocked
6. Deploys when all work is complete

`/autocoder:monitor-workers` detects the hosting multiplexer itself from live state
(its "Multiplexer detection" section) and carries the tmux, cmux, **and herdr**
read/dispatch forms natively — including herdr-aware `worker-idle`, `worker-health`,
and `restart-worker`. Schedule it **bare**; do not append per-multiplexer
instructions to the loop prompt. An appended note goes stale (e.g. one claiming the
helpers are tmux-only) and then overrides the newer, correct protocol on every tick.

## Gate efficiency, every tick

The loop is where a slow or churning gate gets noticed while it still runs. Each
`/autocoder:monitor-workers` iteration runs the project's gate monitor
(`gateMonitor` in `.autocoder.json`; without one, the plugin's generic read of
`/tmp/autocoder-merge-*.log`) and acts on its warnings. The thresholds, which the
project's monitor owns (the generic read uses these defaults):

- a gate pass over **20 minutes** : read the three largest stages;
- a targeted selection over **150** test files
  : the train or diff is too wide;
- **two or more re-gates** in one gate (the integration branch moved under it): land waiting
  hotfixes before the next train, or ask the other swarm to hold landings while it gates;
- a live gate with **no log write for 15 minutes** : a wedge, check it;
- **READY branches waiting with no gate or train live**: launch one.

The interval sets how late a warning can be: at the default 15 minutes a 20-minute pass is
seen at most one tick after it crossed the line, which is the point of the loop. A tick that
skips the gate read because nothing else changed has skipped the one thing the operator asked
the loop to watch.

## Progress watchdog, every tick

The loop is also where a worker that is busy going nowhere gets noticed. Each
`/autocoder:monitor-workers` iteration runs `worker-progress-watchdog.sh --once --json`
beside `worker-idle --all` and the verdict watchdog (its Step 3c). For each flagged row the
manager reads only that issue's evidence packet (`--packet --dry-run --issue N`), writes a
one-paragraph diagnosis, and runs `worker-progress-act.sh` on that row. The ladder is nudge,
then refresh (a fresh session on the same claim) or re-staff (a fresh worker on the deep
tier), then escalate (a blocking label that releases `working` in the same step). Every
verdict cites evidence, each issue gets at most one action per tick, and only escalation
ends work without a human, by handing the issue to one. Thresholds are `workers.progress`
in `.autocoder.json`; Step 3c lists the keys and defaults.

## Routing mode (self vs manager)

`start-parallel-agents.sh` records the swarm's issue-routing mode in the
`AUTOCODER_ROUTE` environment variable exported into this manager session:

- **`AUTOCODER_ROUTE=self`** (default) — workers run their own `/autocoder:fix-loop`
  and self-claim issues. This manager loop co-monitors: it cleans up stale labels,
  restarts unhealthy workers, deploys, and dispatches *supplementary* work only. A
  dispatch here is an OVERRIDE of the worker's own next pick, written as a file with
  `dispatch-issue.sh <N> --worktree <wt>` (monitor-workers Step 5), never `/clear` +
  `/autocoder:fix <N>` typed into the pane, which ends the loop and leaves the worker
  idle when the issue is done.
- **`AUTOCODER_ROUTE=manager`** — workers were launched **without** the self-claim
  fix-loop; they idle at a ready prompt. **This manager is the SINGLE assigner.**
  On each `/autocoder:monitor-workers` iteration it must:
  1. Read open/claimable issues and prioritize them (P0 > P1 > … > unlabeled).
  2. Pick **distinct** issues — never route the same issue to two workers.
  3. Add the `working` label **before** dispatching, so the assignment is durable.
  4. Dispatch exactly one `/autocoder:fix <N>` (or the codex wrapper) per idle worker.
     On Grok the same commands are the bare names `grok inspect` lists
     (`/fix <N>`, `/fix-loop`, `/monitor-loop`, `/manager-resume`). Send those
     wherever this file writes `/autocoder:…`.

  Because no worker ever selects its own issue, manager routing structurally
  eliminates the worker-vs-worker claim races that the best-effort self-claim path
  can hit. When `AUTOCODER_ROUTE` is unset, treat it as `self`.

## Relationship to the Idle Sentinel

- **Step-down deletes this loop's job.** When `/autocoder:monitor-workers` detects
  sustained quiescence (its Step 6b), it hands off, schedules the idle sentinel
  (`idle-sentinel.sh --ensure`), deletes the loop job this command created
  (CronDelete in `/loop` mode; killing the sleep loop in fallback mode), stops the
  event watch, and exits the manager session. A loop job that disappears this way is the normal end of a
  work wave, not a failure.
- **Sentinel-woken managers run this loop unattended.** A manager spawned by the
  idle sentinel carries `AUTOCODER_UNATTENDED=1` in its environment (its spawn
  prompt runs `/autocoder:manager-resume --non-interactive`, then this command);
  every monitor-workers iteration then applies its "Unattended Mode" policy —
  autonomous defaults plus durable records instead of AskUserQuestion. See
  `docs/specs/2026-09-16-idle-sentinel-design.md`.

## How It Works

**Mode 1: `/loop` command (preferred, when CronCreate tool is available)**

Uses the native CronCreate mechanism to schedule recurring `/autocoder:monitor-workers` calls. No stop hook or settings.json modification needed.

**Mode 1b: Grok scheduler (when `scheduler_create` is available and CronCreate is not)**

Same schedule, via `scheduler_create`. Each fire is a detached background subagent. Do not fall through to the sleep loop on Grok: that loop dies when this session ends.

**Mode 2: Manual loop (fallback for older Claude Code versions)**

Runs `/autocoder:monitor-workers` in a bash sleep loop, polling at the configured interval.

## Instructions

```bash
# Parse arguments
INTERVAL_MINUTES="${1:-15}"

echo ""
echo "🔄 Starting monitor-workers loop"
echo "   Interval: ${INTERVAL_MINUTES}m"
echo ""
echo "This will:"
echo "  • Check worker status every ${INTERVAL_MINUTES} minutes"
echo "  • Watch gate efficiency (duration, re-gates, test selection) every tick"
echo "  • Dispatch idle workers to unblocked issues"
echo "  • Run /review-blocked when all issues need human review"
echo "  • Deploy to ey-staging when all work completes"
echo ""
```

### Refuse a second manager loop

One repo runs one monitor loop (#709). After a restart, a restored manager pane and a
manager the sentinel started can both reach this command, and the manifest may already
name the newer one while the older one still ticks. So this check reads the heartbeat
instead: each `/autocoder:monitor-workers` iteration ends by writing
`.autocoder/manager-heartbeat` with its writer's pid and pane. When a different process
that is still alive wrote one within 3x the interval, `manager-guard.sh check` names
that pane and exits 3. **Then stop here:** report its message and why, schedule nothing,
register nothing, and close no pane. A heartbeat whose writer has exited (a restart), a
stale one, or this session's own never stops the loop. When the check passes, `--claim`
writes this session's heartbeat at once, so a second manager that reaches this command
before the first iteration ends is refused as well. This is the loop's one claim, written
when the loop starts; each iteration still writes its own heartbeat last (monitor-workers
Step 9).

```bash
GUARD_SH=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/manager-guard.sh" ]; then echo "$d/manager-guard.sh"; exit 0; fi
  done
  find "$HOME/.claude/plugins/cache" -type f -name manager-guard.sh -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | awk -F/ '{print $(NF-2) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ -n "$GUARD_SH" ]; then
  bash "$GUARD_SH" check --interval "${INTERVAL_MINUTES:-15}" --claim
  GUARD_RC=$?
  if [ "$GUARD_RC" -eq 3 ]; then
    echo "🛑 Another manager is already running this repo's monitor loop; not starting a second one."
    exit 3
  fi
fi
```

### Register in the swarm manifest

```bash
# Record the manager in the swarm manifest (#217, part of #178), so the manifest names the live manager pane and pid, even when this
# session was started by hand rather than by start-parallel-agents.sh.
# Outside a swarm (no manifest) swarm-register.sh prints a note and exits 0.
# Never fatal: a failed registration must not stop the loop.
REGISTER_SH=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/swarm-register.sh" ]; then echo "$d/swarm-register.sh"; exit 0; fi
  done
  found=$(
  find "$HOME/.claude/plugins/cache" -type f -name swarm-register.sh -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | awk -F/ '{print $(NF-2) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
  )
  if [ -n "$found" ]; then echo "$found"; exit 0; fi
  # Grok installs to ~/.grok/installed-plugins/<name>-<hash>/. The hash is in
  # the directory name, so the Claude cache glob */autocoder/* does not match.
  find "$HOME/.grok/installed-plugins" -type f -name swarm-register.sh -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
    | awk -F/ '{print $(NF-2) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ -n "$REGISTER_SH" ]; then
  bash "$REGISTER_SH" --manager || echo "⚠️  swarm-register.sh failed; continuing without updating the manifest" >&2
fi
```

### Ensure quota failover

The monitor loop dies when this manager's own agent hits its usage limit, so
install the shell watchdog before the first check. It is idempotent, and the
idle sentinel also runs `quota-failover.sh` each tick.

```bash
QUOTA_SH=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/quota-failover.sh" ]; then echo "$d/quota-failover.sh"; exit 0; fi
  done
)
if [ -n "$QUOTA_SH" ]; then
  bash "$QUOTA_SH" --ensure || echo "⚠️  quota-failover.sh --ensure failed; the sentinel tick still runs it" >&2
fi
```

### Arm the event watch

With `manager.eventWatch: true` in `.autocoder.json`, this session also runs
`manager-watch.sh` under a background Monitor, so a worker that finishes or blocks, or a
change on a worker's pull request, reaches the manager before the next tick. Step 0c of
`/autocoder:monitor-workers` arms it: the first iteration below starts the one watch, and each later
tick re-arms it if it has died. A manager woken by the idle sentinel does the same. With the
setting unset, nothing is started. Where this session has no background Monitor, say so: the
tick is the only trigger. The tick and its interval stay the same either way. Stopping this
loop, however it is stopped, means stopping the watch too: TaskStop on its Monitor task. See
`docs/manager-event-watch.md`.

### Detect /loop availability and choose mode

**Check whether the `CronCreate` tool is available** (it appears in the available deferred tools list when Claude Code supports the `/loop` command).

**If CronCreate IS available → Use `/loop` mode (preferred):**

```bash
echo "✅ Using /loop command (CronCreate available)"
echo "To stop: use CronDelete to remove the scheduled job, and TaskStop for the event watch if one runs"
echo ""
```

**Run the first iteration immediately, then schedule the loop:**

First, invoke the monitor-workers skill directly (using the Skill tool) to do an immediate check. Then use the loop skill to schedule recurring checks:

```
Use the Skill tool to invoke: monitor-workers
```

After the first iteration completes:

```
Use the Skill tool to invoke: loop
With args: ${INTERVAL_MINUTES}m /autocoder:monitor-workers
```

This schedules `/autocoder:monitor-workers` to run every `INTERVAL_MINUTES` minutes using CronCreate.

---

**If `scheduler_create` is available and `CronCreate` is not (Grok) → schedule with the Grok scheduler:**

Run `/autocoder:monitor-workers` once in this session, then call `scheduler_create`:

| Parameter | Value |
|---|---|
| `interval` | `${INTERVAL_MINUTES}m`. If that would be under 60 seconds, use `1m`. |
| `prompt` | `/autocoder:monitor-workers` exactly. Do not append multiplexer notes. |
| `fire_immediately` | `false` (this session already ran the first check) |
| `recurring` | `true` |
| `durable` | `true` |

Record the id the same way `/fix-loop` does, with `"kind": "monitor-loop"`. Replace any previous monitor-loop entry; leave a fix-loop entry in place. If `scheduler_list` already has a job with this prompt, `scheduler_delete` it first. Recurring Grok tasks expire after 7 days. `/stop-loop` deletes this job. Do not enter the sleep loop below.

---

**If neither `CronCreate` nor `scheduler_create` is available → Use manual loop (fallback):**

```bash
echo "⚠️  /loop command not available — using manual sleep loop"
echo "To stop: Ctrl+C"
echo ""
```

Run the first iteration immediately, then loop with sleep:

```
Use the Skill tool to invoke: monitor-workers
```

After each iteration, sleep and repeat:

```bash
INTERVAL_SECONDS=$((INTERVAL_MINUTES * 60))
echo ""
echo "💤 Next check in ${INTERVAL_MINUTES} minutes..."
sleep "$INTERVAL_SECONDS"
```

Then invoke monitor-workers again via the Skill tool. Repeat until manually stopped (Ctrl+C) or all work is complete and deployed.
