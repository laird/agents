# How the agents improve with use

This paper describes how the autocoder and modernize agents get better as they work. The
mechanisms are commands, scripts and files in this repository. Each section names the file that
implements the mechanism. Where a step needs a person, the paper says so.

## The idea

An agent run leaves a record behind. Some records show a failure. Fixing that one failure helps
once. The goal is to turn a failure that keeps happening into something permanent: a test, a
lint, a protocol step or a review rule, so the same mistake is caught every time after.

This repository does that at four levels, from the fastest feedback to the slowest:

| Level | Mechanism | Evidence it reads | What it changes |
|---|---|---|---|
| One change | The `/fix` pre-landing review gate | The diff and the issue | The diff, and rules for later diffs |
| The codebase | Regression tests and the post-merge sentinel | Test runs on the integration branch | Bug issues; optionally, reverts of bad pushes |
| The process | `/retro` and `/retro-apply` | History, git log, issue tracker, event logs (with `--label`) | Command protocols and scripts |
| The harness | Traces, evals and `/propose-fix` | Per-attempt traces against `BEHAVIOR.md` | One harness change at a time, kept only if evals improve |

Alongside these, the `improve` skill is a general method for hardening any platform through
repeated live runs.

## 1. The `improve` loop: repeated live runs against a contract

Source: [`skills/improve/SKILL.md`](../skills/improve/SKILL.md), shipped to Claude Code as
`plugins/autocoder/skills/improve/`.

`improve` hardens a platform by running its real end-to-end cycle again and again. Its loop is
**scope, run, grade, fix, log, rerun**. It stops after a number of consecutive clean runs (two by
default, or the operator's N). One good run is never enough.

- **Scope.** The run is either general (the whole platform) or focused on one goal, such as cost
  accuracy. A focused run still exercises the whole cycle, but grades on the goal and files
  off-goal defects as issues for later.
- **The exercise.** The command to run comes from a "Validation & Refinement Loop" section of the
  target repository's `CLAUDE.md`. If there is none, the agent discovers one. If a run costs
  money, needs credentials or changes shared state, the agent asks the operator first. It then
  writes what it learned into `CLAUDE.md` for the next session.
- **Grade against an executable contract.** "Success" is a checklist that the run tool itself
  checks and exits non-zero on. Grading also covers new error classes in the logs, and compares
  the system's own figures with an external source where one exists (for example, provider
  billing against internal cost tracking).
- **Fix at the root, before the next run.** The skill lists the failure shapes to look for:
  silent substitution, instrumentation that only runs on the happy path, several live code paths
  where one was expected, and environment drift.
- **Log every run.** Each round gets a chapter in a run log, with what was found, what was fixed
  (with commit SHAs) and what was learned. The loop ends with a stabilization verdict.

With a swarm, the coordinator fixes entangled defects itself and files independent ones as
issues for workers. The next run is the acceptance test for the whole batch.

**Who does what.** The agent runs, grades, fixes and logs. The operator chooses the scope and the
number of clean runs, approves runs that cost money or touch shared state, and supplies
credentials and budget.

## 2. `/retro` and `/retro-apply`: improving the process from its history

Sources: [`plugins/autocoder/commands/retro.md`](../plugins/autocoder/commands/retro.md),
[`plugins/autocoder/commands/retro-apply.md`](../plugins/autocoder/commands/retro-apply.md).
The modernize plugin has its own `/retro` with the same output shape.

### The evidence

`/retro` reads these sources (last 12 months by default; `--since` sets the start):

- **The history log.** `HISTORY.md` with the file backend, or the `history-log` issue on GitHub.
  `/fix` and `/full-regression-test` append to it through `append-to-history.sh`.
- **The git log.** Sentinel reverts, counted from `Autocoder-Reverts` trailers by
  [`revert-rate.sh`](../plugins/autocoder/scripts/revert-rate.sh); human corrections found by
  keyword; and issues with more than one `feature/issue-<N>` branch.
