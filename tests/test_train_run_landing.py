"""merge train runner tests (train_run_landing.py): landing: squash landings, keep-open, the landed hook, late landings.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

from train_run_fx import fx, ISSUES_FILE, R, sh, T, tips  # noqa: F401 - `fx` is the fixture


def test_publish_proves_each_member_with_the_other_members_tips_as_its_siblings(fx, monkeypatch):
    """#545: a duplicate-add proof needs another member of the same landing to have added the run the re-merge adds
    again, so the close-out proves each member with the other members' tips, and never with its own."""
    fx.members(3)
    before = tips(fx, 3)
    (fx.state / "squash").write_text("")
    seen, real = {}, T.landing_proof

    def spy(cfg, tip, ref=None, siblings=()):
        if ref is not None and siblings:
            seen[tip] = sorted(siblings)
        return real(cfg, tip, ref, siblings)

    monkeypatch.setattr(T, "landing_proof", spy)
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert seen == {t: sorted(x for x in before if x != t) for t in before}


def test_a_squash_landing_closes_every_member_by_its_content(fx):
    """4.38.0+ lands a train as ONE squash commit, so no member tip is an ancestor of master and no member
    commit is patch-equivalent to one there; the content proof closes them."""
    issues = fx.members(3)
    before = tips(fx, 3)
    (fx.state / "squash").write_text("")
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    assert all(sh("git", "merge-base", "--is-ancestor", t, "origin/master", cwd=fx.work, check=False).returncode != 0 for t in before)
    assert all(T.landing_proof(fx.rc().cfg, t) == "content" for t in before)
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 3
    assert all("landing proof: content" in fx.comments(i) for i in issues)
    assert all(sh("git", "rev-parse", "--verify", "-q", f"origin/feature/m{n}", cwd=fx.work, check=False).returncode != 0 for n in range(3))
    assert fx.dropped() == [] and R.State(fx.rc()).cycle() == {}


def test_a_squash_landing_that_lacks_a_members_work_leaves_that_member_open_and_in_the_queue(fx):
    issues = fx.members(3)
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m1.txt\n")
    code, cyc = fx.run()
    assert code == 0
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "OPEN", "CLOSED"]
    assert "landed on" not in fx.comments(issues[1])
    assert sh("git", "rev-parse", "--verify", "-q", "origin/feature/m1", cwd=fx.work, check=False).returncode == 0
    assert fx.dropped() == [] and R.State(fx.rc()).cycle() == {}
    first = T.plan_queue(fx.rc().cfg)[0]
    assert str(first["issue"]) == str(issues[1]) and first["state"] in ("queue", "launched")


