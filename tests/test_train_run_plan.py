"""merge train runner tests (train_run_plan.py): a cycle's spine: withdrawn and held members, the plan's rows, adaptive batch size, lease and preflight, timings, the READY's tip, the fill wait.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

import pytest

from train_run_fx import (  # noqa: F401 - `fx` is the fixture
    _batch_rows, _events, _fake_nudge, _five, _launched_issues, _reattach_fixture, _withdraw_after_plan, CLI, Fx,
    fx, nudge_env, ISSUES_FILE, land_sibling, named_member, Path, R, RED_ONE_FILE, sh, T, tips,
)


def test_a_ready_withdrawn_between_list_and_launch_is_not_gated_and_its_tip_is_taken_again(fx, monkeypatch):
    issues = fx.members(3)
    real = _withdraw_after_plan(fx, monkeypatch, [issues[1]])
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0 and len(fx.gates()) == 1
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)   # the others still gate and land
    assert any(f"#{issues[1]} feature/m1: withdrawn between list and launch (label `ready-for-review` removed)" in ln for ln in logs)
    assert str(issues[1]) not in _launched_issues(fx)                    # no "launched at this tip" marker
    assert all(d[0] != str(issues[1]) for d in fx.dropped())             # nor a drop at this tip
    # re-banked at the same tip, it is planned again, not refused as launched or dropped
    monkeypatch.setattr(T, "plan_train", real)
    sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--add-label", "ready-for-review", cwd=fx.work)
    q = {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}
    assert q[issues[1]] == "queue"
    code, _ = fx.run()
    assert code == 0 and fx.on_master(1)


def test_a_withdrawn_member_is_left_out_of_the_bisection_after_a_red_first_gate(fx, monkeypatch):
    issues = fx.members(4, bad=(0,))
    _withdraw_after_plan(fx, monkeypatch, [issues[1]])
    code, cyc = fx.run()
    assert code == 0
    assert not any("files/m1.txt" in g for g in fx.gates())        # never in any gate, bisection included
    assert not fx.on_master(1) and fx.on_master(2) and fx.on_master(3) and not fx.on_master(0)
    assert str(issues[1]) not in cyc.returned_total and str(issues[1]) not in _launched_issues(fx)
    assert all(d[0] != str(issues[1]) for d in fx.dropped())
    assert R.State(fx.rc()).batch()["history"][-1]["size"] == 3    # the set gated, not the set planned


def _hold(fx, issue, reason="coordinator hold"):
    p = fx.rc().cfg.overrides
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(p, "a") as f:
        f.write(f"hold {issue} {reason}\n")


def test_a_hold_written_after_a_red_first_gate_keeps_the_member_out_of_the_retrain_of_the_rest(fx, monkeypatch):
    # #524: the red names m0 and returns it; a hold for m2 lands before the rest is re-trained. The re-train gates
    # m1 and m3 only, and m2 waits in the queue at its tip: not gated, not dropped, not marked launched
    issues = fx.members(4, bad={0})
    (fx.state / "name-path").write_text("")
    real = R.Cycle._return_to_owner

    def return_then_hold(self, m, *a, **kw):
        real(self, m, *a, **kw)
        _hold(fx, issues[2])

    monkeypatch.setattr(R.Cycle, "_return_to_owner", return_then_hold)
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0
    gates = fx.gates()
    assert len(gates) == 2 and sorted(gates[1]) == ["files/m1.txt", "files/m3.txt"]
    assert fx.on_master(1) and fx.on_master(3) and not fx.on_master(2)
    assert any(f"#{issues[2]} feature/m2: held during the cycle (coordinator hold); not gated" in ln for ln in logs)
    assert str(issues[2]) not in _launched_issues(fx) and all(d[0] != str(issues[2]) for d in fx.dropped())
    assert {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}[issues[2]] == "hold"


def test_a_ready_label_removed_before_an_infra_regate_drops_the_member_from_the_regate(fx, monkeypatch):
    # #524: the first gate is an infrastructure red; m1's READY comes off before the re-gate, which leaves it out
    issues = fx.members(3)
    (fx.state / "infra.script").write_text("infra\n")
    real = R.Cycle.run_gate

    def gate_then_withdraw(self, *a, **kw):
        out = real(self, *a, **kw)
        if self.gates == 1:
            sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--remove-label", "ready-for-review", cwd=fx.work)
        return out

    monkeypatch.setattr(R.Cycle, "run_gate", gate_then_withdraw)
    code, _ = fx.run()
    assert code == 0
    gates = fx.gates()
    assert len(gates) == 2 and "files/m1.txt" in gates[0] and sorted(gates[1]) == ["files/m0.txt", "files/m2.txt"]
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)


def test_a_member_held_during_a_red_retrain_is_not_bisected_or_returned(fx, monkeypatch, tmp_path):
    # #524 review: the re-train of the rest leaves out a member held since the plan; when that re-train is red, the
    # bisection that follows must not put the held member back into a gate
    members = [{**m, "status": "planned"} for m in _five(fx)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members}
    red_log = tmp_path / "red.log"
    red_log.write_text(RED_ONE_FILE)
    cyc.record["lastRed"] = {"train": "train/x", "line": "::error::vitest: 1 failed", "log": str(red_log)}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: (returned.append(m["issue"]), m.update(status="returned")))

    def fake_gate(ms, first=False, replan=False, tips=False):
        if replan and members[0]["status"] != "held":
            members[0]["status"] = "held"                            # what refresh_members does to a held member
            ms = [m for m in ms if m is not members[0]]
            gated.append([m["issue"] for m in ms])
            return "red"
        gated.append([m["issue"] for m in ms])
        return "green"

    monkeypatch.setattr(cyc, "gate_set", fake_gate)
    cyc.bisect_or_attribute(members)
    assert returned[0] == "102"                                    # the direct hit, returned first
    others = {"101", "102", "103", "104"}                          # every member but the held #100
    assert set().union(*map(set, gated)) <= others and set(returned) <= others


def test_refresh_members_drops_held_and_withdrawn_members_and_puts_a_new_first_row_ahead(fx):
    issues = fx.members(4)
    members = [{"issue": str(i), "branch": f"feature/m{k}", "tip": "0" * 40, "status": "planned"} for k, i in enumerate(issues)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members}
    _hold(fx, issues[0])
    with open(fx.rc().cfg.overrides, "a") as f:
        f.write(f"first {issues[3]}\n")
    sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--remove-label", "ready-for-review", cwd=fx.work)
    kept = cyc.refresh_members(members)
    assert [m["issue"] for m in kept] == [str(issues[3]), str(issues[2])]
    assert members[0]["status"] == "held" and members[1]["status"] == "withdrawn"


def _rebank(fx, n, files, ready=True):
    """The owner of feature/m<n> pushes a fix (writes `files`, a None value deletes the path) and, with `ready`,
    posts a newer READY; returns the new tip."""
    name = f"feature/m{n}"
    sh("git", "checkout", "-q", name, cwd=fx.work)
    sh("git", "reset", "-q", "--hard", f"origin/{name}", cwd=fx.work)
    for path, text in files.items():
        if text is None:
            sh("git", "rm", "-q", path, cwd=fx.work)
        else:
            (fx.work / path).parent.mkdir(parents=True, exist_ok=True)
            (fx.work / path).write_text(text)
            sh("git", "add", path, cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"fix {n}", cwd=fx.work)
    sh("git", "push", "-q", "origin", name, cwd=fx.work)
    tip = sh("git", "rev-parse", "HEAD", cwd=fx.work).stdout.strip()
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    return tip


def _ready(fx, issue, n):
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `feature/m{n}`", cwd=fx.work)


OLD_READY = "2000-01-01T00:00:00Z"   # the file backend stamps comments to the minute: the plan's READY is made older


def test_a_re_planned_gate_leaves_out_a_member_superseded_by_a_newer_ready_at_another_tip(fx):
    # #628: before a re-planned gate, each member's newest READY is read again. m0's owner pushed a fix and posted
    # READY: superseded, left out, no launched marker. m1 was pushed to with no new READY, and m2 was re-banked at
    # the train's own tip: both are gated as planned. Without `superseded` (the first set) nothing is re-read.
    issues = fx.members(3)
    old = tips(fx, 3)
    members = [{"issue": str(i), "branch": f"feature/m{k}", "tip": old[k], "status": "planned", "readyAt": OLD_READY}
               for k, i in enumerate(issues)]
    cfg = fx.rc().cfg                                             # m1's plan took the READY it still has
    members[1]["readyAt"] = T.ledger_ts(T.pick_ready(cfg, T.read_item(cfg, issues[1])[0], issues[1])["createdAt"])
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.record = {"members": members}
    new = _rebank(fx, 0, {"files/m0.txt": "fixed\n"})
    _ready(fx, issues[0], 0)
    _rebank(fx, 1, {"files/m1.txt": "wip\n"}, ready=False)
    _ready(fx, issues[2], 2)
    assert [m["issue"] for m in cyc.refresh_members(list(members))] == [str(i) for i in issues]
    kept = cyc.refresh_members(list(members), superseded=True)
    assert [m["issue"] for m in kept] == [str(issues[1]), str(issues[2])]
    assert members[0]["status"] == "superseded" and R.Cycle.still_in(members) == members[1:]
    assert any(f"#{issues[0]} feature/m0: superseded by a newer READY" in ln and new[:10] in ln and old[0][:10] in ln for ln in logs)
    assert str(issues[0]) not in _launched_issues(fx) and all(d[0] != str(issues[0]) for d in fx.dropped())


def test_the_tail_gate_skips_a_member_whose_owner_posted_a_newer_ready_and_the_next_plan_lands_it(fx, monkeypatch):
    # #628: m2's defect fails a contract test that prints the registry (m0 and m1), so m0 and m1 are suspects; each
    # is green alone and lands. Meanwhile m2's owner fixed it and posted a newer READY: the tail gate ("the
    # member(s) nobody named") does not re-gate the known-red train tip, and the next cycle lands the new one.
    issues = [fx.member(0), fx.member(1), fx.member(2, bad=True)]
    (fx.state / "combo").write_text("files/m2.txt bad/m2.txt\n")
    (fx.state / "registry").write_text("files/m0.txt files/m1.txt\n")
    real_queue, real_gate = T.plan_queue, R.Cycle.run_gate
    monkeypatch.setattr(T, "plan_queue", lambda *a, **kw: [{**r, "readyAt": OLD_READY} for r in real_queue(*a, **kw)])

    def gate_then_rebank(self, *a, **kw):
        out = real_gate(self, *a, **kw)
        if self.gates == 2:   # after m0's gate alone: m2's owner fixes the defect and re-banks
            _rebank(fx, 2, {"bad/m2.txt": None})
            _ready(fx, issues[2], 2)
        return out

    monkeypatch.setattr(R.Cycle, "run_gate", gate_then_rebank)
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0
    assert len(fx.gates()) == 3                                   # the train, m0 alone, m1 alone: no tail gate
    assert fx.on_master(0) and fx.on_master(1) and not fx.on_master(2)
    assert any(f"#{issues[2]} feature/m2: superseded by a newer READY" in ln for ln in logs)
    assert fx.state_of(issues[2]) == "OPEN"
    assert fx.comments(issues[2]).splitlines()[-1] == "READY on `feature/m2`"   # the owner's READY is the last word
    assert all(d[0] != str(issues[2]) for d in fx.dropped())
    code, _ = fx.run()
    assert code == 0 and fx.on_master(2) and len(fx.gates()) == 4


def test_a_member_returned_for_a_conflict_at_the_first_assembly_is_not_bisected_or_returned_again(fx, monkeypatch):
    """#521: a member the first assembly returned (a conflict the plan's merge check did not see) is out of the cycle:
    a red first gate's bisection never re-assembles it, so it is returned once, not once per half that held it."""
    issues = fx.members(4, bad=(0,))
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tip = T.git(fx.work, "rev-parse", "origin/feature/m1").stdout.strip()
    real = T.merge_into

    def conflict_at_assembly(cfg, scratch, ref, message=None, phase="plan"):
        if phase == "assemble" and ref == tip:
            return "conflict", "files/m1.txt"
        return real(cfg, scratch, ref, message=message, phase=phase)

    monkeypatch.setattr(T, "merge_into", conflict_at_assembly)
    code, cyc = fx.run()
    assert code == 0
    assert cyc.returned_total.count(str(issues[1])) == 1             # returned at assembly, and only then
    assert not any("files/m1.txt" in g for g in fx.gates())
    assert fx.comments(issues[1]).count("returned:") == 1
    assert fx.on_master(2) and fx.on_master(3) and not fx.on_master(0)
    assert R.State(fx.rc()).batch()["history"][-1]["size"] == 3      # the set gated