- **The issue tracker.** Open blocked issues by blocking label, and open proposals.
- **Regression runs** recorded in the history log.
- **The issue and merge event logs**, only when the retro is scoped with `--label <name>`. They
  are `issue-events.jsonl` (the lifecycle of each issue, from
  [`issue-events-lib.sh`](../plugins/autocoder/scripts/issue-events-lib.sh)) and
  `merge-events.jsonl` (each merge attempt, from
  [`merge-events-lib.sh`](../plugins/autocoder/scripts/merge-events-lib.sh)), both under
  `${XDG_STATE_HOME:-~/.local/state}/autocoder/`.
  [`retro-scope.sh`](../plugins/autocoder/scripts/retro-scope.sh) limits every source to the
  labelled issues.

There is one more body of evidence that `/retro` does not read itself: the **landing ledger**,
`landing-timings.jsonl`, written by
[`landing-timings.py`](../plugins/autocoder/scripts/landing-timings.py) as changes are claimed,
batched, landed or returned. [`landing-report.py`](../plugins/autocoder/scripts/landing-report.py)
turns it into a report that puts waste first: gate-minutes thrown away, changes returned by cause,
and the time from READY to landed. `landing-report.py --week` writes the weekly page, which also
shows whether the harness loop in section 5 ran and what it kept. Nothing feeds it into
`/retro`; it is a separate page for a person to read. See
[`README-measurement-tooling.md`](../plugins/autocoder/scripts/README-measurement-tooling.md).

### The output

`/retro` groups the signals into patterns (agent behaviour, protocol gaps, recurring failures,
automation opportunities), scores them by frequency and impact, and writes 3 to 5
recommendations to `IMPROVEMENTS.md`. Each recommendation states the problem, the evidence (issue
numbers, commits, history entries), the exact file and section to change, and the expected
effect. The file's status is `Proposed`.

### Applying it

`/retro-apply` reads `IMPROVEMENTS.md`, shows the recommendations, and **waits for explicit
approval**: all, P0 only, a chosen list, or cancel. Only then does it edit protocols, add scripts
or automation, update documentation, commit, and mark the file's status. In this repository a
command edit also goes to its `.agent/workflows/` copy, and a script edit is followed by
`scripts/package-plugin-scripts.py`.

High-risk recommendations are not applied directly. A change to the merge gate, the claim or
merge scripts, CI workflows, git hooks or install scripts is filed as an issue instead, so it is
built on its own branch and goes through the normal review.

**Who does what.** Running `/retro` is a manual step; nothing schedules it. The agent gathers the
evidence and writes the recommendations. A person decides which ones to apply. The agent then
applies them, except the high-risk ones, which become issues.

## 3. A finding that keeps coming back is a missing rule

Source: the Pre-Landing Review Gate in
[`plugins/autocoder/commands/fix.md`](../plugins/autocoder/commands/fix.md).

Before any `/fix` change lands, fresh reviewers (a `/code-review` run or fresh subagents) review
the diff against the issue. Every reviewer also gets [`REVIEW.md`](../REVIEW.md), the repository's
own review rules: what failure looks like here, how severe each kind of finding is, and the nit
cap. Findings are tagged Important (blocks landing), Nit, or Pre-existing (filed with
`/record-issue`, not fixed in this diff). Up to three review-and-fix rounds run; if an Important
finding is still open after round 3, the issue is escalated with `needs-design` and the work is
pushed to an `escalated/review-<N>` branch.

Two rules in the gate turn single findings into lasting checks:

- **Fix the class, not the instance.** For each Important finding, the worker names the bug class
  and searches the diff for every other instance before the next round.
- **A finding that keeps coming back across issues is a missing rule.** The worker files it with
  `/record-issue`, proposing where the rule should live: a line in `REVIEW.md`, a lint or test
  check, or a skill. It does not widen the current diff to add it.

