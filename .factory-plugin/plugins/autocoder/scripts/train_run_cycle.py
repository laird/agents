"""train_run_cycle.py -- the merge train runner's Cycle: one train cycle, composed from the concern mixins.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import time

import train_lib as T
import train_depbot as D  # the dependency-bot pass (the daemon's tick) and its landing close-out
from train_run_core import State, now_iso
from train_run_regen import Regeneration
from train_run_attribution import Attribution
from train_run_notices import Reporter, Notices
from train_run_gate import GateRun
from train_run_plan import PlanSteps
from train_run_landing import Landing


# #576: a cycle's parts, one mixin per concern module. A feature that needs a new concern adds a module with its
# mixin and one entry here; a feature inside a concern adds methods to that concern's mixin.
CYCLE_PARTS = (PlanSteps, GateRun, Regeneration, Attribution, Landing, Notices)


class Cycle(*CYCLE_PARTS):
    def __init__(self, rc: RunConfig, log=None):
        self.rc, self.cfg = rc, rc.cfg
        self.state = State(rc)
        self.log = log or (lambda m: print(f"{now_iso()} merge-train-run: {m}", flush=True))
        self.say = Reporter(rc, self.state, self.log)
        self.regen_returned = []      # #546: members a failed assembled regeneration returned (fail alone)
        self._prepare_each_pass = False   # #557: prepareScratch leaves what a pass's reset undoes
        self._attribution_passes = 0
        self._last_regen_out = ""     # #547: the last attribution pass's hook output, for the lockfile-sync test
        self.lockfile_synced = set()  # #547: issues whose tree alone failed the regeneration on a lockfile-sync error
        self.lockfile_ok = set()      # #547: (tip, base) pairs whose lockfile checks passed: a bisection's re-assembly skips them
        self.attribution_notes = []   # #538: what the last attribute() said about the hook, for the cycle report
        self.gates = 0
        self.abandoned = ""   # #523: the line of a gate this cycle abandoned; it ends the cycle
        self.orphan_gate = False   # #558: reconcile found a live gate a stopped follower left; nothing else may land
        self.reattached = None     # #559: the record's `gate` entry this cycle re-attached to instead of planning
        self.sleep = time.sleep    # #559: the wait between looks at a re-attached gate (tests pass their own)
        self.reattach_poll = 5.0
        self.clock = time.time     # #555: the fill wait's clock (tests pass their own with self.sleep)
        self.fill = None           # #555: the fill wait before this cycle's plan, for its record and first batch row
        self.fill_row = []         # #555: the batch-row arguments of that wait, written once, on the first gate's row
        self.seq = 0
        self.record = {}
        self.landed_total, self.returned_total = [], []
        self.repo_id = T.repo_id(rc.cfg)   # every ledger row names the repository (landing-timings.py --repo)
        self.depbot = D.settings(rc.cfg)   # the dependency-bot pass's settings: a landed tracking issue closes its PR