def test_a_first_set_every_member_of_which_conflicts_at_assembly_gates_nothing_and_keeps_the_limit(fx, monkeypatch):
    """#522: when the first assembly returns every member for a conflict, no gate ran: the batch is not green and the
    limit stays where it was; each member is returned once."""
    issues = fx.members(2)
    real = T.merge_into

    def conflict_at_assembly(cfg, scratch, ref, message=None, phase="plan"):
        if phase == "assemble":
            return "conflict", "files/x.txt"
        return real(cfg, scratch, ref, message=message, phase=phase)

    monkeypatch.setattr(T, "merge_into", conflict_at_assembly)
    before = R.State(fx.rc()).limit()
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and fx.gates() == []
    assert sorted(cyc.returned_total) == sorted(str(i) for i in issues)
    assert any("every planned member conflicted at assembly" in ln for ln in logs)
    assert R.State(fx.rc()).limit() == before
    assert R.State(fx.rc()).batch()["history"][-1]["verdict"] == "conflicted"


def test_a_train_every_member_of_which_was_withdrawn_gates_nothing_and_keeps_the_limit(fx, monkeypatch):
    issues = fx.members(2)
    _withdraw_after_plan(fx, monkeypatch, issues)
    before = R.State(fx.rc()).limit()
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0 and fx.gates() == []
    assert any("every planned member was held or withdrawn between list and launch" in ln for ln in logs)
    assert R.State(fx.rc()).limit() == before and _launched_issues(fx) == set()


