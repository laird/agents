"""train_run_gate.py -- the merge train runner's one gate: assemble and run it, judge its log, settle its verdict.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import time
from pathlib import Path

import train_lib as T
from train_run_core import (
    ERROR_LINE_RE, FaultError, FollowerStopped, GATE_PID, GATE_STOP, LANDED_RE, NOTHING_LANDED, RED_BASE_RE,
    SCRIPTS, _SIGNALS, _proc_start, _raise_pending_stop, _read_json, describe_gate, now_iso, tip_landed,
)
from train_run_attribution import red_base_files, retest_red_base


# #517: the gate's own rejection, the last thing it writes before it stops without pushing. A waiter killed by a
# signal is judged from the gate's own log only when that log has one (or a landing, an INFRASTRUCTURE line, an
# empty, flaky or red-base line): an ❌ line written before the gate decided (`Tests fail ...`, then a base run
# the kill cut short) is not its verdict.
GATE_REFUSED_RE = re.compile(r"^❌ .*NOT (pushing|closing)\.?\s*$", re.M)
# A consumer gate wrapper's launch line, naming the log of the detached gate it waits on.
GATE_LAUNCHED_RE = re.compile(r"gate launched:.*\blog [`'\"]?([^\s`'\"]+)")
# The gate re-ran the failing files on the same tree and they passed: the red did not reproduce (nobody's).
FLAKY_RE = re.compile(r"^merge-to-integration: FLAKY -- .*$", re.M)
# The cause the train's batch row carries for each non-green verdict. landing-timings.py refuses a non-green
# row with no cause, or a cause outside its CAUSES, and timing() discards the refusal, so a verdict missing
# here, or a typo, loses the row silently (#502: `flaky` was refused and a plain red passed no cause).
# `red` is `defect`, the cause the gate writes on the same batch id.
BATCH_CAUSES = {"red": "defect", "infra": "infra", "empty": "other", "red-base": "red-integration", "flaky": "flaky",
                "abandoned": "other"}
# The verdict the train's batch row carries for each verdict judge() returns.
BATCH_VERDICTS = {"green": "green", "red": "red", "infra": "infra", "empty": "aborted", "red-base": "red", "flaky": "aborted",
                  "abandoned": "aborted"}


class GateRun:
    """Cycle's one gate (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    def gate_end_event(self, since_iso, train, gate_s, reason):
        """A gate the host killed outright (an OOM kill of its whole scope, SIGKILL) runs no EXIT trap, so
        its lifecycle ledger has a `gate-start` and no `gate-end`; a gate that ended on a catchable signal
        wrote its own `aborted`. When no `gate-end` for the gate issue follows this gate's start, the train
        writes one: `aborted`, with the seconds and the line that decided the verdict. Best effort."""
        lib = SCRIPTS / "issue-events-lib.sh"
        if not lib.is_file():
            return
        path = Path(os.environ.get("AUTOCODER_ISSUE_EVENTS") or Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state") / "autocoder" / "issue-events.jsonl")
        issue = int(self.rc.gate_issue) if str(self.rc.gate_issue).isdigit() else None
        if path.is_file():
            for ln in reversed(path.read_text(errors="replace").splitlines()):
                try:
                    ev = json.loads(ln)
                except ValueError:
                    continue
                if ev.get("event") == "gate-end" and ev.get("issue") == issue and (ev.get("ts") or "") >= since_iso:
                    return   # the gate recorded its own end
        env = {**os.environ, "AUTOCODER_WORKER": self.rc.swarm, "AUTOCODER_EVENT_BRANCH": train}
        try:
            subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && issue_event gate-end "$4" outcome=aborted duration_s="$5" reason="$6"',
                            "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(self.cfg.repo), str(self.rc.gate_issue), str(int(gate_s)), reason],
                           capture_output=True, text=True, env=env)
        except OSError:
            pass

    # ----- the gate -----
    def gate_command(self, train, sha):
        q = shlex.quote
        c = self.cfg
        if self.rc.gate:
            return self.rc.gate.format(train=q(train), sha=q(sha), issue=q(self.rc.gate_issue), integration=q(c.integration), test_cmd=q(self.rc.test_cmd))
        cmd = (f"bash {q(str(SCRIPTS / 'merge-to-integration.sh'))} --feature {q(train)} --feature-sha {q(sha)} "
               f"--issue {q(self.rc.gate_issue)} --integration {q(c.integration)}")
        return cmd + (f" --test-cmd {q(self.rc.test_cmd)}" if self.rc.test_cmd else "")

    def run_gate(self, train, sha, tag, members=()):
        self.rc.gate_log_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.rc.gate_log_dir / f"{train.replace('/', '-')}-{tag}.log"
        t0 = time.time()
        # The gate learns whose batch it is: merge-to-integration.sh then writes its landing-timings batch row
        # under the train's id with these members (stage seconds, discarded gate time, re-syncs), instead of
        # a solo batch of the gate issue beside the train's own row, which counted every gate twice. The
        # members are the SET BEING GATED, passed in: the record's `gating` status is not reset on the half a
        # bisection holds out, so reading it named siblings the gate never saw.
        env = {**self._ledger_env(), "AUTOCODER_LANDING_BATCH": train.replace("/", "-"),
               "AUTOCODER_LANDING_MEMBERS": ",".join(str(m["issue"]) for m in members)}
        self.gate_t0 = t0   # the gate's own log, read when its waiter dies by signal (#517), is this gate's only if written since
        self.gate_ident = (train, sha)   # ... and only if it names this gate's train branch or sha (#517 review)
        # #523: the gate runs in a process group of its own, named in gate.pid, so `stop-gate` can stop all of it
        # (and only it) after writing its marker. A marker left from an earlier gate never judges this one.
        self.state.dir.mkdir(parents=True, exist_ok=True)
        (self.state.dir / GATE_STOP).unlink(missing_ok=True)
        pidfile = self.state.dir / GATE_PID
        keep_pidfile = False
        with open(log_path, "w") as lf:
            # #558 review: a stop that lands between the launch and the record is held until the record names the gate
            _SIGNALS["defer"] += 1
            deferred = True
            try:
                proc = subprocess.Popen(["bash", "-c", self.gate_command(train, sha)], stdout=lf, stderr=subprocess.STDOUT,
                                        cwd=str(self.cfg.repo), env=env, start_new_session=True)
            except BaseException:
                _SIGNALS["defer"] -= 1
                raise
            try:
                # the start time beside the pid: stop_gate signals only this process, never one reusing a pid left
                # in a pidfile that a killed daemon could not remove (#523 review)
                start = _proc_start(proc.pid)
                pidfile.write_text(f"{proc.pid} {start}\n")
                # #558: the cycle record names the live gate, so a daemon stopped mid-gate leaves enough to find it
                if self.record:
                    self.record["gate"] = {"pid": proc.pid, "start": start, "pidfile": str(pidfile), "log": str(log_path),
                                           "train": train, "sha": sha, "tag": tag, "startedAt": now_iso(),
                                           "members": [str(m["issue"]) for m in members]}
                    self.state.save_cycle(self.record)
                deferred = False          # first: a signal between the two must not decrement twice in finally
                _SIGNALS["defer"] -= 1
                _raise_pending_stop()   # a stop that arrived meanwhile ends the follower here, the gate recorded
                code = proc.wait()
            except FollowerStopped as e:
                # #558: the daemon got SIGTERM or SIGINT. The gate is not ended: it runs on in its own process group,
                # records its own verdict, and gate.pid and the record's `gate` entry still name it. No batch row is
                # written for it here (the exception skips judge and the timing row), so it is never `aborted`.
                keep_pidfile = True
                if self.record.get("gate"):
                    self.record["gate"]["followerStopped"] = {"ts": now_iso(), "signal": e.name}
                    self.state.save_cycle(self.record)
                self.log(f"{e.name}: stopped following the gate and left it running ({describe_gate(self.record.get('gate') or {'pid': proc.pid, 'tag': tag, 'train': train, 'log': str(log_path)})})")
                raise
            except BaseException:
                # anything else that ends the waiter (a Ctrl-C of a hand `run`): take the gate's group with it, as
                # subprocess.run took the gate
                try:
                    os.killpg(proc.pid, 9)
                except OSError:
                    pass
                proc.wait()
                raise
            finally:
                if deferred:
                    _SIGNALS["defer"] -= 1   # a stop still pending is raised at the daemon's next check
                if not keep_pidfile:
                    pidfile.unlink(missing_ok=True)
                    if self.record.pop("gate", None) is not None:
                        self.state.save_cycle(self.record)
        self.gates += 1
        return code, log_path, int(time.time() - t0)

    def judge(self, rc_code, log_path, members):
        """'green' | 'empty' | 'infra' | 'flaky' | 'red-base' | 'red' | 'abandoned' from the exit code, the log and
        git (a gate that pushed landed the members whatever it printed afterwards; a gate whose rebase left
        nothing to land is `empty`, a terminal verdict that blames nobody and is never bisected). #523: a gate
        stopped from outside (`stop-gate`'s marker), or one that ended with no verdict line of its own, is
        `abandoned`: nobody blamed, returned, bisected or re-gated."""
        text = Path(log_path).read_text(errors="replace")
        T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
        verdict, line = self._classify(rc_code, text, members)
        if verdict != "green":
            stopped = self.take_stop_marker()
            if stopped is not None:
                return "abandoned", f"stopped from outside: {stopped}" if stopped else "stopped from outside"
        if verdict != "signal":
            return verdict, line
        # #517: the waiter died by signal (a host sweep killed it), so its relay stopped short; the gate itself may
        # have decided, or may still be running and land. Its own log is judged with the same rules, after a fresh
        # fetch (a gate child that outlived the waiter may have pushed since).
        own = self.gate_own_log(text)
        if own:
            T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
            verdict, line = self._classify(rc_code, text + "\n" + own.read_text(errors="replace"), members, own=True)
            if verdict != "signal":
                self.log(f"the gate's waiter ended by signal (exit {rc_code}) before relaying the verdict; the gate's own log {own} has it: {verdict}")
                return verdict, line
        return "abandoned", f"the gate ended by signal (exit {rc_code}) with no verdict"

    def take_stop_marker(self):
        """The reason `stop-gate` wrote for this gate ('' when it gave none), consumed; None when nobody stopped it.
        A marker older than this gate's start is an earlier gate's and is removed unread."""
        p = self.state.dir / GATE_STOP
        try:
            mtime = p.stat().st_mtime
        except OSError:
            return None
        since = getattr(self, "gate_t0", None)
        try:
            reason = (_read_json(p, {}) or {}).get("reason", "") if since is not None and mtime >= since - 1 else None
        finally:
            p.unlink(missing_ok=True)
        return reason

    def gate_own_log(self, text):
        """The detached gate's own log (#517): the path a consumer gate wrapper names in its `gate launched: ... log
        <path>` line, else merge-launch.sh's `autocoder-merge-<repo-id>-<issue>.log` (or a project launcher's
        `autocoder-merge-<issue>.log`) for the gate issue in the gate dirs, written since this gate started."""
        named = GATE_LAUNCHED_RE.findall(text)
        if named and Path(named[-1]).is_file():
            return Path(named[-1])
        since = getattr(self, "gate_t0", None)
        if since is None:
            return None   # no gate of this cycle's started: a log found by name could be any earlier gate's
        names = [f"autocoder-merge-{self.repo_id}-{self.rc.gate_issue}.log"] if self.repo_id else []
        names.append(f"autocoder-merge-{self.rc.gate_issue}.log")
        found = []
        for d in T.default_gate_dirs():
            for n in names:
                p = d / n
                try:
                    if p.is_file() and p.stat().st_mtime >= since - 1 and self._names_this_gate(p):
                        found.append(p)
                except OSError:
                    continue
        return max(found, key=lambda p: p.stat().st_mtime) if found else None

    def _names_this_gate(self, path):
        """A log found by name is shared by every gate of the gate issue on the repo: it is this gate's only when it
        names this gate's train branch or the sha it gated (merge-to-integration.sh prints both). A prior gate that
        outlived its own killed waiter keeps writing the same file, and its refusal must never return these members."""
        train, sha = getattr(self, "gate_ident", ("", ""))
        if not train and not sha:
            return False
        text = path.read_text(errors="replace")
        return bool(train and train in text) or bool(sha and len(sha) >= 7 and sha[:10] in text)

    def _classify(self, rc_code, text, members, own=False):
        """judge()'s rules over one text. `signal`: ended by a signal with no verdict line of its own (with `own`,
        the text includes the gate's own log, whose red counts only once the gate wrote its refusal)."""
        if rc_code == 0 and LANDED_RE.search(text):
            return "green", ""
        if members and all(tip_landed(self.cfg, m["tip"]) for m in members):
            return "green", ""
        empty = re.compile(self.rc.empty_pattern, re.M).search(text)
        if empty:
            return "empty", empty.group(0)[:300]
        infra = re.compile(self.rc.infra_pattern, re.M).search(text)
        if infra:
            return "infra", infra.group(0)[:300]
        flaky = FLAKY_RE.search(text)
        if flaky:
            return "flaky", flaky.group(0)[:300]
        red_base = RED_BASE_RE.search(text)
        if red_base:
            return "red-base", red_base.group(0)[:300]
        red_files = retest_red_base(text)
        if red_files:
            return "red-base", f"red base: {' '.join(red_files)} (the gate's retest: fails on origin/{self.cfg.integration} too)"[:300]
        first = next((ln for ln in text.splitlines() if ERROR_LINE_RE.match(ln)), "")
        if (rc_code < 0 or rc_code > 128) and (not first or (own and not GATE_REFUSED_RE.search(text))):
            # Ended by a signal (a memory-cap kill, a host shutdown) with no verdict line of its own: the
            # host, not the tree, stopped it; nobody is blamed, bisected or held out.
            return "signal", ""
        if not first:
            # #523: no verdict line of its own (no `::error::`, no `❌`, no landing) is no verdict: a runner stopped
            # from outside, or one that died before deciding. Judging it red blamed the newest members, returned
            # them and re-trained the rest on a set nobody chose.
            return "abandoned", f"the gate exited {rc_code} with no verdict line"
        return "red", first[:300]

    def gate_set(self, members, first=False, replan=False, tips=False):
        """Assemble and gate one set. Lands it on green. Returns 'green', 'red', 'infra', 'flaky', 'red-base', 'regen',
        'empty' (nothing to land: the members are marked landed nothing and dropped at their tips), 'conflicted'
        (every member conflicted at assembly and was returned; nothing gated, #522), 'withdrawn' (every
        member of a first or re-planned set was held or withdrawn before its gate, #519, #524, or every member of a
        set gated with `tips` moved, #636) or 'abandoned' (#523: stopped from
        outside or no verdict of its own; the cycle ends with every member in the queue)."""
        regates = {"infra": self.rc.infra_regates, "flaky": self.rc.flaky_regates}
        while True:
            if first or replan:
                # #519, #524: the first set is the plan's, listed minutes ago, and a re-planned set (the rest after a
                # return, a suspect gated alone) reuses the plan's members; before each assembly, including an infra
                # or flaky re-gate, the overrides and each member's labels are read again. Of a bisection's
                # halves only the branch tips are re-read (`tips`, below); the members a moved one left behind get both.
                members = self.refresh_members(members, superseded=replan)   # #628: a newer READY wins
            if tips:
                # #636: a suspect of the red (a bisection's set, a suspect alone) whose owner pushed since the plan is
                # not gated at its stale tip. bisect() infers nothing from a half that lost a member this way.
                members = self.drop_moved(members)
            if not members:
                return "withdrawn"
            t_asm = time.time()
            try:
                train, sha, assembled, _ = self.assemble(members)
            except FaultError as e:
                self.log(f"planner/scratch fault, nobody is blamed: {e}")
                self.say.report(f"train not gated: {e}")
                return "regen"
            if not assembled:
                return "conflicted"   # everything conflicted and was returned; nothing gated (#522: not a green batch)
            members = assembled
            self._set_status(members, "gating")
            for m in members:
                self.state.launched(m["issue"], m["tip"][:10])
            batch_id = train.replace("/", "-")
            assembly_s = int(time.time() - t_asm)
            for m in members:
                self.timing("change", "--issue", m["issue"], "--event", "batched", "--batch", batch_id)
            gate_since = now_iso()
            code, log_path, gate_s = self.run_gate(train, sha, f"g{self.gates + 1}", members)
            verdict, line = self.judge(code, log_path, members)
            verdict = self.settle(train, members, verdict, line, log_path, gate_s, gate_since, assembly_s, regates)
            if verdict != "regate":
                return verdict

    def settle(self, train, members, verdict, line, log_path, gate_s, gate_since, assembly_s, regates):
        """Act on one gate's verdict (gate_set's, or a re-attached gate's, #559): the log line, the batch row, the
        landing, the report, the train branch. Returns the verdict, or `regate` while `regates` (`infra`, `flaky`:
        the re-gates left, decremented here) allows the same set again."""
        # The gate's own log is kept per gate beside the capture: a consumer wrapper's detached gate writes ONE log
        # per gate issue that its next gate overwrites, so the red's evidence is gone once the remainder re-gates.
        # The verdict line names the log that holds the whole run, and a red keeps that one.
        log_path = self.keep_own_log(log_path)
        self.log(f"{train} ({' '.join('#' + m['issue'] for m in members)}): gate {verdict}" + (f" ({line})" if line else "") + f"; log {log_path}")
        batch_id = train.replace("/", "-")
        member_ids = ",".join(m["issue"] for m in members)
        # The train's batch row: assembly and gate seconds and the verdict it judged. The gate wrote the same
        # id with the seconds it measured and its stages; the report merges the two. A green batch gets a second
        # row with the publish seconds once the close-out is done.
        self.timing("batch", "--batch", batch_id, "--members", member_ids, "--assembly-s", assembly_s, "--gate-s", gate_s,
                    "--verdict", BATCH_VERDICTS[verdict],
                    *(["--cause", BATCH_CAUSES[verdict]] if verdict in BATCH_CAUSES else []), *self.fill_row)
        self.fill_row = []   # #555: the wait was before the first set; a re-gate or a bisection's set waited for nothing
        if verdict in ("infra", "abandoned"):
            self.gate_end_event(gate_since, train, gate_s, line)
        if verdict == "green":
            landed = T.git(self.cfg.repo, "rev-parse", self.cfg.ref).stdout.strip()
            t_pub = time.time()
            self.publish(train, members, landed, log_path)
            self.timing("batch", "--batch", batch_id, "--members", member_ids, "--publish-s", int(time.time() - t_pub), "--verdict", "green")
            return "green"
        T.git(self.cfg.repo, "push", "-q", self.cfg.remote, "--delete", train)
        if verdict == "empty":
            self.land_nothing(train, members, line, log_path)
            return "empty"
        kept = self.keep_log(log_path, train)
        # A pass that did not land ends with the fast lane drained: a documents-only commit never re-gates
        # anyone, so it lands between two gate passes instead of waiting for the whole cycle (a bisecting
        # cycle runs for hours; the lane starved behind it, laird/agents#379).
        self.drain_lane()
        if verdict == "abandoned":
            # #523: stopped from outside, or no verdict of its own: it says nothing about the members. Nobody
            # is blamed, returned, bisected or re-gated, and the cycle ends here (budget() refuses the rest).
            self.abandoned = line
            self.log(f"gate abandoned ({line}): the cycle ends; nobody blamed, returned, bisected or re-gated; every member stays in the queue at its tip")
            self.say.report(f"{train}: gate abandoned (`{line[:200]}`, log `{kept}`): it was stopped from outside or ended with no verdict line of its own, so it says nothing about its members. Nobody is blamed, returned, bisected or re-gated; every member stays in the queue at its tip.")
            return "abandoned"
        # Only a red that can be attributed is the red a bisection cites: an infrastructure refusal or a
        # flake says nothing about the members and must not overwrite the line a later return names
        # (a member was once returned "by elimination" citing an INFRASTRUCTURE line, laird/agents#382).
        if verdict not in ("infra", "flaky"):
            self.record["lastRed"] = {"train": train, "line": line, "log": str(kept)}
        if verdict == "infra":
            if regates["infra"] > 0:
                regates["infra"] -= 1
                self.log(f"infrastructure red: re-gating the same {len(members)} member(s) once; nobody is dropped, held out or bisected")
                self.say.report(f"{train}: infrastructure red (`{line[:200]}`); re-gating the same members once.")
                return "regate"
            return "infra"
        if verdict == "flaky":
            # The gate re-ran the failing files on the same tree and they passed: the failure did not
            # reproduce, so it is nobody's. The same set is re-gated once (never bisected, nobody returned);
            # a second flaky verdict ends the cycle with everyone in the queue, and the report names the
            # flaky files so the flake is filed rather than landed over (laird/agents#378).
            if regates["flaky"] > 0:
                regates["flaky"] -= 1
                self.log(f"flaky red: the failing files passed on a second run of the same tree; re-gating the same {len(members)} member(s) once; nobody is dropped, held out or bisected")
                self.say.report(f"{train}: flaky red (`{line[:200]}`): the failing files passed on a second run of the same tree; re-gating the same members once. File the flake; it is never landed over.")
                return "regate"
            self.say.report(f"{train}: flaky red twice (`{line[:200]}`): the cycle ends with every member in the queue, unfaulted; file the flake.")
            return "flaky"
        if verdict == "red-base":
            base_red = red_base_files(log_path.read_text(errors="replace"))
            self.red_base_hook(train, line, kept, base_red)
            self.reoffer_on_red_base(base_red)
            self.log(f"red {self.cfg.integration}, not a member's: the gate re-ran the failing file(s) on {self.cfg.ref} alone and they fail there too; nobody is dropped, held out, bisected or re-gated")
            self.say.report(f"{train}: red `{self.cfg.integration}`, not a member's (`{line[:200]}`). The gate re-ran the file(s) that failed on the integrated tree on `{self.cfg.ref}` alone and they fail there too, so no member owns this red: nobody dropped, held out or re-gated (it would fail the same way on the same base); every member stays in the queue as it is. Open or cite the issue for red `{self.cfg.integration}` and fix it forward; the next train takes them.")
            return "red-base"
        return "red"

    def land_nothing(self, train, members, line, log_path):
        """The gate's rebase dropped every commit as already upstream: the set's net change against the
        integration branch is nothing (regenerated files put back by the regeneration, or work already
        there). Terminal: every member is marked `landed nothing`, told once, dropped at its tip (the queue
        reads `train-dropped` and never plans that tip again); nothing is closed, nobody is bisected."""
        kept = self.keep_log(log_path, train)
        c = self.cfg
        for m in members:   # dropped FIRST: a death between the two must not offer the tip again
            self.state.drop(m["issue"], m["tip"][:10], NOTHING_LANDED)
        self._set_status(members, "nothing", NOTHING_LANDED)
        for m in members:
            self.timing("change", "--issue", m["issue"], "--event", "returned", "--cause", "other")
            self.say.say(m["issue"], f"{NOTHING_LANDED}: `{m['branch']}` @ `{m['tip'][:10]}` was in **{train}**, whose landing "
                         f"left nothing to land (`{line[:160]}`). The train's net change against `{c.ref}` is empty: a change to a "
                         f"regenerated file is put back by the regeneration, and work already on `{c.integration}` adds nothing. "
                         f"Not closed, not bisected; no train takes this tip again. If the branch should change a source, "
                         f"change it and post a new READY; otherwise close this issue by hand. Gate log: `{kept}` on the gate host.")
        self.say.report(f"{train}: nothing to land ({' '.join('#' + m['issue'] for m in members)}; `{line[:160]}`): "
                        f"every member marked landed nothing and dropped at its tip; no bisection.")
        self.log(f"{train}: nothing to land; {len(members)} member(s) marked landed nothing, no bisection")
        self.drain_lane()

    def keep_own_log(self, log_path):
        """The log that holds this gate's whole run: the gate's own log copied beside the capture as
        `<capture>.own.log` when a wrapper's detached gate wrote one (named by its `gate launched` line, or
        merge-launch.sh's name), else the capture itself. Retention prunes by count after every copy."""
        log_path = Path(log_path)
        try:
            own = self.gate_own_log(log_path.read_text(errors="replace"))
            if own and own.resolve() != log_path.resolve():
                dest = log_path.with_name(log_path.stem + ".own.log")
                shutil.copyfile(own, dest)
                log_path = dest
        except OSError:
            pass   # a log that cannot be copied stays where it is; the verdict never depends on keeping it
        self.prune_logs()
        return log_path

    def prune_logs(self):
        """Keep the newest `logKeep` train logs in each log directory; the red log a return cites is never pruned."""
        keep = {Path((self.record.get("lastRed") or {}).get("log") or "/")} if getattr(self, "record", None) else set()
        for d in {self.rc.gate_log_dir, self.rc.cfg.state_dir / "logs"}:
            try:
                files = sorted((p for p in d.glob("train-*.log") if p.is_file()), key=lambda p: p.stat().st_mtime, reverse=True)
            except OSError:
                continue
            for p in files[self.rc.log_keep:]:
                if p not in keep:
                    p.unlink(missing_ok=True)

    def keep_log(self, log_path, train):
        dest = self.rc.cfg.state_dir / "logs" / f"{train.replace('/', '-')}.red.log"
        dest.parent.mkdir(parents=True, exist_ok=True)
        if Path(log_path) != dest:
            shutil.copy(log_path, dest)
        return dest
