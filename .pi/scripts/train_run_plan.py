"""train_run_plan.py -- the merge train runner's a cycle's spine: lease, preflight, fill wait, plan, re-attach, finish.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import re
import os
import shlex
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4

import train_lib as T
from train_run_core import (
    FaultError, FollowerStopped, GATE_PID, LANDED_RE, Lease, SCRIPTS, _iso_age, _lifted_shas, _read_gate_pid,
    describe_gate, gate_alive, live_gate, now_iso, remote_tip,
)
from train_run_ci import _lift_pending_line


class PlanSteps:
    """Cycle's a cycle's spine (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    # ----- timings (wqb's writer; best effort, never fails the cycle) -----
    def _ledger_env(self):
        env = dict(os.environ)
        if self.repo_id and not env.get("AUTOCODER_LANDING_REPO"):
            env["AUTOCODER_LANDING_REPO"] = self.repo_id
        return env

    def timing(self, *args):
        cmd = self.rc.timings_cmd
        if not cmd:
            w = SCRIPTS / "landing-timings.py"
            if not w.is_file():
                return
            cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(w))}"
        try:
            r = subprocess.run(["bash", "-c", f'{cmd} "$@"', "_", *map(str, args)], capture_output=True, text=True, env=self._ledger_env())
        except OSError as e:
            self.log(f"timings row not written: {' '.join(map(str, args))[:200]}: {e}")
            return
        # Best-effort, never fatal, but never silent (#505): a refused row names itself and the writer's reason.
        if r.returncode != 0:
            why = " ".join((r.stderr or r.stdout or "").split())[:300] or "no output"
            self.log(f"timings row refused (exit {r.returncode}): {' '.join(map(str, args))[:200]}: {why}")

    def note_readys(self, rows):
        """The queue's READYs reach the ledger as `ready` rows once each, stamped with the comment's time
        (train_lib.note_readys), so the report measures the wait after READY from the worker's post."""
        done = T.note_readys(self.cfg, rows, lambda issue, ts: self.timing("change", "--issue", issue, "--event", "ready", "--ts", ts))
        if done:
            self.log(f"{len(done)} READY row(s) recorded in the landing ledger: " + " ".join(f"#{i}" for i in done))

    # ----- the publisher's batch marker: while a cycle is live the fast lane rides in its next publish -----
    def drain_lane(self):
        """Land the documents fast lane now, under the publisher's leases. Called between gate passes and at
        the cycle's end: an empty lane costs nothing (drain takes no lease then), and a documents-only landing
        moves the integration tip without re-gating anyone (the gate's documents-only re-sync rule)."""
        self.publisher("drain", "--branch", self.cfg.integration)

    def publisher(self, *args):
        pub = os.environ.get("AUTOCODER_TRAIN_PUBLISHER") or str(SCRIPTS / "publisher.sh")
        if not Path(pub).is_file():
            return
        try:
            r = subprocess.run(["bash", pub, *args, "--repo", str(self.cfg.repo), "--remote", self.cfg.remote],
                               capture_output=True, text=True)
            if r.returncode != 0:
                self.log(f"publisher.sh {args[0]} exited {r.returncode}: {(r.stdout + r.stderr).strip()[:200]}")
        except OSError as e:
            self.log(f"publisher.sh {args[0]} could not run: {e}")

    # ----- member records -----
    def _set_status(self, members, status, note=""):
        for m in self.record["members"]:
            if any(m["issue"] == x["issue"] for x in members):
                m["status"] = status
                if note:
                    m["note"] = note
        self.state.save_cycle(self.record)

    # ----- the cycle -----
    def plan_dropped_event(self, issue, state, reason, cycle, previous_cycle):
        """A `plan-dropped` row in the lifecycle ledger for a candidate the plan could not judge (its READY unread,
        its listing lost, or launchable at the tick and not in this plan), with the state and the reason, so the trace
        loop sees a dropped candidate as a step and can classify it. Best effort."""
        lib = SCRIPTS / "issue-events-lib.sh"
        if not lib.is_file():
            return
        env = {**os.environ, "AUTOCODER_WORKER": self.rc.swarm}
        try:
            subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && issue_event plan-dropped "$4" state="$5" reason="$6" cycle="$7" previous_cycle="$8"',
                            "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(self.cfg.repo), str(issue), str(state), str(reason)[:300], cycle, previous_cycle or ""],
                           capture_output=True, text=True, env=env)
        except OSError:
            pass

    def compare_launchable(self, rows, launchable, planned, cycle, previous_cycle):
        """The plan's rows against the tick's launchable list: every difference is logged (launchable then and not in
        this plan, with the row's state; in this plan and not launchable then), and every candidate the plan could
        not judge or hold back gets a `plan-dropped` ledger row unless the train actually takes it. Returns
        the dropped issues."""
        by = {int(r["issue"]): r for r in rows}
        dropped = []
        if launchable is not None:
            tick = {int(x) for x in launchable}
            plan = {i for i, r in by.items() if r["state"] == "queue"} | planned
            gone, new = sorted(tick - plan), sorted(plan - tick)
            if gone:
                self.log("launchable at the tick but not launchable in this plan: "
                         + " ".join(f"#{i} ({by[i]['state'] if i in by else 'missing from the listing'})" for i in gone))
            if new:
                self.log("launchable in this plan but not at the tick: " + " ".join(f"#{i} ({by[i]['note'][:80]})" for i in new))
            for i in gone:
                r = by.get(i)
                self.plan_dropped_event(i, r["state"] if r else "missing", r["note"] if r else "not in the plan's listing and no row", cycle, previous_cycle)
                dropped.append(i)
        for i, r in by.items():
            if r["state"] in (*T.SKIP_ROW_STATES, "held", "dep-held") and i not in dropped:
                self.plan_dropped_event(i, r["state"], r["note"], cycle, previous_cycle)
                dropped.append(i)
        return dropped

    def run(self, size=None, launchable=None):
        """Returns (exit_code, summary lines). 0 = a cycle ran (landed or returned or empty); 1 = refused;
        2 = a planner or scratch fault (nobody blamed); 3 = a tracker or environment error."""
        lease = Lease(self.state)
        ok, holder = lease.acquire()
        if not ok:
            self.log(f"ABORT: a train is live ({holder}); one train at a time per repo and integration branch")
            return 1, []
        self.publisher("batch-begin", "--pid", str(os.getpid()))
        stopped = False
        try:
            return self._run_locked(size, launchable)
        except FollowerStopped:
            stopped = True   # #558: the daemon is going down; its gate runs on, so nothing more is started here
            raise
        finally:
            # #529: a write this cycle queued (a return comment that failed) is retried before the cycle lets go;
            # the cycle's log names every issue whose write is still queued. Nothing it raises may keep the lease.
            try:
                self.say.flush()
            except Exception as e:   # noqa: BLE001 - the batch end, the lane drain and the release must still run
                self.log(f"retrying queued tracker writes failed ({e}); they stay queued")
            self.publisher("batch-end", "--force")
            # The fast lane rides behind the batch: an entry enqueued while this cycle was live waited for
            # it, and no other writer is due, so this cycle lands the lane now, under the publisher's
            # leases, whatever its own verdict. An empty lane costs nothing (drain takes no lease then).
            if not stopped and not self.orphan_gate:   # a live gate left by a stopped follower still gates this tip
                self.drain_lane()
            lease.release()

    def _run_locked(self, size, launchable=None):
        c = self.cfg
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"ABORT: git fetch {c.remote} failed in {c.repo}: {f.stderr.strip()}")
            return 3, []
        gate = live_gate(self.state)
        if gate:
            return self.reattach(gate)
        if not self.reconcile():
            return 1, []
        late = self.close_late_landings()
        if late and launchable is not None:
            launchable = [x for x in launchable if str(x) not in late]
        self.say.flush()
        # #555: the fill wait comes before the preflight, so the plan never runs on a preflight a long wait made stale
        limit = size or self.state.limit()
        self.fill = self.fill_wait(launchable, limit)
        if self.fill:
            self.fill_row = ["--fill-wait-s", self.fill["seconds"], "--fill-for", ",".join(map(str, self.fill["for"]))]
        pre = self.preflight()
        if pre:
            self.log(f"ABORT: the launch preflight failed; nothing was cut or planned:\n{pre}")
            return 1, []
        t_plan = time.time()
        # Fetch again right before the plan (and after a fill wait): the preflight can take minutes, and a tip pushed meanwhile (a
        # rebase after a sibling landed) is the tip the plan should classify, not the one the cycle opened on.
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"ABORT: git fetch {c.remote} failed in {c.repo} before the plan: {f.stderr.strip()}")
            return 3, []
        # `launchable` is the tick's list (the daemon passes it): the plan lists again, so every item listed then
        # and missing now gets an `unlisted` row, and the differences are logged; each row the plan could not
        # judge is logged by the planner (the `plan:` lines) and kept in the plan record.
        listing = {}   # each ready state's listing counts (#452): kept in the plan and cycle records
        rows = T.plan_queue(c, expected=launchable, log=lambda line: self.log(f"plan: {line}"), listing=listing)
        for state, rec in listing.items():
            self.log(f"plan: listing {state}: {rec['listed']} listed ({'agreed' if rec['agreed'] else 'never agreed'}; listings {rec['listings']})")
        for sha in _lifted_shas(rows):
            line = _lift_pending_line(c, sha)
            if line:
                self.log(line)
        cycle = uuid4().hex
        previous_cycle = self.state.plan().get("cycle")
        self.note_readys(rows)
        self.tell_queue_verdicts(rows)
        # One `plan` timing row per candidate judged (seconds, verdict): the planning time of a cycle is their
        # sum, beside the gate time in the landing report. The merges run hooks off; the project's
        # regeneration runs once, on the assembled tree (assemble -> regenerate).
        out, fault = T.plan_train(c, rows, limit, on_candidate=lambda i, k, s: self.timing("plan", "--issue", i, "--verdict", k, "--seconds", f"{s:.1f}"))
        plan_s = int(time.time() - t_plan)
        # Every skip row of the plan is kept (the plan record beside cycle.json, and the cycle's own record when
        # there is one) and written to the log: the next silent drop names its path in one line.
        skips = [dict(zip(("issue", "branch", "reason"), ln.split("\t", 3)[1:])) for ln in out if ln.startswith("skip\t")]
        for sk in skips:
            self.log(f"plan skip: #{sk['issue']} {sk['branch']}: {sk['reason']}")
        # Persist the link before emitting any drop. A process killed mid-write
        # leaves a gap in the ledger instead of joining across a partial cycle.
        self.state.save_plan({"ts": now_iso(), "cycle": cycle, "limit": limit, "launchable_at_tick": [int(x) for x in launchable] if launchable is not None else None, "listing": listing,
                              "fill": self.fill, "rows": [{k: r.get(k) for k in ("issue", "state", "branch", "tip", "note")} for r in rows], "skips": skips})
        decisions = {int(parts[1]): parts for ln in out if (parts := ln.split("\t", 4))[0] in ("train", "skip", "drop")}
        planned = {issue for issue, decision in decisions.items() if decision[0] == "train" and not fault}
        dropped = self.compare_launchable(rows, launchable, planned, cycle, previous_cycle)
        for row in rows:
            issue = int(row["issue"])
            if row["state"] != "queue" or issue in dropped:
                continue
            decision = decisions.get(issue)
            if decision and decision[0] == "skip":
                reason = "\t".join(decision[3:])
            elif decision and decision[0] == "drop":
                reason = decision[4]
            elif fault:
                reason = f"planner stopped: {fault}"
            elif issue in planned:
                continue
            else:
                reason = f"batch limit ({limit}) reached"
            self.log(f"plan not taking #{issue}: {reason}")
            self.plan_dropped_event(issue, "skip", reason, cycle, previous_cycle)
        for ln in out:
            if ln.startswith("drop\t"):
                _, issue, branch, tip, reason = ln.split("\t", 4)
                self.state.drop(issue, tip, f"planning: {reason}")
                self.say.say(issue, f"dropped at planning: `{branch}` @ `{tip}`: {reason}. Fix, push, post READY; it rejoins the next plan at its new tip.")
        if fault:
            self.log(f"planner fault, nobody is blamed: {fault}")
            return 2, []
        members = []
        # #628: when the READY the plan took was posted, so a later gate can tell a newer READY from it
        ready_at = {str(r["issue"]): r.get("readyAt") or "" for r in rows}
        for ln in out:
            if ln.startswith("train\t"):
                _, issue, branch, tip, note = (ln.split("\t", 4) + [""])[:5]
                members.append({"issue": issue, "branch": branch, "tip": self._full(tip, branch), "status": "planned", "note": note,
                                "readyAt": ready_at.get(issue, "")})
        self.tell_train_conflicts(rows, skips, members)
        if not members:
            self.log(f"no clean READY branch to train (planning took {plan_s}s)")
            return 0, []
        started = now_iso()
        self.record = {"id": re.sub(r"[^0-9TZ]", "", started), "started": started, "limit": limit, "members": members, "sets": [], "skips": skips, "listing": listing,
                       **({"fill": self.fill} if self.fill else {})}
        self.state.save_cycle(self.record)
        # One `launched` row per member at the moment a cycle took it: the report's READY-to-launch gap
        # (the time a READY waited for someone, or the daemon, to launch a train) reads from it.
        for m in members:
            self.timing("change", "--issue", m["issue"], "--event", "launched")
        self.log(f"planned {len(members)} member(s) (limit {limit}) in {plan_s}s: " + " ".join(f"#{m['issue']}" for m in members))
        first = self.gate_set(members, first=True)
        # #519, #521, #524: a member withdrawn or held before the first gate, or returned for a conflict at its
        # assembly, is out of the cycle: never bisected, blamed again or counted. What is left is the set the first
        # gate gated.
        self.finish(first, self.still_in(members))
        return 0, []

    def prechecks_in_flight(self):
        """#555: the issues `train.fillCmd` names as pre-checks in flight, one per line, the issue number first. A line
        whose first field is not a number is ignored; a command that fails or hangs names none (logged)."""
        try:
            r = subprocess.run(["bash", "-c", self.rc.fill_cmd], cwd=str(self.cfg.repo), capture_output=True, text=True,
                               timeout=max(30, self.rc.fill_poll))
        except subprocess.TimeoutExpired:
            self.log(f"fill command killed after {max(30, self.rc.fill_poll)}s; nothing is waited for: {self.rc.fill_cmd[:120]}")
            return set()
        except OSError as e:
            self.log(f"fill command could not run ({e}); nothing is waited for")
            return set()
        if r.returncode != 0:
            last = (r.stderr.strip().splitlines() or r.stdout.strip().splitlines() or [""])[-1]
            self.log(f"fill command exited {r.returncode}; nothing is waited for: {last[:200]}")
            return set()
        found = set()
        for line in r.stdout.splitlines():
            first = (line.split() or [""])[0].lstrip("#")
            if first.isdigit():
                found.add(int(first))
        return found

    def fill_wait(self, launchable, limit):
        """#555: before the plan, a batch shorter than the limit waits up to `train.fillWaitSeconds` for the pre-checks
        in flight (`train.fillCmd`) of issues the tick's launchable list does not carry, polling every
        `train.fillPollSeconds`, so a change minutes from READY rides this train instead of the next. Only a daemon
        cycle waits (it passes the tick's list); a full list, an unset command or a zero bound waits for nothing.
        Returns None when it did not wait, else {"for": [issues], "seconds": S, "end": "clear"|"bound"|"stop"}."""
        rc = self.rc
        if not rc.fill_cmd or rc.fill_wait <= 0 or launchable is None or len(launchable) >= limit:
            return None
        have = {int(x) for x in launchable}
        stop, pause = self.state.dir / "daemon.stop", self.state.dir / "daemon.pause"
        t0 = self.clock()
        waited_for = set()
        while True:
            inflight = self.prechecks_in_flight() - have
            if not inflight:
                end = "clear"
                break
            if not waited_for:
                self.log(f"fill: {len(have)} launchable of a batch limit of {limit}; waiting up to {rc.fill_wait}s for the "
                         "pre-check(s) in flight of " + " ".join(f"#{i}" for i in sorted(inflight)))
            waited_for |= inflight
            left = rc.fill_wait - (self.clock() - t0)
            if left <= 0:
                end = "bound"
                break
            if stop.exists() or pause.exists():
                end = "stop"   # the daemon is asked to stop or pause: no longer held up for a fuller batch
                break
            self.sleep(min(rc.fill_poll, left))
        if not waited_for:
            return None
        fill = {"for": sorted(waited_for), "seconds": int(self.clock() - t0), "end": end}
        still = f"; still in flight: {' '.join(f'#{i}' for i in sorted(inflight))}" if end != "clear" else ""
        self.log(f"fill: waited {fill['seconds']}s for " + " ".join(f"#{i}" for i in fill["for"]) + f" ({end}){still}; planning")
        return fill

    def finish(self, first, members, count=True):
        """The cycle's end after its first gate (or the gate it re-attached to, #559): bisect or attribute a red, log
        the verdict, move the batch limit (`count`), requeue every member left undecided, and clear the record."""
        twice = "" if self.reattached else " twice"
        if first == "red":
            self.bisect_or_attribute(members)
        elif first == "infra":
            self.log(f"infrastructure red{twice}: the cycle ends, every member stays in the queue unfaulted")
        elif first == "flaky":
            self.log(f"flaky red{twice}: the cycle ends, every member stays in the queue unfaulted; the flaky files are on the report issue")
        elif first == "red-base":
            self.log(f"red {self.cfg.integration}: the cycle ends, every member stays in the queue unfaulted")
        elif first == "regen" and self.regen_returned:
            # The second gate's verdict is the cycle's: a landing there counts for pacing and the batch limit.
            first = self.continue_after_regen_return(members) or first
        elif first == "regen":
            self.log("the assembled tree could not be regenerated: the cycle ends, nobody blamed")
        elif first == "conflicted":
            self.log("every planned member conflicted at assembly and was returned: nothing gated")
        elif first == "withdrawn":
            self.log("every planned member was held or withdrawn between list and launch: nothing gated")
        elif first == "abandoned":
            self.log("the gate was abandoned (stopped from outside, or no verdict of its own): the cycle ends, every member stays in the queue unfaulted")
        elif first == "empty":
            self.log("nothing to land: the gate's rebase dropped every commit as already upstream; every member is marked landed nothing, no bisection")
        verdict = {"green": "green", "red": "red"}.get(first, first)
        self.first_verdict = verdict
        # #7130: the history keeps the verdict's own word (red-base, infra, regen, empty): only green and red move the limit.
        if count:
            cur, nxt = self.state.record_batch(len(members), verdict)
            self.log(f"batch limit {cur} -> {nxt} (first gate {verdict}); landed {len(self.landed_total)}, returned {len(self.returned_total)}")
        else:
            self.log(f"batch limit unchanged (a re-attached gate after the first, {verdict}); landed {len(self.landed_total)}, returned {len(self.returned_total)}")
        left = [m for m in self.record["members"] if m["status"] in ("planned", "assembled", "gating")]
        self.remember_undecided(left, verdict)
        if left:
            self._set_status(left, "requeued", "left in the queue, unfaulted")
            if self.state.unlaunch(left):
                self.log(f"cleared the launched marker(s) of {' '.join('#' + m['issue'] for m in left)}: never decided, offered again")
        self.state.clear_cycle()

    def reattach(self, gate):
        """#559: the cycle record names a gate that still runs (a daemon stopped or restarted mid-gate left it, #558).
        Follow it to its verdict and close the cycle out as the daemon that launched it would have: land, return or
        bisect its members, once. Nothing is planned and the same set is never gated again (an infra or flaky verdict
        ends the cycle instead of re-gating it). The gate is not this process's child, so its exit code is lost: a
        landing is read from git and the gate's `merged into` line, every other verdict from its log."""
        self.record = self.state.cycle()
        self.reattached = gate
        ids = {str(i) for i in gate.get("members") or []}
        members = [m for m in self.record.get("members", []) if str(m["issue"]) in ids]
        train, sha, tag = gate.get("train") or "?", gate.get("sha") or "", str(gate.get("tag") or "g1")
        log_path = Path(gate.get("log") or "")
        self.log(f"re-attaching to the {describe_gate(gate)}: following it to its verdict; its members are not re-planned or re-gated")
        try:
            self.gates = max(self.gates, int(tag.lstrip("g")))
        except ValueError:
            self.gates = max(self.gates, 1)
        started = gate.get("startedAt")
        age = _iso_age(started)
        self.gate_t0 = time.time() - age if age is not None else 0.0   # a stop marker written since the gate began judges it
        self.gate_ident = (train, sha)
        # any way out of the wait but the gate's end leaves it live: run()'s lane drain must not land beside it (a
        # Ctrl-C of a hand `run` is a KeyboardInterrupt, not FollowerStopped)
        self.orphan_gate = True
        try:
            while gate_alive(gate):
                self.sleep(self.reattach_poll)
        except FollowerStopped as e:
            self.record.setdefault("gate", gate)["followerStopped"] = {"ts": now_iso(), "signal": e.name}
            self.state.save_cycle(self.record)
            self.log(f"{e.name}: stopped following the re-attached gate and left it running ({describe_gate(gate)})")
            raise
        self.orphan_gate = False
        pidfile = self.state.dir / GATE_PID
        if _read_gate_pid(pidfile) == (gate.get("pid"), str(gate.get("start") or "")):
            pidfile.unlink(missing_ok=True)
        self.record.pop("gate", None)
        self.state.save_cycle(self.record)
        gate_s = _iso_age(started) or 0
        if not gate.get("log") or not log_path.is_file():
            # the log is gone (a cleanup ran under the gate): a log saying so is judged instead (no verdict line of
            # its own: abandoned, nobody blamed), so the close-out, which keeps the log, runs as for any gate
            missing = gate.get("log") or "(none recorded)"
            self.rc.gate_log_dir.mkdir(parents=True, exist_ok=True)
            log_path = self.rc.gate_log_dir / f"{train.replace('/', '-')}-{tag}-reattached.log"
            log_path.write_text(f"merge-train-run: the re-attached gate's log {missing} is missing\n")
        code = 0 if LANDED_RE.search(log_path.read_text(errors="replace")) else 1
        verdict, line = self.judge(code, log_path, members)
        # the batch limit moves for a cycle's first set only (as finish() counts it): the gated set is every member
        # of the record, none decided yet; a bisection's gate is not
        first_set = ids == {str(m["issue"]) for m in self.record.get("members", [])} and not any(
            m.get("status") in ("landed", "returned", "nothing") for m in self.record.get("members", []))
        fill = self.record.get("fill") if first_set else None
        if fill:   # #555: the wait before this cycle's plan belongs on its first set's row, whoever follows the gate
            self.fill_row = ["--fill-wait-s", fill["seconds"], "--fill-for", ",".join(map(str, fill["for"]))]
        verdict = self.settle(train, members, verdict, line, log_path, gate_s, started or now_iso(), 0, {"infra": 0, "flaky": 0})
        self.log(f"the re-attached gate's verdict: {verdict}")
        self.finish(verdict, self.still_in(members), count=first_set)
        return 0, []

    def remember_undecided(self, left, verdict):
        """#517: the members this cycle left undecided are kept (`undecided.json`) so the next cycle can find a late
        landing: a gate whose waiter was killed may push minutes after the cycle filed it `infra`. A member this
        cycle decided (landed, returned, landed nothing) leaves the list."""
        mine = {m["issue"] for m in self.record.get("members", [])}
        train = (self.record.get("trainBranches") or ["?"])[-1]
        rows = [r for r in self.state.undecided() if r["issue"] not in mine]
        rows += [{"issue": m["issue"], "branch": m["branch"], "tip": m["tip"], "train": train, "verdict": verdict, "ts": time.time()} for m in left]
        self.state.save_undecided(rows)

    def _full(self, tip, branch):
        r = T.git(self.cfg.repo, "rev-parse", "--verify", "--quiet", self.cfg.remote_ref(branch) + "^{commit}")
        full = r.stdout.strip()
        return full if full.startswith(tip) else (full or tip)

    # ----- preflight and reconcile -----
    def preflight(self):
        hook = self.rc.hooks.get("preflight")
        if not hook:
            return ""
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo))
        return "" if r.returncode == 0 else ((r.stdout + r.stderr).strip() or f"preflight hook exited {r.returncode}")

    def reconcile(self):
        """A record left by a dead process: the members git proves landed are closed out (the tracker
        is told, retried if it fails); the rest go back to the queue; the train branch is deleted."""
        old = self.state.cycle()
        if not old:
            return True
        gate = old.get("gate")
        if gate_alive(gate):
            # #558: a daemon stopped on a signal left this gate running. Reconciling now would delete its train
            # branch and plan its members into a second gate beside it; nothing is planned until it ends. (#559: a
            # cycle re-attaches to a live gate before it reconciles, so only a gate started since then lands here.)
            self.log(f"ABORT: a gate left running by a stopped follower is still live ({describe_gate(gate)}); "
                     f"nothing is planned until it ends (stop-gate ends it)")
            self.orphan_gate = True
            return False
        if isinstance(gate, dict):
            pidfile = self.state.dir / GATE_PID
            if _read_gate_pid(pidfile) == (gate.get("pid"), str(gate.get("start") or "")):
                pidfile.unlink(missing_ok=True)   # the ended gate's, kept when its follower stopped
        self.log(f"reconciling a cycle left by a dead process (started {old.get('started')})")
        self.record = old
        for m in old.get("members", []):
            if m["status"] in ("landed", "returned", "nothing"):
                continue
            # No siblings (#545): after a red gate the record cannot say which members the landed tree held (a member
            # bisected out stays `gating`), and a false duplicate-add closes work that never landed; a requeue is cheaper.
            # The other tips may carry it all the same (#681): that proof is of content, not of who was in the landing.
            proof = T.landing_proof(self.cfg, m["tip"]) or T.carried_proof(self.cfg, m["tip"], others=[o["tip"] for o in old.get("members", [])])
            if proof:
                # The branch's tip now is not necessarily the commit this member landed in (another landing may have
                # moved it since the process died), so the ledger row names no commit rather than the wrong one.
                self._close_out(m, landed=T.git(self.cfg.repo, "rev-parse", self.cfg.ref).stdout.strip(), train=old.get("train", "?"), proof=proof, landed_is_this=False)
            else:
                m["status"] = "requeued"
        for br in old.get("trainBranches", []):
            T.git(self.cfg.repo, "push", "-q", self.cfg.remote, "--delete", br)
        self.state.clear_cycle()
        return True

    # ----- assembly -----
    def assemble(self, members):
        """ONE tree: the integration branch plus each member's RECORDED tip, regenerated and pushed as a
        train branch. Returns (train_branch, sha, assembled, conflicted)."""
        c = self.cfg
        T.git(c.repo, "fetch", c.remote, "-q")
        scratch = T.scratch_prepare(c)
        # The commit the scratch was reset to, read from the scratch itself (#589 review): origin/<integration> is
        # shared by every worktree, so a fetch elsewhere can move it before a later read of c.ref.
        base = T.git(scratch, "rev-parse", "HEAD", check=True).stdout.strip()
        ok, why = T.prepare_toolchain(c, scratch)
        if not ok:
            raise FaultError(f"the scratch toolchain is not working ({why}); fix the scratch at {scratch}")
        self.record["base"] = base
        members = self.check_lockfiles(scratch, base, members)
        self.seq += 1
        train = f"train/{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{self.seq}"
        assembled, conflicted = [], []
        for m in members:
            if not T.git(scratch, "cat-file", "-e", m["tip"] + "^{commit}").returncode == 0:
                T.git(scratch, "fetch", "-q", c.remote, m["branch"])
            now_tip = remote_tip(c, m["branch"])
            if T.git(scratch, "merge-base", "--is-ancestor", m["tip"], "HEAD").returncode == 0:
                assembled.append(m)   # a stack's lower slice carried by an earlier member
                continue
            verdict, detail = T.merge_into(c, scratch, m["tip"], message=f"member #{m['issue']}", phase="assemble")
            if verdict == "clean":
                assembled.append(m)
                if now_tip and now_tip != m["tip"]:
                    self.say.say(m["issue"], f"`{m['branch']}` moved on origin to `{now_tip[:10]}` after the plan; the train carries `{m['tip'][:10]}` as planned and the newer tip is not in it. Post a new READY if it adds work.")
            else:
                conflicted.append((m, f"{verdict}: {detail}"))
        for m, why in conflicted:
            self._return_to_owner(m, f"conflicts with the integration branch plus the earlier members when the train is assembled ({why}). Rebase onto `{c.ref}`, push with lease, post READY; it rejoins the next train at its new tip.", cause="conflict", log_path=None,
                                  note=self.bot_note(m, "conflict"))
        if not assembled:
            return None, None, [], conflicted
        self.regenerate(scratch, base, assembled)
        sha = self.assembled_sha(scratch, base, assembled)
        r = T.git(scratch, "push", "-q", c.remote, f"{sha}:refs/heads/{train}")
        if r.returncode != 0:
            raise FaultError(f"push of {train} to {c.remote} failed: {r.stderr.strip()}")
        self.record.setdefault("trainBranches", []).append(train)
        return train, sha, assembled, [m for m, _ in conflicted]

    @staticmethod
    def assembled_sha(scratch, base, assembled):
        """The scratch's HEAD, read ONCE and proven to be the assembly (#589): it must carry the base and every
        assembled member's tip. Another process that reset the scratch mid-assembly (a hand `queue` or `plan`
        from an older checkout) left HEAD on the integration branch, and the gate then judged that tip and
        found nothing to merge. That is now a named fault of the scratch; the push and the gate both use this
        sha, never HEAD again."""
        sha = T.git(scratch, "rev-parse", "HEAD").stdout.strip()
        missing = [] if not sha else [m for m in assembled if T.git(scratch, "merge-base", "--is-ancestor", m["tip"], sha).returncode != 0]
        if not sha or missing or T.git(scratch, "merge-base", "--is-ancestor", base, sha).returncode != 0:
            who = ", ".join("#" + str(m["issue"]) for m in missing) or "the base"
            raise FaultError(f"the scratch moved under the assembly: HEAD `{sha[:10] or '?'}` does not carry {who}; "
                             f"another process prepared the scratch at {scratch} while the train was assembled (a hand-run "
                             f"`merge-train.py queue` or `plan`?); no member is blamed for it")
        return sha

    @staticmethod
    def still_in(members):
        """The members a re-planned gate did not leave out (#524 review): one it held, found withdrawn, returned for
        a conflict at its assembly or found moved (#636) is not bisected or attributed afterwards, as the first set's are not."""
        return [m for m in members if m["status"] not in ("withdrawn", "held", "returned", "superseded", "moved")]

    def refresh_members(self, members, superseded=False):
        """#524: the members still to gate, read again right before an assembly: one `hold` row in the overrides file
        now names is left out (logged `held during the cycle`, marked `held`, its launched marker cleared, so it
        waits in the queue at its tip), one withdrawn is left out as drop_withdrawn says, and a `first` row added
        since the plan moves its member to the front. With `superseded` (a re-planned set, #628), one whose owner
        posted a newer READY at another tip is left out too, as drop_superseded says."""
        ov = T.Overrides.read(self.cfg.overrides)
        held = [m for m in members if m["issue"] in ov.hold]
        for m in held:
            self.log(f"#{m['issue']} {m['branch']}: held during the cycle ({ov.hold[m['issue']] or 'no reason given'}); not gated")
        if held:
            self._set_status(held, "held", "held during the cycle")
            self.state.unlaunch(held)
        kept = self.drop_withdrawn([m for m in members if m not in held])
        if superseded:
            kept = self.drop_superseded(kept)
        return sorted(kept, key=lambda m: ov.first_rank(m["issue"]))   # stable: plan order among equals

    def drop_superseded(self, members):
        """#628: the members whose train tip is still their owner's word. A re-planned gate (a suspect alone, the
        members nobody named, the rest after a return) can start hours after the plan, and by then an owner may
        have fixed the defect and posted a newer READY. Gating the train's tip then spends a gate slot on a
        verdict the owner already superseded. A member whose newest READY (pick_ready, the plan's own rule) was
        posted after the one the plan took, and names a different branch or tip, is logged, marked `superseded`
        and left with no `launched` marker; the next plan takes the newer READY. It is neither dropped nor told
        anything: its owner posted the newer READY. A READY that cannot be read, or carries no time, keeps the
        member as planned."""
        kept, gone = [], []
        for m in members:
            why = self._superseded_by(m)
            if why:
                gone.append(m)
                self.log(f"#{m['issue']} {m['branch']}: superseded by a newer READY ({why}); the train's tip "
                         f"`{m['tip'][:10]}` is not gated, the next plan takes the newer one")
            else:
                kept.append(m)
        if gone:
            self._set_status(gone, "superseded", "superseded by a newer READY during the cycle")
            self.state.unlaunch(gone)
        return kept

    def _superseded_by(self, m):
        """Why `m` is superseded ("" when it is not): its newest READY's branch and tip, and when it was posted."""
        since = m.get("readyAt") or self.record.get("started") or ""
        if not since:
            return ""
        comments, _, _ = T.read_item(self.cfg, m["issue"])
        picked = T.pick_ready(self.cfg, comments, m["issue"]) if comments else None
        if not picked or not picked.get("branch") or picked.get("foreign"):
            return ""   # no READY naming a branch of the item: drop_withdrawn and the next plan say what it is
        at = T.ledger_ts(picked.get("createdAt"))
        if not at or at <= since:
            return ""   # the READY the plan took, or one no newer
        branch = picked["branch"]
        T.git(self.cfg.repo, "fetch", "-q", self.cfg.remote, branch)
        tip = picked.get("named") or remote_tip(self.cfg, branch)
        if branch == m["branch"] and tip and m["tip"].startswith(tip):
            return ""   # re-banked at the train's tip: nothing newer to gate
        return f"posted {at}, `{branch}` @ `{(tip or '?')[:10]}`"

    def drop_withdrawn(self, members):
        """The members still READY, each re-read on its own (#519). A withdrawn one is logged, marked `withdrawn`
        in the cycle record and left with no `launched` marker, so a later READY at the same tip is taken as new;
        it is neither dropped nor told anything: whoever withdrew it already knows."""
        kept, gone = [], []
        for m in members:
            why = T.withdrawn(self.cfg, m["issue"])
            if why:
                gone.append(m)
                self.log(f"#{m['issue']} {m['branch']}: withdrawn between list and launch ({why}); not gated")
            else:
                kept.append(m)
        if gone:
            self._set_status(gone, "withdrawn", "withdrawn between list and launch")
            self.state.unlaunch(gone)
        return kept