def test_a_closed_item_is_withdrawn_and_a_tracker_that_cannot_answer_keeps_it(fx, monkeypatch):
    issue = fx.member(0)
    cfg = fx.rc().cfg
    assert T.withdrawn(cfg, issue) == ""
    real = T.tracker
    monkeypatch.setattr(T, "tracker", lambda c, *a, **kw: (_ for _ in ()).throw(RuntimeError("down")))
    assert T.withdrawn(cfg, issue) == ""
    monkeypatch.setattr(T, "tracker", real)
    sh(sys.executable, str(ISSUES_FILE), "close", str(issue), cwd=fx.work)
    assert T.withdrawn(cfg, issue) == "the issue is closed"


def test_a_regate_at_the_same_tip_keeps_one_launched_row(fx):
    state = R.State(fx.rc())
    for _ in range(3):
        state.launched("7", "abc1234567")
    assert fx.rc().cfg.launched.read_text() == "7 abc1234567\n"


def test_abandon_clears_the_launched_markers_of_the_undecided_members(fx):
    rc = fx.rc()
    state = R.State(rc)
    state.save_cycle({"members": [{"issue": "7", "branch": "feature/a", "tip": "abc1234567ff", "status": "gating"},
                                  {"issue": "8", "branch": "feature/b", "tip": "def1234567ff", "status": "landed"}]})
    state.launched("7", "abc1234567")
    state.launched("8", "def1234567")
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "abandon")
    assert "cleared 1 launched marker(s) of #7" in r.stdout
    assert rc.cfg.launched.read_text() == "8 def1234567\n" and not state.cycle_path.exists()


# ── adaptive batch size ─────────────────────────────────────────────────────────────────
def test_the_limit_starts_at_eight_grows_after_green_halves_after_red_and_keeps_its_floor_and_ceiling(fx):
    st = R.State(fx.rc())
    assert st.limit() == 8
    assert st.record_batch(8, "green") == (8, 9)
    assert st.record_batch(9, "red") == (9, 4)
    assert st.record_batch(4, "red") == (4, 2)
    assert st.record_batch(2, "red") == (2, 2)                     # floor
    assert st.record_batch(2, "abort") == (2, 2)
    fx.train.update(batchMax=3)
    fx.write_config()
    st = R.State(fx.rc())
    st.record_batch(2, "green"); st.record_batch(3, "green")
    assert st.limit() == 3                                         # ceiling
    assert st.batch()["history"][0]["verdict"] == "green"


def test_the_plan_is_cut_at_the_limit(fx):
    issues = fx.members(6)
    fx.train.update(batchStart=3)
    fx.write_config()
    fx.run()
    assert [len(g) for g in fx.gates()] == [3]
    dropped = {row["issue"]: row["detail"] for row in events_of("plan-dropped")}
    assert set(dropped) == set(issues[3:])
    assert {(d["state"], d["reason"]) for d in dropped.values()} == {("skip", "batch limit (3) reached")}


def test_planner_fault_records_provisional_and_unjudged_candidates(fx, monkeypatch):
    issues = fx.members(2)

    def partial_plan(cfg, rows, limit, on_candidate):
        row = rows[0]
        return [f"train\t{row['issue']}\t{row['branch']}\t{row['tip']}\tprovisional"], "test fault"

    monkeypatch.setattr(T, "plan_train", partial_plan)
    code, _ = fx.run()
    assert code == 2 and fx.gates() == []
    dropped = {row["issue"]: row["detail"] for row in events_of("plan-dropped")}
    assert set(dropped) == set(issues)
    assert {(d["state"], d["reason"]) for d in dropped.values()} == {("skip", "planner stopped: test fault")}


# ── lease, preflight, regeneration, timings ─────────────────────────────────────────────
def test_a_second_train_is_refused_while_the_lease_is_held(fx):
    held = R.Lease(R.State(fx.rc()))
    assert held.acquire()[0]
    fx.members(2)
    code, _ = fx.run()
    assert code == 1 and fx.gates() == []
    held.release()
    assert fx.run()[0] == 0 and len(fx.gates()) == 1


def test_a_failing_preflight_refuses_before_anything_is_planned(fx):
    fx.members(2)
    fx.train["hooks"] = {"preflight": "echo 'node_modules is stale: npm ci'; exit 1"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 1 and fx.gates() == [] and not (fx.root / "scratch").exists()


def test_the_regeneration_hook_runs_on_the_assembled_tree_and_is_committed(fx):
    fx.members(2)
    fx.train["hooks"] = {"regenerate": "ls files | sort | tr '\\n' ' ' > generated.txt"}
    fx.write_config()
    fx.run()
    assert sh("git", "show", "origin/master:generated.txt", cwd=fx.work).stdout.split() == ["m0.txt", "m1.txt"]
    assert "generated.txt" in fx.gates()[0]


def test_the_regeneration_runs_once_on_the_assembled_tree_and_a_post_merge_hook_never_per_candidate(fx):
    """The planner's probes and the assembly's merges run hooks off: a repository post-merge hook that
    regenerates the tree would otherwise run per candidate (27 minutes of planning for a size-6 train,
    measured); the project's regeneration runs ONCE, on the assembled tree."""
    fx.members(3)
    hooks = fx.root / "hooks"
    hooks.mkdir()
    (hooks / "post-merge").write_text('#!/bin/bash\necho hook >> "$FX_STATE/marker"\n')
    (hooks / "post-merge").chmod(0o755)
    sh("git", "config", "core.hooksPath", str(hooks), cwd=fx.work)
    fx.train["hooks"] = {"regenerate": 'echo regen >> "$FX_STATE/marker"'}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and all(fx.on_master(i) for i in range(3))
    assert (fx.state / "marker").read_text().split() == ["regen"]


def test_a_failing_regeneration_blames_nobody_and_gates_nothing(fx):
    issues = fx.members(2)
    fx.train["hooks"] = {"regenerate": "echo 'generator exploded'; exit 3"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and fx.gates() == [] and fx.dropped() == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]


def test_a_scratch_reset_by_another_process_mid_assembly_is_a_named_fault_and_gates_nothing(fx):
    """#589: a second reader of the train's scratch (a hand-run queue from an older checkout) reset it to the
    integration branch while the assembly ran its hooks; the gate was handed master's tip and found nothing to
    merge. The reset here comes from inside the regenerate hook, which runs in the scratch: the cycle must name
    the moved scratch, push no train branch at master and launch no gate, and blame nobody."""
    issues = fx.members(2)
    fx.train["hooks"] = {"regenerate": "git checkout -q --detach origin/master && git reset -q --hard origin/master"}
    fx.write_config()
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0 and fx.gates() == [] and fx.dropped() == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]
    assert any("the scratch moved under the assembly" in m and all(f"#{i}" in m for i in issues) for m in logs), logs
    assert sh("git", "ls-remote", "--heads", "origin", "train/*", cwd=fx.work).stdout == ""


