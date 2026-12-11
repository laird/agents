# Workflow Map

## Core Sequence

1. Triage unprioritized issues and assign `P0` to `P3`.
2. Fix open bugs in priority order.
3. Run regression tests when no prioritized bugs remain.
4. Create or fix issues from regression failures.
5. Implement approved enhancements only.
6. Propose improvements only when no higher-priority work exists.

## Reusable Source Material

- Primary protocol: `plugins/autocoder/commands/fix.md`
- Continuous loop behavior: `plugins/autocoder/commands/fix-loop.md`
- Manager review protocol: `plugins/autocoder/commands/monitor-workers.md`
- Continuous manager loop: `plugins/autocoder/commands/monitor-loop.md`
- Help and command inventory: `plugins/autocoder/commands/autocoder-help.md`
- Automation scripts:
  - `plugins/autocoder/scripts/regression-test.sh`
  - `plugins/autocoder/scripts/start-parallel-agents.sh` (start a swarm; for cmux+Codex: `start-parallel-agents.sh N --mux cmux --agent codex`)
  - `plugins/autocoder/scripts/add-worker.sh` (add one worker to a running swarm)
  - `plugins/autocoder/scripts/worker-health.sh` (report worker RSS + stall; flags UNHEALTHY = stalled AND high memory)
  - `plugins/autocoder/scripts/worker-idle.sh` (idle vs busy per pane, by double-sampling; a bare `❯` prompt is NOT idle)
  - `plugins/autocoder/scripts/restart-worker.sh` (restart a wedged worker in place on the same worktree/issue)
  - `plugins/autocoder/scripts/fetch-blocked-issues.sh`
  - `plugins/autocoder/scripts/approve-blocked-issue.sh`
  - `plugins/autocoder/scripts/reject-blocked-issue.sh`

## Product Definition (manager, interactive)

A `needs-design` issue, or a new feature idea with no issue yet, needs product definition before workers can build it. `needs-design-next-step.sh` is the one gate: `--guide <N>` and `--guide-idea` print the manager's opening. When nlyu-pm is installed (an `nlyu-pm:*` skill is listed, or `needs-design-next-step.sh --installed` succeeds), the manager should initiate and guide scout, prototype and PRD with the person per [pm-path-guide.md](pm-path-guide.md), then files the approved PRD through `/brainstorm-issue` Step 5. Otherwise it must never mention nlyu-pm: `/brainstorm-issue <N>` for needs-design issues, brainstorming and `/record-issue` for new ideas. Workers never initiate it.

## Dispatch vs. Self-Select

**When a manager dispatches you to a specific issue, always invoke `/fix <N>` with that exact number.** Running `/fix` without a number self-selects the highest-priority unclaimed issue — that bypasses the manager's assignment and causes workers to collide on the same files or pick up issues already in-flight by peers.

Only self-select (run `/fix` with no number) when you are genuinely idle and have received no explicit assignment.

## Lock Hierarchy

A claim on issue `N` is signalled in three layers, in increasing strength:

1. `working` label on the GitHub issue — weakest; can be cleared by a manager for stale issues.
2. `Automated Fix Started` comment on the issue with the branch name — durable, but posted after branch creation.
3. **Remote branch `feature/issue-N` on `origin`** — strongest lock; exists as soon as the worker pushes. Before attempting to claim any issue (both in explicit and self-select paths), check `git ls-remote --heads origin feature/issue-N`. A non-empty result means the issue is owned; skip it.

If the remote branch exists but the `working` label and start comment are absent (e.g. manager cleared a stale label), the branch is still the authoritative lock. To take over such an issue, the manager must explicitly delete the remote branch first.

## Execution Notes

- Keep GitHub issue state as the source of truth.
- Before editing files for issue `N`, run `plugins/autocoder/scripts/start-issue-work.sh N` from the shared agents repo or installed plugin path. This claims the issue, switches to `feature/issue-N`, and posts the `Implementation Started` marker that peer workers use to validate the lock.
- If the issue-start helper fails, do not work that issue; select another claimable issue or report idle.
- Before landing — before `merge-launch.sh` / `merge-to-integration.sh` in `merge` mode, before `gh pr create` in `pr` mode — pass the **Pre-Landing Review Gate** in `plugins/autocoder/commands/fix.md`: a fresh-context review (`/code-review`, or fresh subagents with correctness / scope / security lenses) of the diff against the repo and the issue's intent, plus `/security-review` when the diff touches sensitive paths. Tag findings Important / Nit / Pre-existing; landing is blocked while any Important finding is open; Pre-existing findings go to `/record-issue`, not into this fix. At most 3 review-and-fix rounds (later rounds re-review only the new diff, never repeat a finding, fix the whole bug class), then escalate with `add-blocking-label.sh <N> needs-design`. Record the findings and their resolutions in the close comment or PR body.
- When an issue's work is committed and tests pass, land it on the shared integration branch with `plugins/autocoder/scripts/merge-to-integration.sh`. Auto-detect the branch first: `INTEGRATION_BRANCH=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@'); INTEGRATION_BRANCH="${INTEGRATION_BRANCH:-main}"`. Then: `plugins/autocoder/scripts/merge-to-integration.sh --feature feature/issue-N --issue N --integration "$INTEGRATION_BRANCH" --test-cmd "<repo test command>"`. After a successful merge, delete the local feature branch: `git branch -d feature/issue-N 2>/dev/null || git branch -D feature/issue-N 2>/dev/null || true`. It is worktree-safe (never checks out the integration branch locally), re-runs tests on the combined tree, and pushes with retry. **Never** merge into or push the per-worktree `main-wt-N` branch — that strands work off the integration branch and fragments the swarm's output.
- Landing model: each worker's merge job lands its branch, and jobs on one host queue, one landing per integration branch at a time, so siblings never race a push (`merge-queue-fns.sh`, #189; `AUTOCODER_MERGE_QUEUE=0` turns it off). **Merge trains** (the next 3–5 READY branches merged onto `train/<UTC>` by real merges in a scratch worktree, gated once as one tree, pushed once; a red train drops the member whose files the failure names and re-trains the rest) are an optional manager procedure with no plugin tooling; when a manager runs them, workers bank READY and do not launch merges. Stacks land at their tip; hot files and shared identifiers are claimed on the tracker first. See the README's "Landing" section.
- Prefer existing repo scripts for automation-heavy steps.
- As manager, decide idle-vs-busy with `worker-idle.sh --all`, never by eyeballing a pane capture: the agent TUI renders a bare `❯` input box while a turn is running, so reading the prompt line dispatches work over a busy worker. Panes it reports as `SELF` are the manager's own and must never be dispatched to.
- When acting as the manager of a swarm, periodically run `worker-health.sh`; for any worker it reports as UNHEALTHY (stalled AND high memory), run `restart-worker.sh --worktree <path> --agent codex` to recover it in place.
- Translate Claude slash commands into direct actions instead of preserving slash syntax.
- Continuous loops should be implemented with shell/session control, not Claude hooks.
- Do not depend on `agents/`; that tree is reserved for the OpenCode platform (see `agents/README.md`).