def _stack(fx):
    """Two members: m1 is stacked on m0 and rewrites the line m0 added."""
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    base = fx.member(0, extra={"README.md": "base\nm0 wrote this\n"})
    top = fx.member(1)
    sh("git", "checkout", "-q", "-B", "feature/m1", "origin/feature/m0", cwd=fx.work)
    (fx.work / "README.md").write_text("base\nm1 rewrote it\n")
    sh("git", "commit", "-qam", "m1 on m0", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/m1", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    return [base, top]


def test_a_stacks_base_is_closed_when_the_tip_rewrote_its_line(fx):
    """#681: the base of a landed stack was left open and queued because its line was no longer in master."""
    issues = _stack(fx)
    top = tips(fx, 2)[1]
    (fx.state / "squash").write_text("")
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 2
    assert f"landing proof: stack (carried by {top[:10]}: " in fx.comments(issues[0])
    assert T.plan_queue(fx.rc().cfg) == []


def test_a_dead_cycles_stack_base_is_closed_by_the_landed_tip(fx):
    """#681: the reconcile of a cycle that died after its landing proves the base the same way."""
    issues = _stack(fx)
    both = tips(fx, 2)
    sh("git", "merge", "-q", "--squash", "origin/feature/m1", cwd=fx.work)
    sh("git", "commit", "-qm", "squash of the train", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    state = R.State(fx.rc())
    state.dir.mkdir(parents=True, exist_ok=True)
    state.save_cycle({"started": R.now_iso(), "limit": 8, "sets": [], "trainBranches": [], "members": [
        {"issue": str(i), "branch": f"feature/m{n}", "tip": both[n], "status": "gating", "note": ""} for n, i in enumerate(issues)]})
    fx.run()
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 2 and fx.gates() == []


def test_a_member_with_no_proof_is_called_unproven(fx):
    issues = fx.members(2)
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m1.txt\n")
    logs = []
    R.Cycle(fx.rc(), log=logs.append).run()
    line = next(ln for ln in logs if "the gate says landed but" in ln)
    assert f"#{issues[1]} is unproven in " in line and "left in the queue" in line


def test_a_member_another_landing_already_carried_is_closed_not_queued_again(fx, monkeypatch):
    """#681: the landed commit does not hold m1, but master does by the time the train closes out."""
    issues = fx.members(2)
    m1 = tips(fx, 2)[1]
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m1.txt\n")
    real = R.Cycle.publish

    def publish(self, train, members, landed, log_path):
        sh("git", "fetch", "-q", "origin", cwd=fx.work)
        sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
        sh("git", "merge", "-q", "--no-ff", "-m", "another landing of m1", m1, cwd=fx.work)
        sh("git", "push", "-q", "origin", "master", cwd=fx.work)
        return real(self, train, members, landed, log_path)

    monkeypatch.setattr(R.Cycle, "publish", publish)
    hooked = []
    monkeypatch.setattr(R.Cycle, "landed_hook", lambda self, train, members, unlanded, landed: hooked.append((members, unlanded)))
    fx.run()
    # the landed hook names the train's commit, so a member that commit does not hold is not listed with it
    assert [([m["issue"] for m in a], b) for a, b in hooked] == [([str(issues[0])], [])]
    sha = sh("git", "rev-parse", "origin/master", cwd=fx.work).stdout.strip()
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 2
    assert f"landed on `master` as `{sha[:10]}`" in fx.comments(issues[1])


def _labels_of(fx, issue):
    data = json.loads(T.tracker(fx.rc().cfg, "issue_get", str(issue)).stdout)
    return {lb["name"] if isinstance(lb, dict) else lb for lb in data.get("labels") or []}


def test_a_member_with_a_keep_open_label_is_landed_and_parked_not_closed(fx):
    """#532: `keepOpenOnLandLabels` names labels whose second half happens after the landing (an environment
    apply, an approval). Such a member gets the landing comment, leaves the queue (ready label off) and is
    parked under awaiting-integration; a member without one closes as before."""
    kept = fx.member(0, labels=("needs-azure",))
    plain = fx.member(1)
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": ["needs-azure", "needs-approval"]}))
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.on_master(1)
    assert [fx.state_of(kept), fx.state_of(plain)] == ["OPEN", "CLOSED"]
    assert "landed on `master`" in fx.comments(kept) and "Kept open: `needs-azure`; close it when that half is done." in fx.comments(kept)
    labels = _labels_of(fx, kept)
    assert "awaiting-integration" in labels and "ready-for-review" not in labels and "needs-azure" in labels
    # its newest READY was landed: the planner does not queue it again
    assert all(str(it["issue"]) != str(kept) for it in T.plan_queue(fx.rc().cfg))


def test_a_kept_open_issue_with_a_newer_unlanded_ready_rejoins_the_queue(fx):
    """#532 review: a kept-open member is parked under awaiting-integration, which the planner's list leaves
    out, so a newer READY on a branch the landing did not carry must take the park label off as well."""
    kept = fx.member(0, labels=("needs-azure",))
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": ["needs-azure"]}))
    fx.run()
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    sh("git", "checkout", "-q", "-B", "feature/m0-upper", "origin/master", cwd=fx.work)
    (fx.work / "files").mkdir(exist_ok=True)
    (fx.work / "files/upper.txt").write_text("u\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "upper", cwd=fx.work)
    sh("git", "push", "-q", "origin", "feature/m0-upper", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    sh(sys.executable, str(ISSUES_FILE), "comment", str(kept), "--body", "READY on `feature/m0-upper`", cwd=fx.work)
    assert T.reopen_if_newer_ready(fx.rc().cfg, kept, "feature/m0", landed, kept_open=True)
    labels = _labels_of(fx, kept)
    assert "ready-for-review" in labels and "awaiting-integration" not in labels and fx.state_of(kept) == "OPEN"
    assert "re-queued. This issue stayed open" in fx.comments(kept)
    assert any(str(it["issue"]) == str(kept) for it in T.plan_queue(fx.rc().cfg))


PARTIAL = "::autocoder::close-on-land=false::"


def _ready(fx, issue, body):
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", body, cwd=fx.work)


def test_a_partial_slice_lands_and_stays_open_out_of_the_queue(fx):
    """#600: a newest READY carrying the partial-slice marker on a line of its own lands one slice: the landing
    comment names the sha, the issue stays open with its ready, host and claim labels off and no park label, and
    the planner does not queue it again. A member without the marker closes as before."""
    part = fx.member(0, labels=("working", "host-a"))
    plain = fx.member(1)
    _ready(fx, part, f"READY on `feature/m0`\n{PARTIAL}")
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "train": {**cfg.get("train", {}), "anyLabels": ["host-a", "host-b"]}}))
    _ready(fx, plain, "READY on `feature/m1`")
    sh(sys.executable, str(ISSUES_FILE), "update", str(plain), "--add-label", "host-b", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.on_master(1)
    assert [fx.state_of(part), fx.state_of(plain)] == ["OPEN", "CLOSED"]
    said = fx.comments(part)
    assert "landed on `master` as `" in said and "marks this landing a partial slice" in said
    assert said.count("landed on `master`") == 1
    labels = _labels_of(fx, part)
    assert not labels & {"ready-for-review", "working", "host-a", "awaiting-integration", "merging"}
    assert all(str(it["issue"]) != str(part) for it in T.plan_queue(fx.rc().cfg))


@pytest.mark.parametrize("bodies", [
    # the marker on an older READY does not hold a later landing open
    [f"READY on `feature/m0`\n{PARTIAL}", "READY on `feature/m0`"],
    # a READY that quotes the marker in prose is not a partial slice
    [f"READY on `feature/m0`; the last one carried {PARTIAL} but this one finishes it"],
])
def test_only_the_newest_ready_with_the_marker_alone_on_a_line_keeps_the_issue_open(fx, bodies):
    issue = fx.member(0)
    for b in bodies:
        _ready(fx, issue, b)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(issue) == "CLOSED"


def test_the_partial_slice_check_is_switched_off_by_the_environment(fx, monkeypatch):
    monkeypatch.setenv("AUTOCODER_TRAIN_PARTIAL_SLICE", "off")
    issue = fx.member(0)
    _ready(fx, issue, f"READY on `feature/m0`\n{PARTIAL}")
    assert fx.rc().cfg.partial_slice is False
    code, _ = fx.run()
    assert code == 0 and fx.state_of(issue) == "CLOSED"


def test_the_marker_is_read_in_any_namespace_and_only_from_a_worker_s_newest_ready(fx):
    cfg = fx.rc().cfg
    c = lambda *bodies: [{"body": b, "createdAt": None, "id": None} for b in bodies]   # noqa: E731
    assert T.newest_ready_marks_partial(cfg, c("READY on `feature/m0`\n  ::athena::close-on-land=false::  "))
    assert not T.newest_ready_marks_partial(cfg, c("READY on `feature/m0`\n::athena::close-on-land=true::"))
    # the train's own comment after it is no READY, so the worker's newest READY still decides
    assert T.newest_ready_marks_partial(cfg, c(f"READY on `feature/m0`\n{PARTIAL}", f"{cfg.swarm}: READY noted\n{PARTIAL[:-2]}"))
    assert not T.newest_ready_marks_partial(cfg, c(f"Status: the slice is under review\n{PARTIAL}"))
    # quoted under `> ` it is not on a line of its own (the file backend strips `> ` from its own comment lines, so
    # this case is read here, not through it)
    assert not T.newest_ready_marks_partial(cfg, c(f"READY on `feature/m0`\n> {PARTIAL}"))


def test_keep_open_on_land_labels_default_to_none_and_must_be_a_list(fx, tmp_path):
    assert fx.rc().cfg.keep_open_labels == []
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": "needs-azure"}))
    with pytest.raises(SystemExit, match="keepOpenOnLandLabels"):
        fx.rc()


def test_the_landed_hook_runs_once_after_a_landing_with_the_landing_in_its_environment(fx):
    issues = fx.members(2)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    before = tips(fx, 2)
    fx.train["hooks"] = {"landed": 'printf "%s %s %s %s\\n" "$AUTOCODER_TRAIN_BRANCH" "$AUTOCODER_TRAIN_LANDED" "$AUTOCODER_TRAIN_BASE" "$AUTOCODER_TRAIN_INTEGRATION" >> "$FX_STATE/landed.log"; printf "%s\\n" "$AUTOCODER_TRAIN_MEMBERS" >> "$FX_STATE/landed.log"; pwd >> "$FX_STATE/landed.log"'}
    fx.write_config()
    fx.run()
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    lines = (fx.state / "landed.log").read_text().splitlines()
    head = lines[0].split()
    assert head[0].startswith("train/") and head[1] == T.git(fx.work, "rev-parse", "origin/master").stdout.strip() and head[2] == base and head[3] == "master"
    assert lines[1:3] == [f"{issues[0]}\t{before[0]}\tfeature/m0", f"{issues[1]}\t{before[1]}\tfeature/m1"]
    assert lines[3] == str(fx.work.resolve()) and len(lines) == 4


def test_a_failing_landed_hook_cannot_unland_and_is_reported(fx):
    issues = fx.members(2)
    report = fx.member(9)
    fx.train["hooks"] = {"landed": "echo 'upstream push refused'; exit 4"}
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]
    assert "`landed` hook exited 4" in fx.comments(report) and "upstream push refused" in fx.comments(report)


def test_the_landed_hook_runs_on_a_partial_landing_and_names_the_members_apart(fx):
    issues = fx.members(2)
    before = tips(fx, 2)
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m0.txt\n")
    fx.train["hooks"] = {"landed": 'printf "landed=%s\\nunlanded=%s\\n" "$AUTOCODER_TRAIN_MEMBERS" "$AUTOCODER_TRAIN_UNLANDED" >> "$FX_STATE/landed.log"'}
    fx.write_config()
    fx.run()
    assert (fx.state / "landed.log").read_text().splitlines() == [f"landed={issues[1]}\t{before[1]}\tfeature/m1", f"unlanded={issues[0]}\t{before[0]}\tfeature/m0"]


def test_a_member_landed_after_an_infra_cycle_is_closed_out_not_planned_again(fx):
    # #517: the gate's waiter was killed, the cycle ended `infra`, and the gate's push went through afterwards;
    # the next cycle finds the member's tip on master and closes it out with the landing sha before planning
    issues = fx.members(2)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 2 and len(fx.gates()) == 2
    assert {r["issue"] for r in R.State(fx.rc()).undecided()} == {str(i) for i in issues}
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tip0 = T.git(fx.work, "rev-parse", "origin/feature/m0").stdout.strip()
    sh("git", "push", "-q", "origin", f"{tip0}:refs/heads/master", cwd=fx.work)       # the late landing
    code, _ = fx.run()
    assert code == 0
    assert fx.state_of(issues[0]) == "CLOSED"
    assert f"landed on `master` as `{tip0[:10]}`" in fx.comments(issues[0])
    assert fx.gates()[2:] == [["files/m1.txt"]]                                     # only the other member was planned
    assert fx.state_of(issues[1]) == "CLOSED" and fx.on_master(1)
    assert R.State(fx.rc()).undecided() == []


def test_every_hook_of_a_cycle_gets_the_cycle_s_id_and_the_returned_hook_runs_per_return(fx):
    # a consumer's close-out pairs an attribution, a landing and a return with the cycle that made them
    issues = fx.members(3, bad={2})
    row = 'printf "%s|%s\\n" "$AUTOCODER_TRAIN_CYCLE" '
    fx.train["hooks"] = {
        "attribute": 'cat >/dev/null; ' + row + '"attribute" >> "$FX_STATE/hooks.log"; exit 0',
        "landed": row + '"landed" >> "$FX_STATE/hooks.log"',
        "returned": row + '"returned $AUTOCODER_TRAIN_RETURN_CAUSE $AUTOCODER_TRAIN_RETURNED $AUTOCODER_TRAIN_RETURN_LOG" >> "$FX_STATE/hooks.log"',
    }
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0
    cycle = cyc.record          # the cycle's own record; cycle.json is removed when the cycle ends
    rows = [ln.split("|", 1) for ln in (fx.state / "hooks.log").read_text().splitlines()]
    assert cycle["id"] and cycle["id"] == cycle["started"].replace("-", "").replace(":", "")
    assert rows and {r[0] for r in rows} == {cycle["id"]}                     # one id, on every hook that ran
    kinds = [r[1].split()[0] for r in rows]
    assert "landed" in kinds and kinds.count("returned") == 1
    returned = next(r[1] for r in rows if r[1].startswith("returned")).split()
    assert returned[1] == "defect" and returned[2].split("\t")[0] == str(issues[2])


def test_a_failing_returned_hook_cannot_undo_the_return_and_is_reported(fx):
    issues = fx.members(2, bad={1})
    report = fx.member(9)
    fx.train["hooks"] = {"returned": "echo 'tracker unreachable'; exit 5"}
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and fx.state_of(issues[0]) == "CLOSED" and fx.state_of(issues[1]) == "OPEN"
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]                   # still returned and dropped
    assert "`returned` hook exited 5" in fx.comments(report) and "tracker unreachable" in fx.comments(report)