def test_a_queue_classification_that_needs_a_real_merge_never_touches_the_train_s_scratch(fx, monkeypatch):
    """#589: the queue's real merge (a prefilter that cannot decide) runs in its own scratch, under its lock,
    so a queue run during an assembly leaves the assembled tree alone."""
    issue = fx.member(0)
    cfg = fx.rc().cfg
    tip = T.git(fx.work, "rev-parse", "origin/feature/m0").stdout.strip()
    train_scratch = T.scratch_prepare(cfg, ref=tip)   # stands for an assembly in progress
    monkeypatch.setattr(T, "merge_prefilter", lambda *a, **k: ("unknown",))
    state, _, note = T._classify_merge(cfg, T.Overrides.read(cfg.overrides), str(issue), cfg.remote_ref("feature/m0"), tip)
    assert state == "queue", note
    assert T.git(train_scratch, "rev-parse", "HEAD").stdout.strip() == tip
    assert (T.queue_scratch(cfg) / ".git").exists()
    assert T.queue_scratch(cfg) != cfg.scratch


def test_a_hand_run_plan_merges_in_the_queue_scratch_not_the_train_s(fx, monkeypatch):
    """#589: `merge-train.py plan` is a dry run; its merges must not reset a live assembly's scratch."""
    fx.members(2)
    cfg = fx.rc().cfg
    tip = T.git(fx.work, "rev-parse", "origin/feature/m1").stdout.strip()
    train_scratch = T.scratch_prepare(cfg, ref=tip)
    r = sh(sys.executable, str(Path(T.__file__).parent / "merge-train.py"), "plan", cwd=fx.work, check=False)
    assert r.returncode == 0, r.stderr
    assert r.stdout.count("train\t") == 2, r.stdout
    assert T.git(train_scratch, "rev-parse", "HEAD").stdout.strip() == tip
    assert (T.queue_scratch(cfg) / ".git").exists()


def test_the_assembly_s_chain_merges_carry_the_train_switch_for_merge_drivers(fx):
    """#364: the assembly's merges are chain merges too; a regenerate driver keeps ours under the switch and
    the regenerate hook rewrites the assembled tree once."""
    marker = fx.root / "driver-env"
    probe = fx.root / "probe.sh"
    probe.write_text(f"#!/bin/sh\necho \"${{AUTOCODER_TRAIN_MERGE:-unset}} ${{AUTOCODER_TRAIN_PHASE:-unset}}\" >> '{marker}'\nexit 0\n")
    probe.chmod(0o755)
    sh("git", "config", "merge.probe.driver", f"sh {probe} %O %A %B %P", cwd=fx.work)
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    (fx.work / "gen.txt").write_text("base\n")
    (fx.work / ".gitattributes").write_text("gen.txt merge=probe\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "a generated file under the probe driver", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    issues = []
    for n in range(2):
        name = f"feature/m{n}"
        sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=fx.work)
        (fx.work / "gen.txt").write_text(f"changed by m{n}\n")
        (fx.work / "files").mkdir(exist_ok=True)
        (fx.work / f"files/m{n}.txt").write_text(f"{n}\n")
        sh("git", "add", "-A", cwd=fx.work)
        sh("git", "commit", "-q", "-m", f"work {n}", cwd=fx.work)
        sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
        sh("git", "checkout", "-q", "master", cwd=fx.work)
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"m{n}", "--body", "", "--label", "ready-for-review", cwd=fx.work)
        issues.append(json.loads(r.stdout)["number"])
        sh(sys.executable, str(ISSUES_FILE), "comment", str(issues[-1]), "--body", f"READY on `{name}`", cwd=fx.work)
    marker.unlink(missing_ok=True)
    fx.train["hooks"] = {"regenerate": "printf 'regenerated on the assembled tree\\n' > gen.txt"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    seen = set(filter(None, marker.read_text().split("\n")))
    assert "1 assemble" in seen, seen                      # m1's merge after m0 conflicted in gen.txt at assembly
    assert seen <= {"1 plan", "1 assemble"}, seen          # every train merge carried the switch; no developer merge ran the driver
    assert sh("git", "show", "origin/master:gen.txt", cwd=fx.work).stdout == "regenerated on the assembled tree\n"
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]


def test_a_regeneration_that_fails_on_one_member_alone_returns_that_member_and_gates_the_rest_in_the_same_cycle(fx):
    """#364: a failed assembled regeneration that names no path is attributed once, by trying each member
    alone; the member whose tree fails alone is returned. #546: the rest, each just shown to regenerate alone,
    are re-assembled and gated in the SAME cycle rather than left for a re-plan on the next tick."""
    issues = fx.members(3)
    fx.train["hooks"] = {"regenerate": "if [ -f files/m1.txt ]; then echo 'generator exploded'; exit 3; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1                    # one gate, this cycle, for the two that passed alone
    assert sorted(fx.gates()[0]) == ["files/m0.txt", "files/m2.txt"]
    assert [str(i) for i in cyc.returned_total] == [str(issues[1])]
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]
    assert "fails on this member's tree alone" in fx.comments(issues[1])
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "OPEN", "CLOSED"]
    assert cyc.first_verdict == "green"                           # the cycle landed: the daemon follows on at once


def test_a_regeneration_that_fails_again_without_the_returned_member_ends_the_cycle(fx):
    """#546: the rest are re-assembled and regenerated once more; if that fails too (an interaction between
    the members that each passed alone), the cycle ends with them in the queue, nobody else blamed."""
    issues = fx.members(3)
    fx.train["hooks"] = {"regenerate": "if [ -f files/m1.txt ]; then exit 3; fi; "
                                       "if [ -f files/m0.txt ] && [ -f files/m2.txt ]; then exit 4; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and fx.gates() == []
    assert [str(i) for i in cyc.returned_total] == [str(issues[1])]
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 3
    assert not fx.on_master(0) and not fx.on_master(2)
    assert cyc.first_verdict == "regen"


def test_a_regeneration_every_member_fails_alone_blames_nobody(fx):
    """Every member failing alone is the regeneration's own failure (as a path every member touches names
    nobody): no member is returned."""
    issues = fx.members(2)
    fx.train["hooks"] = {"regenerate": "echo 'generator exploded'; exit 3"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and fx.gates() == [] and fx.dropped() == [] and cyc.returned_total == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]


def test_a_row_the_timings_writer_refuses_is_logged_and_the_cycle_goes_on(fx):
    """#505: timing() is best-effort, but a refused row must leave a trace in the cycle's log."""
    refuse = fx.root / "refuse.sh"
    refuse.write_text("#!/bin/bash\necho \"landing-timings: argument --cause: invalid choice: 'bogus'\" >&2\nexit 2\n")
    fx.train["timingsCmd"] = f"bash {refuse}"
    fx.write_config()
    issues = fx.members(2)
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]   # never fatal
    refused = [ln for ln in logs if ln.startswith("timings row refused")]
    assert refused and all("invalid choice: 'bogus'" in ln and "(exit 2)" in ln for ln in refused)
    assert any("change --issue" in ln for ln in refused)        # the refused row's own arguments are named


