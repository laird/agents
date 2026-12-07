"""merge train runner tests (train_run_notices.py): what owners are told: tracker writes that fail, train-conflict tells, conflict nudges.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import dataclasses
import json
import os
import subprocess
import sys

import pytest

from train_run_fx import _events, _fake_nudge, fx, ISSUES_FILE, land_sibling, named_member, R, sh, T, tips  # noqa: F401 - `fx` is the fixture


# ── member accounting survives a failed tracker call ────────────────────────────────────
def test_a_failed_tracker_call_does_not_change_the_member_set(fx, monkeypatch):
    issues = fx.members(4)
    real = T.tracker

    def flaky(cfg, *args, **kw):
        if args[0] in ("issue_comment", "issue_close"):
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", flaky)
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert all(fx.on_master(i) for i in range(4))                  # they landed, git says so
    assert sorted(cyc.landed_total) == sorted(str(i) for i in issues)
    st = R.State(fx.rc())
    assert len(st.pending()) >= 4                                   # the closes wait in the retry list
    monkeypatch.setattr(T, "tracker", real)
    assert R.Reporter(fx.rc(), st, lambda m: None).flush() == []
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 4
    assert st.pending() == []


def _comment_bodies(fx, issue):
    return [c["body"] for c in T.ready_comments(json.loads(T.tracker(fx.rc().cfg, "issue_get", str(issue)).stdout))]


def test_a_failed_comment_is_posted_by_the_next_daemon_tick_and_leaves_the_queue(fx, monkeypatch):
    # #529: the write fails once and is queued; no cycle runs after it, yet the next tick delivers it
    issue = fx.members(1)[0]
    real = T.tracker
    fails = {"left": 1}

    def once_down(cfg, *args, **kw):
        if args[0] == "issue_comment" and fails["left"]:
            fails["left"] -= 1
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", once_down)
    st = R.State(fx.rc())
    assert R.Reporter(fx.rc(), st, lambda m: None).say(issue, "returned: the gate failed") is False
    assert [r["issue"] for r in st.pending()] == [str(issue)]
    monkeypatch.setattr(T, "plan_queue", lambda cfg, log=None: [])   # nothing launchable: the tick runs no cycle
    logs = []
    R.Daemon(fx.rc(), log=logs.append, once=True, sleep=lambda s: None).tick()
    assert st.pending() == []
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 1
    assert any("1 queued tracker write(s) now on the tracker" in ln for ln in logs)


def test_a_write_that_exits_0_and_posts_nothing_stays_queued_and_is_named(fx, monkeypatch):
    issue = fx.members(1)[0]
    real = T.tracker

    def swallow(cfg, *args, **kw):
        if args[0] == "issue_comment":
            return subprocess.CompletedProcess(args, 0, "", "")      # a 200 to a request that did nothing
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", swallow)
    st = R.State(fx.rc())
    logs = []
    rep = R.Reporter(fx.rc(), st, logs.append)
    assert rep.say(issue, "returned: the gate failed") is True     # accepted: the caller does not write it again
    assert rep.flush() == [str(issue)] and len(st.pending()) == 1
    assert any(f"still queued, for #{issue}" in ln for ln in logs)
    # a write whose call once succeeded is read again on each flush, never posted again (a tracker that rewrites
    # comment text would otherwise get one copy per tick)
    calls = []
    monkeypatch.setattr(T, "tracker", lambda cfg, *args, **kw: calls.append(args[0]) or real(cfg, *args, **kw))
    assert rep.flush() == [str(issue)] and calls == ["issue_get"]
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 0


def test_an_identical_comment_from_an_earlier_cycle_does_not_stand_in_for_a_failed_write(fx, monkeypatch):
    # #529 review: the same return text reaches one issue in two cycles; the second write fails and must be
    # posted by the retry, not dropped because the first cycle's comment carries the same text
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: the gate failed") is True
    real = T.tracker

    def down(cfg, *args, **kw):
        if args[0] == "issue_comment":
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", down)
    assert rep.say(issue, "returned: the gate failed") is False
    monkeypatch.setattr(T, "tracker", real)
    assert rep.flush() == [] and st.pending() == []
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 2


def test_a_write_queued_while_the_tracker_was_unreadable_is_posted_even_with_an_identical_earlier_comment(fx, monkeypatch):
    # #529 review: the tracker is down for both the pre-read and the write; an identical comment from an earlier
    # cycle must not make the retry drop the row unsent. A row from before the count (no `before`) is the same.
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: the gate failed") is True
    real = T.tracker

    def down_get(cfg, *args, **kw):
        if args[0] == "issue_get":
            return subprocess.CompletedProcess(args, 1, "", "down")
        if args[0] == "issue_comment":
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", down_get)
    assert rep.say(issue, "returned: the gate failed") is False
    assert st.pending()[0]["before"] is None
    st.save_pending(st.pending() + [{"issue": str(issue), "body": "returned: legacy row", "close": False}])
    monkeypatch.setattr(T, "tracker", real)
    assert rep.flush() == [] and st.pending() == []
    bodies = _comment_bodies(fx, issue)
    assert sum("returned: the gate failed" in b for b in bodies) == 2 and sum("returned: legacy row" in b for b in bodies) == 1


def test_a_write_accepted_but_never_shown_is_dropped_after_the_check_limit(fx, monkeypatch):
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    logs = []
    rep = R.Reporter(fx.rc(), st, logs.append)
    st.save_pending([{"issue": str(issue), "body": "never shown", "close": False, "before": 0, "posted": True,
                      "checks": R.POSTED_CHECKS - 2}])
    assert rep.flush() == [str(issue)]
    assert rep.flush() == [] and st.pending() == []
    assert any("no longer checked" in ln for ln in logs)


def test_a_queued_write_that_already_landed_is_dropped_without_posting_again(fx):
    # the write landed although its call reported a failure (a timeout after the server acted): a retry would
    # post it twice, so the flush reads the issue first
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: once only") is True
    st.save_pending([{"issue": str(issue), "body": "returned: once only", "close": False, "before": 0}])
    assert rep.flush() == [] and st.pending() == []
    assert sum("returned: once only" in b for b in _comment_bodies(fx, issue)) == 1


def test_a_cycle_left_by_a_dead_process_is_reconciled_against_git(fx):
    issues = fx.members(2)
    cfg = fx.rc().cfg
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(2)]
    fx.land_branch = sh("git", "push", "-q", "origin", f"{tips[0]}:refs/heads/master", cwd=fx.work)   # member 0 landed, then the process died
    st = R.State(fx.rc())
    st.save_cycle({"started": "then", "members": [{"issue": str(issues[i]), "branch": f"feature/m{i}", "tip": tips[i], "status": "gating", "note": ""} for i in range(2)]})
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.reconcile()
    assert fx.state_of(issues[0]) == "CLOSED" and fx.state_of(issues[1]) == "OPEN"
    assert st.cycle() == {} and not (cfg.state_dir / "current.tsv").exists()


# ── #562: a candidate skipped for a conflict with the train so far is told once ─────────
def _ready_branch(fx, name, files, title):
    """A READY issue whose branch `name` writes `files` ({path: content}) on top of origin/master (or the branch)."""
    base = f"origin/{name}" if sh("git", "rev-parse", "--verify", "-q", f"origin/{name}", cwd=fx.work, check=False).returncode == 0 else "origin/master"
    sh("git", "checkout", "-q", "-B", name, base, cwd=fx.work)
    for p, c in files.items():
        (fx.work / p).parent.mkdir(parents=True, exist_ok=True)
        (fx.work / p).write_text(c)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"{name} {len(files)}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    if title is None:
        return None
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", title, "--body", "", "--label", "ready-for-review", cwd=fx.work)
    issue = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `{name}`", cwd=fx.work)
    return issue


def test_a_candidate_that_conflicts_with_a_train_member_is_told_once_per_tip_and_members(fx):
    a = _ready_branch(fx, "feature/ta", {"shared.txt": "a\n", "files/a.txt": "a\n"}, "a")
    c = _ready_branch(fx, "feature/tc", {"files/c.txt": "c\n"}, "c")            # on the train, never touches shared.txt
    b = _ready_branch(fx, "feature/tb", {"shared.txt": "b\n"}, "b")             # conflicts with a, not with master
    (fx.state / "infra.script").write_text("infra\ninfra\n")                   # the cycle ends with a and c still queued
    code, _ = fx.run()
    assert code == 0
    told = fx.comments(b)
    assert told.count("`train-conflict`") == 1
    assert f"conflicts in `shared.txt` with #{a}, already on this cycle's train" in told   # c never touched it: not named
    assert f"#{a} #{c}" in told and "rebase onto it" in told and "judged again at the next plan" in told
    assert "`train-conflict`" not in fx.comments(a) + fx.comments(c)
    rows = [ln.split("\t") for ln in (fx.rc().cfg.state_dir / "train-conflict.tsv").read_text().splitlines()]
    assert [r[:3] for r in rows] == [[str(b), rows[0][1], str(a)]]

    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()                                                                     # the same tip and members: no second comment
    assert fx.comments(b).count("`train-conflict`") == 1

    _ready_branch(fx, "feature/tb", {"shared.txt": "b2\n"}, None)              # a new tip that still conflicts with a
    sh(sys.executable, str(ISSUES_FILE), "comment", str(b), "--body", "READY on `feature/tb`", cwd=fx.work)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert fx.comments(b).count("`train-conflict`") == 2


def test_conflict_skip_reads_the_files_and_members_judge_candidate_writes():
    assert T.conflict_skip("conflicts with master plus the train so far in a.txt,b/c.txt (merge-tree prefilter; no merge driver owns the path)"
                           "; train members that touched it: #12 #7") == (["a.txt", "b/c.txt"], ["12", "7"])
    assert T.conflict_skip("conflicts with master plus the train so far in a.txt (merge-tree prefilter; no merge driver owns the path)") == (["a.txt"], [])
    assert T.conflict_skip("does not merge clean onto master plus the train so far (a.txt)") is None
    assert T.conflict_skip("queue-held: x") is None


@pytest.fixture
def nudge_env():
    yield
    os.environ.pop("AUTOCODER_TRAIN_NUDGE_CMD", None)


def _held_conflict(fx):
    issue, old = named_member(fx, 0)
    fx.member(1)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # m0 now conflicts with master
    return issue, old


def test_a_conflict_tell_nudges_the_owner_once_and_a_busy_pane_is_retried_on_the_next_tick(fx, nudge_env):
    calls = _fake_nudge(fx, codes=[1, 0])                                   # busy at the tell, idle a tick later
    issue, old = _held_conflict(fx)
    code, _ = fx.run()
    assert code == 0 and fx.comments(issue).count("`conflict`") == 1
    assert len(calls()) == 1
    first = calls()[0]
    assert f"--issue {issue} " in first and "files/m0.txt" in first and f"`{old}`" in first and "Rebase onto `master`" in first
    assert "--repo " in first
    tick = lambda: R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    tick()                                                                   # the busy pane is tried again: sent
    assert len(calls()) == 2
    rows = [ln.split("\t") for ln in (fx.rc().cfg.state_dir / "nudged.tsv").read_text().splitlines()]
    assert [r[:3] for r in rows] == [[str(issue), old, "sent"]]
    tick()
    fx.run()                                                                 # neither a tick nor a cycle nudges this tip again
    assert len(calls()) == 2 and fx.comments(issue).count("`conflict`") == 1
    told = [e for e in _events("hold-told") if e["issue"] == issue]
    assert [(e["detail"]["kind"], e["detail"]["tip"], e["branch"]) for e in told] == [("conflict", old, "feature/m0")]


def test_a_nudge_that_raises_is_logged_and_never_fails_the_tick(fx, nudge_env, monkeypatch):
    _fake_nudge(fx)
    _held_conflict(fx)
    monkeypatch.setattr(R.train_run_notices, "_nudge_one", lambda *a: (_ for _ in ()).throw(RuntimeError("boom")))
    said = []
    code, _ = R.Cycle(fx.rc(), log=said.append).run()
    assert code == 0 and any("conflict nudge failed (RuntimeError: boom)" in m for m in said)
    d = R.Daemon(fx.rc(), log=said.append, interval=0, once=True, sleep=lambda s: None)
    assert d.tick() == "idle"


def test_a_missing_pane_is_final_for_the_tip_and_never_retried(fx, nudge_env):
    calls = _fake_nudge(fx, codes=[2])
    issue, old = _held_conflict(fx)
    fx.run()
    R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert len(calls()) == 1
    assert (fx.rc().cfg.state_dir / "nudged.tsv").read_text().split("\t")[:3] == [str(issue), old, "no-pane"]


def test_train_nudge_off_sends_nothing_and_still_tells_once(fx, nudge_env):
    calls = _fake_nudge(fx)
    fx.train["nudge"] = "off"
    fx.write_config()
    issue, old = _held_conflict(fx)
    fx.run()
    R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert calls() == [] and fx.comments(issue).count("`conflict`") == 1
    assert [e["detail"]["kind"] for e in _events("hold-told") if e["issue"] == issue] == ["conflict"]


def test_a_train_conflict_tell_writes_its_event_and_nudges_nobody(fx, nudge_env):
    calls = _fake_nudge(fx)
    a = _ready_branch(fx, "feature/ta", {"shared.txt": "a\n"}, "a")
    b = _ready_branch(fx, "feature/tb", {"shared.txt": "b\n"}, "b")
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert fx.comments(b).count("`train-conflict`") == 1 and calls() == []
    told = [e["detail"] for e in _events("hold-told") if e["issue"] == b]
    assert [(d["kind"], d["members"]) for d in told] == [("train-conflict", str(a))] and told[0]["tip"]


def test_the_nudge_text_fills_train_nudgeText_and_falls_back_on_a_bad_template(fx):
    rc = fx.rc()
    row = {"issue": "7", "branch": "feature/x", "tip": "abc1234567", "note": "needs rebase (conflicts in a.txt,b/c.txt; merge-tree prefilter)"}
    said = []
    default = R.nudge_text(rc, row, said.append)
    assert "`feature/x` @ `abc1234567`" in default and "a.txt, b/c.txt" in default and said == []
    rc = dataclasses.replace(rc, nudge_text="#{issue} {branch} {tip} {integration}: {files}")
    assert R.nudge_text(rc, row, said.append) == "#7 feature/x abc1234567 master: a.txt, b/c.txt"
    for bad in ("{nope}", "-x {issue}", "{", "{issue.real}", "{files[x]}", "Enter", "  "):
        said.clear()
        assert R.nudge_text(dataclasses.replace(rc, nudge_text=bad), row, said.append) == default and len(said) == 1
