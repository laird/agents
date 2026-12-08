"""merge train runner tests (train_run_gate.py): one gate's verdict: infra, flaky, red-base, signals and stop-gate, the gate command, empty landings.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import json
import os
import subprocess
import sys

import pytest

from train_run_fx import _abandoned_cleanly, fx, ISSUES_FILE, Path, R, sh, T, tips  # noqa: F401 - `fx` is the fixture


def test_a_flaky_red_is_regated_once_and_everyone_lands_with_the_limit_untouched(fx):
    # the gate re-ran the failing files on the same tree and they passed: nobody's red, the same set once more
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("flaky\n")
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 2 and fx.gates()[0] == fx.gates()[1]     # the SAME set, once more; never a bisection
    assert fx.dropped() == [] and cyc.returned_total == []
    assert all(fx.on_master(i) for i in range(4)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 4
    assert R.State(fx.rc()).limit() == 9                                 # the landing was green: the limit grew as after any green
    rows = [ln.split() for ln in (fx.state / "timings.log").read_text().splitlines()]
    assert any(r[:1] == ["batch"] and "aborted" in r and "flaky" in r for r in rows)   # the wasted pass is a flaky row, not a red


def test_two_flaky_reds_end_the_cycle_with_everyone_in_the_queue_unfaulted(fx):
    issues = fx.members(4)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("flaky\nflaky\n")
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 2            # never a third, never a bisect
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert cyc.returned_total == []
    assert R.State(fx.rc()).limit() == 8                 # a flaky red says nothing about the batch size
    note = fx.comments(report)
    assert "flaky red twice" in note and "t_flaky.test" in note and "file the flake" in note


def test_an_infrastructure_red_inside_a_bisection_is_not_the_red_a_later_return_cites(fx):
    # the set is red for a bad member; the first half's gate is refused as INFRASTRUCTURE, re-gated green; the bad
    # member is then red by inference and its return must cite the set's red, never the INFRASTRUCTURE line (#382)
    issues = fx.members(3, bad={2})
    (fx.state / "infra.script").write_text("pass\ninfra\n")
    code, _ = fx.run()
    assert code == 0
    gated = [ln.split("|")[1] for ln in (fx.state / "gate-env.log").read_text().splitlines()]
    assert len(gated) == 3 and gated[1] == gated[2] == ",".join(str(i) for i in issues[:2])   # the half: infra, then green
    assert [fx.on_master(i) for i in range(3)] == [True, True, False]
    assert fx.state_of(issues[2]) == "OPEN"
    returned = fx.comments(issues[2])
    assert "returned" in returned and "tests: 1 failed" in returned and "INFRASTRUCTURE" not in returned
    assert [d[0] for d in fx.dropped()] == [str(issues[2])]


def test_a_red_base_refusal_ends_the_cycle_with_everyone_in_the_queue_unfaulted_and_names_the_integration_branch(fx):
    issues = fx.members(4)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1            # never a re-gate, never a bisect: the same base fails the same way
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert R.State(fx.rc()).limit() == 8                 # a red base says nothing about the batch size
    note = fx.comments(report)
    assert "red `master`, not a member's" in note and "nobody dropped, held out or re-gated" in note
    assert "RED-BASE -- origin/master" in note and "Open or cite the issue for red `master`" in note
    assert all("returned:" not in fx.comments(i) for i in issues)


def test_a_red_base_gate_re_offers_a_member_dropped_earlier_for_the_same_failing_file(fx):
    # #516: a member returned for t_shared.test, later proved red on master alone, is offered again at its tip
    # without a re-bank and is told so; a drop that named another file stays.
    issues = fx.members(2)
    prior, other = fx.member(5), fx.member(6)
    cfg = fx.rc().cfg
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    tp, to = T.short_tip(cfg, "feature/m5"), T.short_tip(cfg, "feature/m6")
    (cfg.state_dir / "dropped.tsv").write_text(f"{prior}\t{tp}\t2026\tdefect\tt_shared.test\n{other}\t{to}\t2026\tdefect\tt_other.test\n")
    (fx.state / "infra.script").write_text("red-base\n")
    code, _ = fx.run()
    assert code == 0 and all(fx.state_of(i) == "OPEN" for i in issues)
    assert T.drops_left(cfg, prior, tp) == 0 and T.drops_left(cfg, other, to) == 1
    assert "re-offered at" in fx.comments(prior) and "re-offered at" not in fx.comments(other)


def test_a_return_records_the_failing_test_files_with_the_drop(fx):
    st = R.State(fx.rc())
    st.drop("7", "abc1234567", "the gate\tfailed", ["tests/a.test", "tests/b.test"])
    assert fx.dropped() == [["7", "abc1234567", fx.dropped()[0][2], "the gate failed", "tests/a.test tests/b.test"]]


def test_a_retest_that_proves_every_failing_file_red_on_the_base_is_a_red_base_whatever_the_gate_concluded(fx):
    """#7130 (train 253): the gate compared the two runs' named failures, found its own summary lines unequal (a wall
    time), called the red the change's and did not print the RED-BASE line; the per-file retest had said the file
    fails on master alone. The train reads the retest: nobody is returned, the limit stays, the report and the
    project's redBase hook name the files, the ledger's batch row carries cause red-integration."""
    issues = fx.members(3)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.train["hooks"] = {"redBase": 'printf "%s|%s|%s|%s\\n" "$AUTOCODER_TRAIN_BRANCH" "$AUTOCODER_RED_BASE_FILES" "$AUTOCODER_TRAIN_INTEGRATION" "$AUTOCODER_RED_BASE_LINE" >> "$FX_STATE/redbase.log"'}
    fx.write_config()
    (fx.state / "infra.script").write_text("retest-red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1            # no bisection, no re-gate
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(3))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 3
    assert all("returned:" not in fx.comments(i) for i in issues)
    st = R.State(fx.rc())
    assert st.limit() == 8 and st.batch()["history"][-1]["verdict"] == "red-base"
    note = fx.comments(report)
    assert "red `master`, not a member's" in note and "red base: t_shared.test" in note
    hook = (fx.state / "redbase.log").read_text().splitlines()
    assert len(hook) == 1 and hook[0].startswith("train/") and "|t_shared.test|master|red base: t_shared.test" in hook[0]
    rows = (fx.state / "timings.log").read_text()
    assert "--verdict red --cause red-integration" in rows


def test_a_retest_with_one_file_still_the_changes_is_the_changes_red_and_is_attributed_as_before(fx):
    issues = fx.members(1)
    (fx.state / "infra.script").write_text("retest-mixed\n")
    code, _ = fx.run()
    assert code == 0
    assert [d[0] for d in fx.dropped()] == [str(issues[0])] and "returned:" in fx.comments(issues[0])
    assert R.State(fx.rc()).batch()["history"][-1]["verdict"] == "red"


def test_retest_red_base_reads_only_a_unanimous_retest():
    red = "   a.test: fails on origin/master too (red base, not this change's)\n"
    own = "   b.test: passes on origin/master (this change's)\n"
    unnamed = "   c.test: not named on origin/master, whose run failed without naming a test file\n"
    assert R.retest_red_base(red + red) == ["a.test"]
    assert R.retest_red_base(red + own) == [] and R.retest_red_base(red + unnamed) == [] and R.retest_red_base("::error::x\n") == []
    assert R.red_base_files(red + "merge-to-integration: RED-BASE -- origin/master (c44669ae) fails alone too with the same 2 named failure(s) in a.test d.test: red master, not this change's.\n") == ["a.test", "d.test"]


def test_a_landing_on_a_red_base_publishes_and_says_the_red_is_the_integration_branchs(fx):
    issues = fx.members(3)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("land-red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert all(fx.on_master(i) for i in range(3)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 3
    note = fx.comments(report)
    assert "landed on a RED `master`" in note and "RED-BASE -- origin/master" in note and "not this train's" in note


def test_a_gate_ended_by_a_signal_is_abandoned_and_the_train_records_the_gate_end_it_could_not(fx):
    # #523 (was infra, re-gated once): a signal with no verdict line is abandoned; the cycle ends at once
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("killed\n")
    fx.run()
    _abandoned_cleanly(fx, issues, limit)
    events = [json.loads(ln) for ln in Path(os.environ["AUTOCODER_ISSUE_EVENTS"]).read_text().splitlines()]
    ends = [e for e in events if e["event"] == "gate-end"]
    assert len(ends) == 1 and ends[0]["issue"] == 0 and ends[0]["detail"]["outcome"] == "aborted"
    assert ends[0]["branch"].startswith("train/") and "signal" in ends[0]["detail"]["reason"] and ends[0]["detail"]["duration_s"] >= 0


def _signalled_members(fx, n=2):
    issues = fx.members(n)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(n)]
    return [{"issue": str(i), "branch": f"feature/m{k}", "tip": t} for k, (i, t) in enumerate(zip(issues, tips))]


def test_a_signalled_waiter_is_judged_red_from_the_gate_s_own_log(fx, tmp_path):
    # #517: the waiter was killed (exit -9) before it relayed the verdict; the gate's own log, named by the
    # wrapper's `gate launched` line, has its full rejection: the verdict is the gate's, not `infra`
    members = _signalled_members(fx)
    own = tmp_path / "own-gate.log"
    own.write_text("❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).\n"
                   "❌ origin/master passes alone, so this change broke it. NOT pushing.\n")
    cap = tmp_path / "capture.log"
    cap.write_text(f"gate launched: issue 0 pid 4242 log {own}\n⏳ waiting on the gate\n")
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    assert cyc.judge(-9, cap, members) == ("red", "❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).")
    # an ❌ line the gate wrote before it decided (killed during its base run) is not a verdict
    own.write_text("❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).\n")
    assert cyc.judge(-9, cap, members)[0] == "abandoned"
    # no own log at all: no verdict, abandoned (#523)
    cap.write_text("⏳ waiting on the gate\n")
    assert cyc.judge(-9, cap, members) == ("abandoned", "the gate ended by signal (exit -9) with no verdict")


def test_a_signalled_waiter_is_judged_green_from_the_gate_s_own_log_by_merge_launch_s_name(fx, tmp_path, monkeypatch):
    # #517: no `gate launched` line; the own log is merge-launch.sh's autocoder-merge-<repo-id>-<issue>.log, written
    # since the gate started. A `merged into` line counts only with the members' tips on the integration branch.
    monkeypatch.setenv("AUTOCODER_TMP", str(tmp_path / "merge-tmp"))
    (tmp_path / "merge-tmp").mkdir()
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.gate_t0 = __import__("time").time()
    own = tmp_path / "merge-tmp" / f"autocoder-merge-{cyc.repo_id}-0.log"
    cyc.gate_ident = ("train/t-1", "")
    own.write_text("Feature: train/t-1\n✅ Issue #0 merged into 'master' and verified: tests passed on the published tree 0123abcd.\n")
    cap = tmp_path / "capture.log"
    cap.write_text("⏳ waiting on the gate\n")
    assert cyc.judge(-9, cap, members)[0] == "abandoned"      # the members are not on master: a `merged into` alone is no landing
    sh("git", "checkout", "-q", "-B", "land", "origin/master", cwd=fx.work)
    for m in members:
        sh("git", "merge", "-q", "--no-edit", m["tip"], cwd=fx.work)
    sh("git", "push", "-q", "origin", "land:master", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    assert cyc.judge(-9, cap, members) == ("green", "")
    # a log of the same name that names another train is another gate's, never read
    cyc.gate_ident = ("train/t-2", "fedcba9876543210")
    assert cyc.gate_own_log("") is None
    cyc.gate_ident = ("train/t-1", "")
    # the same name written before this gate started is an earlier gate's log, never read
    os.utime(own, (cyc.gate_t0 - 600, cyc.gate_t0 - 600))
    assert cyc.gate_own_log("") is None


def test_a_gate_that_exits_1_with_no_verdict_line_is_abandoned_not_red(fx):
    # #523: stages printed, exit 1, no `::error::` / `❌` / landing line: no return comments, no second gate
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("noverdict\n")
    fx.run()
    _abandoned_cleanly(fx, issues, limit)


def test_a_real_error_line_with_exit_1_is_still_red(fx, tmp_path):
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cap = tmp_path / "capture.log"
    cap.write_text("stage: tests\n::error::tests: 1 failed\n")
    assert cyc.judge(1, cap, members) == ("red", "::error::tests: 1 failed")
    cap.write_text("stage: tests\n")
    assert cyc.judge(1, cap, members) == ("abandoned", "the gate exited 1 with no verdict line")


def test_stop_gate_marks_the_running_gate_abandoned_and_ends_its_process_group(fx):
    # #523: a coordinator stops a running gate; its early ❌ line is not read as a red, nobody is returned
    import threading, time as _t
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("hang\n")
    state = R.State(fx.rc())
    out = {}

    def stopper():
        deadline = _t.time() + 60
        while _t.time() < deadline and not ((fx.state / "hanging").exists() and (state.dir / R.GATE_PID).exists()):
            _t.sleep(0.1)
        if not (state.dir / R.GATE_PID).exists():
            out["res"] = (99, "the gate never started within 60s")
            return
        out["pid"] = int((state.dir / R.GATE_PID).read_text().split()[0])
        out["res"] = R.stop_gate(state, "plan was wrong", grace=5)

    th = threading.Thread(target=stopper)
    th.start()
    fx.run()
    th.join(70)
    assert out["res"][0] == 0, out["res"]
    _abandoned_cleanly(fx, issues, limit)
    with pytest.raises(ProcessLookupError):
        os.killpg(out["pid"], 0)                                      # the gate's whole group is gone (its sleep too)
    assert not (state.dir / R.GATE_STOP).exists() and not (state.dir / R.GATE_PID).exists()
    assert R.stop_gate(state, "again")[0] == 1                        # no gate running: refused, no marker left
    assert not (state.dir / R.GATE_STOP).exists()


def test_stop_gate_refuses_a_pidfile_whose_process_is_not_the_gate_it_recorded(fx):
    # #523 review: a daemon killed mid-gate leaves gate.pid behind; a later process reusing the pid (here: a live
    # group leader with a different start time) must never be signalled, and no marker is left
    state = R.State(fx.rc())
    state.dir.mkdir(parents=True, exist_ok=True)
    p = subprocess.Popen(["sleep", "30"], start_new_session=True)
    try:
        (state.dir / R.GATE_PID).write_text(f"{p.pid} not-its-start-time\n")
        code, msg = R.stop_gate(state, "x", grace=1)
        assert code == 1 and "not the gate" in msg and p.poll() is None
        assert not (state.dir / R.GATE_STOP).exists()
        (state.dir / R.GATE_PID).write_text(f"{p.pid}\n")          # no start time recorded: refused too
        assert R.stop_gate(state, "x", grace=1)[0] == 1 and p.poll() is None
        (state.dir / R.GATE_PID).write_text(f"{p.pid} {R._proc_start(p.pid)}\n")
        assert R.stop_gate(state, "x", grace=5)[0] == 0
        assert p.wait(10) is not None and (state.dir / R.GATE_STOP).exists()
    finally:
        if p.poll() is None:
            p.kill()


def test_a_stop_marker_from_an_earlier_gate_is_never_read(fx, tmp_path):
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.state.dir.mkdir(parents=True, exist_ok=True)
    R._write_json(cyc.state.dir / R.GATE_STOP, {"reason": "old"})
    cyc.gate_t0 = __import__("time").time() + 600                     # this gate started after the marker
    cap = tmp_path / "capture.log"
    cap.write_text("::error::tests: 1 failed\n")
    assert cyc.judge(1, cap, members)[0] == "red"
    assert not (cyc.state.dir / R.GATE_STOP).exists()                  # removed unread
    R._write_json(cyc.state.dir / R.GATE_STOP, {"reason": "manager: host needed"})
    cyc.gate_t0 = __import__("time").time() - 5
    assert cyc.judge(1, cap, members) == ("abandoned", "stopped from outside: manager: host needed")


def test_a_gate_that_recorded_its_own_end_gets_no_second_gate_end_from_the_train(fx):
    fx.members(2)
    (fx.state / "infra.script").write_text("infra\n")
    fx.run()
    events = [json.loads(ln) for ln in Path(os.environ["AUTOCODER_ISSUE_EVENTS"]).read_text().splitlines()]
    assert [e["detail"]["outcome"] for e in events if e["event"] == "gate-end"] == ["escalated"]


def test_the_gate_command_defaults_to_the_plugin_gate_contract(fx):
    fx.train.pop("gate")
    fx.train.update(gateIssue="42", testCmd="make test")
    fx.write_config()
    cmd = R.Cycle(fx.rc(), log=lambda m: None).gate_command("train/x", "abc123")
    assert "merge-to-integration.sh" in cmd and "--feature train/x" in cmd and "--feature-sha abc123" in cmd
    assert "--issue 42" in cmd and "--integration master" in cmd and "--test-cmd 'make test'" in cmd


def test_the_gate_budget_leaves_undecided_members_in_the_queue(fx):
    issues = fx.members(8, bad={0})
    fx.train["maxGates"] = 2
    fx.write_config()
    fx.run()
    assert len(fx.gates()) <= 3 and fx.dropped() == []             # nobody faulted for want of budget
    assert any(fx.state_of(i) == "OPEN" for i in issues)


# ── an empty landing is terminal: nothing to land, nobody bisected ──────────────────────
def gen_member(fx, n, paths):
    """A READY issue whose branch changes only <paths> (generated files on master)."""
    name = f"feature/g{n}"
    sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=fx.work)
    for p in paths:
        (fx.work / p).write_text(f"edited by g{n}\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"gen work {n}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"g{n}", "--body", "", "--label", "ready-for-review", cwd=fx.work)
    issue = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `{name}`", cwd=fx.work)
    return issue


def generated_on_master(fx, attrs=True):
    """gen/a.txt and gen/b.txt on master, merged by the `regen` driver when <attrs>, and a regenerate hook
    that puts them back from the base (what a project's regeneration does to a hand edit of a generated file)."""
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    (fx.work / "gen").mkdir(exist_ok=True)
    (fx.work / "gen/a.txt").write_text("generated\n")
    (fx.work / "gen/b.txt").write_text("generated\n")
    if attrs:
        (fx.work / ".gitattributes").write_text("gen/* merge=regen\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "generated files", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    hook = fx.root / "regen.sh"
    hook.write_text("#!/bin/bash\ngit checkout -q \"$AUTOCODER_TRAIN_BASE\" -- gen/\n")
    fx.train["hooks"] = {**fx.train.get("hooks", {}), "regenerate": f"bash {hook}"}
    fx.write_config()


def test_an_empty_rebase_ends_the_train_as_nothing_to_land_without_a_bisect(fx):
    generated_on_master(fx, attrs=False)          # not classified at the queue: the gate is where it shows
    issues = [gen_member(fx, 0, ["gen/a.txt"]), gen_member(fx, 1, ["gen/b.txt"])]
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 1 and fx.gates()[0] == []          # one gate, of a tree with no change; never a second
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 2       # nothing closed
    assert all("landed nothing (regenerate-only or already on the integration branch)" in fx.comments(i) for i in issues)
    assert all("not bisected" in fx.comments(i) for i in issues)
    assert sorted(d[0] for d in fx.dropped()) == sorted(str(i) for i in issues)
    assert all(d[3].startswith("landed nothing") for d in fx.dropped())
    assert R.State(fx.rc()).limit() == 8                           # an empty landing says nothing about the batch size
    assert cyc.returned_total == [] and cyc.landed_total == []
    rows = [ln.split() for ln in (fx.state / "timings.log").read_text().splitlines()]
    assert any(r[:1] == ["batch"] and "aborted" in r and "other" in r for r in rows)
    # the queue never offers these tips again: a train dropped them
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert {q[i]["state"] for i in issues} == {"train-dropped"}
    # and a second cycle plans nothing and gates nothing
    fx.run()
    assert len(fx.gates()) == 1


def test_an_empty_half_in_a_bisection_puts_the_other_half_red_by_inference(fx):
    generated_on_master(fx, attrs=False)
    g = [gen_member(fx, 0, ["gen/a.txt"]), gen_member(fx, 1, ["gen/b.txt"])]
    bad = fx.member(2, bad=True)
    fx.run()
    gates = fx.gates()
    assert gates[0] and gates[1] == []                             # the set is red; the first half (the two gen members) is empty
    assert fx.state_of(bad) == "OPEN" and "returned" in fx.comments(bad)
    assert {d[0]: d[3].split(" (")[0].split(" with")[0] for d in fx.dropped()} == {str(g[0]): "landed nothing", str(g[1]): "landed nothing", str(bad): "the gate failed"}
    assert len(gates) == 2                                         # the bad member alone is red by inference, no third gate


def test_a_regenerate_only_item_is_told_once_per_tip_and_never_planned(fx):
    fx.train["regeneratedMergeDrivers"] = ["regen"]
    fx.train["regeneratedAdvice"] = "Change the source and regenerate."
    generated_on_master(fx)
    gen = gen_member(fx, 0, ["gen/a.txt"])
    ok = fx.member(1)
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]   # the gen member is not in the train
    assert fx.on_master(1) and fx.state_of(ok) == "CLOSED" and fx.state_of(gen) == "OPEN"
    told = fx.comments(gen)
    assert told.count("regenerate-only") == 1 and "`gen/a.txt`" in told and "Change the source and regenerate." in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(gen).count("regenerate-only") == 1 and len(fx.gates()) == 1
    assert fx.dropped() == []                                      # never trained, so never dropped: the queue state keeps it out
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert q[gen]["state"] == "regenerate-only"


def test_a_gate_s_own_log_is_kept_per_gate_and_a_red_keeps_that_one(fx, tmp_path):
    # a consumer's detached gate writes ONE log that its next gate overwrites: the train copies it beside the
    # capture per gate, names the copy in the verdict line, and the red log it keeps is that copy
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    own = tmp_path / "own-gate.log"
    own.write_text("stage output of gate one\n❌ Tests fail on the integrated tree 73ed0986.\n")
    cap = fx.rc().gate_log_dir / "train-20260101T000000Z-1-g1.log"
    cap.parent.mkdir(parents=True, exist_ok=True)
    cap.write_text(f"gate launched: issue 0 pid 4242 log {own}\n⏳ waiting on the gate\n")
    kept = cyc.keep_own_log(cap)
    assert kept.name == "train-20260101T000000Z-1-g1.own.log" and "stage output of gate one" in kept.read_text()
    own.write_text("the next gate overwrote the log\n")                 # the consumer's file is reused
    assert "stage output of gate one" in kept.read_text()               # the copy is not
    red = cyc.keep_log(kept, "train/20260101T000000Z-1")
    assert red.name == "train-20260101T000000Z-1.red.log" and "stage output of gate one" in red.read_text()
    # no own log: the capture is the log that holds the run
    cap2 = cap.with_name("train-20260101T000000Z-1-g2.log")
    cap2.write_text("everything is here\n")
    assert cyc.keep_own_log(cap2) == cap2


def test_the_verdict_line_names_the_gate_log(fx):
    fx.members(2, bad={1})
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.run()
    verdicts = [m for m in logs if ": gate " in m]
    assert verdicts and all("; log " in m for m in verdicts)
    named = [Path(m.rsplit("; log ", 1)[1]) for m in verdicts]
    assert all(p.is_file() for p in named)


def test_train_logs_are_pruned_by_count_and_the_cited_red_is_kept(fx):
    fx.rc().gate_log_dir.mkdir(parents=True, exist_ok=True)
    fx.train["logKeep"] = 10
    fx.write_config()
    d = fx.rc().gate_log_dir
    for i in range(14):
        p = d / f"train-20260101T0000{i:02d}Z-1-g1.log"
        p.write_text("x\n")
        os.utime(p, (1000 + i, 1000 + i))
    cited = d / "train-20260101T000000Z-1.red.log"
    cited.write_text("the red\n")
    os.utime(cited, (1, 1))                                              # the oldest of all
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"lastRed": {"log": str(cited)}}
    cyc.prune_logs()
    left = sorted(p.name for p in d.glob("train-*.log"))
    assert len(left) == 11 and cited.name in left                        # the newest 10, plus the cited red
    assert "train-20260101T000013Z-1-g1.log" in left and "train-20260101T000003Z-1-g1.log" not in left