def test_timing_rows_go_through_the_writer(fx):
    fx.members(3)
    fx.run()
    rows = (fx.state / "timings.log").read_text().splitlines()
    assert sum(r.startswith("change --issue") and "--event batched" in r for r in rows) == 3
    assert sum(r.startswith("change --issue") and "--event landed" in r for r in rows) == 3
    # every landed row names the landed commit (the landing report looks the CI verdict up by it)
    assert all(re.search(r"--event landed --batch \S+ --sha [0-9a-f]{40}$", r) for r in rows if "--event landed" in r)
    # the verdict row carries the assembly and gate seconds; a green batch gets a second row with the publish
    # seconds once the close-out is done (the report merges the rows of one id)
    batch = [r for r in rows if r.startswith("batch ")]
    assert len(batch) == 2 and all("--verdict green" in r and "--members" in r for r in batch)
    assert "--assembly-s" in batch[0] and "--gate-s" in batch[0] and "--publish-s" in batch[1]
    assert re.search(r"--assembly-s \d+ --gate-s \d+", batch[0]) and re.search(r"--publish-s \d+ --verdict green$", batch[1])
    plan = [r for r in rows if r.startswith("plan --issue")]
    assert len(plan) == 3 and all("--verdict train --seconds" in r for r in plan)
    # every READY reached the ledger once, stamped with the comment's own time (the file backend keeps minutes)
    ready = [r for r in rows if r.startswith("change --issue") and "--event ready" in r]
    assert len(ready) == 3 and all(re.search(r"--event ready --ts \d{4}-\d\d-\d\dT\d\d:\d\d:00Z$", r) for r in ready)
    fx.run()   # a second cycle sees the same READYs (closed issues are not listed) and writes no second row
    rows2 = (fx.state / "timings.log").read_text().splitlines()
    assert sum(r.startswith("change --issue") and "--event ready" in r for r in rows2) == 3


def test_every_ledger_row_and_the_gate_learn_the_repository_id(fx):
    fx.members(2)
    fx.run()
    rid = T.repo_id(fx.rc().cfg)
    assert rid and re.fullmatch(r"work-[0-9a-f]{8}", rid)
    assert set((fx.state / "timings-repo.log").read_text().split()) == {rid}
    assert set((fx.state / "gate-repo.log").read_text().split()) == {rid}


def test_the_cli_reports_and_pins_the_limit(fx):
    def run(*a):
        return sh(sys.executable, str(CLI), "--repo", str(fx.work), *a).stdout.strip()
    assert run("limit") == "8"
    assert run("limit", "--set", "50") == "16"                     # clamped to the ceiling
    assert "batch limit 16" in run("status")
    assert "cleared" in run("abandon")


def test_the_publisher_batch_marker_brackets_a_cycle(fx, tmp_path, monkeypatch):
    stub = tmp_path / "publisher.sh"
    stub.write_text('#!/bin/bash\necho "$1 $2 $3" >> "$FX_STATE/publisher.log"\n')
    monkeypatch.setenv("AUTOCODER_TRAIN_PUBLISHER", str(stub))
    fx.members(2)
    fx.run()
    rows = (fx.state / "publisher.log").read_text().splitlines()
    assert rows[0].startswith("batch-begin --pid") and rows[-2].startswith("batch-end --force")
    assert rows[-1] == "drain --branch master"                     # the fast lane lands right behind the batch
    assert len(fx.gates()) == 1                                    # the cycle itself pushes nothing to the integration branch


def test_the_fast_lane_is_drained_between_gate_passes_not_only_at_the_cycle_end(fx, tmp_path, monkeypatch):
    # a red set bisects over several passes; a documents-only commit must not wait for the whole cycle (#379)
    stub = tmp_path / "publisher.sh"
    stub.write_text('#!/bin/bash\necho "$1 $2 $3" >> "$FX_STATE/publisher.log"\n')
    monkeypatch.setenv("AUTOCODER_TRAIN_PUBLISHER", str(stub))
    fx.members(4, bad={3})
    fx.run()
    rows = (fx.state / "publisher.log").read_text().splitlines()
    drains = [i for i, r in enumerate(rows) if r == "drain --branch master"]
    # four members, the last bad: the set is red (a drain follows that pass), the first half lands, the second
    # half's first member lands alone and the bad one is red by inference (no gate): one pass that did not
    # land, followed by a drain, plus the cycle's own drain at the end
    assert len(fx.gates()) == 3
    assert len(drains) == 2
    assert drains[0] < rows.index(next(r for r in rows if r.startswith("batch-end")))   # the first drain came before the batch ended


