"""train_run_notices.py -- the merge train runner's what the owner is told: tracker comments (Reporter), the queue's once-per-tip holds (a registry of tells), conflict nudges, ledger events.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

import train_lib as T
from train_run_core import SCRIPTS
from train_run_attribution import failing_test_files


NUDGES = ("conflict", "off")
NUDGE_TEXT_DEFAULT = ("Merge train: #{issue} `{branch}` @ `{tip}` conflicts with `{integration}` in {files}, so no train takes it. "
                      "Rebase onto `{integration}`, push with lease, and post READY at the new tip.")


def issue_event(rc, event, issue, branch="", **fields):
    """One row in the lifecycle ledger (issue-events-lib.sh's issue_event) under the train's swarm name, naming the
    issue's branch when given. Best effort, bounded."""
    lib = SCRIPTS / "issue-events-lib.sh"
    if not lib.is_file():
        return
    env = {**os.environ, "AUTOCODER_WORKER": rc.swarm, **({"AUTOCODER_EVENT_BRANCH": branch} if branch else {})}
    try:
        subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && shift 3 && issue_event "$@"',
                        "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(rc.cfg.repo), event, str(issue),
                        *[f"{k}={v}" for k, v in fields.items()]],
                       capture_output=True, text=True, env=env, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        pass


def nudge_text(rc, row, log):
    """The text a `conflict` hold sends to the owner's pane (#564): `train.nudgeText` with its fields filled in, or the
    default. A template that does not fill (any error: `{issue.x}` raises AttributeError), that starts with `-` (tmux
    send-keys would read it as a flag), or that is empty or one word (a bare key name such as `Enter`), falls back
    to the default, logged."""
    m = re.search(r"conflicts in ([^;)]+)", row.get("note") or "")
    fields = {"issue": row["issue"], "branch": row.get("branch") or "", "tip": row.get("tip") or "",
              "integration": rc.cfg.integration, "files": ", ".join(f for f in (m.group(1).split(",") if m else []) if f) or "?"}
    if rc.nudge_text:
        try:
            text = " ".join(rc.nudge_text.format(**fields).split())
            if text.startswith("-"):
                log("train.nudgeText starts with `-`, which tmux would read as a flag; the default nudge text is sent")
            elif len(text.split()) < 2:
                log(f"train.nudgeText fills to `{text}`, empty or one word (tmux may send it as a key); the default nudge text is sent")
            else:
                return text
        except Exception as e:   # an operator's template must never stop a tick
            log(f"train.nudgeText does not fill ({type(e).__name__}: {e}); the default nudge text is sent")
    return NUDGE_TEXT_DEFAULT.format(**fields)


def nudge_conflicts(rc, state, rows, log, only=None):
    """#564: a told `conflict` hold nudges the owner's pane with worker-nudge.sh, once per (issue, tip). A busy pane
    (exit 1) is retried on a later call (the daemon calls once per tick); a sent nudge, a missing worktree or pane
    (exit 2) or a withheld or failed send (exit 3) is final for that tip and recorded in `nudged.tsv`. `only` limits
    the pass to the issues just told. Nothing here posts a comment or changes a label; `train.nudge: off` sends
    nothing. `train-conflict` nudges nobody: the owner has nothing to do until the train resolves."""
    if rc.nudge == "off":
        return
    cmd = rc.nudge_cmd or str(SCRIPTS / "worker-nudge.sh")
    for r in rows:
        issue, tip = str(r["issue"]), r.get("tip")
        if r["state"] != "conflict" or not tip or (only is not None and issue not in only):
            continue
        if not state.told("conflict", issue, tip) or state.told("nudged", issue, tip):
            continue
        if rc.nudge not in NUDGES:
            log(f"train.nudge `{rc.nudge}` is not one of {', '.join(NUDGES)}; read as `conflict`")
        try:
            _nudge_one(rc, state, r, issue, tip, cmd, log)
        except Exception as e:   # a nudge is best effort: it never fails a cycle or a tick
            log(f"#{issue} conflict nudge failed ({type(e).__name__}: {str(e)[:200]}); retried next tick")


