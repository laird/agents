#!/usr/bin/env python3
"""manager_pr_events.py: GitHub PR events as a source for the manager's inbox (#641, part of #637).

manager-pr-events.sh is the entry point; README.md beside this file documents it.

An event is only a prompt to read the open PRs again; what is signalled is the difference from the state last
seen, kept in <inbox>.prs. So a repeated event is harmless, and a change made while a listener was detached, or
while nothing ran, is signalled by the next read: one follows every line a listener prints, and gh prints one
each time its stream attaches. The state is saved after its signals are written: a stop in between repeats them.
"""
from __future__ import annotations

import argparse
import contextlib
import json
import os
import select
import signal
import subprocess
import sys
import time
from pathlib import Path

import branch_policy
from manager_inbox import Settings, one_line, write_private

PREFIX = "com.github.pull_request."
KINDS = {PREFIX + "check_suite.status.changed.v1": "checks",
         PREFIX + "head.changed.v1": "head-changed",
         PREFIX + "merge_conflict.v1": "merge-conflict",
         PREFIX + "state.changed.v1": "state-changed"}
FIELDS = "number,url,headRefName,headRefOid,isDraft,mergeable,isCrossRepository,statusCheckRollup"
LIST_LIMIT = 200
GH_TIMEOUT = 30
READ_GAP = 5.0          # shortest time between two reads that listeners ask for
SETTLE = 15.0           # a second read this long after, for state GitHub computes late (mergeability, checks)
HEALTHY = 60.0          # a listener that lived this long, or delivered an event, was not refused
MAX_FAILS = 6           # this many short-lived listeners in a row and the PR counts as refused
ROLLUP_MAX = 100        # `gh pr list` cuts a PR's checks here without saying so
MAX_BACKOFF = 600.0
SIGNAL = Path(__file__).resolve().parent / "manager-signal.sh"


def note(msg):
    with contextlib.suppress(OSError):
        print(f"manager-pr-events: {msg}", file=sys.stderr, flush=True)


def gh(*args, ok=(0,)):
    """(stdout, "") of a gh command that exits with one of `ok`, or (None, why it failed)."""
    try:
        r = subprocess.run(["gh", *args], capture_output=True, text=True, errors="replace",
                           stdin=subprocess.DEVNULL, timeout=GH_TIMEOUT)
    except (OSError, subprocess.SubprocessError) as e:
        return None, one_line(e)
    return (r.stdout, "") if r.returncode in ok else (None, one_line(r.stderr) or f"exit {r.returncode}")


def selected_events(block):
    """The event types of `manager.events`: the four by default, [] when it is an empty list."""
    want = block.get("events")
    if want is None:
        return list(KINDS)
    if not isinstance(want, list):
        note("manager.events must be a list of event types; using the default")
        return list(KINDS)
    known = [e for e in KINDS if e in want]
    unknown = [e for e in want if e not in list(KINDS)]
    if unknown:
        note(f"manager.events: ignored {one_line(', '.join(map(str, unknown)))}; known: {', '.join(KINDS)}")
    return known


def read_checks(n, rollup):
    """{check: [result, when]} for a PR's head, result being pass, fail or pending; None when gh failed.
    From `gh pr checks`, which drops superseded runs of a check and pages through all of them; the list's
    `rollup` does neither, and only supplies the time of a commit status, which `gh pr checks` leaves out."""
    out, _ = gh("pr", "checks", n, "--json", "name,workflow,event,bucket,state,completedAt", ok=(0, 1, 8))
    posted = {c.get("context"): c.get("startedAt") for c in rollup if c.get("context")}
    checks = {}
    try:
        for c in json.loads(out or ""):
            when = str(c["completedAt"])
            if when.startswith("0001-"):        # Go's zero time
                when = str(posted.get(c["name"]) or "")
            if c["bucket"] in ("pass", "skipping"):
                result = "pass"
            elif c["bucket"] in ("fail", "cancel") or c["state"] in ("STARTUP_FAILURE", "STALE"):
                result = "fail"                 # gh files those two under pending, but they are final
            else:
                result, when = "pending", ""
            checks[" / ".join((c["workflow"], c["name"], c["event"]))] = [result, when]
    except (ValueError, KeyError, TypeError, AttributeError):
        return None
    return checks


