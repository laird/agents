"""train_run_landing.py -- the merge train runner's landing: publish a green set, close out, late landings, the project's close-out hooks.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path

import train_lib as T
import train_depbot as D  # the dependency-bot pass (the daemon's tick) and its landing close-out
from train_run_core import RED_BASE_RE, remote_tip


# How long a member a cycle left undecided is watched for a late landing (#517): a detached gate that outlived
# its killed waiter lands within its own run; a day bounds the watch, never the gate.
LATE_LANDING_WATCH_S = 24 * 3600


class Landing:
    """Cycle's landing (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    def close_late_landings(self):
        """#517: before planning, each member an earlier cycle left undecided whose tip is now on the integration
        branch (the gate landed it after its waiter was killed) is closed out with the commit that landed it,
        instead of being planned again. Returns the issues found landed. Rows older than LATE_LANDING_WATCH_S are
        forgotten; the rest are kept until a cycle decides them."""
        rows = self.state.undecided()
        if not rows:
            return set()
        keep, done = [], set()
        rows = [r for r in rows if isinstance(r, dict) and r.get("tip") and r.get("issue") and r.get("branch")]
        tips = [r["tip"] for r in rows]
        saved, self.record = self.record, {"members": []}
        try:
            for i, r in enumerate(rows):
                try:
                    if time.time() - float(r.get("ts") or 0) > LATE_LANDING_WATCH_S:
                        continue
                except (TypeError, ValueError):
                    continue
                proof = T.landing_proof(self.cfg, r["tip"]) or T.carried_proof(self.cfg, r["tip"], others=tips)
                if not proof:
                    keep.append(r)
                    continue
                done.add(str(r["issue"]))
                try:
                    closed = json.loads(T.tracker(self.cfg, "issue_get", str(r["issue"])).stdout or "{}").get("state") == "CLOSED"
                except (RuntimeError, ValueError):
                    closed = False
                if closed:
                    self.log(f"#{r['issue']} ({r['branch']} @ {r['tip'][:10]}), left undecided by {r.get('train')}, is on {self.cfg.ref} and already closed")
                    continue
                landed, exact = self.landing_commit(r["tip"])
                m = {"issue": r["issue"], "branch": r["branch"], "tip": r["tip"], "status": "gating"}
                self.record["members"].append(m)
                self.log(f"#{r['issue']} ({r['branch']} @ {r['tip'][:10]}) landed after {r.get('train')} was filed {r.get('verdict')}: "
                         f"on {self.cfg.ref} as {landed[:10]} ({proof}); closed out, not planned again")
                try:
                    self._close_out(m, landed, r.get("train") or "?", proof=f"{proof}, found after that cycle ended {r.get('verdict')}", landed_is_this=exact)
                except Exception as e:   # an unexpected failure keeps this row and the rest for the next tick
                    self.log(f"late close-out of #{r['issue']} failed ({type(e).__name__}: {str(e)[:160]}); kept for the next tick")
                    done.discard(str(r["issue"]))
                    keep.extend(rows[i:])
                    break
        finally:
            self.record = saved
            self.state.clear_cycle()   # _close_out's status writes went to a scratch record, not a live cycle
            self.state.save_undecided(keep)
        return done

    def landing_commit(self, tip):
        """(sha, exact): the integration branch's commit that landed <tip>: tip itself when it is in the first-parent
        history (a fast-forward), the first-parent commit that merged it in, or the oldest of the branch's last 50
        first-parent commits still carrying it (a rebase or squash landing); else the branch's head, inexact."""
        c = self.cfg
        head = T.git(c.repo, "rev-parse", c.ref).stdout.strip()
        if T.git(c.repo, "merge-base", "--is-ancestor", tip, c.ref).returncode == 0:
            if tip in T.git(c.repo, "rev-list", "--first-parent", c.ref).stdout.split():
                return tip, True
            path = T.git(c.repo, "rev-list", "--reverse", "--first-parent", "--ancestry-path", f"{tip}..{c.ref}").stdout.split()
            return (path[0], True) if path else (head, False)
        chain = T.git(c.repo, "rev-list", "--first-parent", "-n", "50", c.ref).stdout.split()
        found = ""
        for sha in chain:
            if not T.landing_proof(c, tip, sha):
                break
            found = sha
        if found and found != chain[-1]:
            return found, True
        return head, False
        # infra / flaky / regen / abandoned: the cycle ends with everything undecided left in the queue

    # ----- publish and close-out -----
    def publish(self, train, members, landed, log_path):
        """Each member is proven against the LANDED commit (not the moving integration branch), closed out
        with the proof that applied, and only then the project's `landed` hook runs, once per landing."""
        c = self.cfg
        T.git(c.repo, "fetch", c.remote, "-q")
        red_base = RED_BASE_RE.search(Path(log_path).read_text(errors="replace")) if log_path else None
        if red_base:
            self.log(f"{train} landed on a red {c.integration}: {red_base.group(0)[:200]}")
            self.say.report(f"{train}: landed on a RED `{c.integration}` (`{red_base.group(0)[:200]}`): the file(s) that failed on the integrated tree fail on `{c.ref}` alone too, so that red is the integration branch's, not this train's; it was red before this landing and is red after it. Open or cite its issue and fix it forward.")
        # Each member's siblings are the other members' tips: a duplicate-add proof needs one of them to have added
        # the run the re-merge adds again (#545).
        proofs, elsewhere = {}, {}
        for m in members:
            others = [o["tip"] for o in members if o is not m]
            # A later member may have rewritten this one's lines (#681): then it is proven through that member.
            proofs[m["issue"]] = T.landing_proof(c, m["tip"], landed, others) or T.carried_proof(c, m["tip"], landed, others)
            if not proofs[m["issue"]] and T.git(c.repo, "merge-base", "--is-ancestor", m["tip"], c.ref).returncode == 0:
                # Not this landing's, but already in the branch by another one: close it out, never queue it again.
                proofs[m["issue"]], elsewhere[m["issue"]] = "ancestor", self.landing_commit(m["tip"])
        unlanded = [m for m in members if not proofs[m["issue"]]]
        for m in members:
            if m in unlanded:
                continue
            sha, exact = elsewhere.get(m["issue"], (landed, True))
            self._close_out(m, sha, train, proofs[m["issue"]], landed_is_this=exact)
        here = [m for m in members if m not in unlanded and m["issue"] not in elsewhere]
        for issue, (sha, _) in elsewhere.items():
            self.log(f"{train}: #{issue} is not in {landed[:10]} but was already on {c.ref} ({sha[:10]}): closed out")
        if unlanded:
            named = []
            for m in unlanded:
                gap = T.landing_gap(c, m["tip"], landed)
                named.append(f"#{m['issue']}" + (f" ({gap})" if gap else ""))
            missing = ", ".join(named)
            self.log(f"{train}: the gate says landed but {missing} is unproven in {landed[:10]}: not closed, left in the queue")
            self._set_status(unlanded, "requeued", "unproven in the landed commit after the gate; nothing closed")
            self.say.report(f"{train}: landed `{landed[:10]}` but {missing} is unproven in it (no proof that it carries that work); nothing closed for them.")
        else:
            self.say.report(f"{train}: landed `{landed[:10]}`: {' '.join('#' + m['issue'] for m in here) or 'nothing of its members (each was already there)'}")
        T.git(c.repo, "push", "-q", c.remote, "--delete", train)
        self.landed_hook(train, here, unlanded, landed)

    def reoffer_on_red_base(self, base_red):
        """#516: a member dropped for failing files this gate proved red on the base alone was returned for the
        integration branch's red, not its own: re-offer it at the tip it has, with a note, without a re-bank."""
        red = set(base_red)
        why = f"re-offered: a later gate proved the failing file(s) red on `{self.cfg.integration}` alone"
        for issue, tip in T.reoffer_drops(self.cfg, lambda files, at: set(files) <= red, why):
            self.log(f"re-offered #{issue} @ {tip}: its drop's failing files are red on {self.cfg.ref} alone")
            self.say.say(issue, f"re-offered at `{tip}`: the failure it was returned for is red on `{self.cfg.integration}` alone "
                                f"(a later gate's retest), so it was not this branch's. The next train offers it as it is; no re-bank needed.")

    def red_base_hook(self, train, line, log_path, files):
        """The project's red-base close-out (#7130): file or reuse its red-integration issue, name the files. Run in
        the repo with the train, the base, the files and the kept log in its environment. It cannot change the
        verdict: a failure is logged and reported, the members stay in the queue unfaulted."""
        hook = self.rc.hooks.get("redBase")
        if not hook:
            return
        env = {**os.environ, "AUTOCODER_TRAIN_BRANCH": train, "AUTOCODER_TRAIN_BASE": self.record.get("base", ""),
               "AUTOCODER_TRAIN_INTEGRATION": self.cfg.integration, "AUTOCODER_RED_BASE_FILES": "\n".join(files),
               "AUTOCODER_RED_BASE_LINE": line, "AUTOCODER_RED_BASE_LOG": str(log_path or ""), **self.cycle_env()}
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo), env=env)
        if r.returncode != 0:
            tail = ((r.stdout + r.stderr).strip().splitlines() or ["(no output)"])[-1][:200]
            self.log(f"redBase hook exited {r.returncode} for {train} (the members stay in the queue unfaulted): {tail}")
            self.say.report(f"{train}: the `redBase` hook exited {r.returncode} (`{tail}`); file or cite the issue for red `{self.cfg.integration}` by hand.")

    def cycle_env(self):
        """The cycle's id for every hook (`AUTOCODER_TRAIN_CYCLE`): the cycle record's `id`, so a consumer's close-out can
        pair an attribution, a landing or a return with the cycle that made it. Empty outside a cycle (a late landing)."""
        return {"AUTOCODER_TRAIN_CYCLE": str((self.record or {}).get("id") or "")}

    def red_env(self):
        """The red the hook judges, from the cycle record's `lastRed` (set before attribution runs): the train branch
        (`AUTOCODER_TRAIN_BRANCH`), the kept gate log (`AUTOCODER_TRAIN_LOG`) and the verdict line the gate judged
        (`AUTOCODER_TRAIN_VERDICT_LINE`), so a hook never re-derives them from the text it was handed. Empty with no red."""
        red = (self.record or {}).get("lastRed") or {}
        return {"AUTOCODER_TRAIN_BRANCH": str(red.get("train") or ""), "AUTOCODER_TRAIN_LOG": str(red.get("log") or ""),
                "AUTOCODER_TRAIN_VERDICT_LINE": str(red.get("line") or "")}

    def returned_hook(self, m, why, cause, log_path, files=()):
        """The project's close-out after a member is returned to its owner, whatever the cause (a red it caused, a
        conflict at assembly, a failed regeneration). Run once per returned member, in the repo, with the cycle, the
        member, the cause, the reason, the kept gate log and the failing test files in its environment. It cannot undo the return: a failure
        is logged and reported, the member stays returned."""
        hook = self.rc.hooks.get("returned")
        if not hook:
            return
        env = {**os.environ, "AUTOCODER_TRAIN_BASE": self.record.get("base", ""), "AUTOCODER_TRAIN_INTEGRATION": self.cfg.integration,
               "AUTOCODER_TRAIN_RETURNED": f"{m['issue']}\t{m['tip']}\t{m['branch']}", "AUTOCODER_TRAIN_RETURN_CAUSE": cause,
               "AUTOCODER_TRAIN_RETURN_WHY": why, "AUTOCODER_TRAIN_RETURN_LOG": str(log_path or ""),
               "AUTOCODER_TRAIN_RETURN_FILES": "\n".join(files), **self.cycle_env()}
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo), env=env)
        if r.returncode != 0:
            tail = ((r.stdout + r.stderr).strip().splitlines() or ["(no output)"])[-1][:200]
            self.log(f"returned hook exited {r.returncode} for #{m['issue']} (the return stands): {tail}")
            self.say.report(f"#{m['issue']}: the `returned` hook exited {r.returncode} (`{tail}`); the return stands, run the hook by hand.")

    def landed_hook(self, train, members, unlanded, landed):
        """The project's close-out after a landing (an upstream sync, a drift check, a deploy note), run in
        the repo with the landing in its environment: the integration branch moved, whether or not every
        member was proven in it. It cannot unland anything: a failure is logged and reported, the members
        stay closed."""
        hook = self.rc.hooks.get("landed")
        if not hook:
            return
        rows = lambda ms: "\n".join(f"{m['issue']}\t{m['tip']}\t{m['branch']}" for m in ms)
        env = {**os.environ, "AUTOCODER_TRAIN_LANDED": landed, "AUTOCODER_TRAIN_BASE": self.record.get("base", ""),
               "AUTOCODER_TRAIN_BRANCH": train, "AUTOCODER_TRAIN_INTEGRATION": self.cfg.integration,
               "AUTOCODER_TRAIN_MEMBERS": rows(members), "AUTOCODER_TRAIN_UNLANDED": rows(unlanded), **self.cycle_env()}
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo), env=env)
        if r.returncode != 0:
            tail = ((r.stdout + r.stderr).strip().splitlines() or ["(no output)"])[-1][:200]
            self.log(f"landed hook exited {r.returncode} after {train} landed as {landed[:10]} (the landing stands): {tail}")
            self.say.report(f"{train}: the `landed` hook exited {r.returncode} after `{landed[:10]}` landed (`{tail}`); the landing stands, run the hook by hand.")

    def _close_out(self, m, landed, train, proof="ancestor", landed_is_this=True):
        c = self.cfg
        cur = remote_tip(c, m["branch"])
        # The recorded tip is the one the caller proved (with its siblings, #545): only a branch that moved since is kept.
        kept = bool(cur) and cur != m["tip"] and not T.landing_proof(c, cur, landed)
        self._set_status([m], "landed", landed[:10])
        self.landed_total.append(m["issue"])
        self.timing("change", "--issue", m["issue"], "--event", "landed", "--batch", train.replace("/", "-"), *(["--sha", landed] if landed_is_this else []))
        # A member labelled with a `keepOpenOnLandLabels` entry has a second half after the landing (#532): the
        # landing comment is posted, the issue is parked under `awaiting-integration` (out of the queue; the
        # sentinels leave it alone) and a person closes it when that half is done.
        hold = T.kept_open_by(c, m["issue"])
        note = (f" Kept open: {', '.join(f'`{lb}`' for lb in hold)}; close it when that half is done." if hold
                else " Kept open: its labels could not be read to check `keepOpenOnLandLabels`; close it by hand if no second half is pending." if hold is None else "")
        hold = hold is None or bool(hold)
        # A newest READY carrying the partial-slice marker (#600) lands one slice of a larger issue: the issue stays
        # open, out of the queue and unclaimed, for the next slice; the final slice's READY omits the marker and closes it.
        partial = False if hold else T.partial_slice(c, m["issue"])
        if partial is None:
            self.log(f"could not read #{m['issue']} for a partial-slice marker; closed on landing as before (reopen it by hand if its newest READY carried one)")
        elif partial:
            note = " Kept open: its newest READY marks this landing a partial slice (`::autocoder::close-on-land=false::`); the READY of the final slice omits the marker, and that landing closes it."
        self.say.say(m["issue"], f"landed on `{c.integration}` as `{landed[:10]}` in **{train}** (the tested tree is the published tree; landing proof: {proof}). Branch `{m['branch']}` @ `{m['tip'][:10]}` merged"
                     + (f"; origin/{m['branch']} kept at `{cur[:10]}` (moved after the plan, not in the train: re-bank it if it adds work)." if kept else " and deleted.")
                     + note, close=not (hold or partial))
        if hold:
            self._park_kept_open(m["issue"])
        elif partial:
            self._unlabel_partial(m["issue"])
        try:
            T.reopen_if_newer_ready(c, m["issue"], m["branch"], landed, who=self.rc.swarm, kept_open=hold or bool(partial),
                                    parked=hold)   # the train's prefix, so the queue never reads it as a READY
        except RuntimeError as e:
            self.log(f"could not check #{m['issue']} for a newer READY ({e}); reopen it by hand if its newest READY names another branch")
        # A dependency-bot tracking issue (train_depbot): its PR is closed naming the landed sha BEFORE the branch goes, so
        # the PR reads closed-by-the-train, never closed-because-the-branch-vanished. A branch kept (moved after the plan)
        # keeps its PR open too: the next pass sees an open PR on a closed tracking issue and says so for a person.
        if not kept:
            D.close_landed_pr(c, self.depbot, m["issue"], landed, m["branch"], train=train, log=self.log)
        if cur and not kept:
            T.git(c.repo, "push", "-q", c.remote, "--delete", m["branch"], f"--force-with-lease=refs/heads/{m['branch']}:{cur}")

    def _unlabel_partial(self, issue):
        """A partial slice landed (#600): the issue stays open but leaves the queue and the claim, so the next slice is
        claimed and READY'd afresh. Ready, `anyLabels` (host or team), claim and merge labels come off; no park label goes
        on. A refused label write is logged, never fatal."""
        for lb in dict.fromkeys([*self.cfg.ready_labels, *self.cfg.any_labels, "working", "merging"]):
            if T.tracker(self.cfg, "issue_update", str(issue), "--remove-label", lb, check=False).returncode != 0:
                self.log(f"could not take `{lb}` off partial-slice #{issue}; remove it by hand")

    def _park_kept_open(self, issue):
        """Landed but kept open (#532): out of the queue (no ready labels, no claim label) and parked under
        `awaiting-integration`, so no worker claims landed work. A refused label write is logged, never fatal."""
        for args in [("--add-label", "awaiting-integration")] + [("--remove-label", lb) for lb in [*self.cfg.ready_labels, "working", "merging"]]:
            r = T.tracker(self.cfg, "issue_update", str(issue), *args, check=False)
            if r.returncode != 0 and args[0] == "--add-label":
                self.log(f"could not park kept-open #{issue} under awaiting-integration; label it by hand so no worker claims it")