def _nudge_one(rc, state, r, issue, tip, cmd, log):
    """One worker-nudge.sh call for a told `conflict` row; records a final result in `nudged.tsv`."""
    try:
        p = subprocess.run(["bash", cmd, "--issue", issue, "--text", nudge_text(rc, r, log), "--repo", str(rc.cfg.repo)],
                           capture_output=True, text=True, timeout=120)
        code, said = p.returncode, " ".join((p.stdout + p.stderr).split())[:200]
    except (OSError, subprocess.TimeoutExpired) as e:
        code, said = 1, f"{type(e).__name__}: {e}"
    if code == 1:
        log(f"#{issue} ({r.get('branch')} @ {tip}) conflict nudge not sent, the pane is busy or unprobed ({said}); retried next tick")
        return
    result = {0: "sent", 2: "no-pane"}.get(code, "withheld")
    state.tell("nudged", issue, tip, result)
    log(f"#{issue} ({r.get('branch')} @ {tip}) conflict nudge {result} (exit {code}): {said}; not sent again for this tip")


# ── tracker writes that never change the member set ─────────────────────────────────────
POSTED_CHECKS = 30   # reads of a write the tracker accepted but does not show, before it is no longer checked (#529)


class Reporter:
    """Comments and closes on the tracker. A write is read back after it is made; one that failed, or that the
    tracker does not show (a call that exited 0 and posted nothing), is queued in pending.json and retried by
    `flush()`, which runs at the start and end of every cycle and on every daemon tick (#529). A write counts as
    shown only when the issue holds more comments carrying its text than it did just before the first attempt,
    so an identical comment from an earlier cycle never stands in for it. A retry reads the issue first, so a
    write that did land is dropped rather than posted twice, and a write whose call once succeeded is only read
    again, never re-posted. It never raises and never touches membership."""

    def __init__(self, rc: RunConfig, state: State, log):
        self.rc, self.state, self.log = rc, state, log

    def _do(self, row):
        c = self.rc.cfg
        body = f"{self.rc.swarm}: {row['body']}"
        if row.get("close"):
            T.tracker(c, "issue_close", str(row["issue"]), "--comment", body)
        else:
            T.tracker(c, "issue_comment", str(row["issue"]), "--body", body)

    def _read(self, row):
        """(comments carrying the row's text, closed) as the tracker shows them now, or None when unreadable."""
        r = T.tracker(self.rc.cfg, "issue_get", str(row["issue"]), check=False)
        if r.returncode != 0:
            return None
        try:
            data = json.loads(r.stdout)
        except ValueError:
            return None
        if not isinstance(data, dict):
            return None
        want = " ".join(f"{self.rc.swarm}: {row['body']}".split())[:300]
        count = sum(want in " ".join(c["body"].split()) for c in T.ready_comments(data))
        return count, str(data.get("state", "OPEN")).upper() != "OPEN"

    def shown(self, row):
        """True when the tracker shows the write, False when it does not, None when the issue cannot be read."""
        now = self._read(row)
        if now is None:
            return None
        count, closed = now
        if row.get("close") and not closed:
            return False
        if row.get("before") is None:
            return False   # the count before the write is unknown: an earlier identical comment proves nothing
        return count > row["before"]

    def say(self, issue, body, close=False):
        """True when the tracker accepted the write (a caller may treat it as done); a write it accepted but does
        not show is still queued, to be read again."""
        row = {"issue": str(issue), "body": body, "close": bool(close)}
        before = self._read(row)
        row["before"] = before[0] if before else None
        try:
            self._do(row)
        except RuntimeError as e:
            self.log(f"tracker write to #{issue} failed ({e}); queued for retry, the member set is unchanged")
            self.state.save_pending(self.state.pending() + [row])
            return False
        if self.shown(row) is not True:
            # Accepted, but not (yet) shown: queued to be read again, never posted again, so a tracker that rewrites
            # comment text (markup conversion) costs a log line per tick, not a comment per tick.
            self.log(f"tracker write to #{issue} was accepted but the issue does not show it; queued to be checked again")
            self.state.save_pending(self.state.pending() + [{**row, "posted": True}])
        return True

    def report(self, body):
        if self.rc.report_issue:
            self.say(self.rc.report_issue, body)

    def flush(self):
        """Retry every queued write; returns the issues whose write is still queued. A row whose write the issue
        already shows is dropped without posting again; one posted once already is only read again. When the
        tracker cannot be read, the flush stops there and keeps the rest as they are (each read of an unreachable
        tracker waits out its transport retries)."""
        rows = self.state.pending()
        if not rows:
            return []
        left = []
        for i, row in enumerate(rows):
            seen = self.shown(row)
            if seen:
                continue
            if seen is None:
                left.extend(rows[i:])
                break
            if row.get("posted"):
                checks = row.get("checks", 0) + 1
                if checks >= POSTED_CHECKS:
                    self.log(f"tracker write to #{row['issue']} was accepted {checks} reads ago and the issue still does not show it "
                             f"(a tracker that rewrites comment text?); no longer checked")
                    continue
                left.append({**row, "checks": checks})
                continue
            if row.get("before") is None:
                # The count before the first attempt is unknown (the tracker was unreadable then, or the row predates
                # the count): post it now against today's count. A write that did land unseen may show twice; a
                # failed one is never dropped unsent because an earlier identical comment matched.
                now = self._read(row)
                if now is None:
                    left.extend(rows[i:])
                    break
                row = {**row, "before": now[0]}
            try:
                self._do(row)
            except RuntimeError:
                left.append(row)
                continue
            if self.shown(row) is not True:
                left.append({**row, "posted": True})
        self.state.save_pending(left)
        done = len(rows) - len(left)
        if done:
            self.log(f"{done} queued tracker write(s) now on the tracker")
        if left:
            self.log(f"{len(left)} tracker write(s) still queued, for " + " ".join(sorted({'#' + r['issue'] for r in left})))
        return [r["issue"] for r in left]