def judge_checks(old, runs):
    """(state to keep, verdict to signal or None). `old` is the state kept for the same head, {} at first.
    Any failure settles the verdict; otherwise one unfinished check leaves it open. A broken run is one signal
    however many of its checks fail: `told` holds until a check that had finished runs again."""
    before = old.get("runs") or {}
    again = any(was[0] != "pending" and runs.get(name, was) != was for name, was in before.items())
    told = bool(old.get("told")) and not again
    results = {result for result, _ in runs.values()}
    if "fail" in results:
        fresh = any(run[0] == "fail" and before.get(name) != run for name, run in runs.items())
        return {"runs": runs, "told": told or fresh}, "failure" if fresh and not told else None
    passed = results == {"pass"}
    return {"runs": runs, "told": False}, "success" if passed and runs != before else None


class Listener:
    def __init__(self, url):
        self.url, self.proc, self.started = url, None, 0.0
        self.ended_at, self.retry_at, self.refused = 0.0, 0.0, False
        self.fails = self.strikes = 0       # short lives in a row: all of them, and those not in an outage
        self.delivered, self.last_err = False, ""

    def start(self, now, events, pgid):
        self.started, self.delivered = now, False
        self.proc = subprocess.Popen(
            ["gh", "event", "listen", "--resource", self.url, "--follow", "--event", ",".join(events)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            preexec_fn=lambda: os.setpgid(0, pgid))

    def fds(self):
        return [f for f in (self.proc.stdout, self.proc.stderr) if not f.closed] if self.proc else []

    def read(self, f):
        """True when it printed something."""
        data = os.read(f.fileno(), 65536)
        if not data:
            f.close()
            return False
        if f is self.proc.stdout:
            self.delivered = True
        else:
            lines = [x for x in data.decode(errors="replace").splitlines() if x.strip()]
            self.last_err = one_line(lines[-1]) if lines else self.last_err
        return True

    def ended(self, now, backoff):
        """Account for a listener that exited by itself."""
        code = self.proc.returncode
        self.stop()
        if self.delivered or now - self.started >= HEALTHY:
            self.fails = self.strikes = 0
        else:
            self.fails, self.strikes = self.fails + 1, self.strikes + 1
        self.ended_at = now
        self.retry_at = now + min(backoff * 2 ** max(0, self.fails - 1), MAX_BACKOFF)
        self.last_err = self.last_err or f"exit {code}"

    def stop(self):
        if self.proc is None:
            return
        for f in self.fds():
            f.close()
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.proc = None


class Follower:
    def __init__(self, events, policy, state_path, backoff):
        self.events, self.kinds = events, {KINDS[e] for e in events}
        self.policy, self.state_path, self.backoff = policy, state_path, backoff
        self.listeners, self.list_failed, self.said_refused = {}, False, False
        self.was_down = False
        self.rollups = {}       # per PR, the list's checks when read_checks() last answered
        self.seen = self.load()
        # Listeners share this child's process group. It ends the group when our end of its stdin closes, which
        # the kernel does however we die, so no listener outlives this process.
        self.guard = subprocess.Popen(["sh", "-c", "cat >/dev/null; kill -TERM 0"], stdin=subprocess.PIPE,
                                      preexec_fn=os.setpgrp)

    def load(self):
        try:
            seen = json.loads(self.state_path.read_text())
            seen = {str(int(n)): dict(s) for n, s in seen.items()}
            for s in seen.values():
                for result, when in s["checks"].get("runs", {}).values():
                    if not (isinstance(result, str) and isinstance(when, str)):
                        raise ValueError("bad checks")
            return seen
        except FileNotFoundError:
            return {}
        except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError) as e:
            note(f"unreadable {self.state_path.name} ({one_line(e)}); taking every PR as new")
            return {}

    def save(self):
        tmp = self.state_path.with_name(self.state_path.name + ".tmp")
        write_private(tmp, json.dumps(self.seen).encode())
        os.replace(tmp, self.state_path)

    def signal(self, n, issue, changes):
        """Signal the selected changes; False when one could not be written."""
        for kind, detail in changes:
            if kind in self.kinds:
                r = subprocess.run(["bash", str(SIGNAL), "--source", "github", "--subject", f"pr-{n}", kind,
                                    f"{detail} (issue #{issue})"], stdin=subprocess.DEVNULL, stdout=sys.stderr)
                if r.returncode != 0:
                    return False
        return True

    def issue_of(self, pr):
        # A fork's branch name is its owner's choice, and workers push to this repository.
        issues = [] if pr.get("isCrossRepository") else self.policy.claim_issues(pr["headRefName"])
        return next(iter(issues), None)

    def read(self):
        """Read the open PRs, signal what changed, and return {number: url} to follow; None when gh failed."""
        out, why = gh("pr", "list", "--state", "open", "--limit", str(LIST_LIMIT), "--json", FIELDS)
        try:
            prs = {str(pr["number"]): (pr, self.issue_of(pr)) for pr in json.loads(out)} if out is not None else None
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            prs, why = None, f"unexpected output: {one_line(e)}"
        if prs is None:
            if not self.list_failed:
                note(f"cannot list the open PRs ({why}); trying again at each poll")
            self.list_failed = True
            return None
        self.list_failed = False
        before = json.dumps(self.seen)
        follow = {n: pr["url"] for n, (pr, issue) in prs.items() if issue is not None}
        for n in follow:
            self.compare(n, *prs[n])
        for n in [n for n in self.seen if n not in follow]:
            if n in prs or self.closed(n):
                del self.seen[n]
            elif n in self.listeners:       # open, but past the list's limit
                follow[n] = self.listeners[n].url
        if json.dumps(self.seen) != before:
            self.save()
        return follow

    def compare(self, n, pr, issue):
        old = self.seen.get(n)
        head, rollup = pr["headRefOid"], pr.get("statusCheckRollup") or []
        checks = (old.get("checks") if old and old.get("head") == head else None) or {}
        verdict, listed = None, (head, rollup)
        if not rollup:
            checks = {}
        elif self.rollups.get(n) != listed or len(rollup) >= ROLLUP_MAX:
            runs = read_checks(n, rollup)
            if runs is not None:
                checks, verdict = judge_checks(checks, runs)
                self.rollups[n] = listed
        conflict = {"CONFLICTING": True, "MERGEABLE": False}.get(pr.get("mergeable"), (old or {}).get("conflict"))
        new = {"issue": issue, "head": head, "draft": bool(pr.get("isDraft")),
               "conflict": conflict, "checks": checks}
        changes = []
        if old and old.get("head") != new["head"]:
            changes.append(("head-changed", new["head"][:12]))
        if old and old.get("draft") != new["draft"]:
            changes.append(("state-changed", "draft" if new["draft"] else "ready for review"))
        if conflict and not (old or {}).get("conflict"):
            changes.append(("merge-conflict", "conflicts with its base"))
        if verdict:
            changes.append(("checks", verdict))
        if self.signal(n, issue, changes):
            self.seen[n] = new
        else:
            self.rollups.pop(n, None)       # read and signal it again next time

    def closed(self, n):
        """Signal a PR that left the open list; False while it is open or unknown."""
        out, _ = gh("pr", "view", n, "--json", "state", "--jq", ".state")
        state = (out or "").strip()
        return state in ("MERGED", "CLOSED") and self.signal(
            n, self.seen[n].get("issue"), [("state-changed", state.lower())])

    def tend(self, now, follow):
        """Match the listeners to `follow`; returns True when one was started or had ended."""
        gone = [n for n in self.listeners if n not in follow]
        for n in gone:
            self.listeners.pop(n).stop()
        if gone:                            # that may have freed a subscription: one more try each
            for x in self.listeners.values():
                if x.refused:
                    x.refused, x.strikes, x.retry_at = False, MAX_FAILS - 1, now
        for n in follow:
            self.listeners.setdefault(n, Listener(follow[n]))
        changed = False
        for n, x in self.listeners.items():
            if x.proc is not None and x.proc.poll() is not None and not x.fds():
                x.ended(now, self.backoff)
                changed = True
            if x.proc is None and not x.refused and now >= x.retry_at:
                x.start(now, self.events, self.guard.pid)
                changed = True
        return changed

    def judge(self, asked_at, reachable):
        """After a read: a listener that keeps ending is refused only while GitHub answers. In an outage every
        listener ends, and none of that counts."""
        for n, x in self.listeners.items():
            if not reachable:
                x.strikes = 0
            elif self.was_down:
                x.fails, x.retry_at = 0, asked_at
            elif x.proc is None and x.strikes >= MAX_FAILS and x.ended_at < asked_at and not x.refused:
                x.refused = True
                if not self.said_refused:
                    self.said_refused = True
                    note(f"gh event listen is refused for pr-{n} ({x.last_err}); "
                         "a PR without a listener waits for the poll or the manager's tick")
        self.was_down = not reachable

    def all_refused(self):
        return bool(self.listeners) and all(x.refused for x in self.listeners.values())

    def run(self, poll):
        follow, next_poll, asked, last_read = {}, 0.0, [], float("-inf")
        while True:
            now = time.monotonic()
            if now >= next_poll or any(t <= now for t in asked):
                asked = [t for t in asked if t > now]
                next_poll, last_read = now + poll, now
                fresh = self.read()
                self.judge(now, fresh is not None)
                follow = follow if fresh is None else fresh
                now = time.monotonic()
            look = self.tend(now, follow)
            if self.all_refused():
                note("no PR can be followed; stopping (the inbox and the manager's tick still work)")
                return
            by_fd = {f: x for x in self.listeners.values() for f in x.fds()}
            wait = max(0.0, min([next_poll, *asked]) - now)
            ready, _, _ = select.select([sys.stdin, *by_fd], [], [], min(wait, 0.5))
            for f in ready:
                if f is sys.stdin:
                    if not os.read(sys.stdin.fileno(), 65536):
                        return
                elif by_fd[f].read(f):
                    look = True
            if look:
                asked = [max(now, last_read + min(READ_GAP, poll)), now + SETTLE]

    def stop(self):
        for x in self.listeners.values():
            with contextlib.suppress(ProcessLookupError):
                if x.proc:
                    x.proc.terminate()      # all at once, so stopping them takes one wait, not one each
        for x in self.listeners.values():
            x.stop()
        self.guard.stdin.close()
        self.guard.wait()


