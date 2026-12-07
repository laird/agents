"""train_run_regen.py -- the merge train runner's the project's regeneration on the assembled tree, lockfile checks, and attribution of a failed regeneration (a registry of searches).

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import fnmatch
import os
import re
import signal
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import train_lib as T
import train_depbot as D  # the dependency-bot pass (the daemon's tick) and its landing close-out
from train_run_core import FaultError, IDENT, _one_line, changed_files


# #547: a regeneration's output that says a lockfile does not match its manifest (npm's "not in sync" / "Missing: ... from lock
# file", pnpm's ERR_PNPM_OUTDATED_LOCKFILE, cargo's "Cargo.lock needs to be updated", and "lockfile is out of date"-style
# wording). Error words only, never command-line flags (`--frozen-lockfile` echoed in a command line is not a sync error).
LOCKFILE_SYNC_RE = re.compile(r"(are not in sync|Missing: \S+ from lock ?file|lock ?file\b.*\b(is out of date|is outdated|is not up to date|needs to be updated|"
                              r"is not in sync)|ERR_PNPM_OUTDATED_LOCKFILE|Cargo\.lock needs to be updated)", re.I)
LOCKFILE_CHECK_TIMEOUT = 300   # seconds; a check that runs longer is not the cheap check it is meant to be: the member is admitted


# #576: how a regeneration failure that names nobody is attributed (`train.attributeSearch`): each name maps to the
# Regeneration method that runs it, called as (hook, scratch, base, members) -> the members that fail alone. The
# first is the default. A new search is a method plus one entry here.
ATTRIBUTE_SEARCHES = {"halving": "_attribute_halving", "serial": "_attribute_serial"}


class _ToolchainBroken(Exception):
    """#557: prepareScratch failed during an attribution pass; the attribution stops and names nobody."""