# ── the cycle ───────────────────────────────────────────────────────────────────────────
def tell_queue_verdicts(rc, state, say, log, rows):
    """Six queue verdicts are told to the issue ONCE per tip (a `<kind>.tsv` record in the state dir), so
    the owner learns them without a train slot and never twice:
      regenerate-only  which files it changes and why no train takes it; never planned at that tip
      tip-moved        the tip carries work the READY did not name; not READY until one names it
      foreign-branch   the READY names a branch that does not belong to the issue; never planned at that tip
      conflict         the tip conflicts with the integration branch before any train (the merge-tree
                       prefilter); never planned at that tip; a rebased tip is judged, and told, afresh
      followed         a rebased or fast-forwarded tip was taken in the named sha's place (same patches)
      no-branch        the READY names no branch on the remote (#531); it has no tip, so once per READY
    `held` (a red master) and `dep-held` (an open dependency, #458) are told once per tip and red or
    dependency set.
    The queue state keeps the first four out of the plan; the record only stops a second comment.
    Every tell writes a `hold-told` lifecycle event (#564), and a `conflict` tell nudges the owner's pane
    (nudge_conflicts; the daemon's tick retries a busy pane).
    A cycle tells them before it plans; a daemon tick with nothing launchable tells them before it idles (#575),
    so a lone hold (a `conflict` with nothing else READY) is told without waiting for another branch."""
    told_conflict = set()
    for r in rows:
        for tell in QUEUE_TELLS:
            kind = tell(rc, state, say, log, r)
            if kind:
                if kind == "conflict":
                    told_conflict.add(str(r["issue"]))
                break
    if told_conflict:
        nudge_conflicts(rc, state, rows, log, only=told_conflict)


def _tell_hold(rc, state, kind, issue, tip, key=None, event=None, branch=""):
    """Record a told hold (State.tell) and write its `hold-told` lifecycle event (#564): `kind` (the record's,
    or `event` where the record's name carries a key) and the tip, plus the blocking members of a train-conflict,
    so a report can count holds by kind."""
    state.tell(kind, issue, tip, key)
    issue_event(rc, "hold-told", issue, branch=branch, kind=event or kind, tip=tip, **({"members": key} if key else {}))

