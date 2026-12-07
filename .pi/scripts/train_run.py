"""train_run.py -- train assembly, the gate, publish and the red-batch rules (CLI: merge-train-run.py).

Slice 2 of the merge train (slice 1, train_lib.py, reads the READY queue and plans the members).
One CYCLE: take the lease, run the project's preflight, plan up to `limit` members, assemble them
as ONE tree on a train branch, gate that tree through merge-to-integration.sh (its contract is
unchanged: exit 0 and a `merged into` line mean the branch landed), publish and close out with a
comment per member, and apply the red-batch rules.

Red-batch rules (every one learned from a measured miss):

  * A red that names members (a path in the failure that only some members' diffs touch) returns
    those members to their owners and RE-GATES THE REMAINING members as a new set: a hold-out never
    lets the rest land untested, and never leaves them behind unjudged.
  * A red that names nobody bisects. The first half is gated; a green half lands at once and the
    other half is red by inference (the batch failed and this half passed), so it splits without
    spending a gate on itself; a red half is split again and the other half, still unjudged, is
    gated. A single member left red is returned to its owner with the log. One bad member of eight
    costs at most three further gates while seven land.
  * An INFRASTRUCTURE red (a line `::error::<stage>: INFRASTRUCTURE ...`, which the stage prints
    when the host, not the tree, failed) re-gates the same set once and never drops, holds out or
    bisects anyone. A second one ends the cycle with everyone back in the queue, unfaulted.
  * An EMPTY landing (the gate's rebase dropped every commit as already upstream: the set changed
    only regenerated files, which the regeneration put back, or work already on the integration
    branch) is a terminal verdict, not a red: every member is marked `landed nothing`, told so once,
    dropped at that tip, and nobody is bisected or re-gated. Measured: a train of two such members
    bisected (held one out, re-gated the other alone) until it was killed by hand.
  * A candidate the queue reads as `regenerate-only` (train_lib: every changed path carries one of
    `regeneratedMergeDrivers`) is never planned; the cycle tells its issue ONCE per tip which files
    and why, so it costs no train slot and no second comment.
  * The plan reads each branch's CURRENT remote tip, fetched again right before planning (the
    preflight can take minutes). With `readyTip: named` (the default) a tip other than the sha its
    READY names is taken when it carries the same patches (a rebase onto the moved integration
    branch, a merge of it into the branch), told once per tip, and refused as `tip-moved` when it
    carries other work, told once per tip, until a READY names it. Measured on one project: a worker
    who rebased after a sibling landed waited a cycle, or a hand nudge, for a new READY to be read.
  * A RED-BASE refusal (merge-to-integration.sh's `merge-to-integration: RED-BASE -- ...` line:
    the files that failed on the integrated tree fail on the integration branch alone too, and
    landing on a red base is off) is the integration branch's red, nobody's to own: the cycle ends
    with everyone back in the queue unfaulted and the report names the integration branch; a
    re-gate on the same base would fail the same way. A landing on a red base (the default once
    a sentinel proved green) publishes as usual and the report says the red is the branch's.
  * Member accounting is in git and in `cycle.json`, never in the tracker: a failed tracker call
    is queued in `pending` and retried, and cannot change who is in a set, who landed or who was
    returned. A landing is proven by the member's commits being in the integration branch.

Adaptive batch size: the limit starts at `batchStart` (8), grows by one after a green first gate
(ceiling `batchMax`) and halves after a red one (floor `batchMin`); kept in `batch.json`.

Project tuning is only the `train` object of `.autocoder.json` (keys: train_run_config.py), never code here.

Modules (#576). This file is the entry point: it holds no logic and re-exports every module's names, so
`import train_run as R` (merge-train-run.py, the tests) reaches all of them. One module per concern:

  train_run_core.py         the state dir (State), the lease, the live gate's pid, signals, JSON io
  train_run_config.py       the `train` settings (RunConfig, load_run_config)
  train_run_notices.py      what owners are told: Reporter, the queue's once-per-tip tells (QUEUE_TELLS), nudges
  train_run_plan.py         a cycle's spine: lease, preflight, fill wait, plan, re-attach, finish (PlanSteps)
  train_run_gate.py         one gate: assemble, run, judge, settle (GateRun)
  train_run_attribution.py  who a red names, suspects gated alone, bisection (Attribution)
  train_run_regen.py        regeneration, lockfile checks, regeneration attribution (ATTRIBUTE_SEARCHES)
  train_run_landing.py      publish, close-out, late landings, the project's close-out hooks (Landing)
  train_run_ci.py           the integration branch's CI verdict for a lifted hold
  train_run_cycle.py        Cycle: the mixins above composed (CYCLE_PARTS lists them)
  train_run_daemon.py       Daemon: the train launches itself (TICK_STEPS)

Adding a train feature: README-merge-train-run.md, "Adding a merge-train feature".
"""

from __future__ import annotations

import train_run_core
import train_run_config
import train_run_notices
import train_run_attribution
import train_run_regen
import train_run_gate
import train_run_ci
import train_run_plan
import train_run_landing
import train_run_cycle
import train_run_daemon

MODULES = (train_run_core, train_run_config, train_run_notices, train_run_attribution, train_run_regen, train_run_gate,
           train_run_ci, train_run_plan, train_run_landing, train_run_cycle, train_run_daemon)
# Every module's names, imported ones included (R.os, R.T), as attributes of this module. A test that patches a
# function a module calls patches it on that module (train_run_notices._nudge_one), not here.
for _m in MODULES:
    globals().update({k: v for k, v in vars(_m).items() if not k.startswith("__")})
del _m
