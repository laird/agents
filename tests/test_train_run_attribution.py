"""merge train runner tests (train_run_attribution.py): who a red names: the red-batch acceptance cases, bisection, the evidence ladder, suspects gated alone.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import re
import time

import pytest

from train_run_fx import _branch, _five, _launched_issues, _on_master, fx, R, RED_ONE_FILE, sh, T, TEST_FILE  # noqa: F401 - `fx` is the fixture


# ── the acceptance cases of the red-batch rules ─────────────────────────────────────────
def test_a_green_batch_of_eight_lands_in_one_gate(fx):
    issues = fx.members(8)
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 1 and len(fx.gates()[0]) == 8
    assert all(fx.on_master(i) for i in range(8))
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 8
    assert all("landed on `master`" in fx.comments(i) for i in issues)
    assert fx.dropped() == []
    assert R.State(fx.rc()).limit() == 9          # grew by one after a green batch


def test_the_gate_learns_the_batch_id_and_members_it_gates(fx):
    # merge-to-integration.sh writes its landing-timings batch row under this id with these members, so a
    # train's gate is one batch row, not a solo row of the gate issue beside the train's
    issues = fx.members(3)
    code, _ = fx.run()
    assert code == 0
    envs = (fx.state / "gate-env.log").read_text().splitlines()
    assert len(envs) == 1
    batch, members = envs[0].split("|")
    assert re.fullmatch(r"train-\d{8}T\d{6}Z-1", batch) and members == ",".join(map(str, issues))


def test_each_bisection_gate_names_only_the_members_it_gates(fx):
    # the record keeps the held-out half at `gating`, so the members come from the gated set, never the record
    issues = [str(i) for i in fx.members(8, bad={7})]
    code, _ = fx.run()
    assert code == 0
    gated = [ln.split("|")[1] for ln in (fx.state / "gate-env.log").read_text().splitlines()]
    assert gated[0] == ",".join(issues)
    assert all(set(g.split(",")) < set(issues) for g in gated[1:])          # every later gate is a strict subset
    assert len(gated) >= 2 and issues[7] not in gated[-1].split(",")         # the last gate is a good set; the culprit is found by elimination
    assert all(sorted(g.split(","), key=int) == g.split(",") for g in gated)


def test_one_bad_member_in_the_last_position_is_found_in_three_further_gates_and_seven_land(fx):
    issues = fx.members(8, bad={7})
    code, cyc = fx.run()
    assert code == 0
    assert 1 + 3 >= len(fx.gates())               # the full batch, then at most three partial gates
    assert [fx.on_master(i) for i in range(8)] == [True] * 7 + [False]
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 7 + ["OPEN"]
    assert "returned" in fx.comments(issues[7])
    assert [d[0] for d in fx.dropped()] == [str(issues[7])]
    assert R.State(fx.rc()).limit() == 4          # halved after a red batch


@pytest.mark.parametrize("pos", [0, 3, 4])
def test_one_bad_member_anywhere_is_found_and_every_good_member_lands(fx, pos):
    issues = fx.members(8, bad={pos})
    fx.run()
    assert [fx.on_master(i) for i in range(8)] == [i != pos for i in range(8)]
    assert [d[0] for d in fx.dropped()] == [str(issues[pos])]
    assert len(fx.gates()) <= 1 + 6               # sound halving: never more than twice the depth


def test_two_bad_members_are_both_found_and_the_rest_land(fx):
    issues = fx.members(8, bad={1, 5})
    fx.run()
    assert [fx.on_master(i) for i in range(8)] == [i not in (1, 5) for i in range(8)]
    assert sorted(d[0] for d in fx.dropped()) == sorted(str(issues[i]) for i in (1, 5))
    assert {fx.state_of(issues[i]) for i in (1, 5)} == {"OPEN"}
    assert all(fx.state_of(issues[i]) == "CLOSED" for i in (0, 2, 3, 4, 6, 7))


def test_an_infrastructure_red_is_regated_once_and_nobody_is_dropped(fx):
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("infra\n")
    fx.run()
    assert len(fx.gates()) == 2 and fx.gates()[0] == fx.gates()[1]     # the SAME set, once more
    assert fx.dropped() == []
    assert all(fx.on_master(i) for i in range(4)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 4


def test_two_infrastructure_rereds_end_the_cycle_with_everyone_back_in_the_queue_unfaulted(fx):
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 2            # never a third, never a bisect
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert R.State(fx.rc()).limit() == 8                 # an infrastructure red says nothing about the batch size
    # #450: the members were never gated, so the cycle leaves no `launched` marker that reads "awaiting its gate"
    launched = fx.rc().cfg.launched
    assert not launched.exists() or launched.read_text().strip() == ""
    q = {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}
    assert [q[i] for i in issues] == ["queue"] * 4


def _bisect_with(fx, monkeypatch, tmp_path, verdict_of):
    """Bisect five planned members with a fake gate: verdict_of(issues, members) returns the verdict and may mark
    members returned (a conflict at assembly). Returns (gated sets, returned issues)."""
    members = [{**m, "status": "planned"} for m in _five(fx)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members, "lastRed": {"train": "train/x", "line": "::error::tests: 1 failed", "log": str(tmp_path / "red.log")}}
    (tmp_path / "red.log").write_text("::error::tests: 1 failed\n")
    gated, returned = [], []

    def ret(m, why, cause, log_path, drop=True):
        returned.append(m["issue"])
        m["status"] = "returned"

    monkeypatch.setattr(cyc, "_return_to_owner", ret)

    def fake_gate(ms, first=False, replan=False, tips=False):
        ids = tuple(m["issue"] for m in ms)
        gated.append(ids)
        return verdict_of(ids, ms)

    monkeypatch.setattr(cyc, "gate_set", fake_gate)
    cyc.bisect(members)
    return gated, returned


def test_a_half_whose_every_member_conflicts_does_not_convict_the_other_half(fx, monkeypatch, tmp_path):
    # #528: half a (#100 #101 #102) conflicts at assembly, every member returned; the red may have been theirs, so
    # half b is gated on its own: green, it lands and nobody in it is returned
    def verdict(ids, ms):
        if ids == ("100", "101", "102"):
            for m in ms:
                m["status"] = "returned"
            return "conflicted"
        return "green"

    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, verdict)
    assert gated == [("100", "101", "102"), ("103", "104")] and returned == []


def test_a_half_that_lost_one_member_to_a_conflict_gates_the_other_half_rather_than_inferring_it(fx, monkeypatch, tmp_path):
    # the same flaw with a partial loss: #101 conflicts in half a, the rest of a is green; b is gated alone, and
    # because b is red it is bisected (never including the returned #101)
    def verdict(ids, ms):
        if ids == ("100", "101", "102"):
            ms[1]["status"] = "returned"
            return "green"
        return "red" if "104" in ids else "green"

    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, verdict)
    assert gated[:2] == [("100", "101", "102"), ("103", "104")]
    assert returned == ["104"] and set().union(*map(set, gated[2:])) <= {"103", "104"}


def test_a_fully_gated_green_half_still_convicts_the_other_half_by_inference(fx, monkeypatch, tmp_path):
    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, lambda ids, ms: "red" if "104" in ids else "green")
    assert gated[0] == ("100", "101", "102") and ("103", "104") not in gated   # b split without a gate of its own
    assert returned == ["104"]


def _push(fx, branch, files):
    """The owner pushes a fix to `branch` from a clone of their own: `files` written, a None value deleted. No READY."""
    clone = fx.root / "owner"
    if not clone.exists():
        sh("git", "clone", "-q", str(fx.origin), str(clone))
    sh("git", "fetch", "-q", "origin", cwd=clone)
    sh("git", "checkout", "-q", "-B", branch, f"origin/{branch}", cwd=clone)
    for path, text in files.items():
        (clone / path).unlink() if text is None else (clone / path).write_text(text)
    sh("git", "add", "-A", cwd=clone)
    sh("git", "commit", "-q", "-m", "owner's fix", cwd=clone)
    sh("git", "push", "-q", "origin", branch, cwd=clone)
    return sh("git", "rev-parse", "HEAD", cwd=clone).stdout.strip()


def _run_pushing(fx, monkeypatch, pushes):
    """One cycle in which, right after gate number k, the owners in pushes[k] = {n: files} push. Returns its log."""
    real, logs = R.Cycle.run_gate, []

    def gate_then_push(self, *a, **kw):
        out = real(self, *a, **kw)
        for n, files in pushes.get(self.gates, {}).items():
            _push(fx, f"feature/m{n}", files)
        return out

    monkeypatch.setattr(R.Cycle, "run_gate", gate_then_push)
    assert R.Cycle(fx.rc(), log=logs.append).run()[0] == 0
    monkeypatch.setattr(R.Cycle, "run_gate", real)
    return logs


def _gated(fx):
    """Per gate, the member numbers it held."""
    return [sorted(int(p[len("files/m"):-len(".txt")]) for p in g if p.startswith("files/m")) for g in fx.gates()]


def _requeued(fx, issue):
    """The member was neither returned nor dropped, and the queue offers it at its new tip."""
    assert re.fullmatch(r"READY on `feature/m\d+`", fx.comments(issue).strip()) and all(d[0] != str(issue) for d in fx.dropped())
    assert fx.state_of(issue) == "OPEN" and str(issue) not in _launched_issues(fx)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    assert {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}[issue] == "queue"


# ── a member whose branch moved leaves the bisection (#636) ─────────────────────────────
def test_a_member_fixed_after_the_first_red_is_requeued_and_the_rest_land_in_one_gate(fx, monkeypatch):
    # the issue's case: the owner pushes the fix before the first half is assembled; the other seven are gated as one
    # set, nobody is bisected, and the next cycle lands the fixed tip
    issues = fx.members(8, bad={2})
    old = T.git(fx.work, "rev-parse", "origin/feature/m2").stdout.strip()
    logs = _run_pushing(fx, monkeypatch, {1: {2: {"bad/m2.txt": None}}})
    new = T.git(fx.work, "rev-parse", "origin/feature/m2").stdout.strip()
    assert _gated(fx) == [list(range(8)), [0, 1, 3, 4, 5, 6, 7]]
    assert f"#{issues[2]} tip moved {old[:10]} -> {new[:10]}: re-queued, not bisected" in logs
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 2 + ["OPEN"] + ["CLOSED"] * 5
    _requeued(fx, issues[2])
    assert fx.run()[0] == 0 and fx.on_master(2) and len(fx.gates()) == 3


def test_a_moved_bystander_does_not_hide_the_real_culprit(fx, monkeypatch):
    # m0 moved but m3 is the bad one: the rest are still red, so they are bisected and m3 alone is returned
    issues = fx.members(4, bad={3})
    _run_pushing(fx, monkeypatch, {1: {0: {"files/m0.txt": "more\n"}}})
    assert _gated(fx)[:2] == [[0, 1, 2, 3], [1, 2, 3]]
    assert [d[0] for d in fx.dropped()] == [str(issues[3])]
    assert [fx.state_of(i) for i in issues] == ["OPEN", "CLOSED", "CLOSED", "OPEN"]
    _requeued(fx, issues[0])


def test_a_member_red_by_inference_that_moved_is_not_returned(fx, monkeypatch):
    # m3 is pinned by elimination (m0 m1, then m2, are green), but its owner pushed during the last gate
    issues = fx.members(4, bad={3})
    _run_pushing(fx, monkeypatch, {3: {3: {"bad/m3.txt": None}}})
    assert _gated(fx) == [[0, 1, 2, 3], [0, 1], [2]] and fx.dropped() == []
    _requeued(fx, issues[3])


def test_a_member_that_moves_during_the_first_halfs_gate_is_not_gated_in_the_second(fx, monkeypatch):
    # both halves are red (m0, m3); m3 is fixed while the first half gates, so the second half is m2 alone
    issues = fx.members(4, bad={0, 3})
    _run_pushing(fx, monkeypatch, {2: {3: {"bad/m3.txt": None}}})
    assert all(3 not in g for g in _gated(fx)[1:])
    assert [d[0] for d in fx.dropped()] == [str(issues[0])]
    assert [fx.on_master(i) for i in range(4)] == [False, True, True, False]
    _requeued(fx, issues[3])


def test_a_second_half_gated_on_its_own_reads_its_tips_again(fx, monkeypatch):
    # m0 moves while the first half is re-gated after an infrastructure red, and m3 while what is left of that half
    # gates: the second half, gated on its own, is m2 alone
    issues = fx.members(4, bad={0, 3})
    (fx.state / "infra.script").write_text("pass\ninfra\n")
    _run_pushing(fx, monkeypatch, {2: {0: {"bad/m0.txt": None}}, 3: {3: {"bad/m3.txt": None}}})
    assert _gated(fx) == [[0, 1, 2, 3], [0, 1], [1], [2]] and fx.dropped() == []
    _requeued(fx, issues[0])
    _requeued(fx, issues[3])


def test_the_members_left_by_a_moved_one_read_their_tips_again_before_a_re_gate(fx, monkeypatch):
    # m0 moved, so m1 m2 m3 are gated; that gate is an infrastructure red and m1 moves during it: not gated again
    issues = fx.members(4, bad={0})
    (fx.state / "infra.script").write_text("pass\ninfra\n")
    _run_pushing(fx, monkeypatch, {1: {0: {"bad/m0.txt": None}}, 2: {1: {"files/m1.txt": "more\n"}}})
    assert _gated(fx) == [[0, 1, 2, 3], [1, 2, 3], [2, 3]] and fx.dropped() == []
    _requeued(fx, issues[0])
    _requeued(fx, issues[1])


def test_the_members_left_by_a_moved_one_are_a_re_planned_set(fx, monkeypatch):
    # m0's owner pushed the fix and m1 was held after the first red: m1 does not land with the rest
    issues = fx.members(4, bad={0})
    real = R.Cycle.drop_moved

    def hold_then_drop(self, members):
        with open(fx.rc().cfg.overrides, "a") as f:
            f.write(f"hold {issues[1]} wait\n")
        return real(self, members)

    monkeypatch.setattr(R.Cycle, "drop_moved", hold_then_drop)
    _run_pushing(fx, monkeypatch, {1: {0: {"bad/m0.txt": None}}})
    assert _gated(fx) == [[0, 1, 2, 3], [2, 3]]
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN", "CLOSED", "CLOSED"]


@pytest.mark.parametrize("lost, verdict_a", [((1,), "green"), ((0, 1, 2), "withdrawn")])
def test_a_half_that_lost_a_moved_member_does_not_convict_the_other_half(fx, monkeypatch, tmp_path, lost, verdict_a):
    def verdict(ids, ms):
        if ids == ("100", "101", "102"):
            for i in lost:
                ms[i]["status"] = "moved"
            return verdict_a
        return "green"

    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, verdict)
    assert gated == [("100", "101", "102"), ("103", "104")] and returned == []


def test_a_half_regated_after_an_infrastructure_red_reads_the_tips_again(fx, monkeypatch):
    issues = fx.members(4, bad={0})
    (fx.state / "infra.script").write_text("pass\ninfra\n")
    _run_pushing(fx, monkeypatch, {2: {0: {"bad/m0.txt": None}}})
    assert _gated(fx) == [[0, 1, 2, 3], [0, 1], [1], [2, 3]] and fx.dropped() == []
    _requeued(fx, issues[0])


def test_a_moved_suspect_is_not_gated_alone_and_the_members_nobody_named_are(fx, monkeypatch):
    # the red names m0 and m1; both owners push: no lone gate, and m2 m3 are gated as green candidates
    issues = fx.members(4)
    (fx.state / "combo").write_text("files/m0.txt files/m1.txt\n")
    (fx.state / "registry").write_text("files/m0.txt files/m1.txt\n")
    _run_pushing(fx, monkeypatch, {1: {0: {"files/m0.txt": "fixed\n"}, 1: {"files/m1.txt": "fixed\n"}}})
    assert _gated(fx) == [[0, 1, 2, 3], [2, 3]]
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN", "CLOSED", "CLOSED"]
    _requeued(fx, issues[0])
    _requeued(fx, issues[1])


def test_a_suspect_not_yet_gated_that_moved_is_left_out_of_the_remaining_set(fx, monkeypatch):
    # m0 reproduces the red alone and is returned; m1, the other suspect, moved meanwhile: m2 is gated without it
    issues = [fx.member(0, bad=True), fx.member(1), fx.member(2)]
    (fx.state / "combo").write_text("files/m0.txt bad/m0.txt\n")
    (fx.state / "registry").write_text("files/m0.txt files/m1.txt\n")
    _run_pushing(fx, monkeypatch, {2: {1: {"files/m1.txt": "fixed\n"}}})
    assert _gated(fx) == [[0, 1, 2], [0], [2]]
    assert [d[0] for d in fx.dropped()] == [str(issues[0])]
    _requeued(fx, issues[1])


def test_tips_that_cannot_be_fetched_keep_every_member_as_planned(fx, monkeypatch):
    members = [{**m, "status": "planned"} for m in _five(fx)]
    _push(fx, members[0]["branch"], {"scripts/alpha.ts": "fixed\n"})
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.record = {"members": members}
    real = T.git
    monkeypatch.setattr(T, "git", lambda repo, *a, **kw: real(repo, "fetch", "-q", "no-such-remote") if a[0] == "fetch" else real(repo, *a, **kw))
    assert cyc.drop_moved(members) == members and any(ln.startswith("member tips not re-read") for ln in logs)
    monkeypatch.setattr(T, "git", real)
    assert cyc.drop_moved(members) == members[1:] and members[0]["status"] == "moved"


# ── a hold-out re-gates the remaining members ───────────────────────────────────────────
def test_a_red_that_names_a_member_returns_it_and_regates_the_remaining_members(fx):
    issues = fx.members(5, bad={2})
    (fx.state / "name-path").write_text("")
    fx.run()
    gates = fx.gates()
    assert len(gates) == 2                                       # the full set, then the REMAINING four as a set
    assert "bad/m2.txt" in gates[0] and not any("m2" in f for f in gates[1]) and len(gates[1]) == 4
    assert [fx.on_master(i) for i in range(5)] == [True, True, False, True, True]
    # #450: the failure names `bad/m2.txt` on a lint line, not a failing test file: a path-scan return, which is
    # not dropped at its tip the first time (an innocent member is offered again without a re-bank)
    assert fx.dropped() == []
    note = fx.comments(issues[2])
    assert "the one the failure names" in note and "path scan" in note and "not dropped at this tip" in note
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert q[issues[2]]["state"] == "queue"                       # no dropped row, and its launched marker is gone


def test_a_second_path_scan_return_at_the_same_tip_drops_the_member(fx):
    # #450: sparing a path-scan return once per tip, never forever: a member the scan named rightly would
    # otherwise fail one train per cycle at the same tip.
    issues = fx.members(3, bad={1})
    (fx.state / "name-path").write_text("")
    fx.run()
    assert fx.dropped() == []
    fx.member(5)                                                  # a second member, so the next red is attributed again
    fx.run()
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]
    assert fx.comments(issues[1]).count("not dropped at this tip") == 1


def test_a_path_every_member_touches_names_nobody(fx, tmp_path):
    fx.members(3)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    members = [{"issue": str(i), "branch": f"feature/m{i}", "tip": T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip()} for i in range(3)]
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    assert cyc.named_members(base, members, "::error::tests: files/m1.txt differs") == [members[1]]
    assert cyc.named_members(base, members, "::error::x: README.md and files/m0.txt files/m1.txt files/m2.txt") == []
    # an attribute hook that names nobody does not stop the path scan: the text still names a member (#391)
    cyc.rc.hooks["attribute"] = "cat >/dev/null; exit 0"
    assert cyc.named_members(base, members, "AssertionError: files/m1.txt: expected a to equal b") == [members[1]]
    # a hook that names a member is believed as before
    cyc.rc.hooks["attribute"] = "cat >/dev/null; echo " + members[0]["issue"]
    assert cyc.named_members(base, members, "::error::tests: files/m1.txt differs") == [members[0]]
    del cyc.rc.hooks["attribute"]


def test_a_one_file_red_reaching_one_member_of_five_returns_only_that_member(fx):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    # the path scan alone would name #100, #101 and #103 too: the failure text names their files
    assert hits == [members[2]]
    assert TEST_FILE in why["102"] and "direct hit" in why["102"] and "the source it tests" in why["102"]


def test_two_direct_hits_return_both_and_only_them(fx):
    members = _five(fx)
    members[0] = _branch(fx, 0, {TEST_FILE: "// changed\n", "scripts/alpha.ts": "a\n"})   # changes the test itself
    cyc = R.Cycle(fx.rc(), log=lambda m: None)                                             # #102 changes its source
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[0], members[2]]
    assert "the diff changes it" in why["100"] and "the source it tests" in why["102"]


def test_a_member_that_changes_only_a_file_the_test_imports_is_a_direct_hit(fx):
    members = _five(fx)
    members[2] = _branch(fx, 2, {"scripts/lib/shared.ts": "export const x = 2\n"})
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[2]] and "`scripts/lib/shared.ts`, which it imports" in why["102"]


def test_no_direct_hit_falls_through_to_the_path_scan_and_says_so(fx):
    members = _five(fx)[:4]
    members[2] = _branch(fx, 2, {"scripts/unrelated.ts": "u\n"})
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE.replace("scripts/beta.ts scripts/gamma.ts", ""))
    assert hits == [members[0]]
    assert why["100"].startswith("path scan, not the failing file") and f"no member's diff reaches the failing file `{TEST_FILE}`" in why["100"]


def test_a_direct_hit_every_member_shares_names_nobody_and_the_scan_decides(fx):
    members = _five(fx)[:2]
    members = [_branch(fx, i, {"scripts/lib/shared.ts": f"export const x = {i + 5}\n", f"scripts/own{i}.ts": "o\n"}) for i in range(2)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE + "::error::at scripts/own1.ts:3\n")
    assert hits == [members[1]] and why["101"].startswith("path scan")
    assert f"every member's diff reaches the failing file `{TEST_FILE}`" in why["101"]


def test_a_hit_on_the_source_by_name_outranks_a_hit_on_an_imported_helper(fx):
    members = _five(fx)
    members[0] = _branch(fx, 0, {"scripts/lib/shared.ts": "export const x = 9\n"})   # imported helper only
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, _ = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[2]]


def test_a_doc_with_the_tests_stem_or_a_path_in_a_comment_is_no_direct_hit(fx):
    _on_master(fx, {"tests/test_config.py": "# see plugins/x/notes.sh for history\nassert 'scripts/lib/data.sh'\n"})
    members = [_branch(fx, 0, {"docs/config.md": "d\n"}), _branch(fx, 1, {"plugins/x/notes.sh": "n\n"}),
               _branch(fx, 2, {"scripts/lib/data.sh": "d\n"}), _branch(fx, 3, {"src/config.py": "c\n"})]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    red = "   tests/test_config.py: passes on origin/master (this change's)\n::error::pytest: 1 failed\n"
    hits, why = cyc.attribute(base, members, red)
    assert hits == [members[3]] and "`src/config.py`, the source it tests" in why["103"]


def test_the_attribute_hook_is_still_asked_first(fx):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    cyc.rc.hooks["attribute"] = "cat >/dev/null; echo 104"
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[4]] and why["104"] == "named by the project's attribute hook"
    del cyc.rc.hooks["attribute"]


# ── an attribute hook that fails, prints nothing or narrows is visible (#538) ───────────────
RED_TWO_OWNERS = "::error::snapshot: scripts/alpha.ts scripts/beta.ts differ\n"   # #100's and #101's files


def _red_cycle(fx, tmp_path, monkeypatch, text, hook):
    logs, reports, returned, gated = [], [], [], []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.rc.hooks["attribute"] = hook
    red_log = tmp_path / "red.log"
    red_log.write_text(text)
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    monkeypatch.setattr(cyc.say, "report", reports.append)
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append(m["issue"]))
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False, tips=False: gated.append(tuple(m["issue"] for m in ms)) or "green")
    return cyc, logs, reports, returned, gated


@pytest.mark.parametrize("hook,said", [("cat >/dev/null; echo 'no map for snapshot' >&2; exit 1", "exited 1"),
                                       ("cat >/dev/null; exit 0", "printed nothing"),
                                       ("cat >/dev/null; echo 999", "named no member of this set")])
def test_a_hook_that_names_nobody_is_logged_and_the_plugins_own_match_decides(fx, tmp_path, monkeypatch, hook, said):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, hook)
    cyc.bisect_or_attribute(members)
    line = next(ln for ln in logs if ln.startswith("attribute hook"))
    assert said in line and "the plugin's own match names #100 #101" in line
    if said == "exited 1":
        assert "stderr `no map for snapshot`" in line
    assert any(ln.startswith("attribution named 2 of 5 (path scan): #100 #101") for ln in logs)
    assert len(reports) == 1 and reports[0].startswith("train/x: attribute hook " + said)
    assert gated[:2] == [("100",), ("101",)]                         # each suspect alone; never the pair together
    assert not any(g == ("100", "101") for g in gated)


def test_a_failing_hooks_output_is_redacted_and_cannot_ping_or_break_the_report(fx, tmp_path, monkeypatch):
    members = _five(fx)
    hook = ("cat >/dev/null; echo 'curl -H Authorization: Bearer abcdef1234567890 https://u:pw@host/x GH_TOKEN=ghp_abcdefghijklmnop "
            "cc @someone see #12 `x`' >&2; exit 2")
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, hook)
    cyc.bisect_or_attribute(members)
    r = reports[0]
    for leak in ("abcdef1234567890", "u:pw@", "ghp_abcdefghijklmnop", "@someone", "#12", "`x`"):
        assert leak not in r, leak
    assert "exited 2" in r and "[redacted]" in r and r.count("`") == 4        # only the two code spans it opens
    assert "@\u200bsomeone" in r and "#\u200b12" in r
    assert "my secret pass" not in R._one_line("DB_PASSWORD='my secret pass' x")
    t = time.time()
    R._one_line("auth" * 50000 + "\n" + "x" * 100000)                       # a huge blob: bounded, not quadratic
    assert time.time() - t < 1


def test_a_hook_that_names_fewer_than_the_plugins_match_is_believed_and_the_rest_are_named(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, "cat >/dev/null; echo 100")
    cyc.bisect_or_attribute(members)
    assert returned == ["100"]
    line = "attribute hook named #100; the plugin's own match also names #101 (path scan, not the failing file) (not returned)"
    assert line in logs and reports == ["train/x: " + line]
    assert any(ln.startswith("attribution named 1 of 5 (the attribute hook): #100") for ln in logs)


def test_a_hook_that_names_what_the_plugin_names_adds_nothing_to_the_report(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, "cat >/dev/null; printf '100\\n101\\n'")
    cyc.bisect_or_attribute(members)
    assert sorted(returned) == ["100", "101"] and reports == []
    assert not any(ln.startswith("attribute hook") for ln in logs)


def test_a_red_nothing_attributes_says_it_is_bisecting(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, "::error::tests: 1 failed\n", "cat >/dev/null; exit 3")
    monkeypatch.setattr(cyc, "bisect", lambda ms: gated.append("bisect"))
    cyc.bisect_or_attribute(members)
    assert "attribution named nobody; bisecting the 5 members" in logs and gated == ["bisect"]
    assert len(reports) == 1 and "exited 3" in reports[0] and "names nobody either" in reports[0]


def test_a_variable_rooted_source_line_is_an_import():
    refs = R.test_file_refs("tests/test_b.sh", 'source "$ROOT/plugins/autocoder/scripts/lib.sh"\n. "${SCRIPTS}/other.sh"\n')
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/lib.sh"})[0] == 2
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/other.sh"})[0] == 2
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/unrelated.sh"}) is None


def test_failing_test_files_reads_the_retest_lines_else_test_paths_on_error_lines():
    assert R.failing_test_files(RED_ONE_FILE) == [TEST_FILE]
    assert R.failing_test_files("::error::vitest: failed tests/a.test.ts and src/b.ts\nnoise tests/c.test.ts\n") == ["tests/a.test.ts"]
    assert R.failing_test_files("::error::tests: 1 failed\n") == []


def test_the_return_comment_and_log_name_the_failing_file_and_the_evidence(fx, monkeypatch, tmp_path):
    members = _five(fx)
    logs, returned = [], []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    red_log = tmp_path / "red.log"
    red_log.write_text(RED_ONE_FILE)
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::vitest: 1 failed", "log": str(red_log)}}
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append((m["issue"], why)))
    regated = []
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False, tips=False: regated.append([m["issue"] for m in ms]) or "green")
    cyc.bisect_or_attribute(members)
    assert [r[0] for r in returned] == ["102"]
    assert "the one the failure names" in returned[0][1] and TEST_FILE in returned[0][1] and "direct hit" in returned[0][1]
    assert regated == [["100", "101", "103", "104"]]                # the re-gated set is the other four
    line = next(ln for ln in logs if ln.startswith("returned"))
    assert "#102 (direct hit: the failing file" in line and "re-gating the remaining 4" in line


# ── several named members are suspects, gated alone before anyone is returned (#527) ──────
def test_a_combination_red_naming_six_of_eight_returns_only_the_member_that_reproduces(fx):
    # a registry walk prints six members' paths; the defect is the combination of m1 and m3. Each suspect is gated
    # alone: m0, m1, m2 land, m3 then fails alone on a master that holds m1 and is the only one returned; the rest land
    issues = fx.members(8)
    (fx.state / "combo").write_text("files/m1.txt files/m3.txt\n")
    (fx.state / "registry").write_text(" ".join(f"files/m{i}.txt" for i in range(6)) + "\n")
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.run()
    assert [fx.on_master(i) for i in range(8)] == [True, True, True, False, True, True, True, True]
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 3 + ["OPEN"] + ["CLOSED"] * 4
    gates = fx.gates()
    assert len(gates) == 6                                       # the train, m0, m1, m2, m3 alone, then the other four
    assert sorted(gates[5]) == sorted(f"files/m{i}.txt" for i in (4, 5, 6, 7))
    note = fx.comments(issues[3])
    assert "among 6 suspects" in note and "reproduces it" in note and f"#{issues[1]}" in note and "combination" in note
    assert any(ln.startswith("the failure names 6 members, so they are suspects") for ln in logs)


def test_suspects_are_gated_alone_and_only_the_reproducing_one_is_returned(fx, monkeypatch, tmp_path):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    red_log = tmp_path / "red.log"
    red_log.write_text("::error::snapshot: scripts/alpha.ts scripts/beta.ts scripts/gamma.ts differ\n")
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append((m["issue"], drop)))
    verdicts = {("100",): "green", ("101",): "red", ("103", "102", "104"): "green"}
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False, tips=False: gated.append(tuple(m["issue"] for m in ms)) or verdicts[gated[-1]])
    cyc.bisect_or_attribute(members)
    assert gated == [("100",), ("101",), ("103", "102", "104")]  # #103 (not yet gated) goes with the unnamed two
    assert returned == [("101", True)]


def test_suspects_left_when_a_lone_gate_is_infra_stay_in_the_queue_unreturned(fx, monkeypatch, tmp_path):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    red_log = tmp_path / "red.log"
    red_log.write_text("::error::snapshot: scripts/alpha.ts scripts/beta.ts differ\n")
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append(m["issue"]))
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False, tips=False: gated.append(tuple(m["issue"] for m in ms)) or "infra")
    cyc.bisect_or_attribute(members)
    assert gated == [("100",)] and returned == []