def main(argv):
    ap = argparse.ArgumentParser(prog="manager-pr-events.sh", description="Signal the manager about worker PRs.")
    ap.add_argument("--poll", type=float, default=120.0, help="seconds between looks for new PRs (default 120)")
    ap.add_argument("--backoff", type=float, default=5.0, help="first wait before restarting a listener (default 5)")
    a = ap.parse_args(argv)
    if not (0 < a.poll <= 3600 and 0 < a.backoff <= MAX_BACKOFF):
        ap.error("--poll takes up to 3600 seconds and --backoff up to 600, both above 0")
    s = Settings()
    if not s.enabled:
        note("manager.eventWatch is not true in .autocoder.json; nothing to follow")
        return 0
    events = selected_events(s.block)
    if not events:
        note("manager.events selects no known event type; nothing to follow")
        return 0
    try:
        policy = branch_policy.load()
    except branch_policy.PolicyError as e:
        note(f"cannot tell which PRs are the workers' ({one_line(e)}); not following any")
        return 0
    if gh("event", "listen", "--help")[0] is None:
        note("this gh has no `gh event listen`; PRs wait for the manager's tick")
        return 0
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda *_: sys.exit(0))
    s.inbox.parent.mkdir(parents=True, exist_ok=True)
    follower = Follower(events, policy, s.inbox.with_name(s.inbox.name + ".prs"), a.backoff)
    try:
        follower.run(a.poll)
    finally:
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)      # a second signal must not cut the cleanup short
        follower.stop()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except OSError as e:
        note(one_line(e))
        sys.exit(1)