An example of the lint route is [`tests/test_magic_strings.sh`](../tests/test_magic_strings.sh)
(#526). It runs `scripts/magic-strings-lint.py` against `tests/magic-strings-baseline.txt`. The
count of bare-word `grep -q` matches in scripts, and of unanchored negative assertions in tests,
may go down but never up. A new instance fails the suite, so reviewers no longer have to spot it.

**Who does what.** The review runs on every landing unless `.autocoder.json` sets `"review"` to
`off` (or to `merge-only` for pull-request landings); a skipped review is recorded as skipped. Filing a recurring finding is the worker's
job. Turning it into a rule is a new issue like any other; whether it lands depends on that
issue's own review.

## 4. Regression tests and proposals

### Failures become issues

Source: [`plugins/autocoder/commands/full-regression-test.md`](../plugins/autocoder/commands/full-regression-test.md).

`/full-regression-test` runs the project's test suite. Each failing test becomes an issue labelled
`bug`, `test-failure` and a priority. If an open `test-failure` issue for that test already exists,
it gets a comment instead of a duplicate. The fix loop then picks these up like any other bug.
`/fix` says to run the regression suite when no priority issues are left, but the fix-loop gate
([`fix-loop-gate.sh`](../plugins/autocoder/scripts/fix-loop-gate.sh)) exits idle on an empty
queue, so in a running fix loop the suite runs when someone starts it.

On the integration branch,
[`main-sentinel.sh`](../plugins/autocoder/scripts/main-sentinel.sh) tests the tip after merges
land; it runs once per call, or on a timer with `--loop`. When the tip is red, it bisects the
recorded pushes to name the one that broke it and files or updates a P0 `test-failure` issue
that names the push and the issue it came from. By default it is report-only: the fix rolls forward as a normal
gated change. With `--auto-revert` (or `AUTOCODER_SENTINEL_AUTO_REVERT=1`), which the script says
to use only where everyone pushing to the branch has agreed to it, the sentinel also reverts the
culprit push with an `Autocoder-Reverts` trailer. Those trailers are what `/retro` counts as the
revert rate, so the rate reads zero where auto-revert is off.

When an agent fixes a bug, the `/fix` skill mapping asks for a test-driven fix (`pstack:tdd` or
`superpowers:test-driven-development`, when installed), so the fix brings a test that fails
without it.

### Proposals wait for a person

Source: [`fix-no-priority-work.md`](../plugins/autocoder/skills/autocoder/references/fix-no-priority-work.md),
[`approve-proposal.md`](../plugins/autocoder/commands/approve-proposal.md).

When there are no bugs and no approved enhancements, `/fix` may brainstorm improvements and file
each as an issue labelled `enhancement`, `proposal` and `P3`. A `proposal` issue is never
implemented automatically: the gate treats the label as blocking. A person reviews it with
`/list-proposals`, comments to refine it, and approves it with `/approve-proposal`, which removes
the label. After that it is an ordinary enhancement in the queue.

## 5. The harness loop: traces, evals and one change at a time

Design: [`docs/specs/2026-11-25-failure-traces-design.md`](specs/2026-11-25-failure-traces-design.md)
(#395). Here "the harness" means the `/fix` protocol, the scripts it runs and the gate.

1. **Traces.** [`trace-build.py`](../plugins/autocoder/scripts/trace-build.py) joins the ledgers
   the loop already writes (issue events, merge events, landing timings, gate ticks, worker
   transcripts) into one trace per issue attempt.
2. **The behaviour spec.** [`plugins/autocoder/BEHAVIOR.md`](../plugins/autocoder/BEHAVIOR.md)
   lists the rules the protocol states, each with a stable id, its source, and how a trace shows
   it broken. `tests/test_behavior_spec.py` keeps it in step with the analyst.
3. **Findings.** `/analyze-traces`
   ([`analyze-traces.py`](../plugins/autocoder/scripts/analyze-traces.py)) runs classifiers over
   the traces and lists the failure classes that repeat, by severity, each citing the rules it
   breaks and the harness surface it points at. The report goes to `docs/reports/traces/`. It
   files no issues.
4. **Evals.** `/author-evals` ([`eval-author.py`](../plugins/autocoder/scripts/eval-author.py))
   scaffolds a dev case and a held-out case for each top finding. A person writes each case's task
   and seed project; `check` refuses a case until they exist. `/run-evals`
   ([`eval-run.py`](../plugins/autocoder/scripts/eval-run.py)) runs a worker on each case in a
   throwaway sandbox and grades the trace it leaves, recording pass rates per harness commit.
5. **One change.** `/propose-fix` makes one harness change for one finding, in a worktree with the
   held-out cases removed. It runs the dev cases before and after; then the held-out cases run on
   both commits. [`eval-decide.py`](../plugins/autocoder/scripts/eval-decide.py) accepts the
   change when the dev pass rate rose and the held-out pass rate did not fall (and rose, if it
   was below 1), or when both rates are unchanged and the mean number of tool calls fell. It
   rejects a change under which any single held-out case regresses, even if the totals improve.
   Too few runs, or runs whose settings differ between the two commits, is `inconclusive`, never
   `accept`. An accepted change is checked on a separate confirmation
   suite ([`eval-confirm.py`](../plugins/autocoder/scripts/eval-confirm.py)) and, unless that
   suite rejects it, pushed as a pull request on the plugin.
6. **Follow-through.** [`eval-track.py`](../plugins/autocoder/scripts/eval-track.py) records when
   an accepted change is merged and when the harness running the workers is updated. The weekly
   landing report shows each accepted change through those stages and compares the target failure
   in the seven days before and after deployment.
   [`eval-cost.py`](../plugins/autocoder/scripts/eval-cost.py) and
   [`eval-benchmark.py`](../plugins/autocoder/scripts/eval-benchmark.py) report what the loop
   spent and compare it with a fixed harness and with simply retrying failures.

**Who does what.** Every step is a command a person starts; nothing runs it on a schedule. People
write the eval tasks and seeds, merge the pull request, and record when a new harness version is
deployed (only the operator knows that). The decision to keep or drop a change is made by
`eval-decide.py`'s rule, not by the agent.

## What improves automatically, and what waits for a person

**Automatic, with no approval step:**

- Every `/fix` landing is reviewed by fresh reviewers against `REVIEW.md` (unless the review
  setting turns it off), and an Important finding blocks it.
- Checks already in the suite, such as the magic-strings ratchet, fail any change that breaks
  them.
- The post-merge sentinel, while it runs, names the push that turned the integration branch red
  and files a P0 issue for it. It reverts the push only where `--auto-revert` is on.
- `/full-regression-test`, once started, files or updates an issue per failing test, and the fix
  loop works those issues.
- Event logs, the history log and the landing ledger are written as the loop works, so the
  evidence for later review builds up on its own.

**Waits for a person:**

- Running `/retro`, `/analyze-traces`, `/author-evals`, `/run-evals`, `/propose-fix` and the
  weekly landing report.
- Approving `IMPROVEMENTS.md` recommendations before `/retro-apply` changes anything. High-risk
  recommendations become issues and go through normal review.
- Approving `proposal` issues before they are implemented.
- Writing eval tasks and seeds, merging accepted harness changes, and recording their deployment.
- Choosing the scope, budget and number of clean runs for an `improve` loop, and approving runs
  that cost money or change shared state.
- Issues escalated with a blocking label (`needs-design`, `needs-clarification`,
  `needs-approval`, `too-complex`), reviewed with `/review-blocked`.

In short, the agents find and record their own failures, and they fix ordinary defects without
asking. Changing how the agents themselves behave (their protocols, scripts, harness or scope of
work) needs a person's approval.
