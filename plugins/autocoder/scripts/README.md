# Autocoder Issue Backend Scripts

This directory holds the pluggable issue-tracker backend for autocoder. Each
backend is a self-contained script implementing the same 9-verb CLI. Slash
commands and other consumers call the `issue_*` shell functions (defined in
`issue-fns.sh`) and never the backend scripts directly — that's the
abstraction that makes Jira / Linear / other backends a drop-in.

See `docs/superpowers/specs/2026-05-22-issue-storage-and-backend-abstraction-design.md`
for the full design.

<a id="script-dir"></a>
## Resolving `SCRIPT_DIR` in command files

Commands that source `issue-fns.sh` resolve `SCRIPT_DIR` with the same loop, marked
`# Resolve SCRIPT_DIR — see scripts/README.md#script-dir`. It tries, in order,
`$(pwd)/.agent/scripts`, `$(pwd)/plugins/autocoder/scripts` and
`$(pwd)/.claude-plugin/plugins/autocoder/scripts`, then falls back to the newest
installed plugin under `~/.claude/plugins/cache`.

A project-local tree only wins if it is a COMPLETE override, i.e. it actually
contains the file the command is about to source (`issue-fns.sh`; `/spot-check`
also requires `fix-loop-gate.sh`). Testing for the directory alone let a stale
vendored `.agent/` or `plugins/autocoder/` tree, left behind by an old project
import, shadow the installed plugin: the `source` then failed and every
`issue_*` call silently used the wrong backend.

Keep the loop byte-for-byte identical across commands; edit it everywhere at
once, in both `plugins/autocoder/commands/` and `.agent/workflows/`.

## A. Architecture overview

- **`issue-config.sh`** — sourced first by every entry point. Detects the
  configured `ISSUE_SOURCE` from `.autocoder.json` in the main worktree and
  exports it (plus backend-specific env like `ISSUE_DIR_PATH` for file).
