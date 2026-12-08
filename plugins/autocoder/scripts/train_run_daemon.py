"""train_run_daemon.py -- the merge train runner's Daemon: the train launches itself.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import fcntl
import json
import os
import signal
import subprocess
import time
from datetime import datetime, timezone

import train_lib as T
import train_depbot as D  # the dependency-bot pass (the daemon's tick) and its landing close-out
from train_run_core import (
    FollowerStopped, State, _SIGNALS, _lifted_shas, _on_stop_signal, _raise_pending_stop, _write_json,
    describe_gate, lease_free, live_gate, now_iso,
)
from train_run_notices import Reporter, nudge_conflicts, tell_queue_verdicts
from train_run_ci import _aggregate_ci_watch, _lift_pending_line, query_ci
from train_run_cycle import Cycle


class Daemon:
    """`merge-train-run.py daemon`: the train launches itself. Each tick reads the queue (one fetch, one
    tracker listing, no scratch tree) and, when it holds a launchable item (`queue` state: not held, not
    in a live gate's lane, not in a train, not launched at this tip) and no train holds the lease, runs
    ONE cycle in this process; otherwise it sleeps `interval` seconds. A cycle that planned members is
    followed by the next tick at once (the items past the batch limit are still waiting); any other
    tick sleeps first, so a queue whose launchable items the planner skips (a conflict, a fault) costs
    one preflight per interval, never a hot loop.

    Why: measured on one project, a READY waited 2 to 15 minutes for a person to notice it and type
    `run`, on every cycle, with the gate idle meanwhile. The holds and the lane are the queue's own
    rules, so the daemon honours them by reading the queue; a `daemon.pause` file in the state dir
    (its text is the reason) holds every launch while it exists, and a `daemon.stop` file ends the loop
    at the next tick (a running cycle finishes first). One daemon per state dir: `daemon.lock`.

    #558: SIGTERM or SIGINT ends the daemon without ending a live gate. The follower stops; the gate runs on in its own
    process group, records its own verdict, and stays named in gate.pid and the cycle record's `gate` entry. No batch
    row is written for it, so it is never `aborted`. #559: the next daemon (or `run`) re-attaches to that gate instead of
    planning: it follows the gate to its verdict and closes the cycle out (land, return or bisect) once, gating nothing again.

    The READY-to-launch gap is a `launched` ledger row per member, written by the cycle (whoever ran
    it), so the weekly report shows the row whether the launch was a person's or the daemon's.
    """

    # #576: what every tick runs before it reads the queue (not paused, not stopped), in order; each catches its own
    # failure. A new per-tick pass is a method and one entry here.
    TICK_STEPS = ("run_tick_cmd", "run_depbot")

    def __init__(self, rc: RunConfig, log=None, interval=60, once=False, max_ticks=0, sleep=time.sleep, cycle=None):
        self.rc, self.cfg = rc, rc.cfg
        self.state = State(rc)
        self.log = log or (lambda m: print(f"{now_iso()} merge-train-daemon: {m}", flush=True))
        self.interval = max(0, int(interval))
        self.once, self.max_ticks, self.sleep = once, int(max_ticks or 0), sleep
        self.cycle = cycle or (lambda: Cycle(self.rc, log=self.log))
        self.paused_said = ""
        self.fd = None

    # files in the state dir
    @property
    def lock_path(self):
        return self.state.dir / "daemon.lock"

    @property
    def stop_path(self):
        return self.state.dir / "daemon.stop"

    @property
    def pause_path(self):
        return self.state.dir / "daemon.pause"

    @property
    def record_path(self):
        return self.state.dir / "daemon.json"

    def acquire(self):
        self.fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            holder = os.pread(self.fd, 200, 0).decode(errors="replace").strip()
            os.close(self.fd)
            self.fd = None
            return False, holder or "unknown holder"
        os.ftruncate(self.fd, 0)
        os.pwrite(self.fd, f"pid {os.getpid()} since {now_iso()}\n".encode(), 0)
        return True, ""

    def release(self):
        if self.fd is not None:
            try:
                os.ftruncate(self.fd, 0)
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None

    @staticmethod
    def holder(state: State):
        """`pid N since TS` when a daemon holds the lock, else ""."""
        path = state.dir / "daemon.lock"
        if not path.exists():
            return ""
        fd = os.open(path, os.O_RDWR)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                return os.pread(fd, 200, 0).decode(errors="replace").strip() or "unknown holder"
            fcntl.flock(fd, fcntl.LOCK_UN)
            return ""
        finally:
            os.close(fd)

    def run_tick_cmd(self):
        """The project's own queue pass (filing a bot PR's tracking issue, starting a lane, telling a stale
        tip), run from the daemon so nothing depends on a hand run: at most once per `tickCmdEverySeconds`,
        under a generous timeout, one log line per run, never fatal to the tick."""
        cmd = self.rc.tick_cmd
        if not cmd:
            return
        stamp = self.state.dir / "tick-cmd.last"
        try:
            last = float(stamp.read_text().strip() or 0)
        except (OSError, ValueError):
            last = 0.0
        if time.time() - last < self.rc.tick_cmd_every:
            return
        # The stamp keeps the full clock: rounded to a second it could read up to half a second in the
        # future, and an interval of 0 then skipped a run on a fast host (CI, 2026-11-25).
        stamp.write_text(f"{time.time():.3f}")
        t0 = time.time()
        try:
            r = subprocess.run(["bash", "-c", cmd], cwd=str(self.cfg.repo), capture_output=True, text=True, timeout=self.rc.tick_cmd_timeout)
            last_line = (r.stdout.strip().splitlines() or r.stderr.strip().splitlines() or [""])[-1]
            self.log(f"tick command exited {r.returncode} in {int(time.time() - t0)}s: {last_line[:200]}")
        except subprocess.TimeoutExpired:
            self.log(f"tick command killed after {self.rc.tick_cmd_timeout}s (tickCmdTimeoutSeconds): {cmd[:120]}")
        except OSError as e:
            self.log(f"tick command could not run: {e}")

    def run_depbot(self):
        """The plugin's own dependency-bot pass (train_depbot.Pass), when `train.depbot` is on: at most once per
        `everySeconds` (the stamp `depbot.last`), after its own fetch (the pass reads the bot branches), one log line
        with the status segment, never fatal to the tick. A pass that cannot read PRs records `unknown`, never zero."""
        try:
            st = D.settings(self.cfg)
        except SystemExit as e:
            self.log(f"the dependency-bot pass is misconfigured: {e}")
            return
        if not st.enabled:
            return
        stamp = self.state.dir / "depbot.last"
        try:
            last = float(stamp.read_text().strip() or 0)
        except (OSError, ValueError):
            last = 0.0
        if time.time() - last < st.every:
            return
        stamp.write_text(f"{time.time():.3f}")
        t0 = time.time()
        try:
            f = T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
            if f.returncode != 0:
                self.log(f"dependency-bot pass: git fetch {self.cfg.remote} failed ({f.stderr.strip()[:200]}); the pass reads what this clone has")
            ps = D.Pass(self.cfg, st, log=lambda m: self.log(f"depbot: {m}")).run()
            ps.save()
            self.log(f"dependency-bot pass in {int(time.time() - t0)}s: {D.status_segment(ps.record())}")
        except Exception as e:   # the pass is a side job of the tick: a failure is logged, the tick goes on
            self.log(f"dependency-bot pass failed ({type(e).__name__}: {str(e)[:300]}); next pass in {st.every}s")

    def _record(self, verdict, launchable, note=""):
        record = {"ts": now_iso(), "pid": os.getpid(), "verdict": verdict, "launchable": launchable, "note": note}
        _write_json(self.record_path, record)
        # Keep the tick notes for the weekly report. Journal I/O must not affect a launch.
        try:
            with (self.state.dir / "daemon-ticks.jsonl").open("a", encoding="utf-8") as journal:
                journal.write(json.dumps({**record, "interval": self.interval}) + "\n")
        except OSError as e:
            self.log(f"could not journal daemon tick: {e}")

    def watch_lifted_ci(self, _rows) -> bool:
        """Ask CI about tips whose fix has landed (#429). A red verdict is recorded so the next plan puts the
        hold back; a green one closes every tracking issue that commit cites, only when `closeOnGreenCi`
        is true. No verdict (still running, no runs, no `gh`) changes nothing and the lift stands.
        An issue already recorded is not asked again; a sibling on the same sha still is. The watch does
        not depend on a queue row still existing: a failed close has to be retried on a later tick even
        after the last ready item has landed. Returns True when the queue should be planned again."""
        if self.cfg.red_hold != "landed":
            return False
        try:
            return self._watch_lifted_ci()
        except Exception as e:  # a watch that throws must not skip the train; the lift stands
            self.log(f"CI watch failed ({type(e).__name__}: {str(e)[:200]}); the hold stays lifted")
            return False

    def _watch_lifted_ci(self) -> bool:
        reds = T.red_master_open(self.cfg)
        landed = T.landed_fix_map(self.cfg, reds)
        if not landed:
            return False
        state = T.ci_watch_read(self.cfg)
        changed = False
        co = {}
        for issue, sha in landed.items():
            co.setdefault(sha, []).append(issue)
        for issue, sha in landed.items():
            rec = state.get(sha) if isinstance(state.get(sha), dict) else {}
            per_all = rec.get("issues") if isinstance(rec.get("issues"), dict) else {}
            per = per_all.get(str(issue)) if isinstance(per_all.get(str(issue)), dict) else {}
            # Each red is judged on the jobs it named. A sibling's red record keeps the hold, and
            # must not skip a green close or leave that close unretried (#429).
            if per.get("conclusion") in T.RED_CI_CONCLUSIONS:
                continue
            if per.get("conclusion") == "success" and (not self.cfg.close_on_green_ci or per.get("closed")):
                continue
            if per.get("conclusion") == "success":
                verdict = per   # the close did not land; retry it without asking gh again
            else:
                full = json.loads(T.tracker(self.cfg, "issue_get", str(issue)).stdout)
                text = "\n".join([str(full.get("title") or ""), str(full.get("body") or "")])
                verdict = query_ci(self.cfg.repo, self.cfg.integration, sha, T.named_ci_jobs(text))
                if not verdict:
                    continue
            if verdict["conclusion"] == "success" and self.cfg.close_on_green_ci:
                run = verdict["run_id"]
                name = f" `{verdict['run_name']}`" if verdict.get("run_name") else ""
                job_bit = f", job `{verdict['job']}`" if verdict.get("job") else ""
                body = f"CI is green on `{self.cfg.integration}` at `{sha}` (run {run}{name}{job_bit})."
                if not Reporter(self.rc, self.state, self.log).say(issue, body, close=True):
                    continue  # this issue stays unjudged, so a sibling's record cannot hide the retry
                self.log(f"CI green on {sha} (run {run}); closed #{issue}")
                stored = {**verdict, "closed": True}
            elif verdict["conclusion"] == "success":
                self.log(f"CI green on {sha} (run {verdict['run_id']}); #{issue} stays open (closeOnGreenCi false)")
                stored = {**verdict, "closed": False}
            else:
                self.log(T.ci_red_phrase(sha, verdict["run_id"], verdict.get("job") or ""))
                stored = {**verdict, "closed": False}
            per_all = dict(per_all)
            per_all[str(issue)] = {k: v for k, v in stored.items() if k != "issues"}
            state[sha] = {**_aggregate_ci_watch(per_all, co[sha]), "issues": per_all}
            changed = True
        if changed:
            T.ci_watch_write(self.cfg, state)
        return changed

    def tick(self):
        """One decision. Returns `stopped`, `paused`, `train-live`, `idle`, `error`, `cycle:<exit code>` or
        `cycle:<exit code>:planned` (the cycle took members; the next tick follows at once)."""
        if self.stop_path.exists():
            self.stop_path.unlink(missing_ok=True)
            self._record("stopped", [])
            return "stopped"
        if self.pause_path.exists():
            reason = self.pause_path.read_text(errors="replace").strip() or "no reason given"
            if reason != self.paused_said:
                self.log(f"paused ({reason}); no train is launched while {self.pause_path} exists")
                self.paused_said = reason
            self._record("paused", [], reason)
            return "paused"
        self.paused_said = ""
        for step in self.TICK_STEPS:
            getattr(self, step)()
        if not lease_free(self.state):
            self._record("train-live", [])
            return "train-live"
        gate = live_gate(self.state)
        if gate:
            # #559: a gate an earlier daemon left running (a stop or restart mid-gate, #558): its members are in no
            # queue state the listing would launch, so the cycle is run for it whatever the queue holds.
            members = [int(i) for i in gate.get("members") or [] if str(i).isdigit()]
            self.log(f"a gate left by an earlier daemon is live; re-attaching ({describe_gate(gate)})")
            self._record("re-attaching", members)
            code, _ = self.cycle().run()
            self._record(f"cycle:{code}", members, "re-attached")
            return f"cycle:{code}"
        # #529: queued tracker writes are retried on every tick, not only when a cycle runs; no train holds the
        # lease here, so nothing else writes pending.json meanwhile.
        Reporter(self.rc, self.state, self.log).flush()
        c = self.cfg
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"git fetch {c.remote} failed in {c.repo}: {f.stderr.strip()}; next tick in {self.interval}s")
            self._record("error", [], f.stderr.strip()[:200])
            return "error"
        try:
            # A short listing is logged at the tick too (#452); the planner's per-item lines are the cycle's to log.
            tick_log = lambda line: self.log(f"tick: {line}") if line.startswith(("listing short", "listing shrank")) else None
            rows = T.plan_queue(c, log=tick_log)
            if self.watch_lifted_ci(rows):
                rows = T.plan_queue(c, log=tick_log)   # a red CI puts the hold back; a green close drops the red (#429)
        except RuntimeError as e:
            self.log(f"the queue could not be read ({e}); next tick in {self.interval}s")
            self._record("error", [], str(e)[:200])
            return "error"
        # #564: a told `conflict` whose nudge found the owner's pane busy is retried once per tick.
        nudge_conflicts(self.rc, self.state, rows, self.log)
        launchable = [r for r in rows if r["state"] == "queue"]
        held = [r for r in rows if r["state"] == "held"]
        if not launchable:
            # #575: a hold with nothing launchable (a lone `conflict`, a `dep-held`) is told here, as a cycle would; the
            # record is once per tip, so the cycle that later plans the queue does not tell it again.
            tell_queue_verdicts(self.rc, self.state, Reporter(self.rc, self.state, self.log), self.log, rows)
            # A lift with nothing else launchable is still told: the hold ended (#428). A cycle logs its own.
            for sha in _lifted_shas(rows):
                line = _lift_pending_line(c, sha)
                if line:
                    self.log(line)
            # #7179: the status says what holds the queue, and the log says it once per change.
            note = f"{len(held)} held: red master " + ",".join(f"#{n}" for n in (held[0].get("red") or [])) if held else ""
            if note and note != getattr(self, "held_said", ""):
                self.log(f"no launchable item: {note}; the red's fix, a lane-labelled branch or a documents-only diff still lands")
            self.held_said = note
            self._record("idle", [], note)
            return "idle"
        self.held_said = ""
        ages = []
        now = datetime.now(timezone.utc)
        for r in launchable:
            ts = r.get("readyAt") or ""
            try:
                age = int((now - datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)).total_seconds())
                ages.append(f"#{r['issue']} (READY {age // 60}m ago)")
            except ValueError:
                ages.append(f"#{r['issue']}")
        self.log(f"{len(launchable)} launchable item(s): {' '.join(ages)}; launching a cycle")
        self._record("launching", [int(r["issue"]) for r in launchable])
        cyc = self.cycle()
        code, _ = cyc.run(launchable=[int(r["issue"]) for r in launchable])
        # #450: a cycle whose first gate said nothing about its members (infra, flaky, red base, regen) requeues them
        # unlaunched; following it at once would re-gate the same set back to back, so it sleeps like any other tick.
        planned = bool(getattr(cyc, "record", None)) and getattr(cyc, "first_verdict", "green") in ("green", "red", "empty", "conflicted")
        self._record(f"cycle:{code}", [int(r["issue"]) for r in launchable], "planned" if planned else "nothing planned")
        return f"cycle:{code}" + (":planned" if planned else "")

    def loop(self):
        """Exit 0 when stopped (the stop file, --once, --max-ticks), 1 when another daemon holds the lock.
        A tick that raises (a tracker call that timed out, a git fetch that failed inside the cycle) is logged and
        recorded as `tick-failed`; the daemon sleeps the interval and ticks again. Only a stop ends it: on
        2026-11-23 one GitHub API timeout inside plan_queue took the whole daemon down mid-cycle, and nothing
        launched trains until a person noticed."""
        ok, holder = self.acquire()
        if not ok:
            self.log(f"a daemon already runs for this state dir ({holder}); one per state dir")
            return 1
        self.log(f"daemon started (pid {os.getpid()}, interval {self.interval}s, state {self.state.dir}); "
                 f"stop: touch {self.stop_path}; pause: write a reason to {self.pause_path}")
        ticks = 0
        previous = self._trap_signals()
        try:
            while True:
                try:
                    v = self.tick()
                    _raise_pending_stop()
                except (KeyboardInterrupt, SystemExit):
                    raise
                except Exception as e:   # a tracker or git call that failed this tick (a GitHub API timeout) is not the daemon's end
                    self.log(f"tick failed ({type(e).__name__}: {str(e)[:300]}); the daemon stays up, next tick in {self.interval}s")
                    self._record("tick-failed", [], type(e).__name__)
                    ticks += 1
                    if self.once or (self.max_ticks and ticks >= self.max_ticks):
                        return 0
                    self.sleep(self.interval)
                    continue
                ticks += 1
                if v == "stopped":
                    self.log("stop file seen; the daemon ends")
                    return 0
                if self.once or (self.max_ticks and ticks >= self.max_ticks):
                    return 0
                if v.endswith(":planned"):
                    continue   # more may be waiting behind the batch limit
                self.sleep(self.interval)
        except FollowerStopped as e:
            gate = live_gate(self.state)
            note = f"the gate runs on ({describe_gate(gate)})" if gate else "no gate was running"
            self.log(f"{e.name}: the daemon ends; {note}")
            try:
                self._record("signalled", [], f"{e.name}; {note}"[:200])
            except OSError:
                pass
            return 128 + e.signum
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
            self.release()

    @staticmethod
    def _trap_signals():
        """#558: SIGTERM and SIGINT raise FollowerStopped, so a stop or restart ends the daemon without ending a live
        gate (its follower stops, the gate runs on). Only the main thread can set handlers; elsewhere none is set.
        Returns the handlers replaced, for the caller to put back."""
        previous = {}
        _SIGNALS["pending"] = None
        for signum in (signal.SIGTERM, signal.SIGINT):
            try:
                previous[signum] = signal.signal(signum, _on_stop_signal)
            except ValueError:   # not the main thread
                break
        return previous
