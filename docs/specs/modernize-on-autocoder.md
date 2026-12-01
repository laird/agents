# Modernize on autocoder

Design for #483: the `modernize` plugin uses the `autocoder` plugin's mechanisms
instead of running its own. This document records what exists today, the decisions,
the interfaces the sub-tasks build to, and what replaces each of modernize's own
mechanisms. The decisions and interfaces are the ones in the parent design note on
#483. Where they disagree, the note wins and this document is corrected.

Sub-tasks: #490 (this document), #491 (phase filer and plan template), #492
(`/retro --label`), #493 (`/modernize` hands phases to the swarm), #494 (modernize
`/retro` wraps the scoped retro), #495 (README, help, skill).

## Survey: what autocoder provides

| Need | Autocoder mechanism |
|---|---|
| Tracked work on any tracker | `issue-fns.sh`, one set of verbs over the GitHub, file, Jira and Azure DevOps backends (`list`, `get`, `create`, `comment`, `update`, `close`, `claim`, `release`, `any-claimable`, and more) |
| Ordering between pieces of work | `Depends on: #<n>` lines and native "blocked by" links, enforced at claim time by `issue-deps.sh` |
| Workers taking work | The fix-loop gate (`fix-loop-gate.sh`) and `claim-issue.sh`: priority pick, claim-then-verify, `working` lock, `Touches:` overlap avoidance |
| Sending work to a given worker | `/dispatch` (`dispatch-issue.sh`) and `/monitor-workers` |
| Splitting work that is too big | `/fix`'s task scope gate: decomposition into sub-tasks with a parent design note |
| Review before landing | `/fix`'s Pre-Landing Review Gate: fresh-context review, findings tagged Important, Nit or Pre-existing, at most three rounds, record bound to `HEAD` |
| Landing | `merge-launch.sh` and `merge-to-integration.sh`: rebase, gate the integrated tree, push, verify, close |
| After landing | `main-sentinel.sh` (re-gates the integration tip, reverts the push that broke it) and `/spot-check` (`spot-check-select.sh`) |
| Worker health | `idle-sentinel.sh`, `worker-auth-watchdog.sh`, `worker-verdict-watchdog.sh`, `quota-failover.sh` |
| Record of what happened | `append-to-history.sh --backend auto` (the history log), plus the issue and merge event logs that the issue layer and the merge pipeline append to |
| Self-improvement | `/retro`, which reads the history log, sentinel reverts (`revert-rate.sh`), human-correction commits, repeated fix attempts and blocked-issue counts and writes `IMPROVEMENTS.md`, and `/retro-apply`, which applies it. `/retro` does not read the event logs yet: #492 adds them as a source when it scopes `/retro` by label |
| Security-first ordering | #482: `hotfix` before `security` and `dependencies` before everything else (#484), with findings filed by #485 to #488 |

## Survey: how modernize works today

- `/modernize-assess` and `/modernize-plan` write `ASSESSMENT.md` and `PLAN.md`. They
  produce documents and stay as they are.
- `/modernize` runs phases 0 to 7 in one session with six specialist agents: architect,
  coder, documentation, migration-coordinator, security and tester. Each phase ends in
  blocking quality gates (security, tests, build, docs).
- Its "Autocoder Integration" section files `gh issue create` issues for test failures
  only, which works on GitHub alone. It then runs its own tmux/cmux idle-pane
  dispatcher and a 3-minute polling loop. Both duplicate `/dispatch`,
  `/monitor-workers` and the claim loop.
- The modernize `/retro` (about 1,100 lines) analyses `HISTORY.md`, ADRs and
  conversations itself, with its own multi-agent protocol. It has its own keyword scan
  of commit messages for corrections and reverts, but none of autocoder's scoped
  sources: sentinel reverts (`revert-rate.sh` and its trailers), repeated fix attempts
  or blocked-issue counts.