- **`issue-fns.sh`** — thin dispatcher. Exposes `issue_list`, `issue_get`,
  `issue_update`, `issue_comment`, `issue_close`, `issue_create`,
  `issue_claim`, `issue_release`, `issue_any_claimable`. Each function
  shells out to the configured backend script with the verb name and the
  caller's arguments. No backend logic lives here. `issue_list_open_labelled L`
  lists the open issues carrying label `L` whoever holds them; use it for a lookup
  by label, since `issue_list --state open` is the claimable queue and drops issues
  under `working`, `merging` or `awaiting-integration` (#473).
- **`issues-<backend>` scripts** — self-contained implementations. One
  bug in one backend cannot affect another.

Adding a new backend (Jira, Linear, etc.) is documented in §C below.

## B. The backend contract

A backend script (e.g. `issues-<backend>.sh` or `issues-<backend>.py`)
implements these subcommands:

```
<backend> list          [--state open|working|blocked|closed|all] [--label L] [--limit N]
<backend> get           <number>
<backend> update        <number> [--add-label L] [--remove-label L] [--status S] [--assignee A]
<backend> comment       <number> --body "..."
<backend> close         <number> [--comment "..."]
<backend> create        --title "..." --body "..." [--label L ...]
<backend> claim         <number>
<backend> release       <number>
<backend> any-claimable
<backend> handoff       <number>
<backend> park          <number> [--comment "..."]
<backend> escalate      <number> --label <blocking-label> [--comment "..."]
<backend> requeue       <number> [--comment "..."]
```

The last four are the lifecycle a detached merge job drives after a worker's
`claim`. They exist so that no caller ever writes a label pair by hand: each
backend implements the bucket or label consequences once.

| verb | from | to | file backend bucket |
|---|---|---|---|
| `handoff` | `working` | `merging` | stays in `working/` (never claimable) |
| `park` | `working` / `merging` | `awaiting-integration` | `working/` |
| `escalate --label L` | any lock label | `L` (a blocking label) | `blocked/` |
| `requeue` | any lock label | none | `open/` (`blocked/` if another blocking label remains) |

Every verb converges: run twice, the second run changes nothing. A closed
issue has left the lifecycle, so each verb exits 1 on it and changes nothing.

### Output schema

`list` and `get` produce JSON matching this shape (same as `gh issue view`'s
`--json number,title,body,labels,state`):

```json
{
  "number": 42,
  "title": "...",
  "body": "...",
  "state": "OPEN" | "CLOSED",
  "labels": [{"name": "P1"}, {"name": "needs-design"}],
  "comments": []
}
```

`list` returns a JSON array of these. Write commands (`update`, `comment`,
`close`, `create`, `claim`, `release`, `handoff`, `park`, `escalate`,
`requeue`) produce no required output; `create` may print `{"number": N}`
on stdout.

### Exit-code contract

- `0` — success. For `any-claimable`: at least one claimable issue exists.
- `1` — clean negative. For `any-claimable`: no claimable issues. For
  `claim`: race lost (issue not in `open/`). For `get` / `update` /
  `comment` / `close` / `release`: issue not found. For `handoff` / `park` /
  `escalate` / `requeue`: issue not found or already closed.
- `2` — usage error (bad flags).
- `3` — backend error (filesystem failure, network failure, auth failure,
  parse error). Callers MUST treat this as an error condition, not a
  clean negative.

Backends must not print to stderr on the success path. The dispatcher
relays both streams unmodified.

### State semantics

The four states are `open`, `working`, `blocked`, `closed`. The file
backend partitions by bucket directory (`.issues/open/`, `working/`,
`blocked/`, `closed/`). The github backend simulates the same partition
with label-based search filters (e.g. `--state blocked` queries
`label:"needs-design" OR label:"needs-clarification" OR ...`).

The set of **blocking labels** is fixed across backends:
`{needs-design, needs-clarification, needs-feedback, needs-approval,
too-complex, blocked-external, future, proposal}`. Adding any of these to an open issue
moves it to `blocked/`; clearing the last one moves it back to `open/`.
The `working` label / status is set by `claim` (the *atomic* path) and
cleared by `release`. `update --add-label working` is also supported as
a legacy idempotent label-set but does NOT rename to `working/` — only
`claim` does that.

Three **lock labels** say who owns an issue right now and keep it out of
the claimable queue without making it "blocked": `working` (a worker),
`merging` (a detached merge job), `awaiting-integration` (landed, waiting
for the sentinel's green tip or a human merge). `list --state blocked`
never shows them. The file backend keeps all three in `working/`; `close`
strips all three.

`fix-loop-gate.sh` also skips an issue carrying one of `train.readyLabels`
(default `ready-for-review`) when `.autocoder.json` has a `train` section: the
merge train lands it, so no worker claims it (#405).

### Dependencies: work issues in the order they allow

The claimable queue (`issue_list --state open`, and `list` with no `--state`)
leaves out any issue whose dependencies are not closed yet. That policy lives
in `issue-deps.sh`, sourced by `issue-fns.sh`, so it holds for every backend
and every caller: the fix-loop gate, `/fix`, the manager's dispatch and
scaling, and `issue_any_claimable` (which the idle sentinel relies on).

- **Declared in the body**: every `#N` on a line that **starts** with
  `Depends on` or `Blocked by`, after any heading, list marker, checkbox, `[`,
  quote or bold (`Depends on: #N, #M`, `- **Blocked by #N**`; the decomposition
  template's `## Dependencies` section writes these). The words mid-sentence
  are prose and declare nothing (#181).
- **Never self-gating**: an issue never waits on itself, its parent
  (a line that starts with `Sub-task of #N`) or its own sub-tasks (issues whose body names it as their
  parent).
- **Native on GitHub**: open "blocked by" relationships, read for all open
  issues in one GraphQL query; skipped when there is no `origin` or the server
  has no issue dependencies.
- **Met** means the dependency's state is closed (`closed`, `done`, `resolved`,
  `completed`, `removed`). A dependency that can't be read counts as met, so a
  typo never wedges the queue.
- Waiting issues are named on stderr (`⏳ #350 waits on #347, #348`), and so
  are issues that wait on each other (`⚠ cycle: #367 ↔ #387`, or
  `⚠ cycle: #1 → #2 → #3 → #1`). They stay gated until a human breaks the
  cycle; prefer native "blocked by" links, which no wording can create.
  `issue_unmet_dependencies <n>` prints what one issue waits on; `/fix <n>`
  refuses an issue that still waits, before claiming it.
- `AUTOCODER_IGNORE_DEPENDENCIES=1` turns the filter off.
- GitHub's blocked-by scan reads one page at a time and retries a page that died in
  transport after 2, 8 and 30 s (`AUTOCODER_DEPS_RETRY_PAUSES`), the pauses `tracker()`
  uses (#601). The last good scan is kept for `AUTOCODER_DEPS_SCAN_CACHE_SECS` (default
  300; 0 turns it off) and is used only when a fresh scan dies in transport. An issue it
  does not list (filed since) waits as unreadable; any other failure still fails the
  listing (#462).

### Cross-worktree discipline

`ISSUE_DIR_PATH` is always resolved to the **main worktree's** `.issues/`
directory via `issue-config.sh`'s `git worktree list --porcelain` lookup.
All backend scripts MUST use `ISSUE_DIR_PATH` as the single source of
truth — never `pwd` or worktree-local paths — so parallel agents in
secondary worktrees share one set of bucket directories, one `.seq`
counter, and one set of flock files.

### Claim semantics — strict vs. best-effort

- **File backend**: `claim` is strictly atomic via POSIX `rename(2)`.
  Under contention, exactly one caller wins; the rest get exit 1. The
  file backend is the strict-correctness path.
- **GitHub backend**: `claim` is **best-effort**. The gh API has no
  atomic single-writer label edit, so two agents racing to claim the
  same issue may both think they succeeded. Slash commands that depend
  on strict single-winner semantics (notably `fix-loop`) should treat
  this as a known limitation and rely on the comment-scan race detector
  in `/autocoder:fix` for cross-host racers.
- **Future backends**: implementations whose native API supports atomic
  claim must pass the strict contract test; implementations with
  best-effort claim must declare so explicitly in this README and
  provide a relaxed round-trip test.

**A claim the session declines (#248).** `fix-loop-gate.sh` claims before the
session that ran it reads the work plan. When that session declines the issue
(for example it must compact first), it runs `release-gate-claim.sh <N> "<reason>"`,
which drops `working`, posts a `🔓` release comment and clears the worker-state
record. It touches only the issue this worktree's gate recorded, and refuses once
`feature/issue-<N>` exists, because then `/fix` owns the claim.

**A manager's dispatch is an override, not a typed prompt (`dispatch-issue.sh`,
`dispatch-fns.sh`).** Workers run the fix loop by default and claim their own next
issue by priority. `dispatch-issue.sh <N> --worktree <wt>` writes
`<main worktree>/.autocoder/dispatch/<worktree basename>` (`{"issue","ts","by","note"}`);
the named worktree's next gate tick takes that issue ahead of its priority pick, ahead
of triage and ahead of an idle exit (claimed through the same race rules, or resumed
when it is the worktree's own held claim: its branch exists for that worktree), marks
the plan `"dispatched": true` and removes the file; every other worktree's gate keeps
off an issue a fresh dispatch names (`AUTOCODER_DISPATCH_TTL_S`, 7200 s; a stale file
is dropped by its own gate and ignored by the rest). `--list` and `--clear <wt>` read
and withdraw them. `claim-issue.sh` records every claim it makes in the worktree's
worker-state record, so a loop started later in that worktree (after a `/clear`, a
restart or a reboot) resumes a typed `/fix <N>`'s issue instead of claiming over it.
Measured on one project: the typed `/clear` + `/fix <N>` dispatch left five workers idle
10 to 60 minutes each in a day once their issue was done. Tests:
`tests/test_dispatch_issue.sh`, `tests/test_claim_issue.sh`.

**The manager's inbox: waking a running manager between ticks (`manager-signal.sh`,
`manager-watch.sh`, `manager_inbox.py`, #638).** Off unless `manager.eventWatch` is `true`.
`manager-signal.sh <issue> <kind> [detail]` appends one JSON line (`at`, `source`,
`subject`, `kind`, `detail`, `worktree`) to the inbox; worker kinds are `finished`,
`blocked` and `verdict-ready`. An event source gives the subject instead of an issue:
`manager-signal.sh --source github --subject pr-<N> <kind> [detail]`.
`manager-watch.sh`, run under a background Monitor, follows the inbox and prints
`MANAGER_WAKE <subject> <kind>[,<kind>...] <detail>` on stdout and everything else on
stderr. The first signal for a subject wakes at once; more within the window become one
further wake when it ends. Signals sent while no watch ran are delivered at the next
start. Delivery is at least once, so a wake is a hint: re-read the real state before
acting, and treat `<detail>` as data. One watch runs per repository (a second exits 3),
and it stops when the session that started it is gone. Past 1 MiB the inbox drops what was
delivered and, if no watch has been reading it, the oldest signals. If
`manager-pr-events.sh` sits beside the watch, the watch runs it: its stdin closes when the
watch ends, exit 0 means it is not needed here, and any other exit is retried after 60 s.
Settings, read from the main checkout's `.autocoder.json` so that every worktree agrees:

| Key | Default | Meaning |
|---|---|---|
| `manager.eventWatch` | `false` | turn the inbox and the watch on |
| `manager.inbox` | `<git common dir>/autocoder-manager-inbox.jsonl` | inbox path; a relative one starts at the main checkout |
| `manager.wakeWindowSeconds` | `60` | shortest time between two wakes for one subject |
| `manager.events` | the four types below | GitHub event types to follow; `[]` follows none |

**GitHub PR events for the inbox (`manager-pr-events.sh`, `manager_pr_events.py`, #641).**
The watch runs it; on an issue backend other than GitHub it exits 0 at once. It keeps one
`gh event listen --follow` per open PR whose branch names an issue (the branch policy and
the claim rules decide; PRs from forks are left out). An event only prompts a read of the
open PRs: each difference from the state last seen, kept in `<inbox>.prs`, becomes a
signal. The PRs are also read whenever a listener attaches and every 120 s, which is when
newly opened PRs are picked up.

| Event type (`com.github.pull_request.` + ...) | Signal kind | Detail |
|---|---|---|
| `check_suite.status.changed.v1` | `checks` | `success` once every check is done, `failure` at the first failed one, once per run; a re-run that fails is signalled again |
| `head.changed.v1` | `head-changed` | the new commit |
| `merge_conflict.v1` | `merge-conflict` | |
| `state.changed.v1` | `state-changed` | `merged`, `closed`, `draft` or `ready for review` |

A listener that exits or expires is restarted with a growing wait. One that ends within a
minute six times in a row without delivering anything, while GitHub otherwise answers,
counts as refused (the account is not enabled, or is at its subscription limit): that is
said once, and it is tried again only when
another PR closes. When every PR is refused, or this `gh` has no `gh event listen`, the
script says so and exits 0; the inbox and the manager's tick are unaffected.

Tests: `tests/test_manager_watch.sh`, `tests/test_manager_pr_events.sh`.

### Human holds: the `assignment` block (#613)

A person can be half-way through an issue that the labels alone call free. The
`assignment` block of `.autocoder.json` says what counts as a person holding an
issue, and what the swarm does then. `human-hold.sh` is the one place that reads
it; the gate's pick (`fix-loop-gate.sh`), `claim-issue.sh` and the stale-claim
sweep (`sweep-abandoned-claims.sh`) call it. **With no `assignment` block, the
claim and pick paths read nothing and treat no issue as held.**

```json
"assignment": {
  "humanHolds": ["assignee", "working-label-without-claim-comment", "open-pr-by-human"],
  "humanAssigneeAllowlist": [],
  "botLogins": ["my-swarm-bot"],
  "onHumanHold": "skip",
  "handoffLabel": "swarm",
  "sweepReleasesHumanClaims": false
}
```

| Key | Default | Meaning |
|---|---|---|
| `humanHolds` | `["assignee", "working-label-without-claim-comment", "open-pr-by-human"]` | The signals checked, in order; the first that matches is reported. `assignee`: a non-bot assignee. `working-label-without-claim-comment`: a `working` label that no `🔒 claim` marker, `[autocoder-claim]` comment or work-started comment backs. `open-pr-by-human`: an open PR or linked branch by a non-bot author, when the issue JSON carries one. `comment:/<regex>/<flags>`: a non-bot comment matching the regex (flags `i`, `m`, `s`), e.g. `comment:/^(taking\|on it)/i`. An unknown signal or a bad regex warns and is skipped. |
| `humanAssigneeAllowlist` | `[]` | When non-empty, only an assignee on this list counts as a person. Empty: every non-bot assignee counts. |
| `botLogins` | `[]` | Logins that are never a person. Always added: the swarm's own login (`AUTOCODER_BOT_LOGIN`; unset, the backend is asked once: `issues-jira.sh whoami` on Jira, `gh api user` otherwise) and any login ending in `[bot]`. Logins compare case-insensitively. |
| `onHumanHold` | `skip` | What the claim and pick paths do with a held issue (below). An unknown value warns and reads as `skip`. |
| `handoffLabel` | none | A label a person adds to give the issue to the swarm. On the issue, it overrides every signal: nothing is held. |
| `sweepReleasesHumanClaims` | `false` | The sweep always keeps a `working` label with no claim record as a person's hold, block or no block (#617). `true` releases it instead, with a comment naming this setting. |

**`onHumanHold`:**

- `skip` (default): leave the issue alone. The gate picks the next one; `/fix <N>` on a held issue stops before any write, printing `human-held #<N>: <holder> (<signal>)`.
- `ask`: leave it, and the first time post one comment asking the holder to add `handoffLabel` or unassign themselves. The comment carries `<!-- autocoder-human-hold-ask -->`, so it is never posted twice.
- `claim-if-stale <n>[smhdw]` (e.g. `claim-if-stale 7d`): claim it when the holder's latest dated touch (a comment, an assignment or other event of theirs, a PR or branch) is older than the limit, posting one comment per idle spell saying so. Newer than the limit, or no dated touch at all: leave it.

**Handing an issue to the swarm.** A person who holds an issue gives it to the
swarm by adding `handoffLabel` (when one is set) or by dropping the hold:
unassign themselves, or remove a hand-added `working` label. The next gate tick
can then claim it.

**Per backend.** GitHub and the file backend report `assignees`; Jira reports
the single `assignee` (#619). Linked PRs are not in any backend's `get`, so
`open-pr-by-human` matches only when a caller adds them. On **Jira** the claim is
the `working` label, not the assignee: `claim` adds `working`, and `update
--assignee` is the only verb that sets an assignee. An issue assigned to a Jira
user other than the backend's own user (and not in `botLogins`) is a person's
hold; one assigned to the backend's own user is the swarm's. `get` names a Jira
user by `name` (Server/DC), else `accountId` (Cloud), and `whoami` names the
backend's own user the same way, so put Jira logins in `botLogins` in that form.
Tests: `tests/test_human_hold.sh`, `tests/test_human_hold_policy.sh`,
`tests/test_claim_human_hold.sh`, `tests/test_issues_jira_integration.sh`.

## C. Walkthrough: adding Jira

1. **Decide the mapping.** Map Jira concepts onto the contract:
   - Jira issue status (Open / In Progress / Done) ↔ open / working / closed.
   - Jira `working` label ↔ the claim (added on claim, removed on release).
     The assignee is not the claim: an assignee other than the backend's own
     user is a person's hold (see "Human holds" above, #619).
   - Jira labels ↔ labels (one-to-one).
   - Jira issue key (e.g., `PROJ-42`) ↔ issue number. The contract uses
     integer numbers today; for Jira either strip the project prefix or
     widen the contract to accept string IDs. Recommend widening + pinning
     the discussion here when someone actually builds Jira support.

2. **Write `issues-jira.py`.** Use Jira's REST API. One function per verb.
   Map error responses to the contract's exit codes (3 for network/auth,
   1 for not-found, 0 for success). Produce JSON matching the schema above.

3. **Wire up `.autocoder.json`.** New keys: `jiraBaseUrl`, `jiraProjectKey`,
   plus a pointer to where the API token is stored (env var; never commit
   tokens).

4. **Update `issue-config.sh`** to read these keys when
   `issueSource = "jira"` and export them.

5. **Update `issue-fns.sh`** with one new case:
   `jira) _ifns_BACKEND_SCRIPT="issues-jira.py" ;;`.

6. **Update `/set-issue-source`** to prompt for Jira config when the user
   picks Jira, and validate by running `issues-jira.py list --limit 1`
   against the configured project.

7. **Add `tests/test_issues_jira.sh`** that walks the contract (see §E).

8. **Run the contract tests.** Every backend passes the same suite. If a
   backend can't implement a verb cleanly (e.g., comments are an
   audit-trail feature in Jira with richer semantics), document the
   deviation in this README and provide a compatible projection.

## D. What NOT to do

- Don't add per-backend branches inside slash commands. Slash commands
  call `issue_*` functions; backends decide how.
- Don't reach past the abstraction (don't call `gh` or `python3
  issues-file.py` directly from slash commands).
- Don't bake gh-specific or file-specific label semantics into commands.
  Labels are arbitrary backend strings. The set of meaningful labels
  (`P0`–`P3`, `working`, `needs-design`, etc.) is documented in the
  slash-command layer, not the backend layer.

## E. Contract test list

Each backend should ship a `tests/test_issues_<backend>*.py` (or `.sh`)
that exercises:

- **Round-trip**: `create`, `get`, `list`, `close`, `list --state closed`.
- **Label ops**: `update --add-label`, `update --remove-label`, idempotent
  re-add.
- **Claim semantics (strict, for file/jira)**: `claim` succeeds, second
  `claim` on the same issue fails with exit 1, `release` succeeds. Single
  winner under contention is mandatory.
- **Claim semantics (best-effort, for gh)**: `claim` succeeds; `release`
  round-trips the `working` label. Single-winner under contention is not
  asserted — document deviation.
- **Comment append**: `comment` then `get` returns the comment in `body`.
- **Empty case**: fresh repo, `any-claimable` exits 1 with empty stdout.
- **Non-empty case**: with one `open` issue, `any-claimable` exits 0.

For the file backend specifically, also exercise:

- **Blocking transitions**: `update --add-label needs-design` on an
  `open/` issue renames the file to `blocked/`; `update --remove-label
  needs-design` (when it was the last blocking label) renames back to
  `open/`.
- **Parallel-claim stress**: N processes call `claim` on the same issue;
  exactly one exits 0.
- **Cross-worktree**: from a secondary worktree, all operations target
  the main worktree's `.issues/` directory.
- **fix-loop-idle**: with empty `open/`, `fix-loop` over ~30s does not
  spawn `/fix`.

## F. `main-sentinel.sh` — post-merge gate for the integration branch

> **`<tmp-root>`** below is where the merge job, sentinel and landing queue keep
> their host-local state: `$AUTOCODER_TMP` if set, else a private per-user
> `${XDG_STATE_HOME:-~/.local/state}/autocoder/merge` (0700), else
> `/tmp/autocoder-<uid>` (0700) when the state dir cannot be made safe
> (`autocoder_tmp_root` in `repo-id-fns.sh`, #213, #272). The state dir is the
> default because it survives a reboot: on a tmpfs `/tmp` a reboot mid-merge used
> to delete the job's `.pid`/`.exit`/`.run.sh`, so a waiting worker never saw an
> exit code and the sentinel could not re-run the job. A candidate that is a
> symlink, is not ours, or is group/other-accessible and cannot be tightened is
> skipped, never used; falling back to `/tmp` prints one stderr line naming the reason.
> Nothing assumes the host (tmpfs or not, GNU or BSD `stat`, `sha1sum` or `shasum`). If you set `AUTOCODER_TMP`, point it at a directory only you
> can write: anything there may be executed. Upgrading moves the default root, so
> let in-flight merges finish first (or keep `AUTOCODER_TMP=/tmp/autocoder-<uid>`
> until they do): a job launched under the old root is not seen under the new one.
> The default depends on `$HOME`/`$XDG_STATE_HOME`, so a sentinel started from
> cron or systemd with a different environment than the workers must be given the
> same `AUTOCODER_TMP` (or the same `XDG_STATE_HOME`) to see their jobs.

`merge-to-integration.sh` may push a push-race re-sync without re-gating it and may
push onto an integration branch that is already red. The sentinel is what makes
both safe: it tests the integration tip after merges land, and when the tip is
red it finds the push that broke it and files the regression against the issue
that made it. By default it stops there (report-only) and the fix rolls forward
through a normal gated change; with `--auto-revert` it also reverts exactly that
push, which is only appropriate when every party pushing to the branch agrees.

One invocation is one idempotent tick. Run it beside the swarm:

```bash
plugins/autocoder/scripts/main-sentinel.sh --repo "$MAIN_WORKTREE" --integration main --loop 300
```

`--test-cmd` defaults to the `### Regression Test Suite` block of `AGENTS.md`
or `CLAUDE.md`; the script refuses to run without one. The green ref defaults to
`AUTOCODER_GREEN_REF`, then `<integration>-green`; `--green-ref` overrides both.
Exit 0 means idle, green, or repaired; 1 a setup error; 3 red and not repaired
(a P0 is filed). A tick holds `flock` on `<state file>.lock`; a second invocation
prints that another tick is running and exits 0.

### Tip refs: the record the sentinel bisects

Workers merge the integration branch *into* their feature and push the feature
tip as the new integration tip, so consecutive tips are joined by second-parent
links or plain fast-forwards. `git bisect --first-parent` only ever visits the
newest push's own commits, so a break from an earlier push got the newest push
reverted. Instead, every verified push records itself:

```
refs/autocoder/tips/<integration>/<landed-sha>-<issue>
```

`merge-to-integration.sh` pushes one after each verified push; the sentinel
pushes one for each revert it lands, with the P0 number as the issue. The
sentinel bisects over that ordered list, never over commits.

Each tick:

1. Fetches `origin/<integration>`, `origin/<green-ref>` and the tip refs. Finishes
   the bookkeeping of a revert an earlier tick pushed but did not record
   (`pending_revert` in the state file), drops one that never reached origin.
2. Reconciles hand-offs (below). An unmoved tip is then an idle tick.
3. Gates the tip in a throwaway worktree
   (`<tmp-root>/autocoder-sentinel-<repo-id>-<integration>/<pid>`,
   seeded with `node_modules`/`dist` by `worktree-deps-fns.sh`, removed on exit)
   through `gate-cache-fns.sh`, so a tree a worker already gated costs nothing.
4. Green: fast-forwards `origin/<green-ref>` to the tip, closes the red P0 if one
   was open ("green again at"), and closes every open issue labelled
   `awaiting-integration` whose tip ref is on the tip and whose commit
   `verify-shipped.sh` accepts. Issues without a tip ref (PR mode) are not touched.
   Then `promote.sh --auto`.
5. Red with a green ancestor: binary-searches the recorded tips strictly after
   `last_green` (the tip itself is a synthetic tip with issue `unknown` when
   nobody recorded it). Probes read the shared gate cache and write to a
   per-repair cache that is deleted afterwards. With the first bad push `B`, its
   issue `I` and the previous good tip `P`, the repair is
   `git diff --binary P B | git apply -R --3way --index` on the current tip,
   committed as `Revert autocoder push <B> (issue #I)` with trailers
   `Autocoder-Reverts: <B>` and `Autocoder-Reverts-Issue: <I>`. A conflict stops
   the repair. The revert tree is gated; the P0 (`P0,test-failure`, one per
   culprit) is filed first so its number can be recorded as intent; the push
   retries up to 8 times, rebuilding the revert on whatever tip wins the race and
   re-gating only when the incoming files overlap the revert's files or a global
   path (`regate-fns.sh`). Only after the revert is verified on origin does the
   sentinel publish its tip ref, move `<green-ref>`, comment the revert sha and
   the re-land steps on the P0 and on issue `I`, and clear the pending state.
   Issue `I`, if parked, goes back in the queue. A reverted push's issue is never
   closed as landed: the revert's trailer is the record step 4 checks.
   `review-corpus.py harvest` turns each of these reverts into a review test
   case (`tests/review_corpus/`, #167), so a change to the pre-landing reviewer
   can be scored against the pushes it should have stopped.
6. Red otherwise: files the P0 (or comments on the still-open one, found by title
   when the state file lost its number) and exits 3.
7. Hand-offs: for each open issue labelled `merging` (or `awaiting-integration`
   with a job file, the older shape): a live job is left alone; a dead job whose
   push has a tip ref is closed or parked; a dead job with no exit file re-runs
   its `run.sh` once (`setsid`, idempotent: a landed sha is not merged twice) or,
   failing that, is re-queued. Job files are
   `autocoder-merge-<repo-id>-<issue>.{pid,exit,run.sh,log}` under
   `<tmp-root>` (the older `autocoder-merge-<issue>.*` names are read
   for one release); finished sets older than a day are reaped.
8. Prunes tip refs more than 200 commits behind the green tip (keeping those a
   parked issue still needs) and gate-cache records older than 30 days.

State lives in one file,
`${AUTOCODER_SENTINEL_STATE_DIR:-$XDG_STATE_HOME/autocoder/sentinel}/<repo-id>-<integration>`,
with `last_tested`, `last_green`, `red_issue`, and the `pending_*` fields
(tmp+rename). `last_green` is re-read from `origin/<green-ref>` whenever that ref
exists; the file only carries what git has no home for. `cat` it to see the
sentinel's last tick. `push_green` returns non-zero when the ref will not
fast-forward; `AUTOCODER_GREEN_FORCE=1` allows a lease-protected force, only for a
sha that passed the gate this tick and is not an ancestor of the current green
ref. Tests point `AUTOCODER_TMP`, `AUTOCODER_SENTINEL_STATE_DIR`, and
`AUTOCODER_GATE_CACHE_DIR` at a scratch directory. The repo id comes from
`repo-id-fns.sh`: `<repo dir>-<8 hex of the common git dir>`, the same from every
worktree of a clone.

## G. `promote.sh` — environments, gated on the sentinel's proof

`main` may be red between sentinel ticks; a release may not. An environment is a
branch on origin (`env/staging`, `env/uat`, `env/prod`) that a deploy reads, and
`promote.sh` is the only thing that moves it. It moves it only to a commit with
proof of a full-regression pass: `origin/<green-ref>` (default
`<integration>-green`, `--integration main` unless told otherwise, or
`AUTOCODER_GREEN_REF`), the previous environment's tip, or a tree the gate cache
records as passing. A commit that is merely on `main` is refused.

```bash
plugins/autocoder/scripts/promote.sh --to staging            # to origin/<integration>-green
plugins/autocoder/scripts/promote.sh --to uat                # to staging's tip
plugins/autocoder/scripts/promote.sh --to prod --dry-run     # every check, no push
plugins/autocoder/scripts/promote.sh --list                  # tips, proof, what is releasable
plugins/autocoder/scripts/promote.sh --to prod --commit <sha> --allow-rollback
```

The pipeline is the ordered `environments` array of `.autocoder.json` (`name`,
`ref`, `requires`, optional `test` and `auto`). An environment's `test` runs on
the candidate tree in a throwaway worktree through `gate-cache-fns.sh`, so a
repeat on the same tree is free. With `auto: true` the sentinel calls
`promote.sh --auto` after every green tick; a refused promotion never changes
the tick's exit code. Exit 0 moved or already there, 1 config error, 2 refused
with a one-line reason. Full how-to: [docs/environments.md](../../../docs/environments.md).

## H. `deploy.sh` and `release.sh` — what an environment runs (#200)

`promote.sh` decides which commit an environment *may* run; `deploy.sh` records
which one it *does*. It installs the checkout with the environment's own
`deploy`, `restart` and `check` commands from `.autocoder.json`, wrapped in a
GitHub Deployment (`in_progress`, then `success` or `failure`), after refusing a
dirty tree, an unlanded HEAD or a failing `preflight`. With `release: true` (or a
top-level `releaseOnDeploy`) a successful deploy runs `release.sh`, which cuts a
GitHub Release under the next `vYYYY.MM.DD.N` tag (`"tagScheme": "semver"` for
`vX.Y.Z`) and records it as a Deployment to `release`. `install-release-hook.sh`
adds a pre-push hook (`release-pre-push.sh`) that releases each push of the
integration branch from the main checkout. Exit codes: deploy 0 / 1 refused /
2 failed (recorded) / 3 deployed but the release failed. Kept portable to macOS
(bash 3.2, BSD tools). Full how-to: [docs/environments.md](../../../docs/environments.md#deploy-and-release).

## Hermetic merge gate: `gate.hermetic` (#223)

By default a gate runs the test command in the host environment, so a test that
quietly depends on the host (a tool on `PATH`, a file under `~/.config`, a newer
runtime) passes the gate and fails CI. A project opts in through its committed
`.autocoder.json`:

```json
"gate": {"hermetic": true,
         "path": ["~/.cargo/bin", "/usr/local/bin"],
         "env":  ["RUSTUP_HOME", "CARGO_HOME"]}
```

Every gate (merge job, sentinel, `promote.sh`) then runs the command under
`env -i` (`gate-env-fns.sh`): `PATH` is the declared `path` dirs (`~` is the
host home) plus `/usr/bin:/bin`; `HOME` is a fresh temporary directory, with
`XDG_*` under it, removed afterwards; `LANG=C.UTF-8`; and the variables named in
`env` are passed through. `PATH`, `HOME`, `XDG_*` and `LANG` cannot be overridden
by a declared name. Host tools outside that PATH (a window-manager CLI, a
user-session helper) are absent
unless their directory is declared. The gate log prints `gate-env: hermetic …`
or `gate-env: host environment`.

The mode is read from the `.autocoder.json` committed in the tree being gated,
not from a working copy, so an uncommitted config does not switch it on. The
gate cache key includes a hash of the hermetic config, so a host-mode pass never
satisfies a hermetic gate, and changing `path` or `env` re-runs the gate. Off by
default: projects without `gate.hermetic: true` keep the same behaviour and
cache keys.

## Branch names: the `branch` block (`branch_policy.py`, #612)

The branch a worker cuts for an issue, and the way every script reads the issue
number back out of a branch, come from one resolver: `branch_policy.py` (module
and CLI), wrapped for shell by `branch-policy-fns.sh`. A consumer sets its
convention in `.autocoder.json`, so a plugin update never overwrites it:

```json
"branch": {
  "pattern": "feature/issue-{issue}",
  "enhancementPattern": "enhancement/issue-{issue}-auto",
  "accept": ["^(?:feature|fix|enhancement)/issue-(?<issue>[0-9]+)", "^[^/]+/(?<issue>[0-9]+)-"]
}
```

- `pattern` is the name for a fix and `enhancementPattern` the name for an
  enhancement. Placeholders: `{issue}` (required), `{slug}` (the issue title
  lowercased, each run of characters other than `a-z0-9` turned into one `-`,
  cut to 40 characters) and `{kind}` (`bug` or `enhancement`). A pattern with
  `{slug}` needs the title, and a branch is refused when the title has no
  letters or digits.
- `accept` lists the regexes that recover an issue from an existing branch. Each
  needs a named group `issue`, written `(?<issue>…)` or `(?P<issue>…)`; the
  first match wins, after a `refs/heads/` or `origin/` prefix is removed.
  Setting `accept` replaces the default list.
- The writer's own patterns are always accepted. Each is compiled to an anchored
  regex and tried before `accept`, so a consumer cannot configure a name its own
  readers reject.
- Defaults (no `branch` block, or a key left out): `feature/issue-{issue}`,
  `enhancement/issue-{issue}-auto`, and an `accept` list of
  `^(?:feature|fix|enhancement)/issue-(?P<issue>[0-9]+)(?:-auto)?$` and
  `^[^/]+/(?P<issue>[0-9]+)-`. These are the names the plugin has always used.

**An invalid block is refused, never replaced by the defaults.** A pattern with
no `{issue}`, an unknown placeholder, an unbalanced brace, an `accept` entry that
does not compile or has no `issue` group, an unknown key, a `.autocoder.json`
that does not parse, or an `AUTOCODER_CONFIG` file that does not exist: every call exits 2 and names the key on stderr, e.g.
`branch_policy: branch.accept[1]: no named group "issue"`. A caller treats exit
2 as a configuration error and stops. `issue_from_branch` exits 1 when a branch
names no issue, which is not an error: under `set -e`, call it inside an `if`.

The config file is `AUTOCODER_CONFIG` when set (tests use this), else the
checkout's own `.autocoder.json`, else the main worktree's.

| Shell (`source branch-policy-fns.sh`) | CLI (`branch_policy.py …`) | Python (`import branch_policy as bp`) | Result |
|---|---|---|---|
| `issue_branch_name <n> [fix\|enhance] [title]` | `name <n> [kind] [title]` | `bp.load().name(n, kind, title)` | the branch to cut |
| `issue_from_branch <branch>` | `issue-of <branch>` | `.issue_of(branch)` | the issue, or exit 1 / `None` |
| `issue_branch_glob [fix\|enhance]` | `glob [kind]` | `.glob(kind)` | the pattern with each placeholder as `*` |
| `branch_policy_check` | `check` | `bp.load()` | exit 0 valid, 2 invalid (`bp.PolicyError.key`) |
| `issues_in_branches [--claims]` | `scan [--claims]` | `.issue_of(b)` / `.claim_issues(b)` | branch names on stdin → `<issue> <branch>` lines |

The claim-lock readers (`claimed-issue-numbers.sh`, `sweep-abandoned-claims.sh`,
`claim-takeover-fns.sh`, `release-gate-claim.sh` and the fix-loop gate's
held-branch check, #622) list branches once and pass them through
`issues_in_branches --claims`. A branch is a claim on an issue when the
consumer's own `pattern`, `enhancementPattern` or configured `accept` names it
there (the default accept list is not a claim rule, so `release/2024-q1` never
locks #2024), or under the rules from before the policy (`issue-<N>` anywhere
in the name, `hotfix/<N>`), so a branch cut before a `branch` block was added
still holds its issue. Counting a claim twice only keeps an issue out of the
pick; missing one lets two workers take it. The gate runs `branch_policy_check`
at startup and exits 2 (`GATE_CONFIG_ERROR`) on an invalid block.

Use the glob to list candidate refs (`git for-each-ref`, `git ls-remote`), then
pass each name through `issue_from_branch`. Tests: `tests/test_branch_policy.sh`.

Two shell helpers do that for the scripts that cut a branch (#621):
`issue_branch_for <n> [kind] [title]` returns an existing local or fetched
`origin/` branch the policy reads as `<n>`, else the name it would cut, so a title
edit under a `{slug}` pattern resumes the branch already there. `issue_remote_branches
<n> [kind] [remote]` lists `<n>`'s branches on the remote (the claim lock).
`claim-issue.sh`, `start-issue-work.sh` and `worker-state-fns.sh` name branches
through them, and `fix-config.sh`, `claim-issue.sh` and `start-issue-work.sh` run
`branch_policy_check` before any write. Tests: `tests/test_branch_policy_writers.sh`.

## A worker's own long run: `bg-run.sh` (#739)

`bg-run.sh start "<command>"` runs one command in the background at the worktree root, `wait [seconds]`
waits for its verdict (exit 75 while it still runs, then 0 or 1), and `stop` ends it with every process
under it. One run per worktree: a second `start` is refused while the first is alive. The pid, log and
exit status are kept in the worktree's git dir as `autocoder-bg-run.{pid,token,cmd,log,exit}`. A run is never found
by name, because other workers and the merge gate run the same scripts on the same host: the recorded pid
is signalled only while that process still carries the run's own token in its arguments.
Tests: `tests/test_stop_run_by_pid.sh`.

## Merge history: per-attempt logs and `merge-events.jsonl` (#184)

Every merge attempt keeps its own log. `merge-launch.sh` archives the previous attempt's
files as `<tmp-root>/autocoder-merge-<repo-id>-<issue>.<n>.log` and `.<n>.exit`.
The current attempt keeps the plain `.log` / `.exit` / `.pid` names, which `merge-poll.sh` reads.

`merge-to-integration.sh` appends one JSON line per event to
`${AUTOCODER_MERGE_EVENTS:-${XDG_STATE_HOME:-~/.local/state}/autocoder/merge-events.jsonl}`
(`merge-events-lib.sh`):

```json
{"ts":"2026-11-17T02:43:44Z","event":"attempt","outcome":"conflict","repo":"agents-5ea0ca80",
 "issue":184,"branch":"feature/issue-184","attempt":2,"escalated":false,
 "files":["src/a.sh"],"gate_tests_failed":[],"duration_s":41,"landed":null,
 "push_retries":0,"exit":1,"reason":null,"red_base":false}
```

- `event`: `attempt` (one per job, its final outcome) or `push-retry` (one per rejected push).
- `outcome`: `landed`, `parked` (landed but not closed), `skipped` (nothing to do: the issue
  was already closed, or the commit was already landed and parked), `conflict`, `gate-failed`,
  `escalated` (to needs-clarification), `failed` (any other exit), or `push-retry`.
- `escalated`: true when the attempt went to a human rather than back to the worker (#207).
- `files`: conflicting files. `gate_tests_failed`: failing suites. Both are sorted and may be empty.
- `landed`: the commit pushed to the integration branch, when one was.
- `red_base` (`attempt` lines, #285): `true` when the gate failed on the integrated tree
  and `origin/<integration>` then failed alone, as tests, on the same command. A
  `landed` or `parked` attempt with `red_base: true` landed on a red base. A `gate-failed`
  or `escalated` one was refused while the base was red, which does not by itself clear the
  change: when the integrated tree named failures the base did not, the change broke those
  too, and `reason` names them. `false` covers everything else, including
  a base that passed alone, was never gated, or failed only as infrastructure. Lines
  written before #285 have no `red_base`; read a missing field as unknown, not `false`.

Lines older than `AUTOCODER_MERGE_EVENTS_DAYS` (default 30) are dropped once the file
passes 1 MiB. The file is created 0600. Recording is best effort and never fails a merge.
After a day, the post-merge sentinel archives a finished job's current log as the next
numbered attempt instead of deleting it. Archived attempts are pruned after
`AUTOCODER_MERGE_ARCHIVE_DAYS` (default 14). Test runs never write to the real
file; see "Tests and the per-user state dir" below.

### Tests and the per-user state dir (#282)

Everything under `${XDG_STATE_HOME:-~/.local/state}/autocoder` (event logs,
landing timings, gate cache and `gate.jsonl`, merge and sentinel state, the
auth watchdog) is real data that `/retro`, `flaky-report.sh` and UIs read, so
the tests keep out of it two ways:

- `tests/lib/private-event-logs.sh`, sourced by every test, points each
  script-specific override and `XDG_STATE_HOME` itself at fresh private paths.
- `tests/run-shell-suite.sh` runs the suite under a scratch `HOME` (with the
  real `.gitconfig`, `.config`, `.cache` and `.local/{share,lib,bin}` symlinked
  in) and a private `XDG_STATE_HOME`. Anything written under the scratch
  `HOME`'s `.local/state` came from code that ignores `XDG_STATE_HOME`. It is
  listed and counted as a failed suite named `state-isolation`. The check uses
  a scratch home instead of a before/after diff of the real directory, because
  live workers on the same host keep appending to the real logs during a run.

Records an older suite left in the real logs can be removed with
`prune-test-events.sh`. It keeps a record only when its `repo` is the repo id
of a root in the swarm-roots registry, a `--root`, or a `--keep-repo`, and it
drops records with no repo. It dry-runs by default. `--apply` keeps a
`.bak-<stamp>` copy of each file and leaves alone any file that grows while it
runs. `landing-timings.jsonl` is not touched: its rows name their repository too
(`repo`, since the one-repository report), and `landing-report.py` keeps one
repository's rows apart itself. Nothing runs the script automatically.

### Flaky tests: same tree fails, then passes (#191)

A gate result is cached per `<tree, command>` (`gate-cache-fns.sh`), and a fail record also
keeps the failing test names and an excerpt of each failure. When the gate runs a tree it
has already seen fail and a test named in that record now passes, nothing changed but the
run, so the test is flaky. The merge job appends one `flaky` line per such test:

```json
{"ts":"2026-11-17T09:12:03Z","event":"flaky","outcome":"flaky","repo":"agents-5ea0ca80",
 "issue":191,"branch":"feature/issue-191","tree":"<tree sha>","test":"test_x.sh",
 "first_failure_excerpt":"FAIL  test_x.sh\n      | ..."}
```

`test` is null when the earlier record named no test (the gate as a whole flipped).

Set `AUTOCODER_GATE_FLAKE_RERUN=1` in the merge job's environment to re-run a failing gate
once on the same tree before calling it red. A clean re-run records the sightings and the
branch lands; a second failure is a real failure. By default the whole command re-runs.
`AUTOCODER_GATE_RERUN_CMD` re-runs only the failed tests: `{tests}` is replaced by their
names, e.g. `bash tests/run-shell-suite.sh {tests}` (the suite runner takes test names).
The narrowed re-run is used only when the first run's `Tests: N failed` summary counts
exactly the named tests (so no unnamed failure can hide behind a narrowed pass) and every
name is a plain word: characters in `[A-Za-z0-9._/:+-]`, no leading `-`, no `..`. Otherwise
the whole command re-runs. The count is read from the last `Tests: N failed` line in the
gate's output, so set `AUTOCODER_GATE_RERUN_CMD` only for a runner that prints that summary
last (as `tests/run-shell-suite.sh` does). At most 50 failing tests are recorded per run.
Without a `Failing suites:` line, only file-shaped names whose basename contains `test` or
`spec` are read from `FAIL` lines; free-text assertion messages are not test names.

`flaky-report.sh [--days N] [--repo ID] [--json]` lists the tests seen flaky in the last N
days (default 14), most sightings first, with the issues whose gates saw them.

## Revert rate: `revert-rate.sh` (#250)

`revert-rate.sh [--last N | --since DATE] [--ref REV] [--json]` reports how many landed
issues the sentinel reverted. A revert is a commit carrying the sentinel's
`Autocoder-Reverts:` trailer, and its issue comes from `Autocoder-Reverts-Issue:`. A
commit that only says "revert" in its message is not counted. A landed issue is a
non-merge commit whose subject starts `#N`, `Issue #N` or `Fix #N`, counted once however
many commits it has. The window is the newest N landed issues (default 50), ending at the
oldest commit of the oldest one, or every commit since DATE. With `--last`, a revert
counts only when the issue it names is one of the N; with `--since`, every sentinel revert
made in the window counts, so the rate can exceed 1. `--json` prints
`{window, landed, reverts, rate, reverted_issues}`; `rate` is `null` when nothing landed.
The ref defaults to `origin/HEAD`, else `HEAD`.

## Revert circuit breaker: `revert-breaker.sh` (#252)

When the sentinel has to revert too much of what lands, the breaker stops merging and
sends work to human review instead. After every revert it pushes, `main-sentinel.sh` runs
`revert-breaker.sh --ref origin/<integration>`. That reads `revert-rate.sh --last <window>`
and trips when at least `minReverts` of the newest `window` landed issues were reverted
and the rate is at or above `threshold`. Tripping opens one tracking issue labelled
`revert-breaker` and `needs-approval`, naming the window, the rate and the reverted
issues. While one is open, a later trip opens no other.

The open issue is the switch. While it is open, `merge-launch.sh` does not start a merge
job: it runs `revert-breaker.sh --land-as-pr`, which pushes the branch, opens a PR
(`gh pr create`, with the summary file as its body) and, with `--own-issue`, parks the
issue under `awaiting-integration`. Without `gh` (a repo not on GitHub) the pushed branch is
the review copy: the issue is parked with a note to merge it by hand. If the push or the
PR fails it exits 1 and changes no label. No merge job starts, so `merge-poll.sh` has
nothing to watch, and a PR needs no test command since a human reviews it. The check runs
after merge-launch's duplicate-job check, so a re-launch never opens a PR for work a
running job is already landing. A human closes the breaker issue to restore `merge`; no commit is needed, and
every worktree sees the change at its next launch. The breaker is checked only after a
revert, so if the window is still bad when it is closed, the next revert trips it again.
If the tracker cannot be read, the launch treats the breaker as closed rather than
stalling; a bad setting is reported on stderr and treated the same way.

Settings are in the main checkout's `.autocoder.json`:

```json
"revertBreaker": {"window": 20, "threshold": 0.15, "minReverts": 2}
```

Those are the defaults. `"revertBreaker": "off"` disables the breaker: it never trips,
and an issue left open from before no longer switches landing. `revert-breaker.sh
--active` exits 0 and prints the open issue's number, or exits 1 when none is open or
the breaker is off.

## Stale `awaiting-integration`: `reconcile-issue-labels.sh` (#79)

`awaiting-integration` keeps an open issue out of the claimable queue while its work waits
on an open PR, a merge job, or a landed commit the sentinel will close. Nothing removes the
label when that wait ends and the issue stays open, most often a PR closed without
merging, so the issue drops out of every worker's queue. `reconcile-issue-labels.sh` lists
each open issue with the label and says whether it can lose it. Removal needs all of: no
`working` or `merging` label, no open PR naming the issue (head branch `issue-<N>` or
`hotfix/<N>`, `#<N>` in the title, or a closing keyword in the body), no merge job recorded
on this host (a live one, or a dead one with no exit code, keeps the label), nothing landed
(no `refs/autocoder/tips/<integration>/<sha>-<N>` and no `#<N>:` commit on the integration
branch), and no revert-breaker "pushed for review" park. Anything it cannot read keeps the
label: an unreadable issue list, PR list, remote or integration branch stops the run with
exit 1 and no changes.

The integration branch is `--integration`, else `$INTEGRATION_BRANCH`, else the `### Integration Branch` section of CLAUDE.md or AGENTS.md (as `fix-config.sh` reads it), else the remote's default branch. A full page of open PRs (1000) counts as unreadable, since it may be truncated.

It is a dry run by default. `--apply` comments on each issue and then removes the label.
Only the GitHub backend has PRs to observe; other backends exit 0 without changes. Merge
jobs are visible only on the host that launched them, so run it where the merge jobs run.

## Issue lifecycle: `issue-events.jsonl` (#190)

The verbs that move an issue through its life append one JSON line each, at the moment
they act, to
`${AUTOCODER_ISSUE_EVENTS:-${XDG_STATE_HOME:-~/.local/state}/autocoder/issue-events.jsonl}`
(`issue-events-lib.sh`). It sits next to `merge-events.jsonl`, which keeps each merge
attempt's detail (conflicting files, failing suites, push retries). A UI builds an
issue's timeline from this file and the time between its events, without scraping
comments, labels or the merge job's temp files.

```json
{"v":1,"ts":"2026-11-17T03:10:02Z","repo":"agents-5ea0ca80","issue":190,"worker":"agents-wt-1",
 "branch":"feature/issue-190","event":"gate-end","detail":{"outcome":"conflict","attempt":1,
 "duration_s":41,"exit":1,"reason":"..."}}
```

This is a contract. Field set **version 1**:

- `v`: the field-set version. A reader skips lines whose `v` it does not know.
- `ts`: ISO-8601 UTC, when the event happened. Order a timeline by `ts`, not by line:
  `first-commit` is written once per issue, when its work first goes to the gate, but
  stamped with the commit's own time.
- `repo`: the repo id (`autocoder_repo_id`, shared by every worktree of a checkout).
- `issue`: the issue number, or `null` for the repo-wide `deployed` and `released-tag`, and
  for a `ctl` command whose target is not an issue.
- `worker`: `AUTOCODER_WORKER` (`<session>:<n>` in a swarm), else the worktree's dir name.
- `branch`: the issue branch, else the current branch.
- `event` and its `detail` keys:

| `event` | written by | `detail` |
|---|---|---|
| `claimed` | `issue_claim` | — |
| `released` | `issue_release`, `issue_requeue`, or `issue_update --remove-label working` without a hand-off label (`issue_handoff` and `issue_park` are hand-offs and record nothing) | `via` (`requeue`, when that) |
| `first-commit` | `merge-launch.sh`, once per issue | `sha` |
| `gate-queued` | `merge-launch.sh` | `attempt`, `sha` (the commit sent to the gate) |
| `gate-start` | `merge-to-integration.sh`, once it holds the landing queue | `attempt` |
| `gate-end` | `merge-to-integration.sh`, on every exit | `outcome` (as `merge-events.jsonl`), `attempt`, `duration_s`, `exit`, `reason` |
| `plan-dropped` | `merge-train-run.py`, per candidate a plan passed over | `state`, `reason`, `cycle` (plan ID), `previous_cycle` (previous plan ID, if known) |
| `landed` | `merge-to-integration.sh` | `sha`, `integration` |
| `escalated` | `issue_escalate`, or `issue_update --add-label` of a blocking label (`add-blocking-label.sh`) | `label`, `reason` (first 200 characters) |
| `decomposed` | `issue_update --add-label decomposed` | `children` (from `AUTOCODER_EVENT_CHILDREN`) |
| `deployed` | `deploy.sh`, after the check passes | `environment`, `sha`, `deployment` |
| `released-tag` | `release.sh` | `tag`, `sha`, `environment` |
| `progress-flagged` | `worker-progress-watchdog.sh`, the first time an issue is flagged in a rung of the progress ladder | `verdict`, `evidence` (first 300 characters), `cost` (tokens since the claim), `rung` |
| `progress-nudged` | `worker-progress-act.sh`, once the nudge prompt reached the worker's pane, or its comment was posted for a headless worker | `verdict`, `pane` (`headless` when nothing was typed) |
| `progress-refreshed` | `worker-progress-act.sh`, once the session was restarted fresh on the same claim (for a headless worker, once its loop's session was stopped) | `verdict`, `pane` (`headless` when the pane was not restarted) |
| `progress-restaffed` | `worker-progress-act.sh`, after the claim is released and the issue re-dispatched to the deep tier | `verdict`, `model` |
| `progress-escalated` | `worker-progress-act.sh`, after the issue is labelled and its claim released (an `escalated` event is recorded too) | `verdict`, `label` |
| `ctl` | `autocoder-ctl.sh`, after each command's result (not `help` or `status`); `issue` is the target when that is an issue number, else `null` | `action`, `target`, `ok` (boolean), `exit`, `actor`, `summary` (the result's `detail`, first 200 characters) |

An issue counts as deployed or released once its `landed` sha is an ancestor of the
event's `sha`. A step can be recorded twice (a release by label and by `issue_release`);
a reader takes the first after each `claimed`. A merge job's own label cleanup is not
recorded as `released`. New events or detail keys may be added
within version 1; renaming or removing one bumps `v`.

Lines older than `AUTOCODER_ISSUE_EVENTS_DAYS` (default 30) are dropped once the file
passes 1 MiB. The file is created 0600. Recording is best effort and never fails the verb.
`tests/run-shell-suite.sh` points the file at a temp path.

## Status for UIs (#193)

autocoder writes no files laid out for any particular UI. A UI, dashboard or monitor
reads the state that scripts publish, which comes out the same on every run:

| Question | Read |
|---|---|
| Which workers exist, what is each on, is it busy or idle? | `autocoder-ctl.sh status --json` ([docs/autocoder-ctl.md](../../../docs/autocoder-ctl.md#status)) |
| What happened to an issue, and when? | `issue-events.jsonl` (*Issue lifecycle*, above) |
| How did each merge attempt go? | `merge-events.jsonl` (*Merge history*, above) |
| What can the UI do to a worker or issue? | `autocoder-ctl.sh` verbs ([docs/autocoder-ctl.md](../../../docs/autocoder-ctl.md)) |

The commands themselves (`/fix`, `/monitor-workers`) write no status files. They
used to have the model write per-session JSON files for one UI; nothing updates
those any more, so a UI that still reads them should move to the sources above.

## Merge trains (`merge-train.py`, `train_lib.py`)

A merge train lands several READY branches as ONE tree: it is merged onto the integration branch,
gated once through `merge-to-integration.sh`, and the integration branch moves once. This is the
queue and planner half; it changes nothing on the remote and writes only its scratch worktree.

```
merge-train.py [--repo DIR] [--config FILE] [--no-fetch] queue [--in-flight N,N] [--status-line]
merge-train.py ...                                           plan  [--size N] [--in-flight N,N]
merge-train.py ...                                           reopen --issue N --member-branch B --landed SHA [--launched TS]
merge-train.py ...                                           carried --branch B
merge-train.py ...                                           next-train --issue N --branch B
merge-train.py ...                                           gates
merge-train.py ...                                           pick-ready ISSUE [--body FILE|-]
merge-train.py ...                                           depbot [--status-line]
```

**READY pickup** goes through the issue-source abstraction (`issue_list`, `issue_get`), so every
backend works. An item is an open issue carrying every `readyLabels` label (and, when `anyLabels` is
set, at least one of those: a scope, such as the host or team labels whose READYs this queue takes
when several feed one tracker) whose comments say READY
(`readyPattern`). The queue lists the tracker states named by `readyStates` (default `["open"]`, one
`issue_list --state` call each, an issue under two states counted once). A tracker's `open` is its
CLAIMABLE queue: the GitHub backend's leaves out any issue carrying `working` or another lock or
blocking label. A project whose convention keeps the claim label on an issue until its landing
closes it sets `["open", "working"]`, or every READY a worker posts while holding the issue is
invisible to the queue. The values are `open`, `working`, `blocked` and `all`; anything else refuses
to load, naming the file. A READY comment SAYS READY FIRST: its first non-empty line matches `readyPattern`, and the
lead before the word (a swarm or worker prefix: `[swarm] READY:`, `[swarm] worker `w`: **READY** —`,
`**[swarm]** READY`) names no branch, no sha and no issue reference and runs under twelve words. A comment
that merely mentions READY (an FYI quoting another issue's READY and branch, a coordinator's "rebase and
re-READY" note, a `> `-quoted READY) is not one: measured on one project, an FYI on a landed issue ("the
commits ride in the stack on `<the other issue's branch>` @ sha (READY posted on #<m>)") reopened it at that
branch and the plan held both issues out as conflicting. An item whose comments mention READY but never say it
is reported as `no-ready`. **A lane beside the train never re-implements this rule:** it calls
`merge-train.py pick-ready <issue>`, which prints the READY the train would act on as JSON (`{branch, sha, tip,
comment_id, created_at, flags}`, exit 0) or the reason it has none (`{reason, note}`, exit 1, reason `unread`,
`no-ready`, `no-branch` or `foreign-branch`); `--body -` classifies one comment body from stdin. Measured: a
hotfix lane whose own bash rule accepted one token before READY read a worker's `[swarm] worker <w>: READY`
as nothing, and a P0 red-master fix sat unlaunched for ten minutes (#464). The branch is the first backticked branch-shaped name of the newest READY comment that
exists on the remote, and it must BELONG TO THE ISSUE (`branchOwnership: issue`, the default): its name carries
the number (`issue-<n>`, or a path segment `<n>-`: `feature/issue-12`, `fix/12-login`), or the READY has a
`stack:` line naming the branch together with `#<n>` (`stack: `feature/issue-13-deck` carries #12 (slice 1a)
and #13`: a lower slice riding in its upper slice's branch). A READY naming an existing branch that belongs to
nobody here is `foreign-branch`, never planned and told once per tip; an older READY is not consulted in its place
(the newest is the worker's word). `branchOwnership: any` takes any branch the READY names. A later comment naming
no branch never shadows the worker's READY, and the train's own comments (every
one starts with `<swarm>: `) are never READYs. The queue classifies the branch's CURRENT remote tip (the
run cycle fetches again right before it plans, since a preflight can take minutes). The READY may also name
that tip (`READY `feat/x` @ abc1234`, the line enqueue.sh posts: the first hex word after the branch on its
line). With `readyTip: named` (the default) a tip other than the named sha is taken when it carries the
SAME patches (one zero-context patch id of the branch's whole diff against its merge base, so a rebase onto
the moved integration branch or a merge of it into the branch passes, and a change to the branch's own
lines, a conflict resolved included, does not); the row's note and a once-per-tip comment say `READY named
abc, taking the rebased tip def: same patches`. A tip that carries other work is `tip-moved`: not READY
until a READY names it (two legitimate rebases read so too and are told the same remedy: the integration
branch renamed a file the branch edits, or landed the very hunk the branch carried, so the branch's diff
changed). A READY naming no sha, a sha this clone cannot resolve (noted; a clone that never fetched the
named tip cannot tell new work from a rebase) or a sha in the integration branch's history (a base, not a
tip) takes the current tip; `readyTip: current` ignores the named sha altogether. Comment timestamps are read
in each backend's own format (GitHub, ADO, Jira) and compared in UTC; a missing or unreadable one is `None`
and never stops the queue (the file backend keeps comments as blockquotes in the issue body, which are read
back with their time). The queue
orders by `first` overrides, then lane labels (`laneLabels`), then priority (`priorityLabels`), then age
(the tracker's `createdAt` when `list` reports it, else the issue number), then number.

**Overrides file** (`overridesFile`, default under the train state dir), one row each:
`hold <issue> [reason]` never plan it; `first <issue>` plan it ahead of the order; `retry <issue>`
plan it although its tip was already launched. `#` lines and blank lines are ignored.

**Item states** printed by `queue`: `queue` (launchable), `launched` (this tip already launched), `hold`,
`in-flight` (the caller's `--in-flight`), `in-lane` (a live gate on this host holds it: a pidfile
`autocoder-merge-[<repo-id>-]<issue>.pid` under `gateDirs` with a live pid names its issue, or the sibling `.log`
of a live gate names its branch as a whole word, as a stack's upper slice or a lane launched under another
number does; the note names the gate and its log, and the status line names the issues; a dead pid is a
finished or killed gate, not a gate), `in-train`, `train-dropped` (a train dropped this tip; a `retry <issue>` row re-offers it, or re-bank;
later evidence that the failure was the integration branch's re-offers it too, #516), `stale` (`staleDays`), `on-master` (the integration branch carries the branch's work: an ancestor, a patch-equivalent rebase, the content itself after a squash landing, or the same rows in another order inside files a merge driver owns; the note names the proof),
`regenerate-only` (every path the branch changes is merged by one of `regeneratedMergeDrivers`, so a landing
would regenerate them from their sources and land nothing; the note names the files and `regeneratedAdvice`; a
cycle tells the issue once per tip and never plans it: measured on one project, three bot PRs that edited only a
generated export each took a tracking issue, a READY and a train slot),
`tip-moved` (`readyTip: named`: the branch's tip carries work the READY's named sha did not; a cycle tells the
issue once per tip; a rebased or fast-forwarded tip with the same patches is not this, it is classified as any
other and its note says which tip was taken),
`conflict` (the merge-tree prefilter, or a real merge),
`driver-fault` / `generator-failed` (only when a `mergeFault` hook classifies the merge), `held` (`redMaster`: an open
tracker issue carrying the configured label whose title starts with the configured prefix, a red integration branch,
holds every READY that is not that issue's own fix (the branch its READY names), a lane-labelled item or a
documents-only diff; the note and the status line name the red, a cycle tells the issue once per tip and red set,
and the hold lifts the moment the red closes), `dep-held` (#458: the issue has an open dependency, a body
`Depends on:` line or a native blocker; the planner lists READYs without the claimable queue's dependency filter so
the item still has a row, and the note names the dependency; never planned, told once per tip and dependency set; the
dependency closing, or a `first <issue>` override, admits it; the check is one `_ideps_filter` call per plan; an unreadable dependency holds the
item, and a call that exits non-zero plans nothing, a failed GitHub blocked-by scan included, #462), `unchecked`
(`classifyLimit` launchable items were already found), `no-branch` (the READY names nothing on the remote),
`foreign-branch` (the READY names a branch that EXISTS but does not belong to the issue, where `no-branch` names none that exists: no `issue-<n>` or `<n>-`
in its name and no `stack:` line naming it with `#<n>`; never planned; a cycle tells the issue once per tip, naming
the `stack:` line to write), `no-ready` (the label is set and the read holds comments, but none says READY first: a true
no-READY, not retried), `unread` (the label is set and the READY could not be read: `issue_get` exited non-zero after the
transport retries, or came back with no comment at all, which under transport pressure is a short answer rather than a
verdict; the note carries the exit code and the comment count, and the item is read again next cycle), `unlisted` (a
cycle only: the daemon's tick listed the item as launchable and the plan's own listing did not return it; a listing lost
in transport or a label change). EVERY LABELLED ITEM HAS A ROW: a plan never passes one over silently. The planner logs
one line per `unread`, `no-ready` and `unlisted` row (`plan: #N: unread: issue_get exit 0, 0 comment(s) read ...` in the
daemon log, `# queue:` lines on stderr from `merge-train.py queue|plan`), the cycle logs every skip row of its plan
(`plan skip: #N <branch>: <state>: <note>`) and keeps them in `plan.json` beside `cycle.json` (and in the cycle's own
record), and compares the tick's launchable list with its own (`launchable at the tick but not launchable in this plan:
#A (unread) #G (unlisted)`, `launchable in this plan but not at the tick: #J`). Each candidate the plan could not judge
gets a `plan-dropped` row in the lifecycle ledger (`state`, `reason`, `cycle`, `previous_cycle`), so the trace loop can count consecutive drops.

**The planner** (`plan`) takes the next `size` launchable items, each merged for real into a scratch
worktree onto the integration branch plus the train so far, so the output is a train that assembles:

- the merge-tree prefilter decides first: a conflict in a path no merge driver owns skips the candidate at
  once, with no merge attempted;
- the planner then goes on to the NEXT candidate (a conflict never ends the plan);
- a branch already contained in the train so far (the lower slice of a stack whose tip is a member) rides
  as a member without a merge: stacks land at their tip;
- one real merge both judges and accepts a candidate; a failed merge is cleared before the next candidate;
  a conflict from a prefilter-clean candidate is the planner's fault, not the branch's (exit 2, `fault` row);
- every merge the planner (and the assembly) makes runs with the repository's HOOKS OFF
  (`git -c core.hooksPath=/dev/null`): a candidate's merge yields the verdict and the driver-resolved tree,
  nothing else. A post-merge hook that regenerates the tree runs ONCE, on the assembled tree, through
  `hooks.regenerate` (merge-train-run.py), never per candidate: measured on one project, the hook ran per
  accepted merge and a size-6 plan over 17 candidates took 27 minutes. Merge drivers are not hooks and still run;
- each candidate's probe is timed: `plan` prints `# plan: #<issue> <kind> <seconds>s` on stderr, and a cycle
  (merge-train-run.py) writes a `plan` row per candidate through the landing-timings writer, so the landing
  report shows planning time beside gate time.

Rows: `train <issue> <branch> <tip> <note>`, `skip <issue> <branch> <reason>`,
`drop <issue> <branch> <tip> <reason>`, and a final `fault <reason>` with exit 2 when the plan cannot be
trusted (nothing blames a branch for a fault of the scratch).

**Live gates and the lane** (`in-lane`, `carried`, `gates`). A READY whose branch is already being gated
alone (a hotfix lane, a worker's own merge job) must not be planned too: the queue would read the same READY,
a lane label ranks it first, and two gates then carry the same commits, so whichever publishes second pays a
full re-gate (measured on one project: 20 to 40 gate-minutes, twice in one morning, with `hold` rows typed by
hand before every launch as the remedy). So the queue reads the host's live gates itself, once per listing
(`live_gates`: every `autocoder-merge-[<repo-id>-]<issue>.pid` under `gateDirs` that is this user's file, carries no
repo id or this repository's (two repositories on one host share issue numbers, never state; the shared temp
directory is anyone's to write), has no `.exit` sibling (the job ended, whoever has its pid now) and whose pid is
alive; the issue number is the last `-<digits>` before `.pid`, so a repo id ending in hex digits never reads as
one), and an item a live gate holds is `in-lane`, never planned. The branch check reads the gate's sibling files
(`<stem>.log`, and `<stem>.run.sh`, which names the branch from the moment of launch: a job queued behind
another landing has printed nothing but its wait), bare or as `<remote>/<b>`, `refs/heads/<b>` or
`refs/remotes/<remote>/<b>`. The other direction is the launcher's: `merge-launch.sh` asks
`merge-train.py carried --branch B` before it starts a job and REFUSES (exit 4, naming the member and its tip)
when the live train carries the branch (`current.tsv`: planned, assembled and gating members, while a runner
holds the state dir's lease; a killed run's leftover members refuse nothing); a check that cannot run is said
and does not block, since the train owns that state. A project's own lane launcher should
ask the same question. **A solo job that arrives mid-cycle joins the next train** (#460, #387 option 3):
once its turn on the host's landing queue comes, before it fetches or checks anything out, a
`merge-to-integration.sh --own-issue` job asks `merge-train.py next-train --issue N --branch B`. The answer is
`join` only while a train is live, a daemon runs to launch the next one (`daemon.lock`), and the next plan would
take the item: it carries every `readyLabels` label (and an `anyLabels` one when set), its READY names this branch,
it waits on no open dependency, and `readyStates` lists `open`. The job then lands nothing, logs
`🚂 … waiting for the next merge train` with the reason (the members the train is gating), puts the issue back in
the open queue with a comment (the backend's requeue verb, recording no release: out of `merging`; the train's ready label keeps
`/fix-loop` workers off it, #405) and exits 0, recorded as `joined-train`; the next cycle plans it and closes it when it lands.
Landing it alone would publish between the train's gate and its push and cost the train a re-sync and a re-gate.
Every other job lands as before (`land`, with the reason): no live train, no daemon, a lane-labelled item
(`laneLabels`), the fix of an open red (`redMaster`), a documents-only diff, or an item the next plan would not
take. A job without `--own-issue` never joins (its exit 0 means landed to its caller), and a question that fails
(exit 3) or outruns `AUTOCODER_TRAIN_JOIN_TIMEOUT` (180 s) is said and lands as configured.
`AUTOCODER_TRAIN_JOIN=0` turns the check off; a train's own gate (`AUTOCODER_LANDING_BATCH`) never asks. While a
train is live, `queue --status-line` counts each launchable READY a solo job would leave to the next train (not a
lane item, a red's fix or a documents-only diff) as `N waiting for the next train (#…: a train is live)`, and its
row's note says so; a cycle's own plan does not. `gates` lists the live gates the queue sees (`<issue> <pid> <pidfile> <log>`), for
checking why an item reads `in-lane`. `gateDirs` defaults to merge-launch.sh's private temp root
(the candidates of repo-id-fns.sh's `autocoder_tmp_root` that exist: `AUTOCODER_TMP`, else the state dir, else
`<tmp>/autocoder-<uid>`; a listing creates nothing), the session's `TMPDIR` when set, and `/tmp` itself (where a
project's own launcher may write `autocoder-merge-<issue>.pid`; a session with a private TMPDIR still shares the
host's /tmp); `AUTOCODER_TRAIN_GATE_DIRS` (colon-separated) overrides them all.

**`reopen`** reopens (state open, ready labels back, a comment saying why) an issue a landing closed while its
newest READY names a branch that landing did not carry; it prints `reopened` or `not reopened`. The READY is
read by the queue's rules: a comment that only mentions READY is none, and a branch that does not belong to the
issue never reopens it (the FYI above left the landed issue closed once this held).

**The dependency-bot pass** (`depbot`; `train_depbot.py`; the daemon runs it from its tick). A dependency-update
bot (Dependabot, Renovate) opens pull requests, not issues, and its branch names carry no issue number, so without
this pass a bot PR is nobody's item: measured on one project, five bot PRs waited six days, and once a project
script filed tracking issues by hand their READYs lacked the `stack:` line, so three of them read `foreign-branch`
for six hours until a person re-posted the READY (the policy there is that a bot PR lands the same day). With a
`train.depbot` object in the config, every pass reads the open PRs by the configured bot authors (`gh pr list`,
filtered by author login; `authors` default `["dependabot[bot]"]`, written as `app/dependabot`, `dependabot[bot]`
or `dependabot`) and, per PR:

- finds its TRACKING ISSUE by the hidden marker `<!-- depbot-pr <n> -->` in the body (the tracker's `--state all`
  listing, newest 500), or a title `<titlePrefix> #<n>` (`titlePrefix` default `Dependency update PR`, for issues
  made by hand); none open and none closed for this very PR: it FILES one (the markers, the PR link, the bot's
  summary, the configured `labels`: default the queue's `readyLabels` plus the first `anyLabels` label; the ready
  labels are always on it) and posts the READY the planner accepts WITHOUT a hand: `[depbot] READY: `<bot branch>`
  @ <tip>` first, then `stack: `<bot branch>` carries #<issue>` and `flag: none`. The test pins that text against
  the planner's own parser (`pick_ready`, `plan_queue` under `branchOwnership: issue`), so the two cannot drift;
- puts it FIRST in priority: `priority: "first"` (the default) keeps a marked `first <issue> # depbot PR #<n>` row
  in the overrides file (hand rows are never touched; the rows are synced to the open tracking issues every pass);
  any other value is a label added to the issue (`"P0"`);
- when the bot moved the branch's tip (a force-push, a recreate on the same branch) it posts a new READY naming the
  new tip, so `readyTip: named` takes it (`ready`); a READY naming a worker's own fixing branch stands
  (`worker-branch`: the worker's word supersedes the bot's); a bot branch this clone has not fetched yet is
  `no-branch` until the next pass;
- when the bot replaced the PR by another (a new number, the same package key: ecosystem, directory and package or
  group, `package_key`, kept in `<!-- depbot-key ... -->`), the older open tracking issue is SUPERSEDED: closed with
  a comment naming the new PR; an open tracking issue whose PR is gone is closed with what became of the PR
  (merged, or closed without landing); a closed tracking issue for a PR still open is `closed-tracking` (the bumps
  landed another way, or the PR needs closing by hand) and nothing is filed twice.

When a train lands a tracking issue, the close-out (README-merge-train-run.md step 5) closes its PR with a comment
naming the landed sha before the member branch is deleted, so the PR reads closed by the train. `depbot` prints one
TSV row per PR (`pr head tip issue action note`, actions `filed`, `ready`, `tracked`, `worker-branch`, `no-branch`,
`closed-tracking`, `error`) plus a `closed` row per tracking issue it closed, and the status segment last:
`depbot: N open, oldest M passes (#pr->#issue action, ...)` (a pass is `everySeconds`, default 900; the age is the
oldest open PR's), `depbot: 0 open`, or `depbot: unknown (pr list failed)` when the PR listing died, never a silent
zero (exit 1; a transport error is retried like a tracker call first). `queue --status-line` appends the last pass's
segment from its record (`depbot.json` in the state dir; `depbot: not run yet` before the first); a listing never
reads PRs itself. `AUTOCODER_DEPBOT_GH` names the `gh` command (a test hands in a fake). The pass is off without the
object or with `enabled: false`.

**Configuration**: the `train` object of the main worktree's `.autocoder.json` (environment:
`AUTOCODER_TRAIN_SIZE`, `_STATE`, `_SCRATCH`, `_REMOTE`, `_INTEGRATION`, `_GATE_DIRS`):

```json
{ "train": { "readyLabels": ["ready-for-review"], "anyLabels": ["host:linux-a", "host:mac"],
             "readyStates": ["open", "working"], "readyTip": "named", "branchOwnership": "issue",
             "priorityLabels": ["P0","P1","P2","P3"],
             "laneLabels": ["hotfix"], "redMaster": { "label": "P0", "titlePrefix": "Red master:" },
             "size": 4, "staleDays": 0, "classifyLimit": 0,
             "notePattern": "^\\[coordinator\\]", "preflightPattern": "=== preflight \\(enqueue\\.sh\\): PASS ===",
             "seedDirs": ["app/node_modules"], "seedMarker": ".package-lock.json",
             "regeneratedMergeDrivers": ["regenerate", "keep-ours"], "regeneratedAdvice": "Change the source and regenerate.",
             "gateDirs": ["/tmp", "~/.local/state/autocoder/merge"],
             "lockfileChecks": { "package-lock.json": "npm ci --ignore-scripts --dry-run" },
             "depbot": { "enabled": true, "authors": ["dependabot[bot]"], "labels": ["ready-for-review", "host:linux-a"],
                         "priority": "first", "everySeconds": 900, "titlePrefix": "Dependency update PR", "limit": 100 },
             "hooks": { "prepareScratch": "make toolchain", "mergeFault": "./classify-merge.sh", "redBase": "./file-red-integration.sh" } } }
```

`regeneratedMergeDrivers` names the merge drivers (the `merge=` attribute value in the integration branch's
`.gitattributes`, read with `git check-attr --source`) of the files a landing regenerates from their sources;
a branch whose every changed path has one is `regenerate-only`. A branch that also edits a source, or
`.gitattributes` itself, is not. `regeneratedAdvice` is the project's remedy, appended to the note and the comment.

`keepReady` (#583, `train_keep.py`; off by default) says when a READY's pre-bank still stands after the
integration branch moved past the base it ran on, so a consumer need not re-bank for commits that cannot touch
the branch. The base is the sha after `on origin/<integration>` in the READY. With B that base, M the
integration tip and D the files of B..M, the READY is **kept** when D meets none of the branch's own files (F),
the tests `hooks.selectedTests` names for F, or the files one hop from F (`hooks.readers` and `hooks.imports`,
each given F as arguments and printing paths; with neither, a generic walk of import / require / from / include
lines one hop each way); D touches no global path (`keepReady.globalPaths`, default lockfiles, manifests, CI,
gate and harness configuration, shared fixtures, tool pins); B is an ancestor of M and the READY's named tip is
the branch's remote tip; and M is at most `maxBehind` commits past B (200) and the READY at most `maxAgeDays`
old (3). A configured hook that fails or prints nothing refuses the keep. Hooks run in the repository with
`AUTOCODER_TRAIN_BASE`, `AUTOCODER_TRAIN_HEAD` and `AUTOCODER_TRAIN_TIP` set; the checkout is whatever the
main worktree holds, so a hook reads the branch's files with `git show "$AUTOCODER_TRAIN_TIP:<path>"`, not from
disk, and one that runs past 120 s refuses the keep. A queue row in `queue` or
`launched` carries the verdict in its note (`READY base <B> kept: <n> master commit(s) touch none of ...`, or
`not kept: 214 commits behind the cap of 200`), and `pick-ready` adds `base` (always) and
`keep: {kept, note}` (when on), which is what a lane reads to skip a re-bank. Forms: `"keepReady": "on"`, or
`{"mode": "on", "maxBehind": 200, "maxAgeDays": 3, "globalPaths": [...]}`. The rule never lands anything: the
train still merge-checks the branch and gates the assembled tree in full.

`lockfileChecks` (#547) maps a lockfile's basename to a cheap consistency check. Before a train is
assembled, each member whose diff changes such a lockfile is merged onto the integration branch alone and the
check runs in that lockfile's directory. A failure that reports a lockfile-sync error returns the member with
the check's own output (npm names the missing packages), so a lockfile that cannot install the tree costs
seconds, not an assembled regeneration plus a solo regeneration per member. A check that is not installed
(exit 127), runs over 300 s, or fails for another reason (no registry, auth) admits the member unchecked. The default is the npm entry above; `{}` turns the checks off. Independently, when an
assembled regeneration fails with a lockfile-sync error, the members that change a lockfile are tried alone
first; once one fails alone with that error and the base alone passes, the others are not tried. On a dependency-bot branch the return says whether
the bot's recreate can fix it: it can rebase a stale tip, but it regenerates the same lockfile.

**Every train chain merge carries `AUTOCODER_TRAIN_MERGE=1` and `AUTOCODER_TRAIN_PHASE=plan|assemble|attribute`**
in its environment (the planner's per-candidate verify, the run's assembly, a regeneration failure's per-member
attribution), so a merge driver of a regenerated file can tell a chain merge from a developer's and keep one side
with exit 0 instead of running its generator: a chain merge's regenerated content is thrown away, since the
`regenerate` hook rewrites the ASSEMBLED tree once and the gate verifies it. Measured on one project: about 3 min
per candidate that touched a generated file, 1476 s to plan a chain of seven, 3 s to assemble it from the driver's
cache (#364). Any non-empty value means on. A driver that honours it loses its per-candidate `generator-failed`
verdict; that failure now surfaces once, at the assembled regeneration, where the run tries each member alone
(README-merge-train-run.md "Red-batch rules").

`seedDirs` are hardlink-copied (never symlinked) from the repo into the scratch, and re-copied when the
marker file's inode changed (a reinstall). `hooks.prepareScratch` runs in the scratch before any candidate is
judged, because a merge driver whose generator cannot run falls back to a textual merge that reads as a
conflict: a failing hook stops the plan with a named fault. `hooks.mergeFault` receives the unmerged paths
on the first stdin line and the merge output after it, and may print `driver-fault<TAB>detail` (the
scratch's fault: stop) or `generator-failed<TAB>detail` (this candidate's merge: drop it for this plan).
`hooks.redBase` runs when a gate's failure is the integration branch's own (its RED-BASE line, or every
retested file failing on the base alone; #7130), with the train, the base, the files (one per line in
`AUTOCODER_RED_BASE_FILES`), the verdict line and the kept log in its environment, to file or reuse the
project's red-integration issue; it cannot return a member. The other hooks (`preflight`, `regenerate`,
`attribute`, `landed`) are in README-merge-train-run.md.

Tests: `tests/test_merge_train.py` (a real git fixture repo and the file backend); `tests/test_merge_launch_train_carries.sh` (the launcher's refusal); `tests/test_merge_train_depbot.py` (the dependency-bot pass over a fake `gh`).

### Enqueue from a host that does not gate (`enqueue.sh`)

A worker on a host that cannot run the project's pre-check or gate (missing tools, a supervisor that
stops child processes, no test database) banks with `enqueue.sh --issue N` instead of the pre-check:

```
enqueue.sh --issue N [--branch B] [--repo DIR] [--remote NAME] [--integration BRANCH]
           [--preflight-cmd CMD] [--build-cmd CMD] [--test-cmd CMD] [--test-pattern REGEX]
           [--budget | --no-budget] [--priority hotfix|ordinary] [--host-exclusive NAME]
           [--add-label L]... [--remove-label L]... [--note TEXT]... [--no-fetch] [--no-push] [--no-post] [--block-only]
```

The PREFLIGHT, in order, stopping at the first FAIL (the rest print SKIP): `fetch`; `rebase` (a clean
working tree, HEAD rebased onto `<remote>/<integration>` when behind; a conflict is aborted and FAILS
naming the files); `merge-tree` (clean, and the changed-file list is taken); then EITHER the project's
`preflight` command (its own rows, its exit status) OR the generic `build` (the configured
build-or-typecheck command) and `tests` rows (the configured test command with `{files}` replaced by the
changed files that match the test pattern; no matching file is a named SKIP); `push`
(`--force-with-lease`, since the rebase moved the tip). On PASS it posts the READY comment the queue reads
(`READY \`<branch>\` @ <tip>`, the block in a fence, the project preflight's last lines, every `--note`
line, such as a flag lifecycle line), adds the ready labels (`train.readyLabels`) and any `--add-label`,
removes the working label (`working`, or `train.enqueue.workingLabel`) and any `--remove-label`, and
records a `ready` landing-timings row. On FAIL nothing is pushed or posted (exit 1). `--block-only`
prints the block and stops; `--no-post` prints the comment instead of posting it.

Commands run through `bash -c` in the repository root with `AUTOCODER_ENQUEUE_BASE` (the integration tip
sha), `AUTOCODER_ENQUEUE_INTEGRATION`, `AUTOCODER_ENQUEUE_CHANGED_FILE` (one changed path per line) and,
for the tests row, `AUTOCODER_ENQUEUE_TEST_FILES`. Configuration, lowest precedence first: the
`train.enqueue` object of `.autocoder.json`, the environment (`AUTOCODER_ENQUEUE_PREFLIGHT_CMD`,
`_BUILD_CMD`, `_TEST_CMD`, `_TEST_PATTERN`, `_WORKING_LABEL`), the flags:

```json
{ "train": { "enqueue": { "preflightCmd": "scripts/preflight.sh",
                          "buildCmd": "make typecheck", "testCmd": "npm test -- {files}",
                          "testPattern": "\\.test\\.[a-z]+$", "workingLabel": "working",
                          "budget": true, "hostExclusive": "types" } } }
```

**The host preflight budget** (`--budget`, `train.enqueue.budget`, `AUTOCODER_ENQUEUE_BUDGET=1`; off by
default). With it, a `budget` row after `merge-tree` takes one of the host's preflight slots from
`preflight-budget.sh` (below) and the rows that follow run holding it; it is released before the push.
The row's line names the slot and the wait (`slot 1/2 after 85s in line; 2 slot(s) (MemTotal 62 GiB,
reserve 4 GiB, 1 running gate(s) x 10240 MiB cap, 10240 MiB per slot)`), and the wait lines (who holds the
slots, this enqueue's position, a load average over the limit) are the row's log. A `hotfix/*` branch, or
`--priority hotfix` (`AUTOCODER_ENQUEUE_PRIORITY`), goes to the front of the line. A slot that never comes
within the bound fails the row naming the holders; nothing heavy ran and nothing was posted.
`--host-exclusive NAME` (`train.enqueue.hostExclusive`) runs the project's preflight command under the
host-exclusive lock NAME in the preflight role, so a gate's stage of that name is admitted first; a
project preflight that runs the stage runner itself needs nothing more, since enqueue.sh exports
`AUTOCODER_HOST_EXCLUSIVE_ROLE=preflight` and `AUTOCODER_SCRIPTS_DIR` to it. Cases: `tests/test_enqueue.sh`
section 4b.

**How the queue takes it.** `pick_ready` reads the block (`preflightPattern`, default the
`=== preflight (enqueue.sh): PASS ===` header) and sets the item's `basis`: `preflight` for such a READY,
`ready` otherwise. The row is launchable like any other (the batch gate is its first full test), its note
says so when nothing else does, the status line counts `N preflight`, and `queue` prints `basis` as its
last column. Nothing in the planner or the train treats it differently: that is the point, a branch from a
non-gating host lands through the same gate as every other.

Tests: `tests/test_enqueue.sh` (every path against a fixture origin and the file backend, ending with the
queue planning the enqueued branch) and the preflight cases of `tests/test_merge_train.py`.

## Preflight budget and host-exclusive stages (`preflight-budget.sh`)

Several workers on one host each run a preflight before READY, beside the gate, and nothing bounded
them: the wait for room was a race with no order and no priority (a hotfix preflight for a red
integration branch waited behind two ordinary preflights started after it, with every train held), and
the bound that did exist counted memory only, so three whole-tree typechecks (two preflights and the
batch's gate) saturated the cores and the gate's own timed out. `preflight-budget.sh` is the bound,
generic and configurable; `enqueue.sh --budget` and the stage runner's `host_exclusive` use it, and a
repository's own bank script can source it or call it:

```
preflight-budget.sh run [--priority hotfix|ordinary] [--branch B] [--what TEXT] -- CMD [ARG...]
preflight-budget.sh exclusive --name NAME [--role gate|preflight] [--waited-file F] -- CMD [ARG...]
preflight-budget.sh status
source preflight-budget.sh; pfb_acquire [--priority P] [--branch B] [--what T]; ...; pfb_release
source preflight-budget.sh; host_exclusive_lock NAME ROLE; ...; host_exclusive_unlock
```

- **Slots** are sized from the gate's memory cap and the host's memory: `floor((MemTotal - reserve -
  running gates x gate cap) / per-preflight memory)`, never under 1, recomputed at every poll so a
  waiter widens to the slots the host has once a gate ends. `AUTOCODER_PREFLIGHT_SLOTS` overrides the
  count; `AUTOCODER_PREFLIGHT_RESERVE_GIB` (4), `AUTOCODER_PREFLIGHT_GATE_CAP_MIB` (else
  `(MemTotal - reserve) / AUTOCODER_PREFLIGHT_GATE_CEILING` (3), floor
  `AUTOCODER_PREFLIGHT_GATE_CAP_FLOOR_MIB` (4096)), `AUTOCODER_PREFLIGHT_SLOT_MIB` (else the gate cap)
  and `AUTOCODER_PREFLIGHT_GATES_CMD` (a command printing how many gates run now; else 0) are the
  inputs. The state lives under `AUTOCODER_PREFLIGHT_DIR` (default
  `${XDG_STATE_HOME:-~/.local/state}/autocoder/preflight-budget`; a host whose workers run under several
  accounts shares one directory).
- **The line.** A waiter takes a ticket named by its rank then arrival, and only the oldest live ticket
  tries the slots, so a later preflight never passes an earlier one; rank 0 is a hotfix (`--priority
  hotfix`, `AUTOCODER_PREFLIGHT_PRIORITY=hotfix`, or a `hotfix/*` branch), which goes ahead of every
  ordinary waiter. The waiting line names the holders (pid, started, what) and the position (`behind 2
  waiter(s), 1 hotfix ahead`). Tickets are `set -o noclobber` redirections and slots are `flock` on an
  open descriptor, never a `mkdir` exit status (uutils coreutils can grant it to two racers); a dead
  holder's lock goes with its process, and dead tickets and stale holder files are swept by whoever
  finds them.
- **Admission on CPU.** No preflight starts while the host's 1-minute load average is over the core
  count x `AUTOCODER_PREFLIGHT_LOAD_FACTOR` (1.0; `off` disables it), nor within
  `AUTOCODER_PREFLIGHT_ADMISSION_GAP_S` (60) of the last admission, since the 1-minute load lags one.
  The line says why (`host 1-minute load 41.20 over 16 cores x 1.0 = 16.00`). A hotfix obeys the rule
  and is first when the load clears. Seams: `AUTOCODER_LOADAVG_FILE`, `AUTOCODER_HOST_CORES`,
  `AUTOCODER_PREFLIGHT_MEMINFO_FILE`.
- **The wait** polls every `AUTOCODER_PREFLIGHT_POLL_S` (15) seconds and is bounded by
  `AUTOCODER_PREFLIGHT_WAIT_MAX_S` (7200, generous on purpose); past it `run` fails loudly naming the
  holders and the reason, and runs nothing.
- **Host-exclusive stages.** `host_exclusive_lock NAME ROLE` is one lock per stage name host-wide. The
  gate's run (role `gate`) leaves a `.wants` marker while it waits and is admitted ahead of every
  waiting preflight; a preflight (role `preflight`) yields while a live marker exists. The stage runner
  takes it for a manifest stage marked `"host_exclusive": true` (role `AUTOCODER_HOST_EXCLUSIVE_ROLE`,
  default `gate`; `enqueue.sh` exports `preflight` to a project's preflight), and a repository's own
  script takes it for the same names. Bounded by `AUTOCODER_HOST_EXCLUSIVE_WAIT_MAX_S` (7200; exit 125
  past it, naming the holder, a host condition rather than a verdict on the tree).

Every line it prints goes to stderr with the prefix `preflight budget:`, so a caller reading the
command's stdout reads only that. Tests: `tests/test_preflight_budget.sh` (the arithmetic, the line
with a hotfix overtaking, CPU admission refused under a seeded load and granted when it clears, dead
tickets and holders reaped, six racers never sharing one slot, the exclusive lock's gate precedence, the
bounds, status).

## Parallel gate stages (#7016)

A gate command that is one `&&` chain runs stages that do not depend on each other one after
another. `stage-runner.py` reads the stages from a JSON manifest in the project, runs the
independent ones at the same time inside a concurrency and a memory budget, and keeps what a chain
gave: each stage's bounded output, a failing stage's block before the verdict, the verdict as the
last line, and a timings summary. The project's doctrine file keeps its `### Regression Test Suite`
block as ONE command, now an invocation of the runner:

```bash
python3 "${AUTOCODER_SCRIPTS_DIR}/stage-runner.py" --manifest ci/gate-stages.json
```

`merge-to-integration.sh` exports `AUTOCODER_SCRIPTS_DIR` to the gate (a hermetic gate lists it in
`gate.env`), and it reads a `.json` manifest named in the gate command, so the scripts the manifest
runs still count as gate paths for the scoped re-gate. Full manifest reference: the docstring of
`stage-runner.py` (`--help` shows the CLI).

```json
{"version": 1, "concurrency": 4, "memory_budget_mib": 10000, "tree_guard": true,
 "stages": [
  {"name": "disk",    "cmd": "scripts/check-disk-space.sh",  "exclusive": true},
  {"name": "install", "cmd": "scripts/install-deps.sh",      "exclusive": true},
  {"name": "build",   "cmd": "npm run build",    "tail": 5,  "memory_mib": 6000, "est_s": 70},
  {"name": "lint",    "cmd": "scripts/check-lint.sh",        "est_s": 60},
  {"name": "types",   "cmd": "scripts/check-types.sh",       "memory_mib": 8000, "est_s": 120},
  {"name": "tests",   "wrapper": "scripts/with-test-db.sh {inner}",
   "stages": [{"name": "unit", "cmd": "npm test"}, {"name": "journey", "cmd": "scripts/journey.sh"}]}
 ]}
```

- **Ordering is declared.** `needs` names prerequisites; nothing is inferred. An `exclusive` stage
  is a barrier: it waits for every stage declared before it, runs alone, and every later stage waits
  for it. Mutating stages (regeneration, a baseline ratchet, the dependency install) are exclusive
  and declared before the stages that read the tree.
- **The tree guard** (`"tree_guard": true`) records HEAD's tree and the tracked-file diff after the
  last exclusive stage and fails the run if they differ when it ends, naming both. A group's
  `wrapper` can carry a guard or shared state of its own (an isolated database created once): the
  wrapper receives the group's inner schedule as one quoted argument.
- **Memory.** A stage's `memory_mib` counts against the budget (default: this process's cgroup
  `memory.max` minus 1 GiB) and is exported as `AUTOCODER_STAGE_MEMORY_MIB` for sizing a heap. A
  stage bigger than the budget still runs, alone.
- **Failure.** By default the first failure cancels the running stages and skips dependents
  (`"on_failure": "finish"` lets running ones end). Exit 1; a manifest error exits 2 before anything
  runs. `--serial` runs the same manifest one stage at a time, the chain's behaviour, for comparison.
- **Output is printed in manifest order**, so the log reads the same whatever finished first, and a
  heartbeat line keeps a no-output watchdog fed while an earlier stage is still running.
- **Timings.** `--timings out.json` (or `AUTOCODER_STAGE_TIMINGS_FILE`) records seconds, status and
  start offset per stage; `stage-runner.py --stage-args out.json` prints the `--stage name=secs`
  words `landing-timings-lib.sh`'s `landing_batch` takes.
- **Retest of the failed stages (#560).** When the merge gate re-runs a red tree's failed files on
  the same tree, it reads the first run's timings and exports `AUTOCODER_GATE_RETEST_STAGES` (the
  stages that failed or were cancelled) and `AUTOCODER_GATE_RETEST_PASSED`. A run in
  `AUTOCODER_GATE_RETEST_DIR` with no `--only` then runs only those stages and their prerequisites.
  It does not repeat a barrier stage, such as a disk check, that passed on the first run, nor the
  stages declared before that barrier. `--stage-status out.json` prints each stage and its status.
- **Host load.** Every stage records the host's 1-minute load average when it starts and ends
  (`load1_start`, `load1_end`; `load 3.10->41.20` in the summary; `AUTOCODER_LOADAVG_FILE` is the seam),
  and `--stage-args` adds `--stage-load name=start:end` words, which the batch row keeps as
  `stage_load` and the landing report prints (a `host load` column per batch and the per-stage maxima),
  so host overload is separable from slow code. A timings file from before the columns yields no such
  word, and a row without them reads `n/a`.
- **One at a time host-wide.** `"host_exclusive": true` runs the stage under the host-exclusive lock
  of its name (`preflight-budget.sh`, above), shared with every other gate and preflight on the host
  that names it: for a whole-tree typecheck or anything else that saturates the host alone. The gate's
  run is admitted ahead of waiting preflights (`AUTOCODER_HOST_EXCLUSIVE_ROLE`, default `gate`). The
  seconds waited are reported apart from the stage's own (`host_exclusive_wait_s`, `waited N s for the
  host lock` in the summary) and are not counted against its `timeout_s`.

Tests: `tests/test_stage_runner.py` (scripted stages, the load columns, two runners' host-exclusive
stages never overlapping and the gate role admitted first) and the manifest case of
`tests/test_merge_scoped_regate.sh`.

## Reboot recovery: `reboot-recover.sh` and `worktree-issue.sh` (#274)

After a host reboot herdr restores panes and resumes each agent's session, but no
turn restarts. tmux restores nothing. The worktrees, their branches and their
uncommitted edits are still on disk. Recovery is split in two:

- `reboot-recover.sh [--project DIR]... [--dry-run]` starts **one manager per
  swarm**, and nothing else. A swarm is a repo main checkout with at least one
  `<repo>-wt-*` worktree. Swarms are found from `--project` and from the working
  directories of herdr's panes and workspaces. A swarm whose manifests all say
  `paused` is skipped. A restored manager pane in the repo root is prompted with
  the sentinel's wake prompt. Two or more such panes are reported, and none is
  prompted. With none, the script writes `.autocoder/wake` and runs
  `idle-sentinel.sh --once` for that root, so the sentinel does the spawn: it
  detects the multiplexer, checks no manager is alive, and records the manager in
  the manifest. The run prints what it detected (`host os=... scheduler=... mux=... boot_id=... state=...`). The sentinel's
  `reboot` wake calls it (#275), and it marks the nested sentinel run with
  `AUTOCODER_REBOOT_RECOVER=1` so that wake does not recurse.
- The manager does the worktrees (`manager-resume`, Step 4b). `worktree-issue.sh`
  prints, per `<repo>-wt-*` worktree, the issue its branch names
  (`feature/issue-N`, `enhancement/issue-N-auto`), whether it is open and claimed,
  and the command its worker should get: `/autocoder:fix N`, or
  `/autocoder:fix-loop` when the issue is closed or the branch names none.
  `--orphan-claims` lists the `working` claims whose worktree is gone; only those
  are released.

## Once per boot: boot triggers, the boot stamp and the swarm-roots registry (#275)

Nothing ran `reboot-recover.sh` at boot. Now two triggers can, and a shared
per-user stamp makes sure recovery runs once per boot, from whichever fires first.
`reboot-lib.sh` holds the shared state and the host detection:

- **Boot identity.** Linux `/proc/sys/kernel/random/boot_id`, else macOS
  `sysctl -n kern.boottime`, else none (the boot check is skipped with a log
  line). `AUTOCODER_BOOT_ID_FILE` overrides the file for tests.
- **State directory.** `${AUTOCODER_REBOOT_STATE_DIR:-${XDG_STATE_HOME:-~/.local/state}/autocoder}`
  holds `last-boot-id` (the boot last recovered) and `swarm-roots` (one swarm root
  per line, deduplicated). `start-parallel-agents.sh`, `add-worker.sh`,
  `swarm-register.sh` and `idle-sentinel.sh --ensure` add their root. On a tmux
  host, or with no multiplexer, the registry is the only thing that names the
  swarms after a reboot; herdr's panes stay an additional source.

`reboot-recover.sh --boot` (implies `--all`, which adds the registry's roots)
does nothing when the stamp matches this boot. Otherwise, under a per-user lock,
it waits for herdr when herdr is an enabled user service (`AUTOCODER_REBOOT_MUX_WAIT`,
90s), recovers every swarm, and only then writes the stamp, so a crash
mid-recovery is retried by the next trigger. No stamp yet means a first run: it
records the boot and recovers nothing.

At boot herdr may still be starting, or a server started some other way may
answer before the service's (#372), so `--boot`:

- runs no herdr command until herdr's socket (`$HERDR_SOCKET_PATH`, else
  `~/.config/herdr/herdr.sock`) accepts a connection, and logs the pid of the
  server that answered. It never starts herdr itself;
- waits for `herdr.service` to be active, not just for a socket, and says so
  when a server answers while the service is not active;
- reads herdr again while its restore is under way: a chosen manager pane that
  does not take the prompt, or a root with a restored workspace (named
  `manager-<project>`, holding the manifest's manager pane, or opened in the
  root) but no live agent, is retried `AUTOCODER_REBOOT_PANE_TRIES` (10) times,
  `AUTOCODER_REBOOT_PANE_WAIT` (15) seconds apart;
- starts a manager through the sentinel when the chosen manager pane never
  takes the prompt, instead of failing every attempt. A pane showing a consent
  dialog is left for a person;
- when it records a boot with a swarm still unrecovered, calls that swarm's
  `sentinel_notify` hook (`.autocoder/sentinel-hooks.sh`), and logs that nobody
  was told when there is none.

The triggers:

1. **The host boot trigger**, installed by `reboot-recover.sh --install` (and by
   `idle-sentinel.sh --ensure` once the sentinel is scheduled). It detects the
   host and picks the first that works: a launchd agent with `RunAtLoad` on
   macOS; a systemd user unit `autocoder-reboot-recover.service` (`Type=oneshot`,
   `After=network-online.target`, `WantedBy=default.target`, with a warning
   and the `loginctl enable-linger` command when lingering is off). The unit is
   ordered on no unit autocoder does not own (#280): a host `herdr.service`
   with `After=default.target` would close a cycle through `WantedBy=`, and
   systemd breaks it by silently deleting the boot job. `--boot` waits for
   herdr itself. `--install` enables the unit, then runs
   `systemd-analyze --user verify default.target` and fails, disabling the unit
   again, when it reports an ordering cycle through it. `--dry-run` prints the
   ordering;
   a cron `@reboot` line; or none, which it says. Each runs
   `~/.local/bin/autocoder-reboot-recover --boot`: the same version-independent
   shim as the sentinel's (#273), which resolves `reboot-recover.sh` from the
   newest installed plugin when installed under that name. The PATH is the one
   `--install` ran with. `--install` records the current boot, so the next boot
   counts as a change.
2. **The sentinel's boot wake**, a backstop on hosts without the trigger. Before
   each tick (outside the tick lock) the sentinel compares the boot id with the
   same stamp; on a change it runs one `reboot` wake (a duty wake, exempt from
   dedup): `reboot-recover.sh --boot --project <root>`. A tick that
   `reboot-recover.sh` itself started (`AUTOCODER_REBOOT_RECOVER=1`) skips it.
   When it finds the stamp still old although the systemd boot unit is enabled
   and user-manager startup has finished, the unit did not do its job: it never
   started (its job was dropped) or it failed. The sentinel notifies once per
   boot, naming which (#280). On cron and launchd hosts it cannot tell "missed"
   from "not run yet", so it says nothing.

Tests: `tests/test_reboot_boot.sh` runs every path against fakes: systemd user,
cron only, launchd, no scheduler, no boot id, macOS `kern.boottime`, a tmux-only
host with registered roots, and herdr roots.