def rebase_member(fx, n):
    name = f"feature/m{n}"
    sh("git", "checkout", "-q", "-B", name, f"origin/{name}", cwd=fx.work)
    sh("git", "rebase", "-q", "origin/master", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    return T.git(fx.work, "rev-parse", "--short=10", f"origin/{name}").stdout.strip()


def test_a_rebased_tip_with_the_readys_patches_is_trained_and_the_issue_is_told_once(fx):
    issue, old = named_member(fx, 0)
    land_sibling(fx)
    new = rebase_member(fx, 0)
    code, cyc = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(issue) == "CLOSED"
    assert [m["tip"][:10] for m in cyc.record["members"]] == [new]
    told = fx.comments(issue)
    assert told.count(f"READY named `{old}`, taking the rebased tip `{new}`: same patches") == 1
    assert "No new READY is needed for a rebase or fast-forward of the same work." in told
    assert (fx.rc().cfg.state_dir / "followed-tip.tsv").read_text().startswith(f"{issue}\t{new}\t")


def test_a_tip_with_other_work_is_told_tip_moved_once_and_never_trained_until_a_ready_names_it(fx):
    moved, old = named_member(fx, 0)
    ok = fx.member(1)
    sh("git", "checkout", "-q", "-B", "feature/m0", "origin/feature/m0", cwd=fx.work)
    (fx.work / "files/m0.txt").write_text("fixed\n")
    sh("git", "commit", "-q", "-am", "an unbanked fix", cwd=fx.work)
    sh("git", "push", "-q", "origin", "feature/m0", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    new = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]    # m0 is not in the train
    assert fx.state_of(ok) == "CLOSED" and fx.state_of(moved) == "OPEN" and not fx.on_master(0)
    told = fx.comments(moved)
    assert told.count("`tip-moved`") == 1 and f"carries work the READY at `{old}` did not name" in told and "re-post READY at this tip" in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(moved).count("`tip-moved`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []
    sh(sys.executable, str(ISSUES_FILE), "comment", str(moved), "--body", f"READY `feature/m0` @ {new} (banked)", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(moved) == "CLOSED"
    assert T.git(fx.work, "cat-file", "-p", "origin/master:files/m0.txt").stdout == "fixed\n"   # the banked tip, not the READY's


def test_a_tip_that_conflicts_with_the_integration_branch_is_told_once_and_planned_at_its_rebased_tip(fx):
    """The queue's merge-tree prefilter holds a branch that conflicts with the integration branch out of the plan
    as `conflict`; before this the owner learned nothing (only an assembly-time conflict was returned with a comment),
    so the branch sat in the queue until a person noticed. Now the cycle tells the issue once per tip, and a
    rebased tip is judged afresh."""
    issue, old = named_member(fx, 0)
    ok = fx.member(1)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # the sibling took m0's file
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]    # m0 is not in the train
    assert fx.state_of(ok) == "CLOSED" and fx.state_of(issue) == "OPEN"
    assert T.git(fx.work, "cat-file", "-p", "origin/master:files/m0.txt").stdout != "0\n"   # m0's content never landed
    told = fx.comments(issue)
    assert told.count("`conflict`") == 1 and "files/m0.txt" in told and f"`{old}`" in told and "Rebase onto" in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(issue).count("`conflict`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []
    sh("git", "checkout", "-q", "-B", "feature/m0", "origin/master", cwd=fx.work)   # the owner's rebase: m0 resolved over master
    (fx.work / "files/m0.txt").write_text("master wrote this first\n0\n")
    sh("git", "commit", "-q", "-am", "work 0, rebased over the sibling", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/m0", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    new = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY `feature/m0` @ {new} (rebased)", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.state_of(issue) == "CLOSED" and fx.comments(issue).count("`conflict`") == 1


def test_a_lone_conflict_is_told_by_an_idle_daemon_tick_once_per_tip(fx, nudge_env):
    """#575: with nothing else launchable the daemon idles before any cycle runs, and the cycle was the only teller,
    so a READY whose tip conflicts with the integration branch was never told. The idle tick tells it once per tip,
    with the #564 nudge and `hold-told` event a cycle's tell carries."""
    calls = _fake_nudge(fx)
    issue, old = named_member(fx, 0)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # the sibling took m0's file
    tick = lambda: R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert tick() == "idle" and fx.gates() == []
    told = fx.comments(issue)
    assert told.count("`conflict`") == 1 and "files/m0.txt" in told and f"`{old}`" in told and "Rebase onto" in told
    assert len(calls()) == 1 and f"--issue {issue} " in calls()[0]
    assert [(e["detail"]["kind"], e["detail"]["tip"]) for e in _events("hold-told") if e["issue"] == issue] == [("conflict", old)]
    assert tick() == "idle" and fx.comments(issue).count("`conflict`") == 1 and len(calls()) == 1   # nothing told twice
    fx.member(1)                                                               # a later cycle does not tell it again
    fx.run()
    assert fx.comments(issue).count("`conflict`") == 1 and fx.state_of(issue) == "OPEN" and len(calls()) == 1


def test_the_plan_reads_a_tip_pushed_while_the_preflight_ran(fx):
    """The cycle fetches once when it opens, then runs the project's preflight, which can take minutes. A
    push in that window (the worker's rebase after a sibling landed) must be the tip the plan classifies,
    so the plan fetches again right before it: here the preflight hook pushes the rebase and leaves the planning
    clone's tracking ref at the old tip, as a push from another clone would (without the second fetch the plan
    takes the old tip and the landed tree lacks the sibling's base)."""
    issue, old = named_member(fx, 0)
    land_sibling(fx)
    hook = fx.root / "preflight-pushes-a-rebase.sh"
    hook.write_text(f"""#!/bin/bash
set -e
cd "{fx.work}"
old=$(git rev-parse origin/feature/m0)
git checkout -q -B feature/m0 origin/feature/m0 && git rebase -q origin/master && git push -q -f origin feature/m0
git rev-parse --short=10 HEAD > "{fx.state}/pushed-tip"
git checkout -q master
git update-ref refs/remotes/origin/feature/m0 "$old"   # as a push from another clone leaves this one: stale until it fetches
""")
    fx.train["hooks"] = {"preflight": f"bash {hook}"}
    fx.write_config()
    fetched_before = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    assert fetched_before == old                                   # the clone still holds the old tip when the cycle opens
    code, cyc = fx.run()
    new = (fx.state / "pushed-tip").read_text().strip()         # the branch is deleted once landed, so read the hook's record
    assert new != old and code == 0
    assert [m["tip"][:10] for m in cyc.record["members"]] == [new]     # the plan took the rebased tip, not the one fetched at open
    assert fx.on_master(0) and fx.state_of(issue) == "CLOSED"
    assert f"taking the rebased tip `{new}`" in fx.comments(issue)


# ── a READY's branch must belong to the issue (train_lib.branch_owned) ───────────────────────
def test_a_cycle_tells_a_foreign_branch_once_per_tip_and_plans_a_declared_stack(tmp_path):
    """With `branchOwnership: issue` (the default) the fixture's `feature/m<n>` branches belong to nobody: the
    cycle tells each such item once, plans none of them, and a READY whose `stack:` line declares the branch
    for the issue is planned like any other."""
    fx = Fx(tmp_path, {"branchOwnership": "issue"})
    foreign = fx.member(0)
    declared = fx.member(1)
    sh(sys.executable, str(ISSUES_FILE), "comment", str(declared), "--body",
       f"READY `feature/m1` @ {T.git(fx.work, 'rev-parse', '--short=10', 'origin/feature/m1').stdout.strip()}\nstack: `feature/m1` carries #{declared}", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]   # m0 is not in the train
    assert fx.state_of(declared) == "CLOSED" and fx.state_of(foreign) == "OPEN" and not fx.on_master(0)
    told = fx.comments(foreign)
    assert told.count("`foreign-branch`") == 1 and f"`feature/m0` does not belong to #{foreign}" in told and f"stack: `feature/m0` carries #{foreign}" in told
    fx.run()   # a second cycle: no second comment, still not planned
    assert fx.comments(foreign).count("`foreign-branch`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []


def test_a_cycle_tells_a_no_branch_ready_once_per_ready(fx):
    """#531: a READY naming no branch on the remote was skipped with no word on the issue. The cycle tells it
    once per READY, naming a bare name the branch pattern refused; a new READY is told again."""
    fx.member(0)
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "bare", "--body", "", "--label", "ready-for-review", cwd=fx.work)
    bare = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(bare), "--body", "READY `issue-9-stacked`", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0)
    told = fx.comments(bare)
    assert told.count("`no-branch`") == 1 and "`issue-9-stacked` did not match the branch pattern (no `/`)" in told
    fx.run()   # a second cycle, same READY: no second comment
    assert fx.comments(bare).count("`no-branch`") == 1
    # the record is keyed by the READY's time: one told for an earlier READY does not silence this one
    rec = fx.rc().cfg.state_dir / "no-branch.tsv"
    row = rec.read_text().split("\t")
    assert row[0] == str(bare) and row[1].endswith("Z")
    rec.write_text(f"{bare}\t2000-01-01T00:00:00Z\t{row[2]}")
    fx.run()
    assert fx.comments(bare).count("`no-branch`") == 2


def test_a_resumed_close_out_names_no_commit_in_its_landed_row(fx):
    # The process died after member 0 landed; another landing moved the integration branch before the resume, so the
    # branch's tip is not the commit member 0 landed in. The ledger row names no commit rather than the wrong one.
    issues = fx.members(2)
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(2)]
    sh("git", "push", "-q", "origin", f"{tips[0]}:refs/heads/master", cwd=fx.work)
    sh("git", "checkout", "-q", "--detach", tips[0], cwd=fx.work)
    (fx.work / "later.txt").write_text("x")
    sh("git", "add", "later.txt", cwd=fx.work)
    sh("git", "-c", "user.name=t", "-c", "user.email=t@e.x", "commit", "-q", "-m", "#999: a later landing", cwd=fx.work)
    sh("git", "push", "-q", "origin", "HEAD:refs/heads/master", cwd=fx.work)
    st = R.State(fx.rc())
    st.save_cycle({"started": "then", "members": [{"issue": str(issues[i]), "branch": f"feature/m{i}", "tip": tips[i], "status": "gating", "note": ""} for i in range(2)]})
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    R.Cycle(fx.rc(), log=lambda m: None).reconcile()
    rows = [ln for ln in (fx.state / "timings.log").read_text().splitlines() if "--event landed" in ln]
    assert len(rows) == 1 and "--sha" not in rows[0]


def test_a_dead_process_reconcile_never_proves_a_member_with_siblings(fx, monkeypatch):
    """#545: a member bisected out of a red gate keeps `gating`, so the record cannot name the landed set; the reconcile
    passes no siblings and can never grant duplicate-add (a folded member is requeued, never falsely closed)."""
    issues = fx.members(3)
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(3)]
    st = R.State(fx.rc())
    st.save_cycle({"started": "then", "members": [{"issue": str(issues[i]), "branch": f"feature/m{i}", "tip": tips[i],
                                                   "status": "gating", "note": ""} for i in range(3)]})
    calls, real = [], T.landing_proof

    def spy(cfg, tip, ref=None, siblings=()):
        calls.append(list(siblings))
        return real(cfg, tip, ref, siblings)

    monkeypatch.setattr(T, "landing_proof", spy)
    R.Cycle(fx.rc(), log=lambda m: None).reconcile()
    assert calls and all(s == [] for s in calls)

# ── a plan never drops a labelled item silently (every item has a row, the tick's list is compared, a ledger event) ──
def short_read_for(real, issue):
    """A tracker whose `issue_get` of <issue> comes back short: exit 0 and no comment, the shape a read under transport
    pressure can take; every other call is the real tracker's."""
    def fake(cfg, *args, **kw):
        if args[0] == "issue_get" and str(args[1]) == str(issue):
            r = real(cfg, *args, **kw)
            body = json.loads(r.stdout)
            body["comments"], body["body"] = [], ""
            return subprocess.CompletedProcess(args, 0, json.dumps(body), "")
        return real(cfg, *args, **kw)
    return fake


def events_of(kind):
    """The lifecycle ledger's rows of one event kind."""
    p = Path(os.environ["AUTOCODER_ISSUE_EVENTS"])
    rows = [json.loads(ln) for ln in p.read_text().splitlines() if ln.strip()] if p.exists() else []
    return [e for e in rows if e.get("event") == kind]


def test_a_cycle_gives_a_short_read_an_unread_row_logs_the_ticks_differences_and_writes_plan_dropped_events(fx, monkeypatch):
    issues = fx.members(3)
    monkeypatch.setattr(T, "tracker", short_read_for(T.tracker, issues[0]))
    logged = []
    cyc = R.Cycle(fx.rc(), log=logged.append)
    code, _ = cyc.run(launchable=[*issues, 9999])        # the tick listed the three and one the listing no longer returns
    assert code == 0 and len(fx.gates()) == 1
    assert [fx.on_master(i) for i in range(3)] == [False, True, True]   # the two readable members landed; the unread one waits
    assert any(f"plan: #{issues[0]}: unread: issue_get exit 0, 0 comment(s) read; not planned this cycle" in m for m in logged), logged
    assert any("plan: #9999: unlisted: launchable at the tick, absent from the plan's listing (3 listed now, 4 launchable then)" in m for m in logged), logged
    assert any(m.startswith("launchable at the tick but not launchable in this plan: ") and f"#{issues[0]} (unread)" in m and "#9999 (unlisted)" in m for m in logged), logged
    assert any(f"plan skip: #{issues[0]} -: unread: the READY could not be read: issue_get exited 0 with 0 comment(s) read; not planned this cycle" in m for m in logged), logged
    assert any("plan skip: #9999 -: unlisted: launchable at the tick" in m for m in logged), logged
    plan = R.State(fx.rc()).plan()
    assert plan["launchable_at_tick"] == [*issues, 9999] and {s["issue"] for s in plan["skips"]} == {str(issues[0]), "9999"}
    assert {r["issue"]: r["state"] for r in plan["rows"]}[issues[0]] == "unread" and {r["issue"]: r["state"] for r in plan["rows"]}[9999] == "unlisted"
    dropped = {e["issue"]: e["detail"] for e in events_of("plan-dropped")}
    assert dropped[issues[0]]["state"] == "unread" and "issue_get exited 0 with 0 comment(s) read" in dropped[issues[0]]["reason"]
    assert dropped[9999]["state"] == "unlisted" and "absent from the plan's own listing" in dropped[9999]["reason"]
    assert all(event["cycle"] == plan["cycle"] and event["previous_cycle"] is None for event in dropped.values())
    assert set(dropped) == {issues[0], 9999}                        # the planned members are not dropped candidates


def test_an_unread_item_is_planned_by_the_next_cycle_once_its_read_is_whole(fx, monkeypatch):
    issues = fx.members(2)
    real = T.tracker
    monkeypatch.setattr(T, "tracker", short_read_for(real, issues[1]))
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and not fx.on_master(1)
    monkeypatch.setattr(T, "tracker", real)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(1)


def test_a_cycle_run_without_a_tick_list_compares_nothing_and_still_records_an_unread_row(fx, monkeypatch):
    issues = fx.members(2)
    monkeypatch.setattr(T, "tracker", short_read_for(T.tracker, issues[0]))
    logged = []
    code, _ = R.Cycle(fx.rc(), log=logged.append).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert not any(m.startswith("launchable at the tick") for m in logged)
    assert [e["issue"] for e in events_of("plan-dropped")] == [issues[0]]
    assert R.State(fx.rc()).plan()["launchable_at_tick"] is None


def test_a_plan_that_admits_an_item_the_tick_did_not_list_says_so(fx):
    issues = fx.members(2)
    logged = []
    code, _ = R.Cycle(fx.rc(), log=logged.append).run(launchable=[issues[0]])
    assert code == 0
    assert any(m.startswith("launchable in this plan but not at the tick: ") and f"#{issues[1]}" in m for m in logged), logged
    assert events_of("plan-dropped") == []


def test_the_daemon_hands_its_launchable_list_to_the_cycle(fx):
    issues = fx.members(2)
    seen = []

    class Watch:
        record = {}

        def run(self, size=None, launchable=None):
            seen.append(launchable)
            return 0, []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=1, max_ticks=1, sleep=lambda s: None, cycle=Watch)
    assert d.loop() == 0
    assert seen == [sorted(issues)] or seen == [issues]