- `/retro-apply` is already one protocol shared by both plugins (#150). It routes on
  the `IMPROVEMENTS.md` title.
- `plugins/modernize/scripts/append-to-history.sh` is a hand-kept copy of autocoder's.
  Today the two differ only in a comment, but nothing keeps them in step, so any fix to
  one silently misses the other.

## Decisions

1. **Modernize becomes a client of autocoder.** `/modernize` stops running phases
   in-session. It files `PLAN.md`'s phases as tracked issues, and the fix-loop swarm
   works them through the normal path: claim, `/fix`, review gate, merge gate,
   spot-check.
2. **Standalone fallback.** When the autocoder scripts cannot be found, `/modernize`
   says how to install autocoder and falls back to today's single-session protocol.
   Standalone users lose nothing.
3. **One issue per phase, chained with dependency edges.** Phase N's issue carries
   `Depends on: #<issue of the phase it follows>`, so `issue-deps.sh` enforces the
   order. A phase too big for one branch is split by `/fix`'s normal scope gate.
   Modernize has no splitter of its own.
4. **Quality gates become acceptance criteria.** A phase's blocking gates (security,
   tests, build, docs) go into its issue's `## Acceptance Criteria`. The merge gate,
   review gate and spot-check apply as they do to any issue. The bespoke dispatcher and
   polling loop are deleted, not ported.