class Regeneration:
    """Cycle's the project's regeneration on the assembled tree, lockfile checks, and attribution of a failed regeneration (a registry of searches) (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    def lockfile_paths(self, base, m, names):
        """The paths among <m>'s changes whose basename is one of <names> (a lockfile)."""
        if T.git(self.cfg.repo, "cat-file", "-e", m["tip"] + "^{commit}").returncode != 0:
            T.git(self.cfg.repo, "fetch", "-q", self.cfg.remote, m["branch"])
        return sorted(p for p in changed_files(self.cfg, base, m["tip"]) if Path(p).name in names)

    def check_lockfiles(self, scratch, base, members):
        """#547: before assembly, each member whose diff changes a lockfile with a `lockfileChecks` entry is merged onto
        the base ALONE and that check is run in the lockfile's directory (npm: `npm ci --ignore-scripts --dry-run`,
        seconds, writes nothing). A failure returns the member with the check's own words (the missing packages) before
        the others are merged, so it never costs them an assembled regeneration and a solo attribution pass each. A
        member that does not merge alone, a check that is not installed (exit 127) or runs past LOCKFILE_CHECK_TIMEOUT
        is admitted as before. Returns the members admitted; the scratch is left at the base."""
        checks = self.cfg.lockfile_checks
        if not checks:
            return members
        kept, ran = [], False
        for m in members:
            paths = [] if (m["tip"], base) in self.lockfile_ok else self.lockfile_paths(base, m, checks)
            if not paths:
                kept.append(m)
                continue
            ran = True
            T.scratch_prepare(self.cfg, base)
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise FaultError(f"the scratch toolchain is not working for the lockfile checks ({why}); fix the scratch at {scratch}")
            verdict, _ = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']} alone", phase="attribute")
            failure = None
            for p in paths if verdict == "clean" else []:
                if not (scratch / p).is_file():
                    continue   # the member deletes this lockfile
                failure = self._run_lockfile_check(scratch, m, p, checks[Path(p).name])
                if failure:
                    break
            if not failure:
                self.lockfile_ok.add((m["tip"], base))
            if failure:
                self._return_to_owner(m, failure, cause="regen", log_path=None, note=self.bot_note(m, "lockfile"))   # a regeneration-class defect (landing-timings CAUSES)
            else:
                kept.append(m)
        if ran:
            T.scratch_prepare(self.cfg, base)
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise FaultError(f"the scratch toolchain is not working after the lockfile checks ({why}); fix the scratch at {scratch}")
        return kept

    def _run_lockfile_check(self, scratch, m, path, cmd):
        """One check of one lockfile; the return sentence when it fails, else None."""
        d = str(Path(path).parent)
        cwd = scratch / d
        t0 = time.time()
        p = subprocess.Popen(["bash", "-c", cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=str(cwd),
                             env={**os.environ, "AUTOCODER_TRAIN_SCRATCH": str(scratch)}, start_new_session=True)
        try:
            out, err = p.communicate(timeout=LOCKFILE_CHECK_TIMEOUT)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(p.pid, signal.SIGKILL)   # the whole group: a check's children must not hold the pipes open
            except ProcessLookupError:
                pass
            p.communicate()
            self.log(f"lockfile check: `{cmd}` for #{m['issue']}'s {path} ran past {LOCKFILE_CHECK_TIMEOUT}s; admitted unchecked")
            return None
        took = int(time.time() - t0)
        if p.returncode == 127:
            self.log(f"lockfile check: `{cmd}` is not available here (exit 127); #{m['issue']}'s {path} admitted unchecked")
            return None
        lines = [ln.strip() for ln in (out + "\n" + err).splitlines() if ln.strip()]
        said = [ln for ln in lines if LOCKFILE_SYNC_RE.search(ln)]
        self.log(f"lockfile check: #{m['issue']} alone, {path}: `{cmd}` {'passes' if p.returncode == 0 else 'fails' if said else 'fails, not on a lockfile-sync error'} ({took}s)"
                 + (f": {_one_line(lines[-1], 160)}" if p.returncode and not said and lines else ""))
        if p.returncode == 0 or not said:
            return None   # a failure that does not say the lockfile is out of sync (no registry, auth, engines) is not the member's
        said += [ln for ln in lines if ln not in said and re.search(r"\bMissing:", ln)]
        detail = "; ".join(_one_line(ln, 160) for ln in said[:6])
        path, d = _one_line(path, 160), _one_line(d, 160)
        where = f" in `{d}`" if d != "." else ""
        return (f"its lockfile `{path}` does not install the tree it makes when merged onto `{self.cfg.ref}` alone: "
                f"`{cmd}`{where} exited {p.returncode}: {detail}. Returned before the train was assembled, so no other member paid for it.")

    def bot_note(self, m, kind):
        """#547: a dependency-bot branch's return says whether the bot's own recreate can fix it. A stale tip (a conflict)
        it can; a lockfile the bot regenerates from the registry cannot be fixed by regenerating it again. "" for any
        other branch, and when the depbot pass is off (no tracker read)."""
        if not self.depbot.enabled:
            return ""
        pr = D.tracked_pr(self.cfg, m["issue"])
        if not pr:
            return ""
        if kind == "lockfile":
            return (f" This is dependency-bot PR #{pr}: a recreate of the PR regenerates the same lockfile and cannot fix this. "
                    "It needs a hand re-bank (the lockfile regenerated by hand on the branch, pushed, READY posted) or a manifest change.")
        return (f" This is dependency-bot PR #{pr} at a stale tip: a recreate of the PR rebases it onto `{self.cfg.ref}`, "
                "and the dependency-bot pass posts READY at the new tip.")

    def _run_regenerate_hook(self, hook, scratch, base):
        env = {**os.environ, "AUTOCODER_TRAIN_BASE": base, "AUTOCODER_TRAIN_SCRATCH": str(scratch)}
        return subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(scratch), env=env)

    def attribute_regeneration(self, hook, scratch, base, members, first=()):
        """The members whose tree ALONE fails the regeneration. A member is blamed only once its own tree,
        merged onto the base by itself (a chain merge under the train switch, in the scratch the failed
        assembly no longer needs), has been seen to fail the hook. A member that does not merge alone is not
        this failure's. A broken regeneration names nobody (as a path every member touches names nobody in
        named_members): `serial` sees it as every member failing alone, `halving` as the base failing alone. The rare path (#364): the per-candidate generation the planner used to pay for a
        `generator-failed` verdict on every plan is gone, so the verdict is found here, once, only when an
        assembled regeneration fails.

        #557: the toolchain is prepared once per attribution, not once per pass: every pass starts from the same
        base, so it needs the same toolchain, and each pass only resets the scratch to the base and merges onto it.
        That reset (`git clean -fd`) keeps ignored files but removes untracked ones, so when `prepareScratch`
        leaves files git neither tracks nor ignores (or edits tracked ones), every pass prepares it again. The
        search is `attributeSearch`: `halving` (the default) regenerates half the suspects assembled and
        follows the half that fails, about log2(N) + 2 regenerations for one culprit among N; `serial`
        regenerates every member alone, N regenerations, and returns every member that fails alone. Every
        pass logs its elapsed time and the attribution logs its total.

        #547: the members in <first> (the lockfile-changing ones, when the failure is a lockfile-sync error) are
        tried alone before the search. When one fails alone on a lockfile-sync error and the base alone passes,
        the members that failed alone are returned and the search is not run, so the common case costs a
        regeneration per lockfile member plus one for the base rather than a search over every member.

        #561: the search takes the likeliest culprits first (a diff that touches a lockfile, a generator, a
        generated path or a `regenPaths` glob): halving then finds such a culprit in the first half, which it
        knows fails, and skips the pass that confirms a culprit found in a second half. `serial` tries
        `attributeParallel` members at a time, each in its own scratch (`<scratch>-attrN`, its toolchain prepared
        once), one at a time while the host's 1-minute load is at `attributeMaxLoad` or above."""
        started = time.monotonic()
        self._attribution_passes = 0
        self._passes_lock = threading.Lock()
        self._worker_ready = set()
        members, likely = self.likely_culprits_first(base, members)
        if likely and len(likely) < len(members):
            self.log("regeneration attribution: searching first the member(s) whose diff touches a lockfile, a generator "
                     "or a generated path: " + " ".join("#" + m["issue"] for m in likely))
        T.scratch_prepare(self.cfg, base)
        ok, why = T.prepare_toolchain(self.cfg, scratch)
        if not ok:
            self.log(f"regeneration attribution stopped: the scratch toolchain is not working ({why})")
            return []
        left = T.git(scratch, "status", "--porcelain").stdout.strip()
        self._prepare_each_pass = bool(left)
        if left:
            self.log("regeneration attribution: prepareScratch leaves changes a reset undoes "
                     f"({_one_line(left, 120)}); preparing the toolchain for every pass")
        search = self.rc.attribute_search
        self.lockfile_synced = set()
        try:
            failed = self._attribute_lockfile_first(hook, scratch, base, [m for m in members if m in first]) if first else []
            if failed is None:
                search, failed = "lockfile-first", []   # the base alone fails too: the regeneration's own failure
            elif failed:
                search = "lockfile-first"
            else:
                failed = getattr(self, ATTRIBUTE_SEARCHES.get(search) or next(iter(ATTRIBUTE_SEARCHES.values())))(hook, scratch, base, members)
        except _ToolchainBroken as e:
            # never read as a member that does not merge: that would skew the serial all-fail rule
            self.log(f"regeneration attribution stopped: the scratch toolchain is not working ({e}); naming nobody")
            failed = []
        finally:
            self.log(f"regeneration attribution ({search}) took {time.monotonic() - started:.0f}s over "
                     f"{self._attribution_passes} regeneration(s) for {len(members)} member(s); returned "
                     + (" ".join("#" + m["issue"] for m in failed) or "nobody"))
        return failed

    def _regeneration_pass(self, hook, scratch, base, subset):
        """One attribution pass: the scratch reset to the base, `subset` merged onto it in the order the attribution
        searches them (#561: likeliest culprit first; none: the base alone), the hook run. Returns (fails, None),
        or (None, why) when the subset does not merge."""
        started = time.monotonic()
        T.scratch_prepare(self.cfg, base, scratch)
        if self._prepare_each_pass:
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise _ToolchainBroken(why)
        alone = len(subset) == 1
        for m in subset:
            verdict, detail = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']}{' alone' if alone else ''}", phase="attribute")
            if verdict != "clean":
                return None, f"#{m['issue']}: {verdict}: {detail[:120]}"
        r = self._run_regenerate_hook(hook, scratch, base)
        with self._passes_lock:
            self._last_regen_out = r.stdout + r.stderr
            self._attribution_passes += 1
        what = (f"#{subset[0]['issue']} alone" if alone else
                " ".join("#" + m["issue"] for m in subset) + " together" if subset else "the base alone")
        self.log(f"regeneration attribution: {what} {'fails' if r.returncode else 'passes'} the regeneration "
                 f"({time.monotonic() - started:.0f}s)")
        return r.returncode != 0, None

    def _attribute_lockfile_first(self, hook, scratch, base, lead):
        """#547: each lockfile member alone. The members that failed alone when one of them failed on a lockfile-sync
        error and the base alone passes (all of them, if all failed: the base passing shows the regeneration works);
        None when the base alone fails too (nobody is named); else [] (the search then runs over every member)."""
        failed, synced = [], False
        for m in lead:
            fails, why = self._regeneration_pass(hook, scratch, base, [m])
            if fails is None:
                self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({why.split(': ', 1)[1]}); not this failure's")
            elif fails:
                failed.append(m)
                if LOCKFILE_SYNC_RE.search(self._last_regen_out):
                    synced = True
                    self.lockfile_synced.add(m["issue"])
        if not synced:
            return []
        base_fails, _ = self._regeneration_pass(hook, scratch, base, [])
        if base_fails:
            self.log("regeneration attribution: the base alone fails the regeneration too; naming nobody")
            return None
        self.log(f"regeneration attribution: a lockfile-sync failure, {' '.join('#' + m['issue'] for m in failed)} "
                 f"fail(s) it alone and the base alone passes; the other members are not searched")
        return failed

    def _attribute_serial(self, hook, scratch, base, members):
        """Each member merged onto the base by itself and regenerated; every member that fails alone, unless
        they all do. #561: `attributeParallel` members at a time, each in its own scratch."""
        failed, i = [], 0
        while i < len(members):
            batch = members[i:i + self.attribution_width(len(members) - i)]
            i += len(batch)
            for m, (fails, why) in zip(batch, self._passes_alone(hook, scratch, base, batch)):
                if fails is None:
                    self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({why.split(': ', 1)[1]}); not this failure's")
                elif fails:
                    failed.append(m)
        return failed if len(failed) < len(members) else []

    # #561: the files a member's diff touches that most often break a regeneration on their own: lockfiles, the
    # generators and their output. `train.regenPaths` adds the project's own globs.
    REGEN_LIKELY_NAMES = {"package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb",
                          "Cargo.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock", "go.sum",
                          "composer.lock", "flake.lock"}
    REGEN_LIKELY_RE = re.compile(r"(^|/)(generated|gen|codegen|__generated__)(/|$)|(^|/)(generate|codegen)[^/]*$", re.I)

    def regen_likely(self, path):
        name = path.rsplit("/", 1)[-1]
        return (name in self.REGEN_LIKELY_NAMES or bool(self.REGEN_LIKELY_RE.search(path))
                or any(fnmatch.fnmatch(path, g) for g in self.rc.regen_paths))

    def likely_culprits_first(self, base, members):
        """#561: the members whose diff touches a lockfile, a generator or a generated path first, each group in
        plan order. Returns (ordered members, the likely ones)."""
        likely = [m for m in members if any(self.regen_likely(f) for f in changed_files(self.cfg, base, m["tip"]))]
        return likely + [m for m in members if m not in likely], likely

    def attribution_width(self, n):
        """#561: how many members the serial search tries alone at once: `train.attributeParallel`, one when the
        host's 1-minute load is at `train.attributeMaxLoad` or above, never more than the members left."""
        width = min(self.rc.attribute_parallel, n)
        if width > 1 and self.rc.attribute_max_load:
            try:
                load = os.getloadavg()[0]
            except OSError:
                load = 0.0
            if load >= self.rc.attribute_max_load:
                self.log(f"regeneration attribution: host load {load:.1f} is at the cap ({self.rc.attribute_max_load:g}); one member at a time")
                return 1
        return max(1, width)

    def attribution_scratch(self, i):
        """The scratch of attribution worker `i`: the train's own for the first, a sibling worktree for each other."""
        return self.cfg.scratch if i == 0 else Path(f"{self.cfg.scratch}-attr{i}")

    def _passes_alone(self, hook, scratch, base, batch):
        """#561: each member of `batch` regenerated alone, at once, worker j in its own scratch; the results in order.
        A worker scratch is created and its toolchain prepared once per attribution, one at a time (`git worktree
        add` is not run concurrently). A stop or a failed pass cancels the members not yet started and waits for the
        hooks already running (at most one regeneration), so no hook outlives the attribution in a scratch the
        next pass or the next cycle resets."""
        if len(batch) == 1:
            return [self._regeneration_pass(hook, scratch, base, batch)]
        for j in range(1, len(batch)):
            path = self.attribution_scratch(j)
            if path in self._worker_ready:
                continue
            T.scratch_prepare(self.cfg, base, path)
            ok, why = T.prepare_toolchain(self.cfg, path)
            if not ok:
                raise _ToolchainBroken(why)
            self._worker_ready.add(path)
        pool = ThreadPoolExecutor(max_workers=len(batch))
        try:
            return list(pool.map(lambda jm: self._regeneration_pass(hook, self.attribution_scratch(jm[0]), base, [jm[1]]),
                                 enumerate(batch)))
        finally:
            pool.shutdown(wait=True, cancel_futures=True)

    def _attribute_halving(self, hook, scratch, base, members):
        """One member whose tree fails alone, found by halving. The suspects are the members that merge alone
        (a merge, no regeneration, each). The assembled set is known to fail; its first half is regenerated
        assembled: when it fails the search follows it, otherwise the culprit is in the second half or the
        failure is an interaction, so the search follows the second half without assuming it fails. A single
        suspect is blamed only when its own tree has been seen to fail; a search that ends on one that passes
        alone names nobody. A culprit found is then checked against the base alone: a base that fails too is the
        regeneration's own failure, and nobody is named.

        One culprit per attribution: a second one stays in the set #546 re-gates, whose regeneration then fails
        again and ends the cycle with them in the queue; the next cycle attributes again. `serial` returns
        every member that fails alone at the cost of a regeneration per member."""
        suspects = []
        for m in members:
            T.scratch_prepare(self.cfg, base)
            verdict, detail = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']} alone", phase="attribute")
            if verdict == "clean":
                suspects.append(m)
            else:
                self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({verdict}: {detail[:120]}); not this failure's")
        known = len(suspects) == len(members)   # the same set, merged in the same order, as the failed assembly
        while len(suspects) > 1:
            half = suspects[:len(suspects) // 2]
            fails, why = self._regeneration_pass(hook, scratch, base, half)
            if fails is None:
                # a half that does not merge together cannot be judged; the culprit may be in it, so the
                # remaining suspects are each tried alone rather than the half being passed over
                self.log(f"regeneration attribution: {' '.join('#' + m['issue'] for m in half)} do not merge together "
                         f"(at {why}); trying the remaining {len(suspects)} alone")
                return self._attribute_serial(hook, scratch, base, suspects)
            if fails:
                suspects, known = half, True
            else:
                suspects, known = suspects[len(suspects) // 2:], False
        if not suspects:
            return []
        if not known:
            fails, _ = self._regeneration_pass(hook, scratch, base, suspects)
            if not fails:
                self.log("regeneration attribution: no member's tree reproduces the failure alone (an interaction between members); naming nobody")
                return []
        base_fails, _ = self._regeneration_pass(hook, scratch, base, [])
        if base_fails:
            self.log("regeneration attribution: the base alone fails the regeneration too; naming nobody")
            return []
        return suspects

    def continue_after_regen_return(self, members):
        """#546: the assembled regeneration failed, and the members whose tree fails it ALONE were returned. Every
        other member passed it alone, so this cycle re-assembles them without the returned ones and gates them now,
        rather than ending and leaving them to a re-plan on the next tick. A second regeneration failure on that
        set (an interaction between members) ends the cycle as before; a red gate is attributed or bisected.
        Returns the gate's verdict (None when nothing was gated), which then stands as the cycle's first verdict."""
        returned = self.regen_returned
        self.regen_returned = []
        rest = self.still_in(members)
        if not rest:
            return None
        self.log(f"regeneration returned {' '.join('#' + m['issue'] for m in returned)}; gating the remaining {len(rest)} in this cycle: "
                 + " ".join("#" + m["issue"] for m in rest))
        if not self.budget():
            return None
        v = self.gate_set(rest, replan=True)
        if v == "red":
            self.bisect_or_attribute(self.still_in(rest))
        elif v == "regen":
            self.regen_returned = []
            self.log("the re-assembled set could not be assembled or regenerated: the cycle ends, the rest stay in the queue")
        elif v not in ("green", "empty"):
            self.log(f"the re-assembled set's gate ended {v}: the cycle ends, the rest stay in the queue")
        return v

    def regenerate(self, scratch, base, assembled):
        """The project's regeneration on the ASSEMBLED tree, committed, so the tree the gate records is the
        tree it publishes. A failure names the members whose diff touches the files its output names; when
        it names nobody and the set has more than one member, each member is tried alone
        (attribute_regeneration) and the members whose own tree fails are returned to their owners; the cycle
        then re-assembles and gates the rest at once (#546, see continue_after_regen_return). A failure no member's tree reproduces is the train's own (a FaultError):
        the cycle ends, no member is blamed."""
        hook = self.rc.hooks.get("regenerate")
        if not hook:
            return
        r = self._run_regenerate_hook(hook, scratch, base)
        if r.returncode != 0:
            tail = (r.stdout + r.stderr).strip()
            last = tail.splitlines()[-1][:200] if tail else "(no output)"
            blamed = self.named_members(base, assembled, tail)
            if not blamed and len(assembled) > 1:
                sync = bool(LOCKFILE_SYNC_RE.search(tail))
                names = set(T.LOCKFILE_NAMES) | set(self.cfg.lockfile_checks)
                first = [m for m in assembled if self.lockfile_paths(base, m, names)] if sync else []
                alone = self.attribute_regeneration(hook, scratch, base, assembled, first=first)
                if alone:
                    for m in alone:
                        self._return_to_owner(m, f"the regeneration on the assembled tree failed (exit {r.returncode}: {last}), and it fails on this member's tree alone (merged onto `{self.cfg.ref}` by itself, then regenerated)", cause="regen", log_path=None,
                                              note=self.bot_note(m, "lockfile") if m["issue"] in self.lockfile_synced else "")
                    self.regen_returned = list(alone)   # #546: the cycle goes on with the members that passed alone
                    raise FaultError(f"regeneration failed (exit {r.returncode}): {last}; it fails alone for {', '.join('#' + m['issue'] for m in alone)}, returned to their owners; the rest are gated without them")
            raise FaultError(f"regeneration failed (exit {r.returncode}): {last}"
                             + (f"; members whose diff touches the files it names: {', '.join('#' + m['issue'] for m in blamed)}" if blamed else ""))
        if T.git(scratch, "status", "--porcelain").stdout.strip():
            T.git(scratch, "add", "-A", check=True)
            T.git(scratch, *IDENT, "commit", "-q", "-m", "regenerate on the assembled tree", check=True)