def test_the_attribute_hook_gets_the_red_s_train_log_and_verdict_line(fx):
    issues = fx.members(3, bad={2})
    fx.train["hooks"] = {"attribute": 'cat >/dev/null; printf "%s|%s|%s\\n" "$AUTOCODER_TRAIN_BRANCH" "$AUTOCODER_TRAIN_LOG" "$AUTOCODER_TRAIN_VERDICT_LINE" >> "$FX_STATE/attr.log"; exit 0'}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0
    branch, log, line = (fx.state / "attr.log").read_text().splitlines()[0].split("|", 2)
    assert branch.startswith("train/") and Path(log).is_file() and branch.replace("/", "-") in Path(log).name
    assert line and line in Path(log).read_text()            # the verdict line the gate judged is in the log the hook is pointed at


def test_the_returned_hook_gets_the_failing_test_files_the_drop_stores(fx, tmp_path):
    fx.members(2)
    fx.train["hooks"] = {"returned": 'printf "%s\\n" "$AUTOCODER_TRAIN_RETURN_FILES" >> "$FX_STATE/files.log"'}
    fx.write_config()
    log = tmp_path / "red.log"
    log.write_text("::error::tests failed: `src/a.test.ts` and `src/b.test.ts` are red on the integrated tree\n")
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"base": "", "id": "x", "members": [{"issue": "5", "tip": "abc1234567", "branch": "feature/m5", "status": "gating", "note": ""}]}
    m = {"issue": "5", "tip": "abc1234567", "branch": "feature/m5"}
    cyc._return_to_owner(m, "the gate failed and this branch is the one the failure names", cause="defect", log_path=log)
    stored = [d for d in fx.dropped() if d[0] == "5"][0][4].split()
    got = [ln for ln in (fx.state / "files.log").read_text().splitlines() if ln]
    assert stored == ["src/a.test.ts", "src/b.test.ts"] and got == stored   # one path per line, the list the drop record keeps


def test_the_returned_hook_gets_no_files_for_a_return_with_no_log(fx):
    fx.members(2)
    fx.train["hooks"] = {"returned": 'printf "[%s]\\n" "$AUTOCODER_TRAIN_RETURN_FILES" >> "$FX_STATE/files.log"'}
    fx.write_config()
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"base": "", "id": "x"}
    m = {"issue": "5", "tip": "abc1234567", "branch": "feature/m5"}
    cyc.returned_hook(m, "conflict at assembly", "conflict", None)
    assert (fx.state / "files.log").read_text().strip() == "[]"