# ── #555: a short batch waits, bounded, for the pre-checks in flight before its plan ─────────
def _fill_fixture(fx, wait=600, poll=30):
    """fillCmd prints $FX_STATE/inflight (the pre-checks in flight) after a header line the cycle must ignore."""
    fx.train.update({"fillCmd": f'echo "issue state started"; cat "{fx.state}/inflight" 2>/dev/null; true',
                     "fillWaitSeconds": wait, "fillPollSeconds": poll})
    fx.write_config()


def _fill_cycle(fx, on_sleep=None):
    """A cycle whose clock is moved only by its own sleeps; `on_sleep(slept_so_far)` runs after each."""
    logged, now, slept = [], [1000.0], []
    cyc = R.Cycle(fx.rc(), log=logged.append)
    cyc.clock = lambda: now[0]

    def sleep(s):
        slept.append(s)
        now[0] += s
        if on_sleep:
            on_sleep(slept)
    cyc.sleep = sleep
    return cyc, logged, slept


def test_a_short_batch_waits_for_a_pre_check_in_flight_and_takes_it_once_it_clears(fx):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running prebank\n")
    late = []

    def on_sleep(slept):
        if len(slept) == 2:   # the pre-check passes: its change posts READY and leaves the in-flight list
            late.append(fx.member(1))
            (fx.state / "inflight").write_text("")
    cyc, logged, slept = _fill_cycle(fx, on_sleep)
    code, _ = cyc.run(launchable=[first])
    assert code == 0
    assert slept == [30, 30]
    assert any("fill: 1 launchable of a batch limit of 8; waiting up to 600s for the pre-check(s) in flight of #4242" in m for m in logged), logged
    assert any(m == "fill: waited 60s for #4242 (clear); planning" for m in logged), logged
    assert len(fx.gates()) == 1 and fx.on_master(0) and fx.on_master(1)        # the late change rode this train
    assert cyc.fill == {"for": [4242], "seconds": 60, "end": "clear"}
    assert R.State(fx.rc()).plan()["fill"] == cyc.fill
    rows = _batch_rows(fx)
    assert "--fill-wait-s 60 --fill-for 4242" in rows[0]
    assert all("--fill-wait-s" not in r for r in rows[1:])                      # the publish row carries no second wait


