"""merge train runner tests (train_run_ci.py): a red master's hold, its hotfix and the integration branch's CI verdict on the lifted tip.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import json
import os
import sys

import pytest

from train_run_fx import fx, ISSUES_FILE, R, sh, T  # noqa: F401 - `fx` is the fixture


def test_while_a_red_master_is_open_a_cycle_lands_only_the_hotfix_and_the_hold_lifts_when_the_red_closes(fx):
    """#7179 (ask 4): a red tracker state, one ordinary READY and one hotfix: only the hotfix lands; the ordinary member
    is told `held: red master #N` once and stays in the queue unfaulted; after the red closes, the next cycle lands it."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12", "--body", "", "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    hot = fx.member(1, labels=("hotfix",))
    code, _ = fx.run()
    assert code == 0
    assert fx.on_master(1) and not fx.on_master(0)
    assert [fx.state_of(hot), fx.state_of(ordinary)] == ["CLOSED", "OPEN"]
    assert fx.dropped() == []
    note = fx.comments(ordinary)
    assert f"held: red master #{red}" in note and "returned:" not in note
    code, _ = fx.run()                                    # a second cycle while the red is open: told once, still held
    assert not fx.on_master(0) and fx.comments(ordinary).count("held: red master") == 1
    sh(sys.executable, str(ISSUES_FILE), "close", str(red), "--comment", "fixed", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"


def test_release_on_landed_lifts_the_hold_on_the_next_cycle_once_the_hotfix_gate_was_green(fx):
    """#428: the first cycle still holds the ordinary READY (the fix is not on the tip yet) and lands only the
    hotfix. The next cycle sees that commit on the tip with a green gate log, logs the lift naming the sha,
    and lands the ordinary member without the red issue closing."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.train["redHold"] = {"releaseOn": "landed"}
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12", "--body", "", "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    hot = fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{red}")
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert [fx.state_of(hot), fx.state_of(ordinary)] == ["CLOSED", "OPEN"]
    assert not any(ln.startswith("hold lifted:") for ln in logs)
    logs.clear()
    code, _ = cyc.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"
    lifted = [ln for ln in logs if ln.startswith("hold lifted: fix landed ") and ln.endswith("(CI verdict pending)")]
    assert len(lifted) == 1
    sha = lifted[0].split("fix landed ", 1)[1].split(" ", 1)[0]
    subjects = sh("git", "log", "-n", "20", "--format=%H %s", "origin/master", cwd=fx.work).stdout
    assert f"{sha} hotfix/m1: fix #{red}" in subjects


def _ci_gh(fx, runs):
    """A `gh` that prints `runs` for `run list` and fails anything else. Returns the saved PATH."""
    bindir = fx.root / "bin"
    bindir.mkdir(exist_ok=True)
    (fx.state / "ci-runs.json").write_text(json.dumps(runs))
    (bindir / "gh").write_text(
        "#!/bin/bash\n"
        "if [ \"$1\" = run ] && [ \"$2\" = list ]; then cat \"$FX_STATE/ci-runs.json\"; exit 0; fi\n"
        "echo \"unexpected gh $*\" >&2; exit 1\n")
    os.chmod(bindir / "gh", 0o755)
    saved = os.environ.get("PATH", "")
    os.environ["PATH"] = str(bindir) + os.pathsep + saved
    return saved


def _lifted_red(fx, *, close_on_green=None, body=""):
    """One cycle lands the hotfix and leaves the ordinary READY held, then lifted on the next plan (#428)."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    hold = {"releaseOn": "landed"}
    if close_on_green is not None:
        hold["closeOnGreenCi"] = close_on_green
    fx.train["redHold"] = hold
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12",
           "--body", body, "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{red}")
    code, _ = R.Cycle(fx.rc(), log=lambda m: None).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    return red, ordinary


def _tick(fx, runs):
    saved = _ci_gh(fx, runs)
    logs = []
    try:
        verdict = R.Daemon(fx.rc(), log=logs.append, interval=0, once=True, sleep=lambda s: None).tick()
    finally:
        os.environ["PATH"] = saved
    return verdict, logs


def test_no_ci_verdict_yet_leaves_the_lifted_hold_up_and_the_ordinary_member_lands(fx):
    """#429: a run still in progress is not a verdict. The lift stands and the daemon plans the queue."""
    red, ordinary = _lifted_red(fx)
    verdict, logs = _tick(fx, [{"databaseId": 42, "conclusion": "", "name": "CI", "status": "in_progress", "headBranch": "master"}])
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(ordinary) == "CLOSED" and fx.state_of(red) == "OPEN"
    assert any("CI verdict pending" in ln for ln in logs)
    assert not any(ln.startswith("hold back:") for ln in logs)


def test_a_red_ci_verdict_on_the_lifted_tip_puts_the_hold_back(fx):
    """#429: a red run on the fix tip (the red names no job, so every run counts) re-holds the queue."""
    red, ordinary = _lifted_red(fx)
    runs = [{"databaseId": 42, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle"
    assert not fx.on_master(0) and fx.state_of(ordinary) == "OPEN" and fx.state_of(red) == "OPEN"
    assert any(ln.startswith("hold back: CI red on ") and "(run 42)" in ln for ln in logs)
    rows = T.plan_queue(fx.rc().cfg)
    assert rows and {r["issue"]: r["state"] for r in rows}[ordinary] == "held"
    assert "hold back: CI red on " in T.status_line(rows, when="W") and "(run 42)" in T.status_line(rows, when="W")
    held = next(r for r in rows if r["issue"] == ordinary)
    assert "until CI on that landed tip is green" in held["note"]


def test_a_completed_red_run_puts_the_hold_back_while_another_run_is_still_going(fx):
    """A sibling workflow still in progress must not hide a completed red (#429)."""
    red, ordinary = _lifted_red(fx)
    runs = [
        {"databaseId": 42, "conclusion": "failure", "name": "test", "status": "completed", "headBranch": "master"},
        {"databaseId": 43, "conclusion": "", "name": "deploy", "status": "in_progress", "headBranch": "master"},
    ]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert any("(run 42)" in ln and ln.startswith("hold back:") for ln in logs)


def test_a_later_named_job_still_red_puts_the_hold_back(fx):
    """ci-watch names every failed job. A green first job must not close the issue while a later one is red."""
    red, ordinary = _lifted_red(fx, close_on_green=True, body="job `unit`\njob `lint`\n")
    runs = [{"databaseId": 11, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "unit", "status": "completed", "conclusion": "success"},
                      {"name": "lint", "status": "completed", "conclusion": "failure"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN" and fx.state_of(ordinary) == "OPEN"
    assert any("job `lint`" in ln for ln in logs)
    assert "run 11" not in fx.comments(red)


def test_a_red_ci_on_a_different_job_does_not_put_the_hold_back(fx):
    """The red names `unit`. A red `lint` with `unit` green is not that job, so the lift stands (#429)."""
    red, ordinary = _lifted_red(fx, body="ci-job: unit\n")
    runs = [{"databaseId": 9, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "lint", "status": "completed", "conclusion": "failure"},
                      {"name": "unit", "status": "completed", "conclusion": "success"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert not any(ln.startswith("hold back:") for ln in logs)
    assert any("stays open (closeOnGreenCi false)" in ln for ln in logs)


def test_a_red_ci_on_the_job_the_red_named_puts_the_hold_back(fx):
    red, ordinary = _lifted_red(fx, body="ci-job: unit\n")
    runs = [{"databaseId": 11, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "lint", "status": "completed", "conclusion": "success"},
                      {"name": "unit", "status": "completed", "conclusion": "failure"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert any("(run 11, job `unit`)" in ln for ln in logs)
    assert "job `unit`" in T.status_line(T.plan_queue(fx.rc().cfg), when="W")


def test_a_green_ci_verdict_leaves_the_tracking_issue_open_by_default(fx):
    red, ordinary = _lifted_red(fx)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert "run 77" not in fx.comments(red)
    assert any("stays open (closeOnGreenCi false)" in ln for ln in logs)
    fx.member(2)   # a READY that arrives after the verdict: the status line must not still say pending
    line = T.status_line(T.plan_queue(fx.rc().cfg), when="W")
    assert "CI green, run 77" in line and "CI verdict pending" not in line


def test_a_green_ci_verdict_closes_the_tracking_issue_when_close_on_green_ci_is_set(fx):
    red, ordinary = _lifted_red(fx, close_on_green=True)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.state_of(red) == "CLOSED" and "run 77" in fx.comments(red) and "`CI`" in fx.comments(red)
    assert any(f"closed #{red}" in ln for ln in logs)


def _two_reds_one_hotfix(fx, *, close_on_green=True, bodies=("", "")):
    """Two open reds whose hotfix commit cites both, so they share one lifted sha."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.train["redHold"] = {"releaseOn": "landed", "closeOnGreenCi": close_on_green}
    fx.write_config()
    reds = []
    for name, body in zip(("a", "b"), bodies):
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"Red master: tests/{name}.test.ts fails at abcdef12",
               "--body", body, "--label", "P0", "--label", "bug", cwd=fx.work)
        reds.append(json.loads(r.stdout)["number"])
    ordinary = fx.member(0)
    fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{reds[0]} #{reds[1]}")
    code, _ = R.Cycle(fx.rc(), log=lambda m: None).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert fx.state_of(reds[0]) == "OPEN" and fx.state_of(reds[1]) == "OPEN"
    return reds[0], reds[1], ordinary


def test_a_green_ci_closes_every_red_the_hotfix_cites(fx):
    """One sha, two open reds. Recording the verdict on the first must not skip the second (#429)."""
    red_a, red_b, ordinary = _two_reds_one_hotfix(fx)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned" and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"
    assert fx.state_of(red_a) == "CLOSED" and fx.state_of(red_b) == "CLOSED"
    assert "run 77" in fx.comments(red_a) and "run 77" in fx.comments(red_b)
    assert any(f"closed #{red_a}" in ln for ln in logs) and any(f"closed #{red_b}" in ln for ln in logs)


def test_a_failed_close_is_retried_for_the_red_a_sibling_already_recorded(fx, monkeypatch):
    """A sibling's success record must not mark the sha judged while this red's close did not land."""
    red_a, red_b, _ordinary = _two_reds_one_hotfix(fx)
    real = R.Reporter.say

    def flaky(self, issue, body, close=False):
        if close and int(issue) == red_a and not getattr(flaky, "tripped", False):
            flaky.tripped = True
            return False
        return real(self, issue, body, close=close)

    monkeypatch.setattr(R.Reporter, "say", flaky)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    _tick(fx, runs)
    assert fx.state_of(red_a) == "OPEN" and fx.state_of(red_b) == "CLOSED"
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle"  # the ordinary member already landed; the retry is the watch, not a new cycle
    assert fx.state_of(red_a) == "CLOSED" and "run 77" in fx.comments(red_a)
    assert any(f"closed #{red_a}" in ln for ln in logs)


def test_a_skipped_or_cancelled_sibling_run_does_not_hide_a_green_verdict(fx):
    """A completed success plus a skipped or cancelled run is green (ci-watch.sh). It must close."""
    red, _ordinary = _lifted_red(fx, close_on_green=True)
    runs = [
        {"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"},
        {"databaseId": 78, "conclusion": "skipped", "name": "deploy", "status": "completed", "headBranch": "master"},
        {"databaseId": 79, "conclusion": "cancelled", "name": "again", "status": "completed", "headBranch": "master"},
    ]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned" and fx.state_of(red) == "CLOSED"
    assert "run 77" in fx.comments(red) and any(f"closed #{red}" in ln for ln in logs)


def test_a_green_named_job_closes_that_red_while_its_siblings_job_stays_red(fx):
    """Two reds, one sha. The red job re-holds; the green job still closes and does not lift the other."""
    red_unit, red_lint, ordinary = _two_reds_one_hotfix(fx, bodies=("ci-job: unit\n", "ci-job: lint\n"))
    runs = [{"databaseId": 11, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "unit", "status": "completed", "conclusion": "failure"},
                      {"name": "lint", "status": "completed", "conclusion": "success"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(ordinary) == "OPEN"
    assert fx.state_of(red_unit) == "OPEN" and fx.state_of(red_lint) == "CLOSED"
    assert "run 11" in fx.comments(red_lint) and "run 11" not in fx.comments(red_unit)
    assert any("job `unit`" in ln for ln in logs) and any(f"closed #{red_lint}" in ln for ln in logs)


def test_close_on_green_ci_must_be_a_bool(fx):
    fx.train["redHold"] = {"releaseOn": "landed", "closeOnGreenCi": "yes"}
    fx.write_config()
    with pytest.raises(SystemExit, match="closeOnGreenCi"):
        T.load_config(fx.work)
    fx.train["redHold"] = {"releaseOn": "landed"}
    fx.write_config()
    assert T.load_config(fx.work).close_on_green_ci is False
