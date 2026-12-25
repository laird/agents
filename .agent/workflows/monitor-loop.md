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

Repeats `/monitor-workers` on a recurring interval. Each iteration:

1. Checks worker status via the swarm's multiplexer (tmux, cmux, or herdr)
2. Detects stale `working` labels, leaving a human-held one (a `working` label with no claim record) alone unless `assignment.sweepReleasesHumanClaims` is true
   - Runs the progress watchdog: catches a worker that is busy going nowhere (looping, a saturated context, spend past the ceiling) and acts on it one rung per tick (monitor-workers Step 3c)
3. Dispatches idle workers to unblocked issues (a worker that runs its own fix loop, the default, takes a dispatch file written by `dispatch-issue.sh`, an override of its next pick, never a typed `/clear` + `/fix <N>` that would end its loop). Grok uses these same bare names (`/fix`, `/fix-loop`, `/monitor-loop`, `/manager-resume`).
4. Runs `/review-blocked` when all remaining issues are blocked

`/monitor-workers` detects the hosting multiplexer itself from live state
(its "Multiplexer detection" section) and carries the tmux, cmux, **and herdr**
read/dispatch forms natively — including herdr-aware `worker-idle`, `worker-health`,
and `restart-worker`. Run it **bare**; do not append per-multiplexer instructions
to the loop prompt. An appended note goes stale (e.g. one claiming the helpers are
tmux-only) and then overrides the newer, correct protocol on every tick.

## Progress watchdog, every tick

The loop is also where a worker that is busy going nowhere gets noticed. Each
`/monitor-workers` iteration runs `worker-progress-watchdog.sh --once --json`
beside `worker-idle --all` and the verdict watchdog (its Step 3c). For each flagged row the
manager reads only that issue's evidence packet (`--packet --dry-run --issue N`), writes a
one-paragraph diagnosis, and runs `worker-progress-act.sh` on that row. The ladder is nudge,
then refresh (a fresh session on the same claim) or re-staff (a fresh worker on the deep
tier), then escalate (a blocking label that releases `working` in the same step). Every
verdict cites evidence, each issue gets at most one action per tick, and only escalation
ends work without a human, by handing the issue to one. Thresholds are `workers.progress`
in `.autocoder.json`; Step 3c lists the keys and defaults.

## Relationship to the Idle Sentinel

- **Step-down ends this loop.** When `/monitor-workers` detects sustained
  quiescence (its Step 6b), it hands off, schedules the idle sentinel
  (`idle-sentinel.sh --ensure`), stops the sleep loop this command runs and
  the event watch, and exits the manager session. A loop that disappears this way is the normal end of a
  work wave, not a failure.
- **Sentinel-woken managers run this loop unattended.** A manager spawned by the
  idle sentinel carries `AUTOCODER_UNATTENDED=1` in its environment (its spawn
  prompt runs `/manager-resume --non-interactive`, then this command);
  every monitor-workers iteration then applies its "Unattended Mode" policy —
  autonomous defaults plus durable records instead of blocking questions. See
  `docs/specs/2026-09-16-idle-sentinel-design.md`.

## Instructions

```bash
INTERVAL_MINUTES="${1:-15}"

echo ""
echo "🔄 Starting monitor-workers loop"
echo "   Interval: ${INTERVAL_MINUTES}m"
echo ""
echo "This will:"
echo "  • Check worker status every ${INTERVAL_MINUTES} minutes"
echo "  • Dispatch idle workers to unblocked issues"
echo "  • Run /review-blocked when all issues need human review"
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
  find "$HOME/.agent/plugins/cache" -type f -name swarm-register.sh -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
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
`/monitor-workers` arms it: the first iteration below starts the one watch, and each later
tick re-arms it if it has died. A manager woken by the idle sentinel does the same. With the
setting unset, nothing is started. Where this session has no background Monitor, say so: the
tick is the only trigger. The tick and its interval stay the same either way. Stopping this
loop, however it is stopped, means stopping the watch too: TaskStop on its Monitor task. See
`docs/manager-event-watch.md`.

**If `scheduler_create` is available (Grok):** do not sleep in this session. Run `/monitor-workers` once, then `scheduler_create` with `interval` `${INTERVAL_MINUTES}m` (minimum `1m`), `prompt` `/monitor-workers`, `fire_immediately` false, `recurring` true, `durable` true. Record the job the same way `plugins/autocoder/commands/monitor-loop.md` does (`kind` `monitor-loop`). `/stop-loop` deletes it. Skip the sleep loop.

Start by running `/monitor-workers` immediately.

After each iteration:

```bash
INTERVAL_SECONDS=$((INTERVAL_MINUTES * 60))
echo ""
echo "💤 Next check in ${INTERVAL_MINUTES} minutes..."
sleep "$INTERVAL_SECONDS"
```

Then run `/monitor-workers` again. Continue until interrupted.