# #576: the queue's tells, in order; a row gets the first that tells it (each says its kind, or None when it does not
# apply or was told at this tip already). A new hold kind is a function here and one entry in QUEUE_TELLS.
def _tell_foreign_branch(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "foreign-branch" and not state.told("foreign-branch", issue, tip):
        say.say(issue, f"not trained, `foreign-branch`: {r['note']}.")
        _tell_hold(rc, state, "foreign-branch", issue, tip, branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is foreign-branch: told once, never planned at this tip")
        return "foreign-branch"


def _tell_no_branch(rc, state, say, log, r):
    issue = r["issue"]
    if r["state"] == "no-branch" and not state.told("no-branch", issue, r.get("readyAt") or "-"):
        # #531: no tip to key on, so once per READY (its time): a new READY that still names nothing is told again.
        say.say(issue, f"not trained, `no-branch`: no branch the READY names exists on the remote ({r['note']}).")
        _tell_hold(rc, state, "no-branch", issue, r.get("readyAt") or "-", branch=r.get("branch") or "")
        log(f"#{issue} is no-branch: told once for this READY, not planned until a READY names a branch on the remote")
        return "no-branch"


def _tell_regenerate_only(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "regenerate-only" and not state.told("regenerate-only", issue, tip):
        say.say(issue, f"not trained, `regenerate-only`: `{r['branch']}` @ `{tip}` {r['note']} "
                     f"No train takes this tip; a tip that also changes a source rejoins the queue with a new READY.")
        _tell_hold(rc, state, "regenerate-only", issue, tip, branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is regenerate-only: told once, never planned at this tip")
        return "regenerate-only"


def _tell_tip_moved(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "tip-moved" and not state.told("tip-moved", issue, tip):
        say.say(issue, f"not trained, `tip-moved`: `{r['branch']}` @ `{tip}`: {r['note']}.")
        _tell_hold(rc, state, "tip-moved", issue, tip, branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is tip-moved: told once, not READY until a READY names this tip")
        return "tip-moved"


def _tell_conflict(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "conflict" and not state.told("conflict", issue, tip):
        say.say(issue, f"not trained, `conflict`: `{r['branch']}` @ `{tip}` {r['note']}. "
                     f"Rebase onto the integration branch, push with lease, post READY at the new tip; "
                     f"it rejoins the next train there.")
        _tell_hold(rc, state, "conflict", issue, tip, branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is conflict: told once, never planned at this tip")
        return "conflict"


def _tell_held(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "held" and not state.told(f"held-{'-'.join(str(n) for n in r.get('red') or [])}", issue, tip):
        # #7179: once per tip AND red set, so a later red tells the same tip again and a closed red costs no comment.
        say.say(issue, f"held: red master {', '.join('#' + str(n) for n in r.get('red') or [])}: `{r['branch']}` @ `{tip}` {r['note']}.")
        _tell_hold(rc, state, f"held-{'-'.join(str(n) for n in r.get('red') or [])}", issue, tip, event="held", branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is held: told once, not planned while the red is open")
        return "held"


def _tell_dep_held(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r["state"] == "dep-held" and not state.told(dep_key := (
            f"dep-held-{'-'.join(str(n) for n in r.get('deps') or [])}"
            # #544: a hold on an unreadable dependency is told apart, so the hold that follows once the
            # tracker reads it again (open) is told too.
            + ("-unreadable" if "state unreadable" in (r.get("note") or "") else "")), issue, tip):
        # #458: once per tip AND dependency set, like `held`: a READY with an open dependency is listed, never planned.
        say.say(issue, f"held: `{r['branch']}` @ `{tip}` {r['note']}.")
        _tell_hold(rc, state, dep_key, issue, tip, event="dep-held", branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}) is dep-held: told once, not planned while its dependency is open or unreadable")
        return "dep-held"


def _tell_followed(rc, state, say, log, r):
    issue, tip = r["issue"], r["tip"]
    if r.get("followed") and not state.told("followed-tip", issue, tip):
        say.say(issue, f"`{r['branch']}`: {r['followed']}. No new READY is needed for a rebase or fast-forward of the same work.")
        _tell_hold(rc, state, "followed-tip", issue, tip, event="followed", branch=r.get("branch") or "")
        log(f"#{issue} ({r['branch']} @ {tip}): {r['followed']}")
        return "followed"


QUEUE_TELLS = [_tell_foreign_branch, _tell_no_branch, _tell_regenerate_only, _tell_tip_moved, _tell_conflict,
               _tell_held, _tell_dep_held, _tell_followed]


class Notices:
    """Cycle's what the owner is told (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    def tell_queue_verdicts(self, rows):
        tell_queue_verdicts(self.rc, self.state, self.say, self.log, rows)

    def _tell(self, kind, issue, tip, key=None, event=None, branch=""):
        _tell_hold(self.rc, self.state, kind, issue, tip, key, event, branch)

    def tell_train_conflicts(self, rows, skips, members):
        """A candidate the plan skipped because it conflicts with the integration branch plus the train so far
        (judge_candidate's merge-tree prefilter) is told ONCE per (issue, tip, blocking members) as `train-conflict`
        (#562): the files, the members whose candidate merges touched them, the train, and the exit. A new tip or a
        different set of blocking members tells again. A skip naming no member (the integration branch alone) is the
        queue's `conflict`, told by tell_queue_verdicts."""
        tips = {str(r["issue"]): r["tip"] for r in rows}
        train = " ".join(f"#{m['issue']}" for m in members)
        for sk in skips:
            parsed = T.conflict_skip(sk.get("reason"))
            issue, tip = str(sk["issue"]), tips.get(str(sk["issue"]))
            if not parsed or not parsed[1] or not tip:
                continue
            files, blocking = parsed
            key = "-".join(sorted(blocking, key=int))
            if self.state.told("train-conflict", issue, tip, key):
                continue
            named = ", ".join(f"`{x}`" for x in files)
            by = ", ".join(f"#{n}" for n in blocking)
            self.say.say(issue, f"not trained, `train-conflict`: `{sk['branch']}` @ `{tip}` conflicts in {named} with {by}, "
                         f"already on this cycle's train ({train}). Nothing to do until that train resolves. If it lands, "
                         f"this tip conflicts with `{self.cfg.integration}` in the same files: rebase onto it, push with lease, "
                         f"post READY at the new tip (the queue will say `conflict` until then). If the train returns, "
                         f"this tip is judged again at the next plan.")
            self._tell("train-conflict", issue, tip, key, branch=sk.get("branch") or "")
            self.log(f"#{issue} ({sk['branch']} @ {tip}) is train-conflict with {by} in {', '.join(files)}: told once for this tip and these members")

    def _return_to_owner(self, m, why, cause, log_path, drop=True, note=""):
        self._set_status([m], "returned", why[:200])
        self.returned_total.append(m["issue"])
        files = failing_test_files(Path(log_path).read_text(errors="replace")) if log_path and Path(log_path).is_file() else []
        if drop:
            self.state.drop(m["issue"], m["tip"][:10], why[:200], files)
        else:
            self.state.unlaunch([m])   # not dropped, and never left `awaiting its gate`
        self.timing("change", "--issue", m["issue"], "--event", "returned", "--cause", cause)
        keep = f" The gate log is kept at `{log_path}` on the gate host." if log_path else ""
        then = (f" Reproduce on the branch merged with `{self.cfg.ref}`, fix, push with lease, post READY; the next train takes it at its new tip." if drop else
                " Named by the path scan only, so it is not dropped at this tip: the next train offers it once more as it is. If the "
                "failure is this branch's, fix, push with lease and post READY; a second path-scan return at this tip drops it.")
        self.say.say(m["issue"], f"returned: `{m['branch']}` @ `{m['tip'][:10]}`: {why}{keep}{then}{note}")
        self.log(f"returned #{m['issue']} ({m['branch']} @ {m['tip'][:10]}): {why[:160]}")
        self.returned_hook(m, why, cause, log_path, files)