5. **Security first (#482).** Phase 1 (security remediation) issues get the `security`
   label and Phase 3 (framework and dependency) issues get `dependencies`, so #484's
   tier 2 ranks them above feature work. Priority: Phases 0 and 1 are P1, the rest P2.
6. **One self-improvement loop.** Autocoder's `/retro` learns to scope its data to one
   label. Modernize's `/retro` becomes a wrapper that runs that scoped retro with
   `--label modernize`, adds modernize-only evidence (ADRs, phase gate outcomes) and
   writes `IMPROVEMENTS.md`. The title must not start with `# Autocoder`, so the shared
   `/retro-apply` routes it to modernize's protocols.
7. **One history writer.** `plugins/modernize/scripts/append-to-history.sh` is deleted.
   Modernize calls autocoder's `append-to-history.sh --backend auto`.
8. **Specialist agents stay.** A phase issue names its lead on an `Agent: <role>` line,
   for example `Agent: security`. The body tells the `/fix` worker to dispatch
   `modernize:<role>` when that agent is installed. `fix.md` does not change.
9. **Generic only.** No host, user or path specifics.

## Interfaces

These three are the parent design note's text (rewrapped) and are the contract between the
sub-tasks.

- **PLAN.md phase block.** Under `## Phase Breakdown`, each phase is a
  `### Phase <N>: <Name>` heading. Inside its section are optional lines
  `Depends on: Phase <M>[, Phase <K>]` (default: the previous phase, none for Phase 0)
  and `Lead: <role>` (one of the six agent names; default `migration-coordinator`). A
  `#### Exit criteria` list under the heading becomes the acceptance criteria. Provided
  by the `/modernize-plan` template (filer sub-task). Consumed by the filer.
- **`modernize-file-plan.sh [--plan <path>] [--dry-run]`** in
  `plugins/autocoder/scripts/`. It reads PLAN.md and creates one issue per phase
  through `issue-fns.sh`, so it works on every backend. Each body carries
  `<!-- modernize-phase key=<project-slug>:phase-<N> -->`, `Depends on: #<n>` lines,
  `Agent: <role>` and the acceptance criteria. Labels: `modernize`, the P-label, plus
  `security` or `dependencies` per the rule above. A re-run creates nothing for a key
  that any issue, open or closed, already carries. Stdout is one
  `phase-<N><TAB><issue#><TAB>created|existing` line per phase; non-zero exit on a parse
  or backend error. `--dry-run` prints what it would create and calls no issue verb.
  Consumed by `/modernize`.
- **`/retro --label <name>`** (autocoder). It limits every data source to issues
  carrying that label: the history entries naming them, their issue and merge events,
  reverts of their commits, and blocked counts. Without `--label`, behaviour is
  unchanged. Consumed by modernize's `/retro`.

  Note: `/retro` does not read the issue and merge event logs today, so #492 adds them
  as a source as well as scoping them.

## How a modernization runs after the change

1. `/modernize-assess` writes `ASSESSMENT.md`, as today.
2. `/modernize-plan` writes `PLAN.md` with one phase block per phase, in the format
   above.
3. `/modernize` checks that autocoder is installed. If not, it prints the install
   command and runs the single-session protocol (decision 2). If so, it runs
   `modernize-file-plan.sh`, which creates or finds one issue per phase, then reports
   the issue numbers and stops. A re-run is safe: phases already filed are reported as
   `existing`.
4. The swarm works the phases. Phase 0 is claimable at once. Every later phase waits
   for the phases on its `Depends on:` lines to close. Security and dependency phases
   rank in #482's tier 2, ahead of feature work. Each phase lands through the review
   gate, the merge gate and spot-check like any other issue, and its exit criteria are
   its acceptance criteria.
5. A `/fix` worker that claims a phase issue reads its `Agent:` line and dispatches
   `modernize:<role>` for the work when that agent is installed.
6. After the run, modernize's `/retro` runs autocoder's `/retro --label modernize`, adds
   the ADRs and phase gate outcomes, and writes `IMPROVEMENTS.md` with a modernize
   title. `/retro-apply` routes that file to modernize's protocols.

## Mapping: each modernize mechanism and its replacement

| Modernize today | After #483 | Sub-task |
|---|---|---|
| Phases 0 to 7 run in one `/modernize` session | One tracked issue per phase, worked by the swarm | #491, #493 |
| Phase order held by the session | `Depends on: #<n>` edges, enforced by `issue-deps.sh` | #491 |
| Blocking quality gates checked in-session | The phase issue's acceptance criteria, plus the review gate, merge gate and spot-check | #491, #493 |
| `gh issue create` for test failures (GitHub only) | `issue-fns.sh` through `modernize-file-plan.sh` (every backend); failures found later are filed by `/fix` and the sentinels as for any issue | #491, #493 |
| tmux/cmux idle-pane dispatcher | Deleted; the fix-loop claim, `/dispatch` and `/monitor-workers` | #493 |
| 3-minute polling loop | Deleted; the fix loop and its sentinels | #493 |
| Phase too large for one session | `/fix`'s scope gate decomposes it | #493 |
| Security remediation ordered by the protocol | `security` and `dependencies` labels, ranked by #484's tier 2 | #491 |
| Specialist agent chosen by the coordinator | `Agent: <role>` line; the `/fix` worker dispatches `modernize:<role>` | #491, #493 |
| Modernize `/retro` with its own analysis | Wrapper over autocoder's `/retro --label modernize`, plus ADRs and phase gate outcomes | #492, #494 |
| `/retro-apply` | Unchanged: already shared (#150), routed by the `IMPROVEMENTS.md` title | none |
| `plugins/modernize/scripts/append-to-history.sh` (hand-kept copy) | Deleted; autocoder's `append-to-history.sh --backend auto` | #493 |
| `/modernize-assess`, `/modernize-plan` | Unchanged, except that the plan template gains the phase block format | #491 |
| Six specialist agents | Unchanged | none |
| Without autocoder | Today's single-session protocol, after an install hint | #493 |

## Fallback

The standalone fallback keeps modernize usable on its own. `/modernize` looks for the
autocoder scripts the same way every autocoder command resolves its script directory.
When none are found, it prints how to install autocoder and runs the single-session
protocol: phases in order, the six agents, in-session quality gates, and `HISTORY.md`
written directly. Nothing in the fallback depends on a tracker, a swarm or autocoder's
scripts, so it behaves as `/modernize` does today. The only difference is the opening
hint.

## Out of scope

- Changing `/fix`, the review gate or the merge pipeline for modernize's sake.
- A modernize-specific splitter, dispatcher or polling loop.
- Version bumps. Each sub-task records its change in
  `plugins/autocoder/changelog.d/<N>.md`.