def test_a_pre_check_that_never_clears_holds_the_batch_only_to_the_bound(fx):
    first = fx.member(0)
    _fill_fixture(fx, wait=100, poll=30)
    (fx.state / "inflight").write_text("4242 running\n#4243 queued\n")
    cyc, logged, slept = _fill_cycle(fx)
    code, _ = cyc.run(launchable=[first])
    assert code == 0 and fx.on_master(0) and len(fx.gates()) == 1
    assert slept == [30, 30, 30, 10]                                             # the last sleep stops at the bound
    assert cyc.fill == {"for": [4242, 4243], "seconds": 100, "end": "bound"}
    assert any(m == "fill: waited 100s for #4242 #4243 (bound); still in flight: #4242 #4243; planning" for m in logged), logged
    assert "--fill-wait-s 100 --fill-for 4242,4243" in _batch_rows(fx)[0]


@pytest.mark.parametrize("case", ["full", "unset", "off", "no-tick-list", "only-launchable", "command-fails"])
def test_no_fill_wait_when_the_batch_is_full_the_command_is_unset_or_nothing_else_is_in_flight(fx, case):
    issues = fx.members(2)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    if case == "unset":
        fx.train.pop("fillCmd")
    elif case == "off":
        fx.train["fillWaitSeconds"] = 0
    elif case == "only-launchable":
        (fx.state / "inflight").write_text(f"{issues[0]} running\n")             # in flight, and already launchable
    elif case == "command-fails":
        fx.train["fillCmd"] = "echo 4242 running; exit 3"
    fx.write_config()
    cyc, logged, slept = _fill_cycle(fx)
    kw = {} if case == "no-tick-list" else {"launchable": issues}
    code, _ = cyc.run(**kw, size=2 if case == "full" else None)
    assert code == 0 and fx.on_master(0) and fx.on_master(1)
    assert slept == [] and cyc.fill is None
    assert not any(m.startswith("fill: ") for m in logged), logged
    assert all("--fill-wait-s" not in r for r in _batch_rows(fx))
    if case == "command-fails":
        assert any(m.startswith("fill command exited 3; nothing is waited for") for m in logged), logged


@pytest.mark.parametrize("marker", ["daemon.stop", "daemon.pause"])
def test_a_daemon_stop_or_pause_ends_the_fill_wait_and_the_cycle_gates_what_it_has(fx, marker):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    cyc, logged, slept = _fill_cycle(fx, lambda s: (cyc.state.dir / marker).write_text("held\n"))
    code, _ = cyc.run(launchable=[first])
    assert code == 0 and fx.on_master(0)
    assert slept == [30] and cyc.fill["end"] == "stop"


def test_the_fill_config_keys_are_read_with_their_defaults(fx):
    rc = fx.rc()
    assert (rc.fill_cmd, rc.fill_wait, rc.fill_poll) == ("", 0, 30)
    _fill_fixture(fx, wait=900, poll=15)
    rc = fx.rc()
    assert rc.fill_cmd.startswith("echo ") and (rc.fill_wait, rc.fill_poll) == (900, 15)


def test_the_fill_wait_runs_before_the_preflight(fx):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    order = []
    cyc, logged, slept = _fill_cycle(fx, lambda s: (fx.state / "inflight").write_text(""))
    real = cyc.preflight
    cyc.preflight = lambda: (order.append(("preflight", len(slept))), real())[1]
    assert cyc.run(launchable=[first])[0] == 0
    assert order == [("preflight", 1)]                                           # after the one sleep of the wait


def test_a_re_attached_first_gate_writes_its_cycles_fill_wait_on_its_batch_row(fx):
    issue = fx.member(0, bad=True)

    def red(log, proc):
        log.write_text(log.read_text() + "::error::tests: 1 failed\n")
        proc.kill()
    state, cyc, logs, proc = _reattach_fixture(fx, [issue], red)
    c = state.cycle()
    c["fill"] = {"for": [4242], "seconds": 90, "end": "clear"}
    state.save_cycle(c)
    assert cyc.run()[0] == 0
    rows = _batch_rows(fx)
    assert sum("--fill-wait-s 90 --fill-for 4242" in r for r in rows) == 1 and "--verdict red" in rows[0]
