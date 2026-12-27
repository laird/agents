"""merge queue and train planner (train_lib.py, merge-train.py): READY pickup, overrides, classification,
ordering, the planner (next candidate on conflict, prefilter first, stacks at their tip, a failed merge
cleared) and the mechanical reopen, over a real git fixture repo and the file issue backend."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parent.parent / "plugins" / "autocoder" / "scripts"
sys.path.insert(0, str(SCRIPTS))
import train_lib as T  # noqa: E402

CLI = SCRIPTS / "merge-train.py"
ISSUES_FILE = SCRIPTS / "issues-file.py"


def sh(*cmd, cwd=None, env=None, check=True):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, env={**os.environ, **(env or {})})
    if check and r.returncode != 0:
        raise AssertionError(f"{cmd} failed: {r.stdout}{r.stderr}")
    return r


class Fixture:
    def __init__(self, root: Path, config=None):
        self.root = root
        self.origin = root / "origin.git"
        self.work = root / "work"
        self.issues = root / "issues"
        (root / "gates").mkdir(exist_ok=True)   # the host's own live gates (its /tmp) are never this fixture's
        self.env = {"ISSUE_DIR_PATH": str(self.issues), "XDG_STATE_HOME": str(root / "state"), "AUTOCODER_TRAIN_SCRATCH": str(root / "scratch"),
                    "AUTOCODER_TRAIN_GATE_DIRS": str(root / "gates"),
                    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
                    "AUTOCODER_ISSUE_EVENTS": str(root / "events.jsonl")}
        os.environ.update(self.env)
        sh("git", "init", "-q", "--bare", str(self.origin))
        sh("git", "init", "-q", "-b", "master", str(self.work))
        (self.work / "README.md").write_text("base\n")
        (self.work / "registry.txt").write_text("a\n")
        (self.work / "data.bin").write_text("0\n")
        (self.work / ".gitattributes").write_text("registry.txt merge=union\ndata.bin merge=binary\n")
        sh("git", "add", "-A", cwd=self.work)
        sh("git", "commit", "-q", "-m", "init", cwd=self.work)
        sh("git", "remote", "add", "origin", str(self.origin), cwd=self.work)
        sh("git", "push", "-q", "origin", "master", cwd=self.work)
        sh("git", "fetch", "-q", "origin", cwd=self.work)
        (self.work / ".git/info/exclude").write_text(".autocoder.json\n")   # config must survive branch checkouts
        # the fixture's branches (`feature/x`) carry no issue number: ownership is off unless a test turns it on
        cfg = {"issueSource": "file", "issueDir": str(self.issues), "train": {"branchOwnership": "any", **(config or {})}}
        (self.work / ".autocoder.json").write_text(json.dumps(cfg))
        sh("git", "update-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master", cwd=self.work)

    def cfg(self):
        return T.load_config(self.work)

    def branch(self, name, files, base="master"):
        """Commit <files> on a new branch cut from <base> (a ref in origin) and push it."""
        sh("git", "checkout", "-q", "-B", name, f"origin/{base}", cwd=self.work)
        for p, c in files.items():
            (self.work / p).parent.mkdir(parents=True, exist_ok=True)
            (self.work / p).write_text(c)
        sh("git", "add", "-A", cwd=self.work)
        sh("git", "commit", "-q", "-m", f"work on {name}", cwd=self.work)
        sh("git", "push", "-q", "-f", "origin", name, cwd=self.work)
        sh("git", "checkout", "-q", "master", cwd=self.work)
        sh("git", "fetch", "-q", "origin", cwd=self.work)

    def land(self, name, how="merge"):
        """Land the branch on master and push: a merge commit, a rebase (cherry-pick of its commits) or a
        squash (one commit, as the gate lands a branch that holds merge commits)."""
        sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=self.work)
        if how == "merge":
            sh("git", "merge", "-q", "--no-ff", "-m", f"land {name}", f"origin/{name}", cwd=self.work)
        elif how == "rebase":
            sh("git", "cherry-pick", f"origin/master..origin/{name}", cwd=self.work)
        else:
            sh("git", "merge", "-q", "--squash", f"origin/{name}", cwd=self.work)
            sh("git", "commit", "-q", "-m", f"squash of {name}", cwd=self.work)
        sh("git", "push", "-q", "origin", "master", cwd=self.work)
        sh("git", "fetch", "-q", "origin", cwd=self.work)

    def commit_on(self, name, files, message="more"):
        """One more commit on an existing branch (or on master), pushed."""
        sh("git", "checkout", "-q", "-B", name, f"origin/{name}", cwd=self.work)
        for p, c in files.items():
            (self.work / p).parent.mkdir(parents=True, exist_ok=True)
            if c is None:
                (self.work / p).unlink()
            else:
                (self.work / p).write_text(c)
        sh("git", "add", "-A", cwd=self.work)
        sh("git", "commit", "-q", "-m", message, cwd=self.work)
        sh("git", "push", "-q", "origin", name, cwd=self.work)
        sh("git", "checkout", "-q", "master", cwd=self.work)
        sh("git", "fetch", "-q", "origin", cwd=self.work)

    def issue(self, title, labels=("ready-for-review",), body=""):
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", title, "--body", body,
               *[x for lb in labels for x in ("--label", lb)], cwd=self.work)
        return json.loads(r.stdout)["number"]

    def comment(self, n, body):
        sh(sys.executable, str(ISSUES_FILE), "comment", str(n), "--body", body, cwd=self.work)

    def ready(self, title, branch, labels=("ready-for-review",)):
        n = self.issue(title, labels)
        self.comment(n, f"READY on `{branch}`")
        return n

    def queue(self, **kw):
        return {r["issue"]: r for r in T.plan_queue(self.cfg(), **kw)}

    def plan(self, size=None, **kw):
        cfg = self.cfg()
        return T.plan_train(cfg, T.plan_queue(cfg, **kw), size)


@pytest.fixture
def fx(tmp_path):
    return Fixture(tmp_path)


# ── READY parsing ───────────────────────────────────────────────────────────────────────
def test_branch_candidates_keeps_branch_shapes_only():
    body = "READY `feature/x-1` and `origin/fix/y`, see `docs/page.md`, `master`, `develop`, `feature/x-1`, `notabranch`"
    assert T.branch_candidates(body) == ["feature/x-1", "fix/y"]


def test_branch_candidates_reads_a_version_suffix_as_a_branch_not_a_file():
    """A dependency-update bot names its branch after the version (`...-4.17.21`): an all-digit tail after the last
    dot is no file extension, where `docs/x.md`, `a/b.py` and `data/x.tar.gz` still are files."""
    body = "READY `dependabot/npm_and_yarn/lodash-4.17.21`, `dependabot/pip/app/requests-2.32`, `a/b.py`, `data/x.tar.gz`, `tools/v2.0`"
    assert T.branch_candidates(body) == ["dependabot/npm_and_yarn/lodash-4.17.21", "dependabot/pip/app/requests-2.32", "tools/v2.0"]


def test_ready_comments_reads_blockquote_comments_of_the_file_backend():
    issue = {"body": "spec text\n\n> **2026-11-21 02:00** READY on `a/b`\n> second line\n> **2026-11-21 03:30** another",
             "comments": []}
    cs = T.ready_comments(issue)
    assert [c["createdAt"] for c in cs] == ["2026-11-21T02:00:00Z", "2026-11-21T03:30:00Z"]
    assert cs[0]["body"] == "READY on `a/b`\nsecond line"


def test_ready_comments_keeps_a_multi_line_file_backend_comment_whole():
    """issues-file.py writes a multi-line comment with its first line in the blockquote header and the rest as
    written; every line up to the next header is that comment (the enqueue.sh block is read back whole)."""
    issue = {"body": "spec\n\n> **2026-11-21 02:00** READY `a/b` @ abc\n\n```\n=== preflight (enqueue.sh): PASS === x\n```\nflag: none\n> **2026-11-21 03:00** later", "comments": []}
    cs = T.ready_comments(issue)
    assert [c["createdAt"] for c in cs] == ["2026-11-21T02:00:00Z", "2026-11-21T03:00:00Z"]
    assert cs[0]["body"] == "READY `a/b` @ abc\n\n```\n=== preflight (enqueue.sh): PASS === x\n```\nflag: none"
    assert cs[1]["body"] == "later"


def test_ready_comments_keeps_tracker_timestamps_and_none_when_absent():
    issue = {"comments": [{"body": "x", "createdAt": "2026-01-01T00:00:00Z"}, {"body": "y"}]}
    assert [c["createdAt"] for c in T.ready_comments(issue)] == ["2026-01-01T00:00:00Z", None]


def test_pick_ready_prefers_the_newest_ready_naming_an_existing_branch(fx):
    fx.branch("feature/real", {"a.txt": "1\n"})
    cfg = fx.cfg()
    cs = [{"body": "READY `feature/real`", "createdAt": None},
          {"body": "rebase and re-READY, no branch named", "createdAt": None},
          {"body": "READY `feature/gone`", "createdAt": None}]
    assert T.pick_ready(cfg, cs, 1)["branch"] == "feature/real"


def test_pick_ready_reports_the_tried_names_when_none_exists(fx):
    p = T.pick_ready(fx.cfg(), [{"body": "READY `feature/gone`", "createdAt": None}], 1)
    assert p["branch"] is None and p["candidates"] == ["feature/gone"]


def test_pick_ready_note_pattern_skips_coordinator_notes_for_the_fallback(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "notePattern": r"^\[coordinator\]"}}))
    cfg = T.load_config(fx.work, fx.root / "c.json")
    cs = [{"body": "READY from the worker", "createdAt": None}, {"body": "[coordinator] READY again please", "createdAt": None}]
    assert T.pick_ready(cfg, cs, 1)["body"] == "READY from the worker"


PREFLIGHT_BODY = ("READY `{b}` @ {sha} (enqueued from a host that does not gate: preflight only, no pre-check; the batch gate is the first full test).\n\n"
                  "```\n=== preflight (enqueue.sh): PASS === tree {sha} on origin/master 0123456789 === host h === 3s\n"
                  "PASS fetch   0s  origin/master at 0123456789\n=== preflight: PASS -- not gated on this host; the batch gate is the test ===\n```\nflag: none")


def preflight_body(fx, b, sha=None):
    """enqueue.sh's READY for branch <b>: it names the branch's tip (the real one unless a sha is given)."""
    return PREFLIGHT_BODY.format(b=b, sha=sha or T.short_tip(fx.cfg(), b))


def test_pick_ready_marks_a_preflight_ready_by_its_block_and_a_plain_one_as_ready(fx):
    fx.branch("feature/pf", {"pf.txt": "1\n"})
    cfg = fx.cfg()
    pf = T.pick_ready(cfg, [{"body": preflight_body(fx, "feature/pf"), "createdAt": None}], 1)
    assert (pf["branch"], pf["basis"]) == ("feature/pf", "preflight")
    plain = T.pick_ready(cfg, [{"body": "READY `feature/pf`, prebank PASS", "createdAt": None}], 1)
    assert plain["basis"] == "ready"
    failed = T.pick_ready(cfg, [{"body": preflight_body(fx, "feature/pf").replace(": PASS ===", ": FAIL ==="), "createdAt": None}], 1)
    assert failed["basis"] == "ready"   # only the PASS block is a preflight READY; a pasted FAIL block is a plain (and odd) READY


def test_preflight_pattern_is_configurable(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "preflightPattern": r"PREFLIGHTED BY HAND"}}))
    cfg = T.load_config(fx.work, fx.root / "c.json")
    assert T.ready_basis(cfg, "READY `a/b` PREFLIGHTED BY HAND") == "preflight"
    assert T.ready_basis(cfg, preflight_body(fx, "a/b", "abc1234")) == "ready"


def test_queue_takes_a_preflight_ready_as_a_first_class_item_and_says_so(fx):
    """The READY enqueue.sh posts (a host that does not gate) is launchable like any other; its row carries
    basis `preflight`, its note says the batch gate is its first full test, the status line counts it, and
    the planner trains it; a non-launchable preflight item keeps its own state's note."""
    fx.branch("feature/pf", {"pf.txt": "1\n"})
    fx.branch("feature/plain", {"plain.txt": "1\n"})
    fx.branch("feature/pf-landed", {"pfl.txt": "1\n"})
    pf = fx.issue("pf"); fx.comment(pf, preflight_body(fx, "feature/pf"))
    plain = fx.ready("plain", "feature/plain")
    landed = fx.issue("pf-landed"); fx.comment(landed, preflight_body(fx, "feature/pf-landed"))
    fx.land("feature/pf-landed")
    q = fx.queue()
    assert (q[pf]["state"], q[pf]["basis"], q[pf]["note"]) == ("queue", "preflight", T.PREFLIGHT_NOTE)
    assert (q[plain]["state"], q[plain]["basis"], q[plain]["note"]) == ("queue", "ready", "-")
    assert (q[landed]["state"], q[landed]["basis"], q[landed]["note"]) == ("on-master", "preflight", "landing proof: ancestor")
    line = T.status_line(list(q.values()), when="W")
    assert "3 ready" in line and "| 2 preflight" in line
    out, fault = fx.plan(size=4)
    assert fault is None
    assert [k for k in kinds(out) if k[0] == "train"] == [("train", pf), ("train", plain)]
    assert any(r.startswith(f"train\t{pf}\tfeature/pf\t") and r.endswith(T.PREFLIGHT_NOTE) for r in out)


def test_pick_ready_is_none_without_a_ready_comment(fx):
    assert T.pick_ready(fx.cfg(), [{"body": "working on it", "createdAt": None}], 1) is None


# ── the queue ───────────────────────────────────────────────────────────────────────────
def test_queue_orders_first_then_lane_then_priority_then_age(fx):
    for i, b in enumerate("abcd"):
        fx.branch(f"feature/{b}", {f"{b}.txt": "1\n"})
    low = fx.ready("low", "feature/a", ("ready-for-review", "P3"))
    high = fx.ready("high", "feature/b", ("ready-for-review", "P0"))
    hot = fx.ready("hot", "feature/c", ("ready-for-review", "P3", "hotfix"))
    pinned = fx.ready("pinned", "feature/d", ("ready-for-review", "P3"))
    fx.cfg().overrides.parent.mkdir(parents=True, exist_ok=True)
    fx.cfg().overrides.write_text(f"first {pinned}\n")
    order = [r["issue"] for r in T.plan_queue(fx.cfg())]
    assert order == [pinned, hot, high, low]


def test_queue_requires_every_ready_label_and_a_ready_comment(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.ready("no second label", "feature/a")
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "readyLabels": ["ready-for-review", "host:x"]}}))
    cfg = T.load_config(fx.work, fx.root / "c.json")
    assert T.plan_queue(cfg) == []
    quiet = fx.issue("labelled but never said READY")
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg())}
    assert rows[quiet]["state"] == "unread" and rows[quiet]["branch"] == "-"   # a row, never launchable: a labelled item is never passed over silently
    assert quiet not in {r["issue"] for r in rows.values() if r["state"] == "queue"}


def test_queue_any_labels_takes_an_item_carrying_at_least_one_of_them(fx):
    """`anyLabels` is a scope ("at least one of"), beside `readyLabels` ("all of")."""
    for b in "abc":
        fx.branch(f"feature/{b}", {f"{b}.txt": "1\n"})
    mac = fx.ready("from the mac", "feature/a", ("ready-for-review", "host:mac"))
    linux = fx.ready("from the linux host", "feature/b", ("ready-for-review", "host:linux-a"))
    unscoped = fx.ready("no host label", "feature/c")
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "anyLabels": ["host:linux-a", "host:mac"]}}))
    cfg = T.load_config(fx.work, fx.root / "c.json")
    assert cfg.any_labels == ["host:linux-a", "host:mac"]
    assert {r["issue"] for r in T.plan_queue(cfg)} == {mac, linux}
    fx.root.joinpath("one.json").write_text(json.dumps({"train": {"branchOwnership": "any", "anyLabels": ["host:mac"]}}))
    assert [r["issue"] for r in T.plan_queue(T.load_config(fx.work, fx.root / "one.json"))] == [mac]
    # no anyLabels: no scope, every READY is an item (the default is unchanged)
    assert fx.cfg().any_labels == []
    assert {r["issue"] for r in T.plan_queue(fx.cfg())} == {mac, linux, unscoped}


def test_queue_ready_states_lists_a_claimed_issue_when_configured(fx):
    """`readyStates` is the tracker states the queue lists. A tracker's `open` is its claimable queue, so
    with the default `["open"]` a READY on a claimed (`working`) issue is no item; `["open", "working"]`
    lists both, an issue under two states is one item, and an unknown state refuses to load."""
    fx.branch("feature/free", {"free.txt": "1\n"})
    fx.branch("feature/held", {"held.txt": "1\n"})
    free = fx.ready("free", "feature/free")
    held = fx.ready("held", "feature/held")
    sh(sys.executable, str(ISSUES_FILE), "claim", str(held), cwd=fx.work)   # working/ until it lands
    assert fx.cfg().ready_states == ["open"]
    assert [r["issue"] for r in T.plan_queue(fx.cfg())] == [free]
    fx.root.joinpath("both.json").write_text(json.dumps({"train": {"branchOwnership": "any", "readyStates": ["open", "working"]}}))
    cfg = T.load_config(fx.work, fx.root / "both.json")
    assert cfg.ready_states == ["open", "working"]
    assert {r["issue"] for r in T.plan_queue(cfg)} == {free, held}
    fx.root.joinpath("twice.json").write_text(json.dumps({"train": {"branchOwnership": "any", "readyStates": ["all", "open", "working"]}}))
    rows = T.plan_queue(T.load_config(fx.work, fx.root / "twice.json"))
    assert sorted(r["issue"] for r in rows) == sorted([free, held])   # once each
    fx.root.joinpath("typo.json").write_text(json.dumps({"train": {"branchOwnership": "any", "readyStates": ["open", "wroking"]}}))
    with pytest.raises(SystemExit, match=r"train\.readyStates in .*typo\.json .*wroking"):
        T.load_config(fx.work, fx.root / "typo.json")
    fx.root.joinpath("empty.json").write_text(json.dumps({"train": {"branchOwnership": "any", "readyStates": []}}))
    assert T.load_config(fx.work, fx.root / "empty.json").ready_states == ["open"]   # empty = the default


def test_queue_states(fx):
    fx.branch("feature/ok", {"ok.txt": "1\n"})
    fx.branch("feature/held", {"held.txt": "1\n"})
    fx.branch("feature/flying", {"flying.txt": "1\n"})
    fx.branch("feature/c1", {"README.md": "c1\n"})
    fx.branch("feature/c2", {"README.md": "c2\n"})
    fx.branch("feature/landed", {"landed.txt": "1\n"})
    ok = fx.ready("ok", "feature/ok")
    held = fx.ready("held", "feature/held")
    flying = fx.ready("flying", "feature/flying")
    gone = fx.ready("gone", "feature/never-pushed")
    onm = fx.ready("onm", "feature/landed")
    fx.land("feature/landed")
    c1 = fx.ready("c1", "feature/c1")
    cfg = fx.cfg()
    cfg.overrides.parent.mkdir(parents=True, exist_ok=True)
    cfg.overrides.write_text(f"# a comment\nhold {held} waiting on the owner\n")
    fx.land("feature/c1")   # c2 now conflicts with master in README.md
    c2 = fx.ready("c2", "feature/c2")
    q = fx.queue(in_flight=[flying])
    assert q[ok]["state"] == "queue"
    assert (q[held]["state"], q[held]["note"]) == ("hold", "waiting on the owner")
    assert q[flying]["state"] == "in-flight"
    assert (q[gone]["state"], q[gone]["note"]) == ("no-branch", "feature/never-pushed")
    assert q[onm]["state"] == "on-master"
    assert q[c1]["state"] == "on-master"
    assert q[c2]["state"] == "conflict" and "README.md" in q[c2]["note"] and "prefilter" in q[c2]["note"]


def test_landing_proof_names_how_master_carries_a_branch(fx):
    cfg = fx.cfg()
    fx.branch("feature/merged", {"a.txt": "1\n"})
    fx.land("feature/merged")
    fx.branch("feature/rebased", {"b.txt": "1\n"})
    fx.commit_on("master", {"m.txt": "1\n"})   # master moved, so the rebase rewrites the commit
    fx.land("feature/rebased", how="rebase")
    fx.branch("feature/squashed", {"c.txt": "1\n"})
    fx.commit_on("feature/squashed", {"d.txt": "1\n"})
    fx.land("feature/squashed", how="squash")
    fx.branch("feature/open", {"e.txt": "1\n"})
    assert T.landing_proof(cfg, "origin/feature/merged") == "ancestor"
    assert T.landing_proof(cfg, "origin/feature/rebased") == "patch"
    assert T.landing_proof(cfg, "origin/feature/squashed") == "content"
    assert T.landing_proof(cfg, "origin/feature/open") == ""
    fx.commit_on("master", {"README.md": "edited after the landings\n"})
    assert T.landing_proof(cfg, "origin/feature/squashed") == "content"   # a later landing elsewhere does not unland it
    fx.commit_on("master", {"c.txt": None}, "revert part of the squash")
    assert T.landing_proof(cfg, "origin/feature/squashed") == ""          # its work is no longer all there


def test_landing_proof_reads_an_adjacent_append_conflict_as_landed(fx):
    """Two members appended a section at the same place of one page; the batch merged them cleanly and
    landed as one squash commit. Each member's re-merge onto the landed commit now conflicts with the
    other's lines right there. Every line each member added is in master, so the proof says `lines`;
    a member whose added line is missing from master still proves nothing."""
    cfg = fx.cfg()
    fx.commit_on("master", {"notes.md": "# Notes\n\n## 23. Earlier\n\n- old row\n"})
    fx.branch("feature/a", {"notes.md": "# Notes\n\n## 23. Earlier\n\n- old row\n\n## 24. From A\n\n- a row\n"})
    fx.branch("feature/b", {"notes.md": "# Notes\n\n## 23. Earlier\n\n- old row\n\n## 24. From B\n\n- b row\n"})
    # the batch's own merge resolved the two appends side by side and landed once
    fx.commit_on("master", {"notes.md": "# Notes\n\n## 23. Earlier\n\n- old row\n\n## 24. From A\n\n- a row\n\n## 24. From B\n\n- b row\n"},
                 "squash of the batch")   # both headings kept as written (the numbering clash is the page's, not the proof's)
    pa = T.landing_proof(cfg, "origin/feature/a")
    pb = T.landing_proof(cfg, "origin/feature/b")
    assert pa.startswith("lines (") and "notes.md" in pa, pa
    assert pb.startswith("lines (") and "notes.md" in pb, pb
    # a branch whose appended line never reached master is not landed, conflict or not
    fx.branch("feature/c", {"notes.md": "# Notes\n\n## 23. Earlier\n\n- old row\n\n## 24. From C\n\n- c row\n"})
    assert T.landing_proof(cfg, "origin/feature/c") == ""


def test_landing_proof_reads_a_folded_duplicate_addition_as_landed(fx):
    """#545: two members added the same function at the same spot; the landing holds it ONCE, somewhere a
    member's stale hunk no longer lines up with. Re-merging that member is clean but adds the function a
    second time. Every line it added is in master and the other member of the landing added the same run,
    so the proof says `duplicate-add`. Without that sibling evidence it proves nothing: a copy master holds
    for another reason is not the member's. A member whose function body differs from master's copy is
    still not landed, and landing_gap names the missing line."""
    cfg = fx.cfg()
    base = "import os\n\ndef a():\n    pass\n\ndef z():\n    pass\n"
    fn = "\ndef helper():\n    return 42\n"
    fx.commit_on("master", {"t.py": base})
    with_fn = "import os\n\ndef a():\n    pass\n" + fn + "\ndef z():\n    pass\n"
    fx.branch("feature/a", {"t.py": with_fn})
    fx.branch("feature/b", {"t.py": with_fn})
    # the batch's assembly folded the two copies into one, after z(), and another landing edited the top
    fx.commit_on("master", {"t.py": "import os\nimport sys\n\ndef a():\n    pass\n\ndef z():\n    pass\n" + fn},
                 "squash of the batch")
    ref_tree = sh("git", "rev-parse", "origin/master^{tree}", cwd=fx.work).stdout.strip()
    merged = sh("git", "merge-tree", "--write-tree", "origin/master", "origin/feature/a", cwd=fx.work, check=False)
    assert merged.returncode == 0 and merged.stdout.split()[0] != ref_tree   # the shape: clean, yet not ref's tree
    for b, sib in (("a", "b"), ("b", "a")):
        assert T.landing_proof(cfg, f"origin/feature/{b}", None, [f"origin/feature/{sib}"]) == "duplicate-add: t.py"
        # no siblings (the queue, a reopen check): the re-added run is not proven to be this member's
        assert T.landing_proof(cfg, f"origin/feature/{b}") == ""
    # a sibling that added something else is no evidence either, and the member's own tip is not its sibling
    fx.branch("feature/o", {"t.py": base.replace("import os\n", "import os\nimport re\n")})
    assert T.landing_proof(cfg, "origin/feature/a", None, ["origin/feature/o"]) == ""
    assert T.landing_proof(cfg, "origin/feature/a", None, ["origin/feature/a"]) == ""
    # a member whose helper returns something else did not land: its own line is missing from master
    fx.branch("feature/c", {"t.py": with_fn.replace("return 42", "return 7")})
    assert T.landing_proof(cfg, "origin/feature/c", None, ["origin/feature/a"]) == ""
    assert T.landing_gap(cfg, "origin/feature/c") == "t.py:     return 7"
    # a member that adds a common line the file holds elsewhere did not land it: one line proves nothing
    fx.commit_on("master", {"r.py": "def f():\n    x = 1\n\ndef g():\n    x = 1\n    return None\n"})
    fx.branch("feature/r", {"r.py": "def f():\n    x = 1\n    return None\n\ndef g():\n    x = 1\n    return None\n"})
    fx.commit_on("master", {"r.py": "def f():\n    x = 1\n\ndef g():\n    x = 1\n    return None\n# other\n"})
    assert T.landing_proof(cfg, "origin/feature/r", None, ["origin/feature/a"]) == ""
    # ...nor two lines that occur in ref only apart from each other
    fx.commit_on("master", {"q.py": "def f():\n    pass\n\ndef g():\n    y = 2\n\ndef h():\n    z = 3\n"})
    fx.branch("feature/q", {"q.py": "def f():\n    pass\n    y = 2\n    z = 3\n\ndef g():\n    y = 2\n\ndef h():\n    z = 3\n"})
    fx.commit_on("master", {"q.py": "def f():\n    pass\n\ndef g():\n    y = 2\n\ndef h():\n    z = 3\n# other\n"})
    assert T.landing_proof(cfg, "origin/feature/q", None, ["origin/feature/a"]) == ""
    # ...nor a boilerplate pair the file already holds elsewhere, when no other member of the landing added it
    fx.commit_on("master", {"e.py": "def f():\n    open(p)\n\ndef g():\n    try:\n        x()\n    except OSError:\n        pass\n"})
    fx.branch("feature/x", {"e.py": "def f():\n    open(p)\n    except OSError:\n        pass\n\ndef g():\n    try:\n        x()\n    except OSError:\n        pass\n"})
    fx.commit_on("master", {"e.py": "def f():\n    open(p)\n\ndef g():\n    try:\n        x()\n    except OSError:\n        pass\n# other\n"})
    assert T.landing_proof(cfg, "origin/feature/x", None, ["origin/feature/a", "origin/feature/b"]) == ""
    # a member that adds lines master holds plus a new file is not this shape either
    fx.branch("feature/d", {"t.py": with_fn, "new.py": "x = 1\n"})
    assert T.landing_proof(cfg, "origin/feature/d", None, ["origin/feature/a"]) == ""


def _tip(fx, name):
    return sh("git", "rev-parse", f"origin/{name}", cwd=fx.work).stdout.strip()


LINES = [f"line {i}\n" for i in range(12)]


def _page(**edits):
    """The twelve-line page with `l<i>` replaced."""
    return "".join(edits.get(f"l{i}", ln.rstrip("\n")) + "\n" for i, ln in enumerate(LINES))


def test_carried_proof_proves_a_stacks_base_by_its_landed_tip(fx):
    """#681: the stack's tip rewrote the line its base added, and both landed in one squash commit. The base's
    line is not in master, so alone it proves nothing; the landed tip carries it."""
    cfg = fx.cfg()
    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/base", {"p.txt": _page(l5="base wrote this")})
    fx.branch("feature/top", {"p.txt": _page(l5="top rewrote it")}, base="feature/base")
    base, top = _tip(fx, "feature/base"), _tip(fx, "feature/top")
    assert T.carried_proof(cfg, base, others=[top]) == ""   # nothing has landed yet
    fx.land("feature/top", how="squash")
    assert T.landing_proof(cfg, base, None, [top]) == ""
    assert T.carried_proof(cfg, base, others=[top]) == f"stack (carried by {top[:10]}: content)"
    assert T.carried_proof(cfg, base) == "" and T.carried_proof(cfg, base, others=[base]) == ""
    # the proof is one-way: a landed base says nothing about a tip above it
    fx.branch("feature/higher", {"new.txt": "x\n"}, base="feature/top")
    assert T.carried_proof(cfg, _tip(fx, "feature/higher"), others=[base, top]) == ""


def test_carried_proof_merges_a_sibling_stacked_on_an_earlier_version(fx):
    """#681: `top` was cut before `base` got its second commit, so it does not contain base's tip."""
    cfg = fx.cfg()
    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/base", {"p.txt": _page(l2="base wrote this")})
    fx.branch("feature/top", {"p.txt": _page(l2="top rewrote it")}, base="feature/base")
    fx.commit_on("feature/base", {"p.txt": _page(l2="base wrote this", l9="base, second commit")})
    base, top = _tip(fx, "feature/base"), _tip(fx, "feature/top")
    fx.land("feature/top", how="squash")
    assert T.carried_proof(cfg, base, others=[top]) == ""   # its second commit is not there
    fx.commit_on("master", {"p.txt": _page(l2="top rewrote it", l9="base, second commit")})
    assert T.landing_proof(cfg, base, None, [top]) == ""
    assert T.carried_proof(cfg, base, others=[top]) == f"merged with {top[:10]}: content"


def test_carried_proof_merges_two_siblings_that_each_rewrote_part_of_the_base(fx):
    """#681: neither sibling is provable alone (the other rewrote a line it carries); the three together are."""
    cfg = fx.cfg()
    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/base", {"p.txt": _page(l1="base 1", l10="base 10")})
    fx.branch("feature/a", {"p.txt": _page(l1="a rewrote 1", l10="base 10")}, base="feature/base")
    fx.branch("feature/b", {"p.txt": _page(l1="base 1", l10="b rewrote 10")}, base="feature/base")
    fx.commit_on("master", {"p.txt": _page(l1="a rewrote 1", l10="b rewrote 10")}, "squash of the train")
    tips = [_tip(fx, f"feature/{n}") for n in ("base", "a", "b")]
    for t in tips:
        others = [o for o in tips if o != t]
        assert T.landing_proof(cfg, t, None, others) == ""
        proof = T.carried_proof(cfg, t, others=others)
        assert proof.startswith("merged with ") and proof.endswith(": content"), proof


def test_carried_proof_never_proves_a_member_whose_work_is_missing(fx):
    """A landed sibling lends nothing to a member that merges cleanly beside it but is not in master, nor to one
    that conflicts with it, nor to one that changed only a driver-owned path."""
    cfg = fx.cfg()
    sh("git", "config", "merge.theirs.driver", "cp %B %A", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text() if (fx.work / ".gitattributes").exists() else ""
    fx.commit_on("master", {".gitattributes": attrs + "gen.txt merge=theirs\n", "p.txt": _page(), "gen.txt": "g\n"})
    fx.branch("feature/landed", {"p.txt": _page(l5="landed")})
    fx.branch("feature/file", {"other.txt": "x\n"})
    fx.branch("feature/line", {"p.txt": _page(l10="missing")})
    fx.branch("feature/clash", {"p.txt": _page(l5="clash")})
    fx.branch("feature/gen", {"gen.txt": "mine\n"})
    fx.land("feature/landed", how="squash")
    names = ("landed", "file", "line", "clash", "gen")
    tips = {n: _tip(fx, f"feature/{n}") for n in names}
    assert T.landing_proof(cfg, tips["landed"]) == "patch"
    for n in names[1:]:
        others = [t for o, t in tips.items() if o != n]
        assert T.landing_proof(cfg, tips[n], None, others) == "", n
        assert T.carried_proof(cfg, tips[n], None, others) == "", n


@pytest.mark.parametrize("edit", [{"l1": "line 1\n    check()"}, {"l1": "line 2", "l2": "line 1"}], ids=["guard", "swap"])
@pytest.mark.parametrize("stacked", [False, True])
def test_carried_proof_takes_no_line_count_for_a_missing_hunk(fx, edit, stacked):
    """#681 review: another landing edits beside the landed branch and happens to hold the member's line elsewhere,
    so the proof of the two together is `lines`, which counts lines and not places. It says nothing of the member."""
    cfg = fx.cfg()
    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/m", {"p.txt": _page(**edit)})
    fx.branch("feature/landed", {"p.txt": _page(l8="landed", **(edit if stacked else {}))}, base="feature/m" if stacked else "master")
    fx.commit_on("master", {"p.txt": _page(l8="landed")}, "only the line-8 edit")
    fx.commit_on("master", {"p.txt": _page(l8="landed", l9="line 9 again\n    check()")}, "another landing")
    m, landed = _tip(fx, "feature/m"), _tip(fx, "feature/landed")
    whole = landed if stacked else T._merged_commit(cfg, m, landed)
    assert T.landing_proof(cfg, whole).startswith("lines (")   # the weak proof that must not carry the member
    assert T.landing_proof(cfg, m) == "" and T.carried_proof(cfg, m, others=[landed]) == ""


@pytest.mark.parametrize("stacked", [False, True])
def test_carried_proof_does_not_revive_a_reverted_landing(fx, stacked):
    """#681 review: `later` was cut from a master that held m's landing, and master then reverted it. Judged from
    later's merge base, m changes nothing and the revert looks like master's own edit."""
    cfg = fx.cfg()
    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/m", {"p.txt": _page(l1="m 1")})
    fx.commit_on("feature/m", {"p.txt": _page(l1="m 1", l5="m 5")})
    fx.land("feature/m", how="squash")
    fx.branch("feature/later", {"later.txt": "1\n"})
    if stacked:   # later also merged m's branch
        sh("git", "checkout", "-q", "feature/later", cwd=fx.work)
        sh("git", "merge", "-q", "--no-ff", "-m", "merge m", "origin/feature/m", cwd=fx.work)
        sh("git", "push", "-q", "origin", "feature/later", cwd=fx.work)
        sh("git", "checkout", "-q", "master", cwd=fx.work)
    fx.commit_on("master", {"p.txt": _page()}, "revert m")
    fx.land("feature/later", how="squash")
    m, later = _tip(fx, "feature/m"), _tip(fx, "feature/later")
    assert T.landing_proof(cfg, later) in ("patch", "content")
    assert T.landing_proof(cfg, m) == "" and T.carried_proof(cfg, m, others=[later]) == ""


@pytest.mark.parametrize("stacked", [False, True])
def test_carried_proof_compares_every_merge_base(fx, stacked):
    """#681 review: a criss-cross gives `later` two merge bases, one of them m's reverted landing, and plain
    `git merge-base` prints only the one it shares with m."""
    cfg = fx.cfg()

    def merge(into, *names):
        sh("git", "checkout", "-q", "-B", into, f"origin/{into}", cwd=fx.work)
        for n in names:
            sh("git", "merge", "-q", "--no-ff", "-m", f"merge {n}", f"origin/{n}", cwd=fx.work)
        sh("git", "push", "-q", "origin", into, cwd=fx.work)
        sh("git", "checkout", "-q", "master", cwd=fx.work)
        sh("git", "fetch", "-q", "origin", cwd=fx.work)

    fx.commit_on("master", {"p.txt": _page()})
    fx.branch("feature/m", {"p.txt": _page(l1="m 1")})
    fx.commit_on("feature/m", {"p.txt": _page(l1="m 1", l5="m 5")})   # two commits, so the squash is no `patch`
    fx.branch("feature/shared", {"s.txt": "1\n"})
    fx.land("feature/m", how="squash")
    fx.branch("feature/later", {"later.txt": "1\n"})
    merge("feature/m", "feature/shared")
    merge("feature/later", "feature/m" if stacked else "feature/shared")
    fx.commit_on("master", {"p.txt": _page()}, "revert m")
    fx.land("feature/shared")
    fx.commit_on("master", {"later.txt": "1\n"}, "later lands")
    m, later = _tip(fx, "feature/m"), _tip(fx, "feature/later")
    all_bases = lambda t: set(sh("git", "merge-base", "--all", "origin/master", t, cwd=fx.work).stdout.split())
    assert len(all_bases(later)) == 2 and all_bases(m) < all_bases(later)
    assert T.landing_proof(cfg, m) == "" and T.carried_proof(cfg, m, others=[later]) == ""


def test_carried_proof_refuses_a_driver_only_base_the_tip_landed_without(fx):
    """#681 review: the tip landed without its base, and the only path that differs is the driver-owned one the
    tip's proof used to ignore: the base's entire work. Since #711 the tip's own proof refuses this one (the row
    `row` it carries never landed); the next test keeps the carried-proof guard covered."""
    cfg = fx.cfg()
    sh("git", "config", "merge.theirs.driver", "cp %B %A", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text() if (fx.work / ".gitattributes").exists() else ""
    fx.commit_on("master", {".gitattributes": attrs + "reg.txt merge=theirs\n", "reg.txt": "a\n"})
    fx.branch("feature/base", {"reg.txt": "a\nrow\n"})
    fx.branch("feature/top", {"top.txt": "1\n"}, base="feature/base")
    fx.commit_on("master", {"top.txt": "1\n", "reg.txt": "a\nother\n"}, "the tip alone, and another row")
    base, top = _tip(fx, "feature/base"), _tip(fx, "feature/top")
    assert T.landing_proof(cfg, top) == ""
    assert T.landing_gap(cfg, top) == "reg.txt: row"
    assert T.carried_proof(cfg, base, others=[top]) == ""


def test_carried_proof_refuses_a_driver_only_base_behind_a_restamp(fx):
    """#681 guard, after #711: the base only re-stamps a driver-owned line that master re-stamped differently,
    so the tip still proves `drivers`; a base with no plain path must not be carried by that proof."""
    cfg = fx.cfg()
    sh("git", "config", "merge.theirs.driver", "cp %B %A", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text() if (fx.work / ".gitattributes").exists() else ""
    fx.commit_on("master", {".gitattributes": attrs + "reg.txt merge=theirs\n", "reg.txt": "a\nstamp: 0\n"})
    fx.branch("feature/base", {"reg.txt": "a\nstamp: base\n"})
    fx.branch("feature/top", {"top.txt": "1\n"}, base="feature/base")
    fx.commit_on("master", {"top.txt": "1\n", "reg.txt": "a\nstamp: master\n"}, "the tip alone, re-stamped")
    base, top = _tip(fx, "feature/base"), _tip(fx, "feature/top")
    assert T.landing_proof(cfg, top) == "drivers (ignored driver-owned: reg.txt)"
    assert T.carried_proof(cfg, base, others=[top]) == ""


def test_landing_gap_names_a_duplicate_readd_beside_a_driver_owned_difference(fx):
    """#545: a re-merge that only re-adds lines master holds, beside a driver-owned file the re-merge rewrites,
    is not proven (neither every path driver-owned nor every path a duplicate), but landing_gap says what it
    is instead of implying lost work. A member missing a whole file still gets no such note."""
    cfg = fx.cfg()
    sh("git", "config", "merge.theirs.driver", "cp %B %A", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text() if (fx.work / ".gitattributes").exists() else ""
    fx.commit_on("master", {".gitattributes": attrs + "gen.txt merge=theirs\n", "gen.txt": "g0\n",
                            "u.py": "def a():\n    pass\n\ndef z():\n    pass\n"})
    fx.branch("feature/e", {"gen.txt": "g-e\n", "u.py": "def a():\n    pass\n\ndef f():\n    return 1\n\ndef z():\n    pass\n"})
    fx.commit_on("master", {"gen.txt": "g-landed\n", "u.py": "def a():\n    pass\n\ndef z():\n    pass\n\ndef f():\n    return 1\n"},
                 "landing that regenerated gen.txt and folded f() after z()")
    assert T.landing_proof(cfg, "origin/feature/e") == ""
    assert T.landing_gap(cfg, "origin/feature/e") == "re-merge duplicates lines origin/master already holds in u.py"
    fx.branch("feature/d", {"u.py": "def a():\n    pass\n\ndef f():\n    return 1\n\ndef z():\n    pass\n", "new.py": "x = 1\n"})
    assert "duplicates" not in T.landing_gap(cfg, "origin/feature/d")


KEYED_ROW_DRIVER = """\
import sys
# A keyed-row merge driver over a file of one row per line (%O %A %B): the result is the rows either side
# kept, in the order such drivers derive from the three sides (the ancestor's surviving rows first, then
# the rows new in ours, then the rows new in theirs). The order therefore depends on WHICH commit was the
# ancestor of the merge, which is the point of the tests that use it.
o, a, b = [open(p).read().splitlines() for p in sys.argv[1:4]]
removed = (set(o) - set(a)) | (set(o) - set(b))
keep = [r for r in o if r not in removed] + [r for r in a if r not in o] + [r for r in b if r not in o]
seen, out = set(), []
for r in keep:
    if r not in seen:
        seen.add(r)
        out.append(r)
open(sys.argv[2], "w").write("".join(r + "\\n" for r in out))
"""


def install_keyed_driver(fx, tmp_path):
    drv = tmp_path / "keyed-rows.py"
    drv.write_text(KEYED_ROW_DRIVER)
    sh("git", "config", "merge.keyed.driver", f"{sys.executable} {drv} %O %A %B", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text()
    fx.commit_on("master", {".gitattributes": attrs + "rows.txt merge=keyed\n", "rows.txt": "p\na\ne\n"}, "a keyed-row file")


def land_through_a_moved_rebase(fx, member, omit_row=None):
    """The landing path of 2026-11-22 (train 245): the member is merged onto the integration branch through the
    keyed driver (ancestor: the member's base), the branch moves under the gate by a commit that reorders the
    same rows, and the gate squashes the train's net change and REBASES it onto the moved branch, where the
    driver runs with ANOTHER ancestor (the train's base) and so writes the same rows in another order. Returns
    the landed sha. `omit_row` drops that row from the squash, a landing that lost the member's work."""
    master1 = sh("git", "rev-parse", "origin/master", cwd=fx.work).stdout.strip()
    sh("git", "checkout", "-q", "-B", "train", "origin/master", cwd=fx.work)
    sh("git", "-c", "core.hooksPath=/dev/null", "merge", "-q", "--no-ff", "-m", "train", f"origin/{member}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "train", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    fx.commit_on("master", {"rows.txt": "p\na\ne\n"}, "a hotfix moved p back")        # moved under the gate
    sh("git", "checkout", "-q", "--detach", "origin/train", cwd=fx.work)
    sh("git", "reset", "-q", "--soft", master1, cwd=fx.work)
    if omit_row:
        rows = (fx.work / "rows.txt").read_text().splitlines()
        (fx.work / "rows.txt").write_text("".join(r + "\n" for r in rows if r != omit_row))
        sh("git", "add", "rows.txt", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "train (squashed: the branch contained merge commits)", cwd=fx.work)
    sh("git", "-c", "core.hooksPath=/dev/null", "rebase", "-q", "origin/master", cwd=fx.work)
    sh("git", "push", "-q", "origin", "HEAD:master", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    return sh("git", "rev-parse", "origin/master", cwd=fx.work).stdout.strip()


def test_landing_proof_rows_when_the_gates_rebase_wrote_a_keyed_files_rows_in_another_order(fx, tmp_path):
    """Two branches each add to one keyed-row file; the first lands, the second's landing is rebased over it and
    the driver, run with another ancestor, moves a row it did not add. The second's rows are all there, so it
    is landed (`rows`), the queue reads it as on-master, and a re-merge byte for byte would have refused it."""
    install_keyed_driver(fx, tmp_path)
    fx.branch("feature/member", {"rows.txt": "p\na\ne\nr\n"})                       # adds r, cut from p a e
    fx.commit_on("master", {"rows.txt": "a\ne\np\n"}, "an earlier landing moved p")   # the first branch's landing
    landed = land_through_a_moved_rebase(fx, "feature/member")
    assert sh("git", "show", f"{landed}:rows.txt", cwd=fx.work).stdout == "a\ne\np\nr\n"   # the member's row, another order
    cfg = fx.cfg()
    re_merged = sh("git", "merge-tree", "--write-tree", "--no-messages", landed, "origin/feature/member", cwd=fx.work).stdout.split()[0]
    assert sh("git", "show", f"{re_merged}:rows.txt", cwd=fx.work).stdout == "p\na\ne\nr\n"   # the driver's own order
    assert T.landing_proof(cfg, "origin/feature/member", landed) == "rows"
    assert T.landing_proof(cfg, "origin/feature/member") == "rows"
    n = fx.ready("member", "feature/member")
    q = fx.queue()
    assert q[n]["state"] == "on-master" and "landing proof: rows" in q[n]["note"]


def test_landing_proof_refuses_a_reordered_keyed_file_that_lost_the_members_row(fx, tmp_path):
    install_keyed_driver(fx, tmp_path)
    fx.branch("feature/member", {"rows.txt": "p\na\ne\nr\n"})
    fx.commit_on("master", {"rows.txt": "a\ne\np\n"}, "an earlier landing moved p")
    landed = land_through_a_moved_rebase(fx, "feature/member", omit_row="r")
    assert "r" not in sh("git", "show", f"{landed}:rows.txt", cwd=fx.work).stdout.split()   # the member's row never landed
    assert T.landing_proof(fx.cfg(), "origin/feature/member", landed) == ""
    n = fx.ready("member", "feature/member")
    assert fx.queue()[n]["state"] == "queue"   # still launchable: its work is not there


def test_landing_proof_refuses_a_driver_owned_row_that_never_landed(fx, tmp_path):
    """#711: a tip edits a plain file (X1) and adds a row to a keyed-row file (X2). X1 lands through another
    branch, X2 never does. The re-merge differs from master only in the driver-owned file, which used to read
    as `drivers (ignored ...)`, closing the issue while the row was not on master. The tip's own row must be
    there; the gap names it. Once the row lands too, the member is landed again."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n"}, "a plain file")
    fx.branch("feature/member", {"plain.txt": "one\ntwo\n"})
    fx.commit_on("feature/member", {"rows.txt": "p\na\ne\nr\n"}, "a row the landing never carries")
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "other.txt": "x\n"}, "X1 squash-landed through a sibling")
    cfg = fx.cfg()
    assert T.landing_proof(cfg, "origin/feature/member") == ""
    assert T.landing_gap(cfg, "origin/feature/member") == "rows.txt: r"
    n = fx.ready("member", "feature/member")
    assert fx.queue()[n]["state"] == "queue"   # still launchable: its row is not there
    fx.commit_on("master", {"rows.txt": "p\na\ne\nr\nz\n"}, "the row lands, beside another landing's")
    assert T.landing_proof(cfg, "origin/feature/member") != ""


def test_landing_proof_refuses_a_driver_owned_value_change_master_does_not_hold(fx, tmp_path):
    """#711: a tip that CHANGES a keyed row's value (base line replaced) is landed only when master holds the new
    value: master still holding the old row means the change was lost, not re-stamped."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n"}, "a plain file")
    fx.branch("feature/member", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nA\ne\n"})
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "other.txt": "x\n"}, "X1 squash-landed through a sibling")
    assert T.landing_proof(fx.cfg(), "origin/feature/member") == ""
    assert T.landing_gap(fx.cfg(), "origin/feature/member") == "rows.txt: A"


def test_landing_proof_refuses_a_driver_owned_row_deletion_that_never_landed(fx, tmp_path):
    """#712: a tip deletes a keyed row (rows.txt `p a e` -> `p e`) and edits a plain file. The plain edit lands
    through a sibling; the deletion never does. Master still holding the row means the member's work is not
    there, so it is not landed; once the row is gone from master (beside another landing's row), it is."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n", "rows.txt": "p\na\ne\n"}, "rows")
    fx.branch("feature/member", {"plain.txt": "one\ntwo\n", "rows.txt": "p\ne\n"})
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "other.txt": "x\n"}, "X1 squash-landed through a sibling")
    cfg = fx.cfg()
    assert T.landing_proof(cfg, "origin/feature/member") == ""
    assert T.landing_gap(cfg, "origin/feature/member") == "rows.txt: retained removed line a"
    n = fx.ready("member", "feature/member")
    assert fx.queue()[n]["state"] == "queue"   # still launchable: the row it deleted is still on master
    fx.commit_on("master", {"rows.txt": "p\ne\nz\n"}, "the deletion lands, beside another landing's row")
    assert T.landing_proof(cfg, "origin/feature/member") != ""


def test_driver_owned_removal_check_counts_rows_and_reads_a_deleted_file(fx, tmp_path):
    """#712: removals are counted, not looked up, so a row the tip only moved, or deleted one copy of while
    keeping another, is not a removal; a driver-owned file the tip deleted outright must be gone from master."""
    install_keyed_driver(fx, tmp_path)
    attrs = (fx.work / ".gitattributes").read_text() + "gone.txt merge=keyed\n"
    fx.commit_on("master", {".gitattributes": attrs, "plain.txt": "one\n", "rows.txt": "p\na\ne\na\n", "gone.txt": "g\n"}, "rows")
    fx.branch("feature/move", {"plain.txt": "one\ntwo\n", "rows.txt": "a\ne\na\np\n"})   # moves p
    fx.branch("feature/dup", {"plain.txt": "one\ntwo\n", "rows.txt": "p\ne\na\n"})       # one copy of a
    fx.branch("feature/drop", {"plain.txt": "one\ntwo\n"})
    sh("git", "checkout", "-q", "feature/drop", cwd=fx.work)
    sh("git", "rm", "-q", "gone.txt", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "drop a driver-owned file", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/drop", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "rows.txt": "p\na\ne\n"}, "X1 landed; one copy of a went")
    cfg = fx.cfg()
    assert T.driver_owned_change_missing(cfg, cfg.ref, "origin/feature/move", ["rows.txt"]) == ""
    assert T.driver_owned_change_missing(cfg, cfg.ref, "origin/feature/dup", ["rows.txt"]) == ""
    assert T.driver_owned_change_missing(cfg, cfg.ref, "origin/feature/drop", ["gone.txt"]) == "gone.txt: retained removed line g"


def test_driver_owned_removal_check_holds_a_row_swapped_for_one_master_already_has(fx, tmp_path):
    """#712 review: the tip replaces row a with row b, one for one, and a sibling already put b on master. b
    being there does not show the replacement landed: master still holding a means it did not."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n"}, "a plain file")
    fx.branch("feature/swap", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nb\ne\n"})   # a -> b
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "rows.txt": "p\na\ne\nb\n"}, "X1 landed; a sibling added b")
    cfg = fx.cfg()
    assert T.landing_proof(cfg, "origin/feature/swap") == ""
    assert T.landing_gap(cfg, "origin/feature/swap") == "rows.txt: retained removed line a"


def test_driver_owned_check_holds_a_new_row_beside_a_restamped_one_and_odd_input(fx, tmp_path, monkeypatch):
    """#711 review: a re-stamp excuses only as many added lines as it replaced, so a row added in the same hunk
    must still be on master; an external diff tool cannot blank the check; a row that starts with `++` is a row;
    a driver-owned file that is not UTF-8 gives a verdict instead of an exception."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n"}, "a plain file")
    fx.branch("feature/mixed", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nA\nb\ne\n"})   # a -> A, and adds b
    fx.branch("feature/plus", {"plain.txt": "one\ntwo\n", "rows.txt": "p\na\ne\n++x\n"})
    fx.branch("feature/latin", {"plain.txt": "one\ntwo\n"})
    sh("git", "checkout", "-q", "feature/latin", cwd=fx.work)
    (fx.work / "rows.txt").write_bytes(b"p\na\ne\ncaf\xe9\n")   # a Latin-1 row: not UTF-8
    sh("git", "commit", "-q", "-am", "a Latin-1 row", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/latin", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    fx.commit_on("master", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nA2\ne\n"}, "X1 landed; another landing changed a")
    cfg = fx.cfg()
    assert T.landing_proof(cfg, "origin/feature/mixed") == ""
    assert T.landing_gap(cfg, "origin/feature/mixed") == "rows.txt: A"   # neither A nor b is on master; the hunk also adds a line, so no re-stamp
    assert T.landing_proof(cfg, "origin/feature/plus") == ""
    assert T.landing_proof(cfg, "origin/feature/latin") == ""
    assert T.landing_gap(cfg, "origin/feature/latin") == "rows.txt: caf\ufffd"
    monkeypatch.setenv("GIT_EXTERNAL_DIFF", "true")
    assert T.landing_proof(cfg, "origin/feature/mixed") == ""


def test_driver_owned_restamp_excuses_only_a_one_for_one_replacement(fx, tmp_path):
    """#711 review round 2: a hunk that changes two rows and adds a third is not a re-stamp, so master holding
    neither old row does not excuse the new one; and a non-UTF-8 row master holds with OTHER invalid bytes is
    not the tip's row. A one-for-one rewrite of a row master also rewrote still reads as landed (#377)."""
    install_keyed_driver(fx, tmp_path)
    fx.commit_on("master", {"plain.txt": "one\n", "rows.txt": "p\na\nc\ne\n"}, "rows a and c")
    fx.branch("feature/grow", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nA\nC\nb\ne\n"})
    fx.branch("feature/swap", {"plain.txt": "one\ntwo\n", "rows.txt": "p\nA\nc\ne\n"})
    fx.branch("feature/bytes", {"plain.txt": "one\ntwo\n"})
    sh("git", "checkout", "-q", "feature/bytes", cwd=fx.work)
    (fx.work / "rows.txt").write_bytes(b"p\na\nc\ne\ncaf\xe9\n")
    sh("git", "commit", "-q", "-am", "a Latin-1 row", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/bytes", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "pull", "-q", "origin", "master", cwd=fx.work)
    (fx.work / "plain.txt").write_text("one\ntwo\n")
    (fx.work / "rows.txt").write_bytes(b"p\nA2\nC\ne\ncaf\xe8\n")   # a and c rewritten; another Latin-1 row
    sh("git", "commit", "-q", "-am", "X1 landed; other landings rewrote a and c", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    cfg = fx.cfg()
    assert T.landing_proof(cfg, "origin/feature/grow") == ""
    assert T.landing_gap(cfg, "origin/feature/grow") == "rows.txt: A"
    assert T.landing_proof(cfg, "origin/feature/bytes") == ""
    assert T.landing_proof(cfg, "origin/feature/swap") != ""   # A for a, one for one, and master rewrote a


def test_landing_proof_refuses_a_reorder_in_a_file_no_driver_owns(fx):
    """A line-order difference in a plain file is the branch's own change (git's own drivers never reorder), so
    a branch that sorts a file and has not landed is not landed."""
    fx.commit_on("master", {"list.txt": "b\na\nc\n"}, "a plain list")
    fx.branch("feature/sorted", {"list.txt": "a\nb\nc\n"})
    assert T.landing_proof(fx.cfg(), "origin/feature/sorted") == ""
    fx.commit_on("master", {"list.txt": "c\nb\na\n"}, "reversed on master")
    assert T.landing_proof(fx.cfg(), "origin/feature/sorted") == ""


REGEN_DRIVER = "#!/bin/sh\nprintf 'regenerated by the probe, from whatever tree the repository has checked out\\n' > \"$2\"\n"


def test_landing_proof_keeps_the_landed_copy_of_a_regenerated_path(tmp_path):
    """A member changes a source and the file generated from it; the landing regenerates that file on the
    assembled tree, so the landed copy is neither side's. The proof must not run the generator (here: a driver
    that writes a third copy) and must judge the member by its source: with `regeneratedMergeDrivers` naming
    the driver the member is `content`; without it the probe's regenerated copy differs and the member reads
    as absent."""
    fx = Fixture(tmp_path, {"regeneratedMergeDrivers": ["regen"]})
    drv = tmp_path / "regen.sh"
    drv.write_text(REGEN_DRIVER)
    drv.chmod(0o755)
    sh("git", "config", "merge.regen.driver", f"{drv} %O %A %B", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text()
    fx.commit_on("master", {".gitattributes": attrs + "gen.txt merge=regen\n", "src.txt": "1\n", "gen.txt": "generated from 1\n"}, "a generated file")
    fx.branch("feature/member", {"src.txt": "2\n"})
    fx.commit_on("feature/member", {"gen.txt": "generated from 2 (the branch's copy)\n"}, "regenerate on the branch")
    fx.land("feature/member", how="squash")   # two commits squashed: no commit is patch-equivalent, the content decides
    fx.commit_on("master", {"gen.txt": "generated from 2 (regenerated at the landing)\n"}, "regenerate on the assembled tree")
    cfg = fx.cfg()
    assert cfg.regenerated_drivers == ["regen"]
    assert T.landing_proof(cfg, "origin/feature/member") == "content"
    import dataclasses
    # without the setting the probe runs the generator and its copy differs, but only in gen.txt, a path the
    # driver owns, and the member's source is there: proven by its sources, the ignored path named (#377)
    unset = dataclasses.replace(cfg, regenerated_drivers=[])
    assert T.landing_proof(unset, "origin/feature/member") == "drivers (ignored driver-owned: gen.txt)"
    fx.commit_on("master", {"src.txt": "1\n"}, "the source change is reverted")
    assert T.landing_proof(cfg, "origin/feature/member") == ""   # the source is what proves it
    assert T.landing_proof(unset, "origin/feature/member") == ""


STAMP_CONFLICT_DRIVER = "#!/bin/sh\nexit 1\n"   # a re-stamp driver that gives up when both sides changed the stamp


def stamped_member(tmp_path, keep_source=True):
    """#377's train: a member changes a source file and a documentation page whose stamp line a custom driver
    owns; the landing carries the source change and a DIFFERENT stamp (re-stamped on the assembled tree), so
    re-merging the member conflicts in the page and nowhere else. `keep_source=False` lands the page only."""
    fx = Fixture(tmp_path)
    drv = tmp_path / "stamp.sh"
    drv.write_text(STAMP_CONFLICT_DRIVER)
    drv.chmod(0o755)
    sh("git", "config", "merge.stamp.driver", f"{drv} %O %A %B", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text()
    fx.commit_on("master", {".gitattributes": attrs + "docs/page.md merge=stamp\n", "src.ts": "export const a = 1;\n",
                            "docs/page.md": "Verified against sources: v1\n"}, "a stamped page")
    fx.branch("feature/member", {"src.ts": "export const a = 1;\nexport const b = 2;\n"})
    fx.commit_on("feature/member", {"docs/page.md": "Verified against sources: v2 (the branch's stamp)\n"}, "re-stamp on the branch")
    landed_src = "export const a = 1;\nexport const b = 2;\n" if keep_source else "export const a = 1;\n"
    fx.commit_on("master", {"src.ts": landed_src, "docs/page.md": "Verified against sources: v2 (re-stamped at the landing)\n"},
                 "train (squashed), re-stamped on the assembled tree")
    return fx


def test_landing_proof_ignores_a_conflict_confined_to_a_driver_owned_path(tmp_path):
    """#377: every line the member added to its sources is in the landed tree; the re-merge conflicts only in
    the page a custom driver re-stamps. The member landed, and the proof names the path it ignored."""
    fx = stamped_member(tmp_path)
    r = sh("git", "merge-tree", "--write-tree", "--no-messages", "origin/master", "origin/feature/member", cwd=fx.work, check=False)
    assert r.returncode == 1 and "docs/page.md" in r.stdout   # the case the issue saw: a conflict in the stamped page
    proof = T.landing_proof(fx.cfg(), "origin/feature/member")
    assert proof == "drivers (ignored driver-owned: docs/page.md)"
    n = fx.ready("member", "feature/member")
    q = fx.queue()
    assert q[n]["state"] == "on-master" and "docs/page.md" in q[n]["note"]


def test_landing_proof_refuses_a_member_whose_source_is_missing_beside_a_driver_owned_conflict(tmp_path):
    fx = stamped_member(tmp_path, keep_source=False)
    assert T.landing_proof(fx.cfg(), "origin/feature/member") == ""
    n = fx.ready("member", "feature/member")
    assert fx.queue()[n]["state"] != "on-master"   # its source is not there (it conflicts in the page, so `conflict`)


def test_landing_proof_never_proves_a_member_that_changes_only_driver_owned_paths(tmp_path):
    """Nothing outside the driver-owned page could show such a member landed, so a stamp-only member whose
    re-merge conflicts in the page is not proven."""
    fx = stamped_member(tmp_path)
    fx.branch("feature/stamp-only", {"docs/page.md": "Verified against sources: v3\n"})
    assert T.landing_proof(fx.cfg(), "origin/feature/stamp-only") == ""


def test_landing_proof_ignores_a_driver_owned_page_beside_a_co_member_edit(tmp_path):
    """#377, comment 10: two members edit one source, and one also changes a page a custom driver re-stamps.
    The landing holds both source additions and a different stamp. Re-merging the first member conflicts in
    the source (the other member's lines sit beside its own) and in the page. The source's added line is in
    the landed tree, so the member landed; the page is driver-owned and named, not evidence it is missing.
    A member whose added source line never landed is not proven, and the gap names that file and line."""
    fx = Fixture(tmp_path)
    drv = tmp_path / "stamp.sh"
    drv.write_text(STAMP_CONFLICT_DRIVER)
    drv.chmod(0o755)
    sh("git", "config", "merge.stamp.driver", f"{drv} %O %A %B", cwd=fx.work)
    attrs = (fx.work / ".gitattributes").read_text()
    fx.commit_on("master", {".gitattributes": attrs + "docs/page.md merge=stamp\n",
                            "src.ts": "export const a = 1;\n",
                            "docs/page.md": "Verified against sources: v1\n"}, "a stamped page")
    fx.branch("feature/a", {"src.ts": "export const a = 1;\nexport const b = 2;\n"})
    fx.commit_on("feature/a", {"docs/page.md": "Verified against sources: v2 (the branch's stamp)\n"}, "re-stamp on the branch")
    fx.branch("feature/b", {"src.ts": "export const a = 1;\nexport const c = 3;\n"})
    fx.commit_on("master", {"src.ts": "export const a = 1;\nexport const b = 2;\nexport const c = 3;\n",
                            "docs/page.md": "Verified against sources: v2 (re-stamped at the landing)\n"},
                 "train landed both sources and re-stamped the page")
    r = sh("git", "merge-tree", "--write-tree", "--no-messages", "origin/master", "origin/feature/a", cwd=fx.work, check=False)
    assert r.returncode == 1 and "src.ts" in r.stdout and "docs/page.md" in r.stdout
    proof = T.landing_proof(fx.cfg(), "origin/feature/a")
    assert proof.startswith("lines ("), proof
    assert "src.ts" in proof and "docs/page.md" in proof, proof
    assert "ignored driver-owned: docs/page.md" in proof, proof
    assert T.landing_proof(fx.cfg(), "origin/feature/b").startswith("lines (")
    n = fx.ready("a", "feature/a")
    q = fx.queue()
    assert q[n]["state"] == "on-master" and "docs/page.md" in q[n]["note"] and "src.ts" in q[n]["note"]
    fx.branch("feature/c", {"src.ts": "export const a = 1;\nexport const d = 4;\n"})
    fx.commit_on("feature/c", {"docs/page.md": "Verified against sources: v9 (never landed)\n"}, "stamp that did not land")
    assert T.landing_proof(fx.cfg(), "origin/feature/c") == ""
    gap = T.landing_gap(fx.cfg(), "origin/feature/c")
    assert gap.startswith("src.ts:"), gap
    assert "export const d = 4;" in gap, gap


def test_landing_proof_does_not_treat_a_boolean_merge_attribute_as_a_custom_driver(tmp_path):
    """`merge` with no driver name is git's built-in 3-way merge (`check-attr` says `set`).
    A missing line in that file is real work, not a driver artefact, so the member stays unproven
    and the gap names the file and the line."""
    fx = Fixture(tmp_path)
    attrs = (fx.work / ".gitattributes").read_text()
    fx.commit_on("master", {".gitattributes": attrs + "*.md merge\n",
                            "src.ts": "export const a = 1;\n",
                            "docs/page.md": "intro\n"}, "boolean merge on markdown")
    fx.branch("feature/a", {"src.ts": "export const a = 1;\nexport const b = 2;\n",
                            "docs/page.md": "intro\nfrom A\n"})
    fx.branch("feature/b", {"src.ts": "export const a = 1;\nexport const c = 3;\n"})
    fx.commit_on("master", {"src.ts": "export const a = 1;\nexport const b = 2;\nexport const c = 3;\n",
                            "docs/page.md": "intro\n"}, "sources landed, page line did not")
    proof = T.landing_proof(fx.cfg(), "origin/feature/a")
    assert proof == "", proof
    gap = T.landing_gap(fx.cfg(), "origin/feature/a")
    assert "docs/page.md" in gap and "from A" in gap, gap


def test_queue_reads_a_squash_landed_branch_as_on_master_and_a_planner_never_retakes_it(fx):
    fx.branch("feature/sq", {"s.txt": "1\n"})
    fx.commit_on("feature/sq", {"t.txt": "1\n"})
    n = fx.ready("sq", "feature/sq")
    fx.land("feature/sq", how="squash")
    q = fx.queue()
    assert (q[n]["state"], q[n]["note"]) == ("on-master", "landing proof: content")
    out, fault = fx.plan()
    assert fault is None and not [r for r in out if r.startswith("train\t")]


def test_launched_tip_is_not_queued_again_until_retry_or_a_new_tip(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    n = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.launched.parent.mkdir(parents=True, exist_ok=True)
    tip = T.short_tip(cfg, "feature/a")
    cfg.launched.write_text(f"{n} {tip} 2026-11-21T00:00Z rc=0\n")
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "cycle.json").write_text("{}")   # a cycle record: something may still be gating it
    assert fx.queue()[n]["state"] == "launched"
    cfg.overrides.write_text(f"retry {n}\n")
    assert (fx.queue()[n]["state"], fx.queue()[n]["note"]) == ("queue", T.RETRY_LAUNCHED_NOTE)
    cfg.overrides.write_text("")
    fx.branch("feature/a", {"a.txt": "2\n"})
    assert fx.queue()[n]["state"] == "queue"


def test_a_launched_marker_nothing_can_still_be_gating_reads_as_queue(fx):
    # #450: a cycle ended as INFRASTRUCTURE left `launched` rows at the tip, no cycle record, no live train and no
    # train branch: the item is queued again and says why, instead of "awaiting its gate" until a person deletes rows.
    fx.branch("feature/a", {"a.txt": "1\n"})
    n = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.launched.parent.mkdir(parents=True, exist_ok=True)
    tip = T.short_tip(cfg, "feature/a")
    cfg.launched.write_text("".join(f"{n} {tip}\n" for _ in range(3)))
    q = fx.queue()[n]
    assert (q["state"], q["note"]) == ("queue", T.STALE_LAUNCHED_NOTE)
    # a train branch on the remote that carries the tip may still be gating it
    full = T.git(fx.work, "rev-parse", "origin/feature/a", check=True).stdout.strip()
    T.git(fx.work, "push", "-q", "origin", f"{full}:refs/heads/train/20261127T000000Z-1", check=True)
    T.git(fx.work, "fetch", "-q", "origin", check=True)
    assert fx.queue()[n]["state"] == "launched"


def test_clear_launched_removes_every_row_of_that_issue_at_that_tip_only(fx):
    cfg = fx.cfg()
    cfg.launched.parent.mkdir(parents=True, exist_ok=True)
    cfg.launched.write_text("# header\n7 abc1234567\n7 abc1234567 2026 rc=0\n7 def0000000\n8 abc1234567\n")
    assert T.clear_launched(cfg, [("7", "abc1234567ffff")]) == 2
    assert cfg.launched.read_text() == "# header\n7 def0000000\n8 abc1234567\n"


def test_a_retry_row_offers_a_dropped_tip_again_and_says_so(fx):
    # #450: `retry <n>` used to be read only past train_state(), so a dropped tip stayed `train-dropped`.
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "dropped.tsv").write_text(f"{a}\t{T.short_tip(cfg, 'feature/a')}\t2026\tpath scan\n")
    q = fx.queue()[a]
    assert q["state"] == "train-dropped" and f'"retry {a}"' in q["note"]
    cfg.overrides.write_text(f"retry {a}\n")
    q = fx.queue()[a]
    assert (q["state"], q["note"]) == ("queue", T.RETRY_DROPPED_NOTE)
    out, fault = fx.plan()
    assert fault is None and [r.split("\t")[1] for r in out if r.startswith("train\t")] == [str(a)]
    # a train drops the tip again after the retry: the row left in the file re-offers nothing, even after another
    # write to the overrides file (the dependency-bot pass rewrites its `first` rows)
    with open(cfg.state_dir / "dropped.tsv", "a") as f:
        f.write(f"{a}\t{T.short_tip(cfg, 'feature/a')}\t2026-11-28T00:00:00Z\tdefect\n")
    cfg.overrides.write_text(f"first 99\nretry {a}\n")
    assert fx.queue()[a]["state"] == "train-dropped"
    out, _ = fx.plan()
    assert not [r for r in out if r.startswith("train\t")]


def test_train_state_holds_and_dropped_tips(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.branch("feature/b", {"b.txt": "1\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "current.tsv").write_text(f"{a}\tfeature/a\tx\n")
    (cfg.state_dir / "dropped.tsv").write_text(f"{b}\t{T.short_tip(cfg, 'feature/b')}\t2026\twhy\n")
    q = fx.queue()
    assert q[a]["state"] == "in-train" and q[b]["state"] == "train-dropped"


def test_classify_limit_skips_the_merge_check_after_enough_launchable_items(fx):
    for b in "abc":
        fx.branch(f"feature/{b}", {f"{b}.txt": "1\n"})
    ns = [fx.ready(b, f"feature/{b}") for b in "abc"]
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "classifyLimit": 1}}))
    q = {r["issue"]: r["state"] for r in T.plan_queue(T.load_config(fx.work, fx.root / "c.json"))}
    assert q[ns[0]] == "queue" and q[ns[1]] == "unchecked" and q[ns[2]] == "unchecked"


def test_status_line_counts_states_and_names_the_next_item(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    gone = fx.ready("gone", "feature/nope")
    line = T.status_line(T.plan_queue(fx.cfg()), when="W")
    assert f"W merge-train: 2 ready | next #{a} feature/a @" in line and f"1 no-branch (#{gone})" in line


# ── the planner ─────────────────────────────────────────────────────────────────────────
def kinds(rows):
    return [(r.split("\t")[0], int(r.split("\t")[1])) for r in rows]


def test_planner_takes_the_next_candidate_when_one_conflicts_and_fills_the_size(fx):
    fx.branch("feature/a", {"README.md": "from a\n"})
    fx.branch("feature/b", {"README.md": "from b\n"})   # conflicts with a, in a path no driver owns
    fx.branch("feature/c", {"c.txt": "1\n"})
    fx.branch("feature/d", {"d.txt": "1\n"})
    a, b, c, d = (fx.ready(x, f"feature/{x}") for x in "abcd")
    rows, fault = fx.plan(size=3)
    assert fault is None
    assert kinds(rows) == [("train", a), ("skip", b), ("train", c), ("train", d)]
    skip = next(r for r in rows if r.startswith("skip"))
    assert "README.md" in skip and "prefilter" in skip


def test_planner_stops_at_the_size_limit(fx):
    for x in "abc":
        fx.branch(f"feature/{x}", {f"{x}.txt": "1\n"})
    ns = [fx.ready(x, f"feature/{x}") for x in "abc"]
    rows, _ = fx.plan(size=2)
    assert kinds(rows) == [("train", ns[0]), ("train", ns[1])]


def test_planner_judges_each_candidate_against_the_train_so_far(fx):
    fx.branch("feature/a", {"shared.txt": "a\n"})
    fx.branch("feature/b", {"shared.txt": "b\n"})   # fine against master, conflicts once a is in
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    rows, _ = fx.plan()
    assert kinds(rows) == [("train", a), ("skip", b)]
    assert "train so far" in rows[1]


def test_a_stack_lands_at_its_tip_and_a_lower_slice_rides_as_a_member_without_a_merge(fx):
    fx.branch("feature/s1", {"s1.txt": "1\n"})
    fx.branch("feature/s2", {"s2.txt": "1\n"}, base="feature/s1")
    top = fx.ready("top", "feature/s2")
    low = fx.ready("low", "feature/s1")
    # the stack's tip is queued first (older issue number is `top`); the lower slice is carried by it
    rows, fault = fx.plan()
    assert fault is None
    assert kinds(rows) == [("train", top), ("train", low)]
    assert "carried by an earlier member" in rows[1]


def test_a_failed_driver_owned_merge_is_cleared_before_the_next_candidate(fx):
    fx.branch("feature/a", {"data.bin": "A\n"})
    fx.branch("feature/b", {"data.bin": "B\n"})   # data.bin is merge=binary: owned by a driver, still conflicts
    fx.branch("feature/c", {"c.txt": "1\n"})
    a, b, c = (fx.ready(x, f"feature/{x}") for x in "abc")
    rows, fault = fx.plan()
    assert fault is None
    assert kinds(rows) == [("train", a), ("skip", b), ("train", c)]
    assert "data.bin" in rows[1]
    # the scratch holds no half-merge for whoever plans next
    assert T.git(fx.cfg().scratch, "status", "--porcelain").stdout.strip() == ""


def test_union_driver_paths_merge_clean_in_the_train(fx):
    fx.branch("feature/a", {"registry.txt": "a\nrow-a\n"})
    fx.branch("feature/b", {"registry.txt": "a\nrow-b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    rows, _ = fx.plan()
    assert kinds(rows) == [("train", a), ("train", b)]


def test_a_dropped_tip_is_skipped_until_it_is_rebanked(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    rows = T.plan_queue(cfg)
    (cfg.state_dir / "dropped.tsv").write_text(f"{a}\t{rows[0]['tip']}\t2026\tx\n")
    out, _ = T.plan_train(cfg, [{**rows[0], "state": "queue"}])   # force it past the queue's own train-dropped state
    assert out == [f'skip\t{a}\tfeature/a\treturned at this tip: "retry {a}" re-offers it, or re-bank']


def test_a_first_row_on_a_dropped_tip_says_so_and_names_the_retry_lever(fx):
    # #516: a `first` row on a returned tip was planned around with the same skip line, in silence.
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "dropped.tsv").write_text(f"{a}\t{T.short_tip(cfg, 'feature/a')}\t2026\tdefect\n")
    cfg.overrides.write_text(f"first {a}\n")
    q = fx.queue()[a]
    assert q["state"] == "train-dropped" and q["note"] == f'first row, but returned at this tip: "retry {a}" re-offers it, or re-bank'
    rows = T.plan_queue(cfg)
    out, _ = T.plan_train(cfg, [{**rows[0], "state": "queue"}])
    assert out == [f'skip\t{a}\tfeature/a\tfirst row, but returned at this tip: "retry {a}" re-offers it, or re-bank']


def test_later_evidence_that_the_base_is_red_re_offers_a_dropped_tip_once(fx):
    # #516: a member returned for a failure later proved the integration branch's is offered again at the tip it
    # has, with a note, without a re-bank; a train that drops it again at that tip makes the drop stand once more.
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.branch("feature/b", {"b.txt": "1\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    ta, tb = T.short_tip(cfg, "feature/a"), T.short_tip(cfg, "feature/b")
    (cfg.state_dir / "dropped.tsv").write_text(
        f"{a}\t{ta}\t2026\tdefect\ttests/test_x.py tests/test_y.py\n"
        f"{b}\t{tb}\t2026\tregen\t\n")   # b's drop named no files: no evidence can clear it
    assert T.reoffer_drops(cfg, lambda files, at: set(files) <= {"tests/test_x.py"}, "why") == []   # covers only one of a's files
    why = "re-offered: a later gate proved the failing file(s) red on master alone"
    assert T.reoffer_drops(cfg, lambda files, at: set(files) <= {"tests/test_x.py", "tests/test_y.py"}, why) == [(str(a), ta)]
    assert T.reoffer_drops(cfg, lambda files, at: True, why) == []   # once: the drop no longer stands
    q = fx.queue()
    assert (q[a]["state"], q[a]["note"]) == ("queue", why)
    assert q[b]["state"] == "train-dropped"
    out, fault = fx.plan()
    assert fault is None and [r.split("\t")[1] for r in out if r.startswith("train\t")] == [str(a)]
    with open(cfg.state_dir / "dropped.tsv", "a") as f:
        f.write(f"{a}\t{ta}\t2026-12-01T00:00:00Z\tdefect\ttests/test_x.py\n")
    assert fx.queue()[a]["state"] == "train-dropped"


def test_an_open_red_integration_issue_filed_after_the_drop_and_naming_the_files_re_offers_it(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    ta = T.short_tip(cfg, "feature/a")
    (cfg.state_dir / "dropped.tsv").write_text(f"{a}\t{ta}\t2026-12-01T10:00:00Z\tdefect\ttests/test_x.py\n")
    red = lambda title, at: [{"number": 9, "title": title, "createdAt": at}]
    assert T.reoffer_for_reds(cfg, red("Red master: tests/test_other.py fails", "2026-12-01T11:00:00Z")) == []
    assert T.reoffer_for_reds(cfg, red("Red master: unit/tests/test_x.py.bak fails", "2026-12-01T11:00:00Z")) == []   # whole tokens only
    assert T.reoffer_for_reds(cfg, red("Red master: tests/test_x.py fails", "2026-12-01T09:00:00Z")) == []   # filed before the drop
    assert T.reoffer_for_reds(cfg, red("Red master: tests/test_x.py fails on master", "2026-12-01T11:00:00Z")) == [(str(a), ta)]
    q = fx.queue()[a]
    assert q["state"] == "queue" and "#9" in q["note"]


def test_a_red_with_no_tracker_creation_time_counts_from_when_the_train_first_saw_it(fx):
    # #516 round 2: no backend's list reports createdAt, so the train's first sight of the red stands in for it.
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "dropped.tsv").write_text("7\tabc0000000\t2026-12-01T10:00:00Z\tdefect\ttests/test_x.py\n"
                                              "8\tdef0000000\t2026-12-01T10:00:00Z\tdefect\ttests/test_y.py\n")
    (cfg.state_dir / "reds-seen.tsv").write_text("5\t2026-12-01T09:00:00Z\n")   # red #5 was listed before the drop
    assert T.reoffer_for_reds(cfg, [{"number": 5, "title": "Red master: tests/test_x.py fails"}]) == []
    # red #6 is seen now, after the drop; a sentence period after the path still names it
    assert T.reoffer_for_reds(cfg, [{"number": 6, "title": "Red master: fails in tests/test_y.py."}]) == [("8", "def0000000")]
    assert "6\t" in (cfg.state_dir / "reds-seen.tsv").read_text()
    assert T.red_seen_at(cfg, {"number": 6, "createdAt": "2026-12-01T08:00:00+0000"}) != "2026-12-01T08:00:00+0000"   # non-Z ignored


def test_only_the_latest_dropped_tip_is_re_offered_and_a_re_offer_cancels_its_drop_once(fx):
    # #516 review: an old tip the issue was re-banked past is never re-offered; two writers re-offering the same drop
    # (the daemon and a `queue` reader) cancel it once, so a later drop of the re-offered tip stands.
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "dropped.tsv").write_text("7\told0000000\t2026\tdefect\tt.test\n7\tnew0000000\t2026\tdefect\tt.test\n")
    assert T.reoffer_drops(cfg, lambda files, at: True, "w") == [("7", "new0000000")]
    assert T.drops_left(cfg, "7", "old0000000") == 1
    with open(cfg.state_dir / "reoffered.tsv", "a") as f:   # a second writer's row for the same drop
        f.write("7\tnew0000000\t2026\tw\tdrop 1\n")
    assert T.drops_left(cfg, "7", "new0000000") == 0
    with open(cfg.state_dir / "dropped.tsv", "a") as f:
        f.write("7\tnew0000000\t2026\tdefect\tt.test\n")
    assert T.drops_left(cfg, "7", "new0000000") == 1


def test_merge_fault_hook_drops_a_candidate_whose_generator_failed(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "hooks": {"mergeFault": "printf 'generator-failed\\tgen died on %s\\n' \"$(head -1)\""}}}))
    fx.branch("feature/a", {"data.bin": "A\n"})
    fx.branch("feature/b", {"data.bin": "B\n"})
    fx.branch("feature/c", {"c.txt": "1\n"})
    a, b, c = (fx.ready(x, f"feature/{x}") for x in "abc")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    rows, fault = T.plan_train(cfg, T.plan_queue(cfg))
    assert fault is None
    assert kinds(rows) == [("train", a), ("drop", b), ("train", c)]
    assert "gen died on data.bin" in rows[1]


def test_merge_fault_hook_driver_fault_is_the_planners_fault_not_the_branchs(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "hooks": {"mergeFault": "printf 'driver-fault\\tno toolchain\\n'"}}}))
    fx.branch("feature/a", {"data.bin": "A\n"})
    fx.branch("feature/b", {"data.bin": "B\n"})
    fx.ready("a", "feature/a"); b = fx.ready("b", "feature/b")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    rows, fault = T.plan_train(cfg, T.plan_queue(cfg))
    assert f"#{b}" in fault and "no toolchain" in fault
    assert not any(r.startswith(("skip", "drop")) and f"\t{b}\t" in r for r in rows)


def test_prepare_scratch_hook_failure_stops_the_plan_with_a_named_fault(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "hooks": {"prepareScratch": "echo toolchain broken >&2; exit 4"}}}))
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.ready("a", "feature/a")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    rows, fault = T.plan_train(cfg, T.plan_queue(cfg))
    assert rows == [] and "prepareScratch exited 4" in fault and "toolchain broken" in fault


def test_seed_dirs_are_hardlink_copies_and_reseeded_when_the_marker_changes(fx):
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "seedDirs": ["deps"], "seedMarker": "stamp"}}))
    deps = fx.work / "deps"
    deps.mkdir()
    (deps / "stamp").write_text("1")
    (deps / "lib.txt").write_text("lib")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    scratch = T.scratch_prepare(cfg)
    assert T.seed_scratch(cfg, scratch) == []
    assert os.stat(scratch / "deps/lib.txt").st_ino == os.stat(deps / "lib.txt").st_ino   # hardlinked, no bytes
    (deps / "stamp").unlink(); (deps / "stamp").write_text("2")   # a reinstall: a new inode
    T.seed_scratch(cfg, scratch)
    assert os.stat(scratch / "deps/stamp").st_ino == os.stat(deps / "stamp").st_ino
    # a missing source is named, not silent
    shutil_rm = __import__("shutil").rmtree
    shutil_rm(deps)
    assert "deps is not present" in T.seed_scratch(cfg, scratch)[0]


def test_seed_copy_holding_a_file_we_do_not_own_is_reseeded(fx, monkeypatch):
    # #596: a file another user planted in a seed copy must not survive the reset because the marker matches.
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "seedDirs": ["deps"], "seedMarker": "stamp"}}))
    deps = fx.work / "deps"
    deps.mkdir()
    (deps / "stamp").write_text("1")
    (deps / "lib.txt").write_text("lib")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    scratch = T.scratch_prepare(cfg)
    assert T.seed_scratch(cfg, scratch) == []
    real_uid = os.getuid()
    monkeypatch.setattr(T.os, "getuid", lambda: real_uid + 1)   # we now run as someone else
    # a copy whose entries all match the repo's owners is kept as is
    kept = os.stat(scratch / "deps").st_ino
    assert T.seed_scratch(cfg, scratch) == [] and os.stat(scratch / "deps").st_ino == kept
    # a planted file owned by neither us nor the repo's copy forces a fresh copy
    (scratch / "deps/planted.sh").write_text("evil")
    assert T.seed_scratch(cfg, scratch) == []
    assert not (scratch / "deps/planted.sh").exists()
    assert os.stat(scratch / "deps/lib.txt").st_ino == os.stat(deps / "lib.txt").st_ino



def test_scratch_reset_drops_ignored_files_but_keeps_seeded_dirs(fx):
    # #595: a reset cleans ignored files too, so a file planted in the scratch never reaches the gated tree;
    # the seeded dependency copies survive it
    fx.root.joinpath("c.json").write_text(json.dumps({"train": {"branchOwnership": "any", "seedDirs": ["deps"], "seedMarker": "stamp"}}))
    deps = fx.work / "deps"
    deps.mkdir()
    (deps / "stamp").write_text("1")
    cfg = T.load_config(fx.work, fx.root / "c.json")
    scratch = T.scratch_prepare(cfg)
    T.seed_scratch(cfg, scratch)
    exclude = Path(sh("git", "rev-parse", "--git-path", "info/exclude", cwd=scratch).stdout.strip())
    if not exclude.is_absolute():
        exclude = scratch / exclude
    exclude.parent.mkdir(parents=True, exist_ok=True)
    exclude.write_text("planted.txt\ndeps/\n")
    (scratch / "planted.txt").write_text("not the train's\n")
    T.scratch_prepare(cfg)
    assert not (scratch / "planted.txt").exists()
    assert (scratch / "deps" / "stamp").exists()


# ── the planner's merges run hooks off; the probe is timed ──────────────────────────────
def install_post_merge_hook(fx, marker):
    """A repository post-merge hook that appends a line to <marker>, shared by every worktree of the repo."""
    hooks = fx.root / "hooks"
    hooks.mkdir()
    (hooks / "post-merge").write_text(f"#!/bin/sh\necho hook >> '{marker}'\n")
    (hooks / "post-merge").chmod(0o755)
    sh("git", "config", "core.hooksPath", str(hooks), cwd=fx.work)


def test_the_planner_merges_with_hooks_off_so_a_post_merge_hook_never_runs_per_candidate(fx):
    fx.branch("feature/a", {"a.txt": "a\n"})
    fx.branch("feature/b", {"b.txt": "b\n"})
    fx.branch("feature/c", {"c.txt": "c\n"})
    marker = fx.root / "hook-marker"
    install_post_merge_hook(fx, marker)
    # The hook is live: a plain merge in the work tree fires it once.
    sh("git", "checkout", "-q", "-B", "probe", "origin/master", cwd=fx.work)
    sh("git", "merge", "--no-ff", "-q", "-m", "probe", "origin/feature/a", cwd=fx.work)
    assert marker.read_text().split() == ["hook"]
    marker.unlink()
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    for b in ("feature/a", "feature/b", "feature/c"):
        fx.ready(b, b)
    out, fault = fx.plan(size=3)
    assert fault is None
    assert [ln.split("\t")[2] for ln in out if ln.startswith("train\t")] == ["feature/a", "feature/b", "feature/c"]
    assert not marker.exists(), "the planner's candidate merges ran the repository's post-merge hook"


def install_probe_driver(fx, marker):
    """A merge driver for gen.txt that records the train switch it saw and keeps ours (what a project's
    regenerate driver does on a chain merge, #364), in the repo's config, which every worktree shares."""
    probe = fx.root / "probe.sh"
    probe.write_text(f"#!/bin/sh\necho \"${{AUTOCODER_TRAIN_MERGE:-unset}} ${{AUTOCODER_TRAIN_PHASE:-unset}}\" >> '{marker}'\nexit 0\n")
    probe.chmod(0o755)
    sh("git", "config", "merge.probe.driver", f"sh {probe} %O %A %B %P", cwd=fx.work)
    fx.commit_on("master", {"gen.txt": "base\n", ".gitattributes": "registry.txt merge=union\ndata.bin merge=binary\ngen.txt merge=probe\n"}, "a generated file under the probe driver")


def test_the_planner_s_chain_merges_carry_the_train_switch_for_merge_drivers(fx):
    """#364: a chain merge's regenerated content is thrown away (the regenerate hook rewrites the assembled
    tree), so every merge the planner makes tells the drivers so; a developer's merge does not."""
    marker = fx.root / "driver-env"
    install_probe_driver(fx, marker)
    fx.branch("feature/a", {"gen.txt": "a\n"})
    fx.branch("feature/b", {"gen.txt": "b\n"})
    for b in ("feature/a", "feature/b"):
        fx.ready(b, b)
    out, fault = fx.plan(size=2)
    assert fault is None
    assert [ln.split("\t")[2] for ln in out if ln.startswith("train\t")] == ["feature/a", "feature/b"]
    seen = marker.read_text().split("\n")
    assert "1 plan" in seen, seen                      # b's chain merge after a conflicted in gen.txt: the driver ran under the switch
    assert set(filter(None, seen)) == {"1 plan"}, seen  # and no planner merge or merge-tree ran a driver without it
    marker.unlink()
    sh("git", "checkout", "-q", "-B", "probe", "origin/feature/a", cwd=fx.work)
    sh("git", "merge", "--no-ff", "-q", "-m", "probe", "origin/feature/b", cwd=fx.work)
    assert marker.read_text().split("\n")[0] == "unset unset"
    sh("git", "checkout", "-q", "master", cwd=fx.work)


def test_plan_train_reports_each_candidate_s_verdict_and_seconds(fx):
    fx.branch("feature/a", {"a.txt": "a\n"})
    fx.branch("feature/b", {"a.txt": "b\n"})   # clean onto master, conflicts with feature/a on the train so far
    fx.branch("feature/c", {"c.txt": "c\n"})
    issues = [fx.ready(b, b) for b in ("feature/a", "feature/b", "feature/c")]
    seen = []
    cfg = fx.cfg()
    out, fault = T.plan_train(cfg, T.plan_queue(cfg), 3, on_candidate=lambda i, k, s: seen.append((i, k, s)))
    assert fault is None
    assert [(i, k) for i, k, _ in seen] == [(issues[0], "train"), (issues[1], "skip"), (issues[2], "train")]
    assert all(isinstance(s, float) and s >= 0 for _, _, s in seen)
    assert sum(1 for ln in out if ln.startswith("train\t")) == 2

# ── reopen ──────────────────────────────────────────────────────────────────────────────
def test_reopen_when_the_newest_ready_names_a_branch_the_landing_did_not_carry(fx):
    fx.branch("feature/lower", {"lower.txt": "1\n"})
    fx.branch("feature/upper", {"upper.txt": "1\n"}, base="feature/lower")
    n = fx.ready("stack", "feature/lower")
    fx.land("feature/lower")
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    sh(sys.executable, str(ISSUES_FILE), "close", str(n), cwd=fx.work)
    fx.comment(n, "READY on `feature/upper`")
    cfg = fx.cfg()
    assert T.reopen_if_newer_ready(cfg, n, "feature/lower", landed) is True
    issue = json.loads(T.tracker(cfg, "issue_get", str(n)).stdout)
    assert issue["state"] == "OPEN"
    assert "ready-for-review" in [lb["name"] for lb in issue["labels"]]
    assert "feature/upper" in issue["body"] and "reopened" in issue["body"]


def test_no_reopen_when_the_newest_ready_is_the_landed_branch_or_already_carried(fx):
    fx.branch("feature/lower", {"lower.txt": "1\n"})
    n = fx.ready("one", "feature/lower")
    fx.land("feature/lower")
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    sh(sys.executable, str(ISSUES_FILE), "close", str(n), cwd=fx.work)
    cfg = fx.cfg()
    assert T.newer_ready(cfg, n, "feature/lower", landed) is None
    fx.branch("feature/other", {"x.txt": "1\n"}, base="master")
    fx.comment(n, "READY `feature/lower`")   # the same branch again: still carried
    assert T.newer_ready(cfg, n, "feature/other", landed) is None   # its tip is an ancestor of the landing


def test_same_branch_ready_after_launch_reopens_when_timestamps_exist(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    n = fx.ready("a", "feature/a")
    cfg = fx.cfg()
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()   # the branch's new commit is NOT in it
    assert T.newer_ready(cfg, n, "feature/a", landed, launched="2000-01-01T00:00:00Z")["branch"] == "feature/a"
    assert T.newer_ready(cfg, n, "feature/a", landed, launched="2999-01-01T00:00:00Z") is None


# ── the CLI ─────────────────────────────────────────────────────────────────────────────
def test_cli_queue_and_plan_and_reopen(fx):
    fx.branch("feature/a", {"a.txt": "1\n"})
    a = fx.ready("a", "feature/a")
    base = [sys.executable, str(CLI), "--repo", str(fx.work)]
    q = sh(*base, "queue", "--status-line")
    assert q.stdout.splitlines()[0].count("merge-train: 1 ready") == 1
    assert q.stdout.splitlines()[1].split("\t")[:3] == ["1", "queue", str(a)]
    assert q.stdout.splitlines()[1].split("\t")[8] == "ready"   # the basis column: `ready`, or `preflight` for enqueue.sh's READY
    p = sh(*base, "plan", "--size", "2")
    assert p.stdout.startswith(f"train\t{a}\tfeature/a\t")
    r = sh(*base, "reopen", "--issue", str(a), "--member-branch", "feature/a", "--landed", "origin/master")
    assert r.stdout.strip() == "not reopened"


def test_cli_plan_exits_2_with_the_fault_when_the_planner_cannot_be_trusted(fx):
    fx.work.joinpath(".autocoder.json").write_text(json.dumps({"issueSource": "file", "issueDir": str(fx.issues),
                                                                "train": {"hooks": {"prepareScratch": "exit 9"}}}))
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.ready("a", "feature/a")
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "plan", check=False)
    assert r.returncode == 2 and "fault\tthe scratch toolchain is not working" in r.stdout


def test_cli_reports_a_failed_fetch_with_the_remote_and_the_repo(tmp_path):
    f = Fixture(tmp_path)
    sh("git", "remote", "set-url", "origin", str(tmp_path / "missing.git"), cwd=f.work)
    r = sh(sys.executable, str(CLI), "--repo", str(f.work), "queue", check=False)
    assert r.returncode == 1 and "git fetch origin failed" in r.stderr and str(f.work) in r.stderr


# ── pick-ready: a lane beside the train reads READY by the train's own rule (#464) ──────────────────
PICK_SHAPES = ["[swarm] READY: `feature/x` @ {sha}",
               "[swarm] worker `w`: **READY** — `feature/x` @ {sha}",
               "**[swarm]** READY `feature/x` @ {sha}"]


def pick_cli(fx, *args, stdin=None):
    r = subprocess.run([sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "pick-ready", *args],
                       capture_output=True, text=True, input=stdin)
    return r.returncode, json.loads(r.stdout) if r.stdout.strip() else None


@pytest.mark.parametrize("shape", PICK_SHAPES)
def test_cli_pick_ready_matches_pick_ready_for_every_ready_shape(fx, shape):
    fx.branch("feature/x", {"x.txt": "1\n"})
    sha = sh("git", "rev-parse", "origin/feature/x", cwd=fx.work).stdout.strip()
    n = fx.issue("x")
    fx.comment(n, shape.format(sha=sha[:10]))
    picked = T.pick_ready(fx.cfg(), T.read_item(fx.cfg(), n)[0], n)
    rc, out = pick_cli(fx, str(n))
    assert rc == 0 and out["branch"] == picked["branch"] == "feature/x"
    assert out["sha"] == picked["named"] == sha[:10] and out["tip"] == sha
    assert out["flags"] == [] and "created_at" in out and "comment_id" in out
    rc, body_out = pick_cli(fx, str(n), "--body", "-", stdin=shape.format(sha=sha[:10]))   # one body, from stdin
    assert rc == 0 and body_out["branch"] == "feature/x" and body_out["sha"] == sha[:10]


def test_cli_pick_ready_passes_over_an_fyi_that_quotes_ready(fx):
    fx.branch("feature/x", {"x.txt": "1\n"})
    n = fx.issue("x")
    fx.comment(n, "FYI: #12's READY names `feature/x` @ abcdef1234")
    assert T.pick_ready(fx.cfg(), T.read_item(fx.cfg(), n)[0], n) is None
    rc, out = pick_cli(fx, str(n))
    assert rc == 1 and out["reason"] == "no-ready"
    rc, out = pick_cli(fx, str(n), "--body", "-", stdin="FYI: #12's READY names `feature/x` @ abcdef1234")
    assert rc == 1 and out["reason"] == "no-ready"


def test_cli_pick_ready_names_no_branch_and_an_unread_issue(fx):
    n = fx.issue("x")
    fx.comment(n, "[swarm] READY: `feature/gone`")
    rc, out = pick_cli(fx, str(n))
    assert rc == 1 and out == {"reason": "no-branch", "note": "feature/gone"}
    rc, out = pick_cli(fx, "9999")   # no such issue: the read fails, which is never a verdict
    assert rc == 1 and out["reason"] == "unread"


def test_cli_pick_ready_reports_a_foreign_branch_a_preflight_ready_and_an_unnamed_sha(tmp_path):
    f = Fixture(tmp_path, {"branchOwnership": "issue"})
    f.branch("feature/other", {"o.txt": "1\n"})
    n = f.issue("x")
    f.comment(n, "[swarm] READY: `feature/other`")
    rc, out = pick_cli(f, str(n))
    assert rc == 1 and out["reason"] == "foreign-branch" and "feature/other" in out["note"]
    f.branch(f"feature/issue-{n}", {"x.txt": "1\n"})
    f.comment(n, preflight_body(f, f"feature/issue-{n}"))
    picked = T.pick_ready(f.cfg(), T.read_item(f.cfg(), n)[0], n)
    rc, out = pick_cli(f, str(n))
    assert rc == 0 and out["branch"] == f"feature/issue-{n}" and out["flags"] == ["preflight"]
    assert out["created_at"] == picked["createdAt"] is not None
    rc, out = pick_cli(f, str(n), "--body", "-", stdin=f"READY `feature/issue-{n}`")
    assert rc == 0 and out["sha"] is None and out["tip"] and out["flags"] == []


def test_cli_pick_ready_answers_json_when_the_fetch_fails(fx):
    sh("git", "remote", "set-url", "origin", str(fx.root / "missing.git"), cwd=fx.work)
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "pick-ready", "1", check=False)
    assert r.returncode == 1 and json.loads(r.stdout)["reason"] == "unread" and "git fetch origin failed" in r.stderr


# ── regenerate-only: a change to regenerated files alone lands nothing and is never planned ──────
def test_a_branch_changing_only_regenerated_paths_is_regenerate_only_and_never_planned(tmp_path):
    fx = Fixture(tmp_path, {"regeneratedMergeDrivers": ["regen", "keep-ours"], "regeneratedAdvice": "Land the change in the source instead."})
    fx.commit_on("master", {".gitattributes": "registry.txt merge=union\ndata.bin merge=binary\ngen/* merge=regen\nexport.lock merge=keep-ours\n",
                            "gen/a.txt": "0\n", "gen/b.txt": "0\n", "export.lock": "0\n"}, message="generated files")
    fx.branch("feature/gen-only", {"gen/a.txt": "1\n", "export.lock": "1\n"})
    fx.branch("feature/gen-and-source", {"gen/b.txt": "1\n", "src.txt": "1\n"})
    fx.branch("feature/attrs-too", {"gen/a.txt": "2\n", ".gitattributes": "gen/* merge=regen\n"})
    gen_only = fx.ready("gen only", "feature/gen-only")
    mixed = fx.ready("gen and source", "feature/gen-and-source")
    attrs = fx.ready("attrs too", "feature/attrs-too")
    q = fx.queue()
    assert q[gen_only]["state"] == "regenerate-only"
    assert "`gen/a.txt`" in q[gen_only]["note"] and "`export.lock`" in q[gen_only]["note"]
    assert "would land nothing. Land the change in the source instead." in q[gen_only]["note"]
    assert q[mixed]["state"] == "queue" and q[attrs]["state"] == "queue"     # a source, or the attributes file itself, is a real change
    rows, fault = fx.plan()
    assert fault is None
    assert [r.split("\t")[:2] for r in rows] == [["skip", str(gen_only)], ["train", str(mixed)], ["train", str(attrs)]]
    assert rows[0].split("\t")[3].startswith("regenerate-only: changes only regenerated files")
    assert "1 regenerate-only" in T.status_line(list(q.values()))


def test_regenerate_only_needs_a_configured_driver_and_reads_the_integration_branch_s_attributes(fx):
    fx.commit_on("master", {".gitattributes": "gen/* merge=regen\n", "gen/a.txt": "0\n"}, message="generated files")
    fx.branch("feature/gen-only", {"gen/a.txt": "1\n"})
    n = fx.ready("gen only", "feature/gen-only")
    assert fx.queue()[n]["state"] == "queue"                                   # no regeneratedMergeDrivers: not classified
    cfg = fx.cfg()
    cfg.regenerated_drivers = ["regen"]
    assert T.regenerate_only(cfg, cfg.remote_ref("feature/gen-only")) == ["gen/a.txt"]
    # The attributes are the integration branch's, not the checkout's: a working tree without the row still classifies.
    (fx.work / ".gitattributes").write_text("")
    assert T.regenerate_only(cfg, cfg.remote_ref("feature/gen-only")) == ["gen/a.txt"]
    sh("git", "checkout", "-q", ".gitattributes", cwd=fx.work)
    assert T.regenerate_only(cfg, cfg.ref) is None                            # nothing changed: not this


# ── the READY's named sha and the branch's current tip (readyTip) ──────────────────────
def rebase_onto_master(fx, name):
    """Rebase <name> onto origin/master and force-push it (the worker's move after a sibling lands)."""
    sh("git", "checkout", "-q", "-B", name, f"origin/{name}", cwd=fx.work)
    sh("git", "rebase", "-q", "origin/master", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)


def merge_master_into(fx, name):
    """Merge origin/master into <name> (a fast-forward of the branch by a merge commit) and push."""
    sh("git", "checkout", "-q", "-B", name, f"origin/{name}", cwd=fx.work)
    sh("git", "merge", "-q", "--no-ff", "-m", "merge master", "origin/master", cwd=fx.work)
    sh("git", "push", "-q", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)


def ready_at(fx, title, branch, sha=None, extra=""):
    """A READY that names the branch AND its tip, as enqueue.sh and a prebank block do."""
    n = fx.issue(title)
    fx.comment(n, f"READY `{branch}` @ {sha or T.short_tip(fx.cfg(), branch)}{extra}")
    return n


def test_named_tip_reads_the_first_sha_after_the_branch_on_its_line():
    assert T.named_tip("READY `feature/x` @ abc1234, rebased onto origin/master deadbee12 (prebank 5s)", "feature/x") == "abc1234"
    assert T.named_tip("READY `feature/x` @ `0123456789abcdef0123456789abcdef01234567`", "feature/x") == "0123456789abcdef0123456789abcdef01234567"
    assert T.named_tip("re-READY on `origin/feature/x` at 9f41624fee on master 0924702650", "feature/x") == "9f41624fee"
    assert T.named_tip("READY on `feature/x`", "feature/x") is None                      # no sha: today's rule
    assert T.named_tip("READY `feature/x`\ntree abc1234 on origin/master", "feature/x") is None   # another line is not this branch's tip
    assert T.named_tip("READY `feature/x-2` @ abc1234", "feature/x") is None             # another branch's name
    assert T.named_tip("READY `feature/x` @ abcdef (short)", "feature/x") is None        # 6 digits is not a sha
    assert T.named_tip("READY `feature/x`: abc1234 banked", "feature/x") == "abc1234"
    assert T.named_tip("READY `feature/x` at abc1234", "feature/x") == "abc1234"
    # Only the sha joined to the branch counts; anything else on the line fails open to the current tip, never to a refusal
    assert T.named_tip("READY `feature/a` (stacked on `feature/b` @ bbbbbbb1) @ aaaaaaa1", "feature/a") is None
    assert T.named_tip("READY `feature/x` CI run 19567890123 green @ abc1234", "feature/x") is None
    assert T.named_tip("READY `feature/x` @ 20261121T20 abc1234", "feature/x") is None


def test_queue_follows_a_rebased_tip_that_carries_the_readys_patches_and_says_so(fx):
    """The worker posts READY naming the tip, a sibling lands, the worker rebases and force-pushes: the queue
    classifies the NEW tip (same patches, another base), the row says which tip it took and why, and the
    planner trains it. No second READY is needed."""
    fx.branch("feature/rb", {"rb.txt": "1\n"})
    fx.branch("feature/sibling", {"README.md": "sibling\n"})
    old = T.short_tip(fx.cfg(), "feature/rb")
    rb = ready_at(fx, "rb", "feature/rb")
    fx.land("feature/sibling")
    rebase_onto_master(fx, "feature/rb")
    new = T.short_tip(fx.cfg(), "feature/rb")
    assert new != old
    q = fx.queue()
    assert (q[rb]["state"], q[rb]["tip"], q[rb]["named"]) == ("queue", new, old)
    assert q[rb]["note"] == q[rb]["followed"] == f"READY named `{old}`, taking the rebased tip `{new}`: same patches"
    out, fault = fx.plan()
    assert fault is None and kinds(out) == [("train", rb)]
    assert any(r.startswith(f"train\t{rb}\tfeature/rb\t{new}\t") for r in out)


def test_queue_follows_a_fast_forwarded_tip_and_a_conflict_resolved_rebase_is_other_work(fx):
    fx.branch("feature/ff", {"ff.txt": "1\n"})
    fx.branch("feature/cr", {"README.md": "cr\n"})
    fx.branch("feature/sibling", {"README.md": "sibling\n"})
    ff_old, cr_old = T.short_tip(fx.cfg(), "feature/ff"), T.short_tip(fx.cfg(), "feature/cr")
    ff = ready_at(fx, "ff", "feature/ff")
    cr = ready_at(fx, "cr", "feature/cr")
    fx.land("feature/sibling")
    merge_master_into(fx, "feature/ff")                          # a merge commit: the named sha is in the tip's history
    # cr's own line conflicts with the sibling's: the rebase resolves it, which changes cr's patch
    sh("git", "checkout", "-q", "-B", "feature/cr", "origin/feature/cr", cwd=fx.work)
    sh("git", "rebase", "origin/master", cwd=fx.work, check=False)
    (fx.work / "README.md").write_text("sibling and cr\n")
    sh("git", "add", "README.md", cwd=fx.work)
    sh("git", "-c", "core.editor=true", "rebase", "--continue", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/cr", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    q = fx.queue()
    ff_new, cr_new = T.short_tip(fx.cfg(), "feature/ff"), T.short_tip(fx.cfg(), "feature/cr")
    assert q[ff]["state"] == "queue" and q[ff]["followed"] == f"READY named `{ff_old}`, taking the fast-forwarded tip `{ff_new}`: same patches"
    assert q[cr]["state"] == "tip-moved" and q[cr]["followed"] == ""
    assert q[cr]["note"] == (f"the tip `{cr_new}` carries work the READY at `{cr_old}` did not name (the patches differ); "
                             "re-post READY at this tip (a rebase or fast-forward of the same patches is taken without one)")
    assert "1 tip-moved" in T.status_line(list(q.values()))


def test_a_tip_with_a_new_commit_is_tip_moved_until_a_ready_names_it(fx):
    fx.branch("feature/nw", {"nw.txt": "1\n"})
    old = T.short_tip(fx.cfg(), "feature/nw")
    nw = ready_at(fx, "nw", "feature/nw")
    fx.commit_on("feature/nw", {"nw.txt": "2\n"}, message="a fix nobody banked")
    new = T.short_tip(fx.cfg(), "feature/nw")
    q = fx.queue()
    assert (q[nw]["state"], q[nw]["tip"], q[nw]["named"]) == ("tip-moved", new, old)
    out, fault = fx.plan()
    assert fault is None and kinds(out) == [("skip", nw)] and "tip-moved" in out[0]
    fx.comment(nw, f"READY `feature/nw` @ {new} (prebank PASS)")      # the owner banks the new tip
    q = fx.queue()
    assert (q[nw]["state"], q[nw]["named"], q[nw]["note"]) == ("queue", new, "-")


def test_a_ready_naming_no_sha_or_ready_tip_current_takes_whatever_tip_the_branch_has(tmp_path):
    fx = Fixture(tmp_path)
    fx.branch("feature/plain", {"p.txt": "1\n"})
    plain = fx.ready("plain", "feature/plain")                                    # "READY on `feature/plain`": no sha
    fx.commit_on("feature/plain", {"p.txt": "2\n"})
    fx.branch("feature/named", {"n.txt": "1\n"})
    named = ready_at(fx, "named", "feature/named")
    fx.commit_on("feature/named", {"n.txt": "2\n"})
    q = fx.queue()
    assert (q[plain]["state"], q[plain]["named"], q[plain]["note"]) == ("queue", "-", "-")
    assert q[named]["state"] == "tip-moved"
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    cfg["train"]["readyTip"] = "current"
    (fx.work / ".autocoder.json").write_text(json.dumps(cfg))
    q = fx.queue()
    assert (q[named]["state"], q[named]["note"], q[named]["followed"]) == ("queue", "-", "")   # the named sha is not consulted
    cfg["train"]["readyTip"] = "latest"
    (fx.work / ".autocoder.json").write_text(json.dumps(cfg))
    with pytest.raises(SystemExit, match=r"train\.readyTip in .*\.autocoder\.json must be one of \['named', 'current'\]; got 'latest'"):
        fx.cfg()


def test_a_base_sha_names_no_tip_and_an_unknown_sha_is_noted_but_the_tip_is_taken(fx):
    fx.branch("feature/b", {"b.txt": "1\n"})
    master = T.git(fx.work, "rev-parse", "--short=10", "origin/master").stdout.strip()
    tip = T.short_tip(fx.cfg(), "feature/b")
    base = ready_at(fx, "base", "feature/b", sha=master)         # the READY line names the base it was rebased onto, not the tip
    fx.branch("feature/u", {"u.txt": "1\n"})
    unknown = ready_at(fx, "unknown", "feature/u", sha="abc1234abc")
    q = fx.queue()
    assert (q[base]["state"], q[base]["note"], q[base]["named"]) == ("queue", "-", master)
    assert q[unknown]["state"] == "queue" and q[unknown]["followed"] == ""
    assert q[unknown]["note"] == f"READY names `abc1234abc`, which this clone cannot resolve; taking the branch's current tip `{T.short_tip(fx.cfg(), 'feature/u')}`"
    assert T.tip_relation(fx.cfg(), "feature/b", tip) == ("same", T.git(fx.work, "rev-parse", "origin/feature/b").stdout.strip())


def test_a_preflight_ready_keeps_its_note_beside_the_followed_tip_note(fx):
    fx.branch("feature/pf2", {"pf2.txt": "1\n"})
    fx.branch("feature/sibling", {"README.md": "sibling\n"})
    old = T.short_tip(fx.cfg(), "feature/pf2")
    pf = fx.issue("pf2"); fx.comment(pf, preflight_body(fx, "feature/pf2"))
    fx.land("feature/sibling")
    rebase_onto_master(fx, "feature/pf2")
    q = fx.queue()
    assert q[pf]["state"] == "queue" and q[pf]["basis"] == "preflight"
    assert q[pf]["note"] == f"{T.PREFLIGHT_NOTE}; READY named `{old}`, taking the rebased tip `{T.short_tip(fx.cfg(), 'feature/pf2')}`: same patches"


def test_the_trains_own_comments_are_never_readys(fx):
    """A told-once comment (`tip-moved`, a drop) quotes the branch, its tip and the word READY; read as a READY
    it would name the very tip the queue refused. Every tracker write of the train starts with `<swarm>: `."""
    fx.branch("feature/own", {"own.txt": "1\n"})
    old = T.short_tip(fx.cfg(), "feature/own")
    n = ready_at(fx, "own", "feature/own")
    fx.commit_on("feature/own", {"own.txt": "2\n"})
    new = T.short_tip(fx.cfg(), "feature/own")
    fx.comment(n, f"merge-train: not trained, `tip-moved`: `feature/own` @ `{new}`: re-post READY at this tip")
    q = fx.queue()
    assert (q[n]["state"], q[n]["named"]) == ("tip-moved", old)
    picked = T.pick_ready(fx.cfg(), [{"body": "[swarm] train: READY `feature/own` (another prefix: a worker's words)", "createdAt": None}], 1)
    assert picked is not None and picked["branch"] == "feature/own"
    assert T.pick_ready(fx.cfg(), [{"body": "[swarm] train: landed `feature/own`, post READY elsewhere", "createdAt": None}], 1) is None   # mentions READY after a branch: no READY
    cfg = json.loads((fx.work / ".autocoder.json").read_text()); cfg["train"]["swarm"] = "[swarm] train"
    (fx.work / ".autocoder.json").write_text(json.dumps(cfg))
    fx.branch("feature/own2", {"own2.txt": "1\n"})
    old2 = T.short_tip(fx.cfg(), "feature/own2")
    n2 = ready_at(fx, "own2", "feature/own2")
    fx.commit_on("feature/own2", {"own2.txt": "2\n"})
    fx.comment(n2, f"[swarm] train: dropped at planning: `feature/own2` @ `{T.short_tip(fx.cfg(), 'feature/own2')}`: a reason. Fix, push, post READY")
    assert (fx.queue()[n2]["state"], fx.queue()[n2]["named"]) == ("tip-moved", old2)   # the configured prefix is skipped too


# ── READY rows for the landing ledger ───────────────────────────────────────────────────
def test_ledger_ts_normalises_a_trackers_comment_time_to_the_ledgers_shape():
    assert T.ledger_ts("2026-11-22T01:02:03Z") == "2026-11-22T01:02:03Z"
    assert T.ledger_ts("2026-11-22T01:02:03.123+02:00") == "2026-11-21T23:02:03Z"   # an offset and a fraction (ADO, Jira)
    assert T.ledger_ts("2026-11-22T01:02:00Z") == "2026-11-22T01:02:00Z"
    assert T.ledger_ts("") is None and T.ledger_ts(None) is None and T.ledger_ts("yesterday") is None


class OldDatetime(datetime):
    """datetime as Python 3.10 and older parse it: an offset needs its colon and a fraction has 3 or 6 digits."""

    @classmethod
    def fromisoformat(cls, text):
        if not re.fullmatch(r"\d{4}-\d\d-\d\d(?:.\d\d(?::\d\d(?::\d\d(?:\.\d{3}(?:\d{3})?)?)?)?(?:[+-]\d\d:\d\d(?::\d\d)?)?)?", text):
            raise ValueError(f"Invalid isoformat string: {text!r}")
        return super().fromisoformat(text)


JIRA_TIME, ADO_TIME = "2026-01-01T00:00:00.000+0000", "2026-01-01T02:03:12.88Z"


@pytest.mark.parametrize("raw, want", [
    (JIRA_TIME, "2026-01-01T00:00:00Z"),
    ("2026-01-01T09:30:00.000-0530", "2026-01-01T15:00:00Z"),
    (ADO_TIME, "2026-01-01T02:03:12Z"),
    ("2026-01-01T02:03:12.1234567Z", "2026-01-01T02:03:12Z"),
])
def test_a_jira_or_ado_comment_time_reads_the_same_on_an_old_python(monkeypatch, raw, want):
    """#737: Jira writes an offset without a colon and Azure DevOps a fraction of any length."""
    monkeypatch.setattr(T, "datetime", OldDatetime)
    with pytest.raises(ValueError):
        T.datetime.fromisoformat(raw.replace("Z", "+00:00"))   # the stand-in refuses what an old Python refuses
    assert T.ledger_ts(raw) == want
    assert T.ready_comments({"comments": [{"body": "x", "createdAt": raw}]})[0]["createdAt"] == want


def restamp(fx, n, ts):
    """Give issue <n>'s one comment the time <ts>, as another tracker would write it."""
    hits = [p for p in fx.issues.rglob("*") if p.is_file() and re.search(rf"(^|/)0*{n}\b", p.name) and "READY on" in p.read_text()]
    assert len(hits) == 1, hits
    text, count = re.subn(r"> \*\*[^*]+\*\* READY", f"> **{ts}** READY", hits[0].read_text())
    assert count == 1
    hits[0].write_text(text)


def test_stale_days_reads_every_trackers_time_and_an_unreadable_one_stops_nothing(tmp_path, monkeypatch):
    """#737: with `staleDays` set, one comment time the parser refused raised out of the whole queue listing."""
    fx = Fixture(tmp_path, {"staleDays": 30})
    ns = {}
    for name, ts in (("jira", JIRA_TIME), ("ado", ADO_TIME), ("bad", "2026-13-45T99:99:99Z"),
                     ("late", "9999-12-31T23:59:59-05:00"), ("early", "0001-01-01T00:00:00+05:00"), ("fresh", None)):
        fx.branch(f"feature/{name}", {f"{name}.txt": "1\n"})
        ns[name] = fx.ready(name, f"feature/{name}")
        if ts:
            restamp(fx, ns[name], ts)
    monkeypatch.setattr(T, "datetime", OldDatetime)
    q = fx.queue(now=datetime(2026, 2, 10, tzinfo=T.timezone.utc))
    assert {name: q[n]["state"] for name, n in ns.items()} == {
        "jira": "stale", "ado": "stale", "bad": "queue", "late": "queue", "early": "queue", "fresh": "queue"}
    assert "40 days old" in q[ns["jira"]]["note"] and "39 days old" in q[ns["ado"]]["note"]
    assert [q[ns[k]]["readyAt"] for k in ("bad", "late", "early")] == ["", "", ""]   # the last two parse, but not into a UTC year


def test_a_ready_is_newer_than_the_launch_by_the_clock_not_by_its_text(fx):
    """#737: a Jira time carries the site's offset, so its text does not sort against the launch's UTC stamp."""
    fx.branch("feature/a", {"a.txt": "1\n"})
    n = fx.ready("a", "feature/a")
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    restamp(fx, n, "2026-01-01T10:00:00.000+1000")   # midnight UTC
    assert T.newer_ready(fx.cfg(), n, "feature/a", landed, launched="2026-01-01T05:00:00Z") is None
    assert T.newer_ready(fx.cfg(), n, "feature/a", landed, launched="2025-12-31T23:00:00Z")["branch"] == "feature/a"


def test_a_ready_is_noted_once_per_issue_and_comment_time_with_the_comments_time(fx):
    cfg = fx.cfg()
    written = []
    rows = [{"issue": 5, "readyAt": "2026-11-22T01:00:00Z", "state": "queue"},
            {"issue": 6, "readyAt": "2026-11-22T01:05:00Z", "state": "no-branch"},   # a READY naming nothing still starts the wait
            {"issue": 7, "readyAt": "", "state": "queue"}]                             # a backend with no comment time: nothing to stamp
    assert T.note_readys(cfg, rows, lambda i, ts: written.append((i, ts))) == [5, 6]
    assert written == [(5, "2026-11-22T01:00:00Z"), (6, "2026-11-22T01:05:00Z")]
    assert T.note_readys(cfg, rows, lambda i, ts: written.append((i, ts))) == []         # the same READYs: nothing new
    rows[0]["readyAt"] = "2026-11-22T02:00:00Z"                                          # a re-bank is a new comment
    assert T.note_readys(cfg, rows, lambda i, ts: written.append((i, ts))) == [5]
    assert written[-1] == (5, "2026-11-22T02:00:00Z")
    assert (cfg.state_dir / "ready-seen.tsv").read_text().count("\n") == 3


def test_the_queue_rows_carry_the_readys_time_and_the_listing_writes_the_ready_row(fx, tmp_path, monkeypatch):
    n = fx.ready("one", "feature/none-yet")
    row = fx.queue()[n]
    assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:00Z", row["readyAt"])
    ledger = tmp_path / "ledger.jsonl"
    monkeypatch.setenv("AUTOCODER_LANDING_TIMINGS", str(ledger))
    monkeypatch.delenv("AUTOCODER_LANDING_REPO", raising=False)
    sh(sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "queue")
    sh(sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "queue")
    rows = [json.loads(ln) for ln in ledger.read_text().splitlines()]
    assert [(r["kind"], r["issue"], r["event"], r["ts"], r["repo"]) for r in rows] == [("change", n, "ready", row["readyAt"], T.repo_id(fx.cfg()))]


# ── a READY says READY first, and its branch belongs to the issue (branchOwnership) ─────────
# On one project an FYI on a landed issue ("no label change here: the commits ride in the stack on `<the
# other issue's branch>` @ sha (READY posted on #<m> just now)") was read as that issue's newest READY: the
# close-out reopened the landed issue, the queue took it at the other issue's branch, and the plan held both
# out as conflicting. A READY comment says READY on its first line, and a branch it names must belong to
# the issue (its name carries the number, or a `stack:` line declares it) or the item is `foreign-branch`.
FYI = ("no label change here: slice 1a's three commits ride in the stack on `feature/issue-{m}-kickoff-deck` @ {sha} "
       "(READY posted on #{m} just now, this issue closes when that stack lands).")
MANAGER_NOTE = ("[swarm] manager: removing `ready-for-review`: `feature/issue-{m}-kickoff-deck` has a REAL merge conflict "
                "with master in `app/x.txt`; rebase, resolve, re-run the checks and re-READY.")
QUOTED = "For the record, #{m}'s READY was:\n> [swarm] READY: `feature/issue-{m}-kickoff-deck` @ {sha}, rebased on origin/master"
STACK_READY = ("[swarm] READY (stack): `feature/issue-{m}-kickoff-deck` @ {sha}, one tree for both slices.\n"
               "stack: `feature/issue-{m}-kickoff-deck` carries #{n} (slice 1a) and #{m}.")


def test_ready_lead_takes_the_real_ready_shapes_and_refuses_mentions(fx):
    cfg = fx.cfg()
    for body in ("READY `feature/issue-7` @ abc1234 (enqueued from a host that does not gate)",
                 "[swarm] READY: `feature/issue-7` @ 1fa7748735, rebased on origin/master d7443d1c",
                 "[Other swarm] READY — branch `fix/7-shell` @ 242781c299 on origin/master 78a62cb2d4",
                 "[swarm] **READY** (train). Branch `feat/7-zero` @ `5ba5835f0b`",
                 "[swarm] worker `w`: **READY** — `fix/7-stop` @ `e52f4aab8`",
                 "[swarm] worker `winfo`, worktree `wt-winfo`: claim and **READY, documents only**, branch `docs/7-pack` @ 2bd964db2a",
                 "**[swarm]** READY: #7 lands combined with #8 on `feat/8-admin` @ `cd156a55a`",
                 "[swarm] READY with #8: branch `fix/8-port` @ `ff8cc9e846`",
                 "✅ READY `feature/issue-7`",
                 "\n\n  [coordinator] READY again please"):
        assert T.ready_lead(cfg, body) is not None, body
    sha = "fee7171595"
    for body in (FYI.format(m=9, sha=sha), MANAGER_NOTE.format(m=9), QUOTED.format(m=9, sha=sha),
                 "FYI: #9's READY names `feature/issue-9-kickoff-deck`",
                 "Landed on master: `fix/9-port` (READY ff8cc9e846, w)",
                 "Progress. Branch `fix/7-sse` is at 0ac72b6f55 (prebank next, then READY).",
                 "Tracker: #8 and #9 are both READY",
                 "> [swarm] READY: `feature/issue-9-x` @ fee7171595",
                 "one two three four five six seven eight nine ten eleven twelve thirteen READY `feature/issue-7`",
                 "working on it\nREADY `feature/issue-7`"):   # not on the first line
        assert T.ready_lead(cfg, body) is None, body
    lead = T.ready_lead(cfg, "one two three four five six seven eight nine ten eleven twelve READY `feature/issue-7`")
    assert lead is not None and len(lead.split()) == 12   # the twelfth word is the limit


def test_is_ready_skips_the_trains_own_comments_and_mentions_ready_counts_the_word():
    cfg = T.Config(repo=Path("."), swarm="[swarm] train")
    assert T.is_ready(cfg, "READY `feature/issue-1`")
    assert T.is_ready(cfg, None) is False and T.is_ready(cfg, "") is False
    assert not T.is_ready(cfg, "[swarm] train: not trained, `tip-moved`: `feature/issue-1` @ abc; re-post READY at this tip")
    assert T.mentions_ready(cfg, [{"body": "working", "createdAt": None}, {"body": FYI.format(m=2, sha="abc1234"), "createdAt": None}])
    assert not T.mentions_ready(cfg, [{"body": "[swarm] train: re-post READY", "createdAt": None}, {"body": "ready-for-review", "createdAt": None}])


def test_branch_names_issue_and_stack_declares():
    for b in ("feature/issue-12", "enhancement/issue-12-auto", "fix/12-login", "12-login", "hotfix/x/issue-12-y", "feat/issue-12.1"):
        assert T.branch_names_issue(b, 12), b
    for b in ("feature/issue-120", "fix/112-login", "feature/x", "feature/issue-1", "fix/a12-b", "feature/issue12"):
        assert not T.branch_names_issue(b, 12), b
    assert T.stack_declares("READY `feature/issue-9-x` @ abc\nstack: `feature/issue-9-x` carries #8 (slice 1a) and #9", "feature/issue-9-x", 8)
    assert T.stack_declares("READY\n- **Stack**: `origin/feature/issue-9-x` carries #8", "feature/issue-9-x", 8)
    assert not T.stack_declares("READY `feature/issue-9-x`\nstack: `feature/issue-9-x` carries #80", "feature/issue-9-x", 8)   # #80 is not #8
    assert not T.stack_declares("READY `feature/issue-9-x`\nthe stack: `feature/issue-9-x` carries #8", "feature/issue-9-x", 8)  # not a `stack:` line
    assert not T.stack_declares("READY `feature/issue-9-x`\nstack: carries #8", "feature/issue-9-x", 8)                        # names no branch


def test_branch_ownership_is_issue_by_default_and_a_typo_refuses_to_load(tmp_path):
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    assert fx.cfg().branch_ownership == "issue"
    fx.root.joinpath("d.json").write_text(json.dumps({"train": {}}))
    assert T.load_config(fx.work, fx.root / "d.json").branch_ownership == "issue"   # the default
    fx.root.joinpath("t.json").write_text(json.dumps({"train": {"branchOwnership": "mine"}}))
    with pytest.raises(SystemExit, match=r"train\.branchOwnership in .*t\.json .*'mine'"):
        T.load_config(fx.work, fx.root / "t.json")


def owned_ready(fx, title, suffix="x", body=None):
    """An issue whose branch carries its number, READY posted; returns (issue, branch)."""
    n = fx.issue(title)
    b = f"feature/issue-{n}-{suffix}"
    fx.branch(b, {f"{b.replace('/', '-')}.txt": "1\n"})
    fx.comment(n, (body or "[swarm] READY: `{b}` @ {sha}").format(b=b, sha=T.short_tip(fx.cfg(), b), n=n))
    return n, b


def test_queue_plans_an_owned_branch_and_reports_a_foreign_one_without_planning_it(tmp_path):
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    own, own_b = owned_ready(fx, "own")
    other, other_b = owned_ready(fx, "other")
    foreign = fx.issue("foreign")
    fx.comment(foreign, f"[swarm] READY: `{other_b}` @ {T.short_tip(fx.cfg(), other_b)} (the work is on the other branch)")
    q = fx.queue()
    assert q[own]["state"] == "queue" and q[own]["branch"] == own_b
    assert q[foreign]["state"] == "foreign-branch" and q[foreign]["branch"] == other_b and q[foreign]["tip"] == T.short_tip(fx.cfg(), other_b)
    assert f"`{other_b}` does not belong to #{foreign}" in q[foreign]["note"] and f"stack: `{other_b}` carries #{foreign}" in q[foreign]["note"]
    out, fault = fx.plan()
    assert fault is None and [ln.split("\t")[1] for ln in out if ln.startswith("train\t")] == sorted([str(own), str(other)], key=int)
    assert any(ln.startswith(f"skip\t{foreign}\t{other_b}\tforeign-branch") for ln in out)   # reported, never a member
    # the newest READY is the worker's word: a foreign branch in it is not papered over by an older READY naming an owned one
    fx.comment(own, f"[swarm] READY: `{other_b}` @ {T.short_tip(fx.cfg(), other_b)}")
    assert fx.queue()[own]["state"] == "foreign-branch"


def test_queue_takes_a_declared_stack_and_the_fyi_shape_is_no_ready(tmp_path):
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    upper, upper_b = owned_ready(fx, "upper", "kickoff-deck")
    sha = T.short_tip(fx.cfg(), upper_b)
    lower = fx.issue("lower")
    fx.comment(lower, FYI.format(m=upper, sha=sha).replace(f"issue-{upper}-kickoff-deck", upper_b.split("/", 1)[1]))
    q = fx.queue()
    assert q[lower]["state"] == "no-ready" and q[lower]["branch"] == "-" and "says READY on its first line" in q[lower]["note"]
    assert q[upper]["state"] == "queue"
    fx.comment(lower, f"[swarm] READY (stack): `{upper_b}` @ {sha}\nstack: `{upper_b}` carries #{lower} (slice 1a) and #{upper}.")
    q = fx.queue()
    assert q[lower]["state"] == "queue" and q[lower]["branch"] == upper_b and q[lower]["named"] == sha
    out, _ = fx.plan()
    assert sum(1 for ln in out if ln.startswith("train\t")) == 2   # the stack's tip is a member once; the lower slice rides on it


def test_a_genuine_ready_is_not_shadowed_by_a_later_fyi(tmp_path):
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    n, b = owned_ready(fx, "n")
    other, other_b = owned_ready(fx, "other")
    fx.comment(n, FYI.format(m=other, sha=T.short_tip(fx.cfg(), other_b)).replace(f"issue-{other}-kickoff-deck", other_b.split("/", 1)[1]))
    assert fx.queue()[n]["state"] == "queue" and fx.queue()[n]["branch"] == b


def landed_and_closed(fx, title="lower"):
    """An owned branch landed on master and its issue closed: (issue, branch, landed sha)."""
    n, b = owned_ready(fx, title)
    fx.land(b)
    sh(sys.executable, str(ISSUES_FILE), "close", str(n), cwd=fx.work)
    return n, b, T.git(fx.work, "rev-parse", "origin/master").stdout.strip()


@pytest.mark.parametrize("shape", ["fyi", "manager-note", "quoted-ready"])
def test_a_landed_issue_stays_closed_for_an_fyi_a_managers_note_or_a_quoted_ready(tmp_path, shape):
    """The acceptance fixture: the FYI quoting another issue's READY and branch leaves the landed issue closed."""
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    n, b, landed = landed_and_closed(fx)
    m, m_b = owned_ready(fx, "upper", "kickoff-deck")   # the other issue's branch, not carried by the landing
    sha = T.short_tip(fx.cfg(), m_b)
    body = {"fyi": FYI, "manager-note": MANAGER_NOTE, "quoted-ready": QUOTED}[shape].format(m=m, sha=sha)
    fx.comment(n, body.replace(f"issue-{m}-kickoff-deck", m_b.split("/", 1)[1]))
    cfg = fx.cfg()
    assert T.newer_ready(cfg, n, b, landed) is None
    assert T.reopen_if_newer_ready(cfg, n, b, landed) is False
    assert json.loads(T.tracker(cfg, "issue_get", str(n)).stdout)["state"] == "CLOSED"


def test_a_landed_issue_stays_closed_for_a_ready_on_a_foreign_branch_and_reopens_for_a_declared_stack(tmp_path):
    fx = Fixture(tmp_path, {"branchOwnership": "issue"})
    n, b, landed = landed_and_closed(fx)
    m, m_b = owned_ready(fx, "upper", "kickoff-deck")
    sha = T.short_tip(fx.cfg(), m_b)
    cfg = fx.cfg()
    fx.comment(n, f"[swarm] READY: `{m_b}` @ {sha}")   # a READY, but the branch is another issue's and no stack line says otherwise
    assert T.newer_ready(cfg, n, b, landed) is None and T.reopen_if_newer_ready(cfg, n, b, landed) is False
    assert fx.queue().get(n) is None   # closed: not listed
    fx.comment(n, STACK_READY.format(m=m, sha=sha, n=n).replace(f"issue-{m}-kickoff-deck", m_b.split("/", 1)[1]))
    assert T.reopen_if_newer_ready(cfg, n, b, landed) is True
    issue = json.loads(T.tracker(cfg, "issue_get", str(n)).stdout)
    assert issue["state"] == "OPEN" and m_b in issue["body"]
    # the reopened issue rejoins the queue through `list` on the file backend too (#325)
    assert fx.queue()[n]["state"] == "queue" and fx.queue()[n]["branch"] == m_b


# ── live gates: in-lane, and the launcher's refusal ────────────────────────────────────
def _exited_pid():
    """A pid that has exited: a shell that printed its own pid and ended (asserted dead, so a reuse is named)."""
    pid = int(subprocess.run(["bash", "-c", "echo $$"], capture_output=True, text=True).stdout.strip())
    assert not T.pid_alive(pid), f"pid {pid} was reused before the test read it"
    return pid


def test_queue_skips_an_issue_whose_gate_is_live_and_plans_one_whose_gate_is_dead(fx, tmp_path, monkeypatch):
    gates = tmp_path / "live-gates"
    gates.mkdir()
    monkeypatch.setenv("AUTOCODER_TRAIN_GATE_DIRS", str(gates))
    fx.branch("feature/lane", {"lane.txt": "1\n"})
    fx.branch("feature/done", {"done.txt": "1\n"})
    fx.branch("feature/other", {"other.txt": "1\n"})
    lane = fx.ready("lane", "feature/lane", labels=("ready-for-review", "hotfix"))   # the lane label ranks it first: the double-gate shape
    done = fx.ready("done", "feature/done")
    other = fx.ready("other", "feature/other")
    (gates / f"autocoder-merge-{lane}.pid").write_text(f"{os.getpid()}\n")                     # a manager's lane: live
    (gates / f"autocoder-merge-myrepo-0a1b2c3d-{done}.pid").write_text(f"{_exited_pid()}\n")   # a worker's job that ended: not a gate
    (gates / f"autocoder-merge-{other}.pid").write_text("not a pid\n")                         # unreadable: not a gate
    q = fx.queue()
    assert q[lane]["state"] == "in-lane"
    assert f"a live gate for #{lane} (pid {os.getpid()}," in q[lane]["note"] and "second gate" in q[lane]["note"]
    assert q[done]["state"] == "queue" and q[other]["state"] == "queue"
    rows, fault = fx.plan()
    assert fault is None
    assert rows[0] == f"skip\t{lane}\tfeature/lane\tin-lane: {q[lane]['note']}"
    assert kinds(rows)[1:] == [("train", done), ("train", other)]
    line = T.status_line(T.plan_queue(fx.cfg()), when="W")
    assert line.endswith(f"| 2 queue | 1 in-lane (#{lane})")
    out = sh(sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "queue", "--status-line", cwd=fx.work).stdout
    assert f"1 in-lane (#{lane})" in out.splitlines()[0]
    assert any(ln.split("\t")[1:3] == ["in-lane", str(lane)] for ln in out.splitlines()[1:])


def test_queue_skips_a_branch_a_live_gate_of_another_issue_names_in_its_log(fx, tmp_path, monkeypatch):
    gates = tmp_path / "live-gates"
    gates.mkdir()
    monkeypatch.setenv("AUTOCODER_TRAIN_GATE_DIRS", f"{tmp_path / 'missing'}:{gates}")   # a missing dir is none
    fx.branch("feature/x", {"x.txt": "1\n"})
    fx.branch("feature/xy", {"xy.txt": "1\n"})
    x = fx.ready("x", "feature/x")
    xy = fx.ready("xy", "feature/xy")
    (gates / "autocoder-merge-900.pid").write_text(f"{os.getpid()}\n")
    (gates / "autocoder-merge-900.log").write_text("ℹ️  Rebased feature/x (abc12345) onto origin/master (def67890): 1 commit(s)\n")
    q = fx.queue()
    assert q[x]["state"] == "in-lane" and "the live gate of #900" in q[x]["note"] and "names `feature/x`" in q[x]["note"]
    assert q[xy]["state"] == "queue"   # `feature/x` is a prefix of its name, not the branch
    (gates / "autocoder-merge-900.log").write_text("checkout refs/heads/feature/x; rebased origin/feature/x\n")   # a ref form of the branch
    assert fx.queue()[x]["state"] == "in-lane"
    (gates / "autocoder-merge-900.log").unlink()   # a live gate with no log holds only its own issue
    assert fx.queue()[x]["state"] == "queue"


def test_live_gates_reads_the_issue_as_the_last_number_of_this_repos_pidfiles_and_the_cli_lists_them(fx, tmp_path):
    gates = tmp_path / "live-gates"
    gates.mkdir()
    me = os.getpid()
    cfg = T.load_config(fx.work, env={"AUTOCODER_TRAIN_GATE_DIRS": str(gates)})
    rid = T.repo_id(cfg)
    assert rid and rid.endswith(tuple("0123456789abcdef"))   # `<basename>-<8 hex>`: the id's tail looks like digits
    (gates / "autocoder-merge-45.pid").write_text(f"{me}\n")                  # a project launcher's bare pidfile
    (gates / f"autocoder-merge-{rid}-4501.pid").write_text(f"{me}\n")         # merge-launch.sh's, this repository's id
    (gates / "autocoder-merge-other-1a2b3c4d-46.pid").write_text(f"{me}\n")   # another repository's gate: not ours
    (gates / "autocoder-merge-7.pid").write_text(f"{_exited_pid()}\n")
    (gates / "autocoder-merge-8.launch.log").write_text("not a pidfile\n")
    (gates / "autocoder-merge-9.pid").write_text("")
    (gates / "autocoder-merge-10.pid").write_text(f"{me}\n")                  # a finished job: its .exit is written
    (gates / "autocoder-merge-10.exit").write_text("0\n")
    assert cfg.gate_dirs == [gates]
    got = [(g["issue"], g["pid"], g["log"].name) for g in T.live_gates(cfg)]
    assert got == [(45, me, "autocoder-merge-45.log"), (4501, me, f"autocoder-merge-{rid}-4501.log")]
    assert [g["issue"] for g in T.live_gates(cfg, repo="")] == [45, 46, 4501]   # no repo id to hold to: every prefix counts
    real_uid = os.getuid
    T.os.getuid = lambda: real_uid() + 1   # another user's files in the shared temp directory are nobody's gate
    try:
        assert T.live_gates(cfg) == []
    finally:
        T.os.getuid = real_uid
    assert T.gate_carrying(T.live_gates(cfg), 450, "feature/z") == ""
    out = sh(sys.executable, str(CLI), "--repo", str(fx.work), "gates", cwd=fx.work, env={"AUTOCODER_TRAIN_GATE_DIRS": str(gates)}).stdout
    assert [ln.split("\t")[:2] for ln in out.splitlines()] == [["45", str(me)], ["4501", str(me)]]


def test_a_queued_gate_names_its_branch_in_the_launchers_wrapper_before_its_log_does(fx, tmp_path, monkeypatch):
    gates = tmp_path / "live-gates"
    gates.mkdir()
    monkeypatch.setenv("AUTOCODER_TRAIN_GATE_DIRS", str(gates))
    fx.branch("feature/q", {"q.txt": "1\n"})
    q = fx.ready("q", "feature/q")
    (gates / "autocoder-merge-77.pid").write_text(f"{os.getpid()}\n")
    (gates / "autocoder-merge-77.log").write_text("⏳ Queued: issue #1 is landing; waiting for it to push\n")   # no branch yet
    (gates / "autocoder-merge-77.run.sh").write_text("exec merge-to-integration.sh --feature feature/q --issue 77\n")
    (gates / "autocoder-merge-77.scripts.abc").mkdir()   # a sibling directory is skipped, not read
    assert fx.queue()[q]["state"] == "in-lane"


def test_gate_dirs_come_from_the_config_or_default_to_the_launchers_tmp_root_and_the_temp_dir(tmp_path):
    fx = Fixture(tmp_path, {"gateDirs": ["/var/tmp/gates", "~/gates"]})
    assert T.load_config(fx.work, env={"AUTOCODER_TRAIN_GATE_DIRS": ""}).gate_dirs == [Path("/var/tmp/gates"), Path("~/gates").expanduser()]
    assert fx.cfg().gate_dirs == [tmp_path / "gates"]   # the environment wins over the config
    (fx.work / ".autocoder.json").write_text(json.dumps({"issueSource": "file", "issueDir": str(fx.issues), "train": {}}))
    (tmp_path / "private").mkdir()
    cfg = T.load_config(fx.work, env={"AUTOCODER_TMP": str(tmp_path / "private"), "TMPDIR": str(tmp_path / "shared")})
    assert cfg.gate_dirs == [tmp_path / "private", tmp_path / "shared", Path("/tmp")]   # a session TMPDIR never hides the host's /tmp
    home = tmp_path / "home"
    (home / ".local/state/autocoder/merge").mkdir(parents=True)
    uid_dir = [Path(f"/tmp/autocoder-{os.getuid()}")] if Path(f"/tmp/autocoder-{os.getuid()}").is_dir() else []   # the fallback root, when a launcher once used it
    cfg = T.load_config(fx.work, env={"AUTOCODER_TMP": "", "XDG_STATE_HOME": "", "HOME": str(home), "TMPDIR": ""})
    assert cfg.gate_dirs == [home / ".local/state/autocoder/merge", *uid_dir, Path("/tmp")]
    cfg = T.load_config(fx.work, env={"AUTOCODER_TMP": "", "XDG_STATE_HOME": "", "HOME": str(tmp_path / "nohome"), "TMPDIR": ""})
    assert cfg.gate_dirs == [*uid_dir, Path("/tmp")] and not (tmp_path / "nohome").exists()   # a listing creates nothing


def test_train_carries_reads_the_live_trains_members_and_the_cli_says_so(fx):
    import fcntl
    cfg = fx.cfg()
    assert T.train_carries(cfg, "feature/a") is None
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (cfg.state_dir / "current.tsv").write_text("12\tfeature/a\tabc1234\n13\tfeature/b\tdef5678\n")
    assert T.train_carries(cfg, "feature/a") is None   # no runner holds the lease: a killed run's leftovers carry nothing
    lease = os.open(cfg.state_dir / "lease.lock", os.O_RDWR | os.O_CREAT, 0o644)
    assert T.train_carries(cfg, "feature/a") is None   # a lease file nobody holds is the same
    fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)   # the test is the runner now
    assert T.train_live(cfg)
    assert T.train_carries(cfg, "feature/a") == {"issue": "12", "branch": "feature/a", "tip": "abc1234"}
    for name in ("refs/heads/feature/b", "origin/feature/b", "refs/remotes/origin/feature/b"):
        assert T.train_carries(cfg, name)["issue"] == "13", name
    assert T.train_carries(cfg, "feature/ab") is None
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "carried", "--branch", "feature/a", cwd=fx.work)
    assert r.stdout.strip() == "in-train\t12\tfeature/a\tabc1234"
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "carried", "--branch", "feature/c", cwd=fx.work, check=False)
    assert (r.returncode, r.stdout.strip()) == (1, "not-carried")
    os.close(lease)   # the runner died: the OS released the lease
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "carried", "--branch", "feature/a", cwd=fx.work, check=False)
    assert (r.returncode, r.stdout.strip()) == (1, "not-carried")


# ── a mid-cycle solo READY joins the next train (#460, #387 option 3) ───────────────────
def hold_lease(cfg, name="lease.lock"):
    """Be the train runner (lease.lock) or the daemon (daemon.lock): an flock the OS drops when the fd closes."""
    import fcntl
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    fd = os.open(cfg.state_dir / name, os.O_RDWR | os.O_CREAT, 0o644)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    return fd


def test_a_mid_cycle_solo_ready_joins_the_next_train_and_a_lane_item_still_lands(tmp_path):
    """While a train is live, a solo merge job for a non-lane READY lands nothing (`join`): landing it would publish
    between the train's gate and its push. A lane-labelled READY, a red's fix and a documents-only diff keep landing
    at once, as does an item the train cannot see; with no live train everything lands as before."""
    fx = Fixture(tmp_path, RED)
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.branch("hotfix/urgent", {"src/c.txt": "urgent\n"})
    fx.branch("docs/note", {"docs/note.md": "a note\n"})
    fx.branch("fix/red", {"src/a.txt": "fixed\n"})
    fx.branch("feature/unready", {"src/e.txt": "e\n"})
    fx.branch("feature/other", {"src/f.txt": "f\n"})
    code = fx.ready("an ordinary change", "feature/code")
    hot = fx.ready("a hotfix", "hotfix/urgent", labels=("ready-for-review", "hotfix"))
    docs = fx.ready("a documents-only change", "docs/note")
    unready = fx.issue("no READY label", labels=("P2",))
    fx.comment(unready, "READY on `feature/unready`")
    other = fx.ready("READY names another branch", "feature/other")
    cfg = fx.cfg()
    assert T.next_train(cfg, code, "feature/code") == ("land", "no merge train is live")
    fd = hold_lease(cfg)
    assert T.next_train(cfg, code, "feature/code") == ("land", "no train daemon runs to launch the next train")
    dfd = hold_lease(cfg, "daemon.lock")
    try:
        (cfg.state_dir / "current.tsv").write_text("901\tfeature/x\tabc1234\n902\tfeature/y\tdef5678\n")
        verdict, why = T.next_train(cfg, code, "feature/code")
        assert verdict == "join" and "#901, #902" in why and "joins the next train" in why
        assert T.next_train(cfg, code, "refs/heads/feature/code")[0] == "join"
        assert T.next_train(cfg, hot, "hotfix/urgent") == ("land", "lane-labelled (`hotfix`): a lane item lands at once")
        assert T.next_train(cfg, docs, "docs/note") == ("land", "a documents-only diff lands at once")
        assert T.next_train(cfg, unready, "feature/unready")[1].startswith("no `ready-for-review` label")
        assert T.next_train(cfg, other, "feature/code")[1].startswith("no READY names this branch")
        red = fx.ready("Red master: tests/x.test.ts fails at abcdef12", "fix/red", labels=("ready-for-review", "P0", "bug"))
        assert T.next_train(cfg, red, "fix/red") == ("land", "the fix of an open red integration branch lands at once")
        (cfg.state_dir / "current.tsv").unlink()
        assert "a merge train is planning" in T.next_train(cfg, code, "feature/code")[1]
        r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "next-train", "--issue", str(code), "--branch", "feature/code", cwd=fx.work, check=False)
        assert r.returncode == 0 and r.stdout.startswith("join\t")
        r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "next-train", "--issue", str(hot), "--branch", "hotfix/urgent", cwd=fx.work, check=False)
        assert r.returncode == 1 and r.stdout.startswith("land\tlane-labelled")
        r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "next-train", "--issue", "4242", "--branch", "feature/code", cwd=fx.work, check=False)
        assert r.returncode == 3 and "issue_get 4242" in r.stderr
        # an item the next plan would hold is not held back from its own landing either
        dep = fx.issue("waits on an open issue", body=f"Depends on: #{unready}")
        fx.comment(dep, "READY on `feature/code`")
        assert T.next_train(cfg, dep, "feature/code")[1].startswith(f"depends on #{unready} (open)")
    finally:
        os.close(fd)
        os.close(dfd)
    assert T.next_train(cfg, code, "feature/code")[0] == "land"   # the runner died: nothing is live


def test_the_queue_says_a_launchable_ready_waits_for_the_next_train_while_one_is_live(fx):
    """`merge-train.py queue` (mark_next_train) notes a launchable row and the status line counts it; a cycle's own
    plan (no mark) and a queue with no live train do not."""
    fx.branch("feature/a", {"a.txt": "1\n"})
    fx.branch("hotfix/h", {"h.txt": "1\n"})
    fx.branch("docs/d", {"docs/d.md": "1\n"})
    a = fx.ready("a", "feature/a")
    h = fx.ready("h", "hotfix/h", labels=("ready-for-review", "hotfix"))
    d = fx.ready("d", "docs/d")
    cfg = fx.cfg()
    assert not fx.queue(mark_next_train=True)[a]["nextTrain"]
    fd = hold_lease(cfg)
    try:
        q = fx.queue(mark_next_train=True)
        assert q[a]["state"] == "queue" and q[a]["nextTrain"] and q[a]["note"].startswith("waits for the next train")
        assert q[h]["state"] == "queue" and not q[h]["nextTrain"]   # a lane item lands at once, so it never waits
        assert q[d]["state"] == "queue" and not q[d]["nextTrain"]   # so does a documents-only diff
        assert f"1 waiting for the next train (#{a}: a train is live)" in T.status_line(list(q.values()), when="W")
        own = fx.queue()   # the cycle plans under its own lease and never marks
        assert not own[a]["nextTrain"] and "next train" not in own[a]["note"]
        r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "--no-fetch", "queue", "--status-line", cwd=fx.work)
        assert "1 waiting for the next train" in r.stdout
    finally:
        os.close(fd)


# ── the red-integration guard (`redMaster`, #7179) ──────────────────────────────────────
RED = {"redMaster": {"label": "P0", "titlePrefix": "Red master:"}}


def test_red_master_guard_holds_every_ready_but_the_reds_fix_a_lane_branch_and_a_documents_only_diff(tmp_path):
    """While an open P0 issue titled `Red master:` exists, the queue admits only the red's own fix (the branch its READY
    names), a lane-labelled item and a documents-only diff; every other READY is `held` with the red named, the status
    line names the red, and the hold lifts the moment the red closes."""
    fx = Fixture(tmp_path, RED)
    fx.branch("fix/red", {"src/a.txt": "fixed\n"})
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.branch("hotfix/urgent", {"src/c.txt": "urgent\n"})
    fx.branch("docs/note", {"docs/note.md": "a note\n"})
    fx.branch("mixed/note", {"docs/other.md": "a note\n", "src/d.txt": "code\n"})
    red = fx.ready("Red master: tests/x.test.ts fails at abcdef12", "fix/red", labels=("ready-for-review", "P0", "bug"))
    code = fx.ready("an ordinary change", "feature/code")
    hot = fx.ready("a hotfix", "hotfix/urgent", labels=("ready-for-review", "hotfix"))
    docs = fx.ready("a documents-only change", "docs/note")
    mixed = fx.ready("docs beside code", "mixed/note")
    q = fx.queue()
    assert q[red]["state"] == "queue" and q[hot]["state"] == "queue" and q[docs]["state"] == "queue"
    assert q[code]["state"] == "held" and q[mixed]["state"] == "held"
    assert f"red master #{red} is open" in q[code]["note"] and "documents-only diff lands until it closes" in q[code]["note"]
    assert q[code]["red"] == [red]
    line = T.status_line(list(q.values()), when="W")
    assert "2 held" in line and f"(#{code},#{mixed})" in line and f"red master #{red}" in line
    rows, fault = fx.plan()
    assert fault is None
    assert sorted(r.split("\t")[1] for r in rows if r.startswith("train\t")) == sorted(str(n) for n in (red, hot, docs))
    assert any(r.startswith(f"skip\t{code}\t") and "held:" in r for r in rows)
    # the red closes: nothing is held any more
    sh(sys.executable, str(ISSUES_FILE), "close", str(red), "--comment", "fixed", cwd=fx.work)
    q = fx.queue()
    assert q[code]["state"] == "queue" and q[mixed]["state"] == "queue" and q[code]["red"] == []
    assert "red master" not in T.status_line(list(q.values()), when="W")


def test_red_master_guard_still_holds_while_the_red_is_claimed_or_lane_labelled(tmp_path):
    """A backend's open list is its claimable list: a red a worker has claimed (`working`), or that a lane label keeps
    out of the queue, vanished from it and the guard lifted mid-fix (2026-11-23: a train of eight planned onto an open
    red). The guard lists every state and keeps the open ones itself."""
    fx = Fixture(tmp_path, RED)
    fx.branch("fix/red", {"src/a.txt": "fixed\n"})
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    red = fx.ready("Red master: tests/x.test.ts fails at abcdef12", "fix/red", labels=("ready-for-review", "P0", "bug", "hotfix"))
    sh(sys.executable, str(ISSUES_FILE), "claim", str(red), cwd=fx.work)   # a worker took the red: working/, out of the open list
    code = fx.ready("an ordinary change", "feature/code")
    q = fx.queue()
    assert q[code]["state"] == "held" and q[code]["red"] == [red]
    assert f"red master #{red} is open" in q[code]["note"]
    sh(sys.executable, str(ISSUES_FILE), "close", str(red), "--comment", "fixed", cwd=fx.work)
    assert fx.queue()[code]["state"] == "queue"


def test_red_master_guard_is_off_without_the_key_and_refuses_a_malformed_one(tmp_path):
    fx = Fixture(tmp_path)
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.issue("Red master: something fails", labels=("P0",))
    code = fx.ready("an ordinary change", "feature/code")
    assert fx.queue()[code]["state"] == "queue"
    (fx.work / ".autocoder.json").write_text(json.dumps({"issueSource": "file", "issueDir": str(fx.issues), "train": {"redMaster": {"label": "P0"}}}))
    with pytest.raises(SystemExit, match="train.redMaster"):
        T.load_config(fx.work)


def test_red_master_guard_ignores_a_label_match_whose_title_is_not_the_prefix_and_a_closed_red(tmp_path):
    fx = Fixture(tmp_path, RED)
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.issue("P0 but not a red master", labels=("P0",))
    closed = fx.issue("Red master: an old one", labels=("P0",))
    sh(sys.executable, str(ISSUES_FILE), "close", str(closed), "--comment", "fixed", cwd=fx.work)
    code = fx.ready("an ordinary change", "feature/code")
    assert fx.queue()[code]["state"] == "queue"


def _hold_fx(root: Path, release=None):
    """A red-master fixture whose gate logs live in <root>/gatelogs. `release` None omits redHold."""
    logs = root / "gatelogs"
    logs.mkdir(parents=True)
    train = dict(RED)
    train["gateLogDir"] = str(logs)
    if release is not None:
        train["redHold"] = {"releaseOn": release}
    return Fixture(root, train), logs


def _green_log(logs: Path, sha, *, passed=True):
    line = f"✅ Issue #1 merged into 'master' and verified: tests passed on the published tree {sha[:8]}.\n"
    if not passed:
        line = ("merge-to-integration: RED-BASE -- origin/master (c44669ae) fails alone too with the same 1 named failure(s) "
                "in t.test: red master, not this change's.\n" + line + "which the gate did not pass.\n")
    (logs / "gate.log").write_text(line)


def _land_fix(fx, red, message):
    """Commit <message> on hotfix/urgent and merge it to master. Returns the fix commit's full sha."""
    fx.branch("hotfix/urgent", {"src/fix.txt": "fixed\n"})
    fx.commit_on("hotfix/urgent", {"src/fix.txt": "fixed-2\n"}, message=message)
    sha = sh("git", "rev-parse", "origin/hotfix/urgent", cwd=fx.work).stdout.strip()
    fx.land("hotfix/urgent")
    return sha


def test_red_hold_defaults_to_closed_and_closed_still_holds_after_a_green_landing(tmp_path):
    """No redHold key, and releaseOn closed, keep today's hold until the red issue closes (#428)."""
    for name, release in (("default", None), ("closed", "closed")):
        fx, logs = _hold_fx(tmp_path / name, release)
        fx.branch("feature/code", {"src/b.txt": "code\n"})
        red = fx.issue("Red master: tests/x.test.ts fails at abcdef12", labels=("P0", "bug"))
        code = fx.ready("an ordinary change", "feature/code")
        sha = _land_fix(fx, red, f"hotfix/urgent: fix #{red}")
        _green_log(logs, sha)
        q = fx.queue()
        assert q[code]["state"] == "held" and q[code]["red"] == [red] and q[code]["lifted"] == []
        assert "until it closes" in q[code]["note"]
        assert "hold lifted" not in T.status_line(list(q.values()), when="W")
        sh(sys.executable, str(ISSUES_FILE), "close", str(red), "--comment", "fixed", cwd=fx.work)
        assert fx.queue()[code]["state"] == "queue"


def test_red_hold_landed_lifts_when_the_fix_is_on_the_tip_and_its_gate_was_green(tmp_path):
    """releaseOn landed: a hotfix commit that cites the red, on the tip, published by a green gate, lifts the hold.
    The status line names that sha. A commit that merely cites the red does not."""
    fx, logs = _hold_fx(tmp_path, "landed")
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.branch("feature/cite", {"src/cite.txt": "cite\n"})
    red = fx.issue("Red master: tests/x.test.ts fails at abcdef12", labels=("P0", "bug"))
    code = fx.ready("an ordinary change", "feature/code")
    fx.ready("a commit that only cites the red", "feature/cite")
    fx.commit_on("feature/cite", {"src/cite.txt": "cited\n"}, message=f"cite #{red}")
    cite_sha = sh("git", "rev-parse", "origin/feature/cite", cwd=fx.work).stdout.strip()
    fx.land("feature/cite")
    _green_log(logs, cite_sha)
    fx.branch("feature/queued", {"src/q.txt": "q\n"})
    queued = fx.ready("a hotfix that has not landed", "feature/queued", labels=("ready-for-review", "hotfix"))
    fx.comment(queued, f"READY on `feature/queued`\nfixes #{red}")
    q = fx.queue()
    assert q[code]["state"] == "held" and q[queued]["state"] == "queue" and q[code]["lifted"] == []
    assert "until its fix is on the integration tip with a green gate" in q[code]["note"]
    assert q[code]["lifted"] == []
    sha = _land_fix(fx, red, f"hotfix/urgent: fix #{red}")
    _green_log(logs, sha)
    q = fx.queue()
    assert q[code]["state"] == "queue" and q[code]["red"] == [] and q[code]["lifted"] == [sha]
    line = T.status_line(list(q.values()), when="W")
    assert f"hold lifted: fix landed {sha} (CI verdict pending)" in line
    assert "red master" not in line
    rows, fault = fx.plan()
    assert fault is None and any(r.startswith(f"train\t{code}\t") for r in rows)


def test_red_hold_landed_still_holds_when_the_fix_is_not_on_the_tip_or_the_gate_was_not_green(tmp_path):
    fx, logs = _hold_fx(tmp_path / "off", "landed")
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    red = fx.issue("Red master: tests/x.test.ts fails at abcdef12", labels=("P0", "bug"))
    code = fx.ready("an ordinary change", "feature/code")
    fx.branch("hotfix/urgent", {"src/fix.txt": "fixed\n"})
    fx.commit_on("hotfix/urgent", {"src/fix.txt": "fixed-2\n"}, message=f"hotfix/urgent: fix #{red}")
    sha = sh("git", "rev-parse", "origin/hotfix/urgent", cwd=fx.work).stdout.strip()
    _green_log(logs, sha)   # green, but the commit is only on the hotfix branch
    q = fx.queue()
    assert q[code]["state"] == "held" and q[code]["lifted"] == []

    fx, logs = _hold_fx(tmp_path / "redgate", "landed")
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    red = fx.issue("Red master: tests/x.test.ts fails at abcdef12", labels=("P0", "bug"))
    code = fx.ready("an ordinary change", "feature/code")
    sha = _land_fix(fx, red, f"hotfix/urgent: fix #{red}")
    _green_log(logs, sha, passed=False)   # on the tip, and the log names it, but the gate did not pass
    q = fx.queue()
    assert q[code]["state"] == "held" and q[code]["red"] == [red] and q[code]["lifted"] == []
    assert "hold lifted" not in T.status_line(list(q.values()), when="W")


def test_red_hold_landed_lifts_when_the_lane_ready_names_the_red(tmp_path):
    """The commit message says nothing about the red; the lane issue's READY does, and that branch tip was published green."""
    fx, logs = _hold_fx(tmp_path, "landed")
    fx.branch("feature/code", {"src/b.txt": "code\n"})
    fx.branch("feature/lane", {"src/lane.txt": "lane\n"})
    red = fx.issue("Red master: tests/x.test.ts fails at abcdef12", labels=("P0", "bug"))
    code = fx.ready("an ordinary change", "feature/code")
    lane = fx.ready("the lane fix", "feature/lane", labels=("ready-for-review", "hotfix"))
    fx.comment(lane, f"READY on `feature/lane`\nfixes #{red}")
    sha = sh("git", "rev-parse", "origin/feature/lane", cwd=fx.work).stdout.strip()
    fx.land("feature/lane")
    _green_log(logs, sha)
    q = fx.queue()
    assert q[code]["state"] == "queue" and q[code]["lifted"] == [sha]
    assert f"hold lifted: fix landed {sha} (CI verdict pending)" in T.status_line(list(q.values()), when="W")


def test_red_hold_refuses_a_malformed_value_and_accepts_the_two_release_values(tmp_path):
    fx = Fixture(tmp_path, RED)
    base = json.loads((fx.work / ".autocoder.json").read_text())
    for bad in ("landed", {"releaseOn": "soon"}, {"release": "landed"}, []):
        base["train"]["redHold"] = bad
        (fx.work / ".autocoder.json").write_text(json.dumps(base))
        with pytest.raises(SystemExit, match="train.redHold"):
            T.load_config(fx.work)
    for release in ("closed", "landed"):
        base["train"]["redHold"] = {"releaseOn": release}
        (fx.work / ".autocoder.json").write_text(json.dumps(base))
        assert T.load_config(fx.work).red_hold == release
    base["train"]["redHold"] = {}
    (fx.work / ".autocoder.json").write_text(json.dumps(base))
    assert T.load_config(fx.work).red_hold == "closed"
    del base["train"]["redHold"]
    (fx.work / ".autocoder.json").write_text(json.dumps(base))
    assert T.load_config(fx.work).red_hold == "closed"


# ── every labelled item gets a row: unread, no-ready, unlisted; a dying read is retried ────────────────────
def fake_fns(tmp_path, message, fail_times=1):
    """An issue-fns stand-in whose issue_get fails <fail_times> times with <message> on stderr, then answers."""
    fns = tmp_path / "fns.sh"
    count = tmp_path / "count"
    fns.write_text(f"""issue_get() {{
  n=$(cat {count} 2>/dev/null || echo 0); echo $((n + 1)) > {count}
  if [ "$n" -lt {fail_times} ]; then printf '%s\\n' "$FNS_MESSAGE" >&2; exit 1; fi
  echo '{{"number": 1, "state": "OPEN", "labels": [], "comments": [{{"body": "READY on `feature/x`"}}]}}'
}}
""")
    os.environ["FNS_MESSAGE"] = message
    return fns, count


@pytest.mark.parametrize("message", [
    'Post "https://api.github.com/graphql": dial tcp 140.82.112.5:443: i/o timeout',
    'Post "https://api.github.com/graphql": net/http: TLS handshake timeout',
    'Post "https://api.github.com/graphql": read tcp 10.1.2.3:51234->140.82.112.5:443: read: connection reset by peer',
    'Post "https://api.github.com/graphql": EOF',
    'error connecting to api.github.com',
    'graphql: request timed out after 30s',
])
def test_tracker_retries_each_graphql_transport_form_instead_of_reading_it_as_empty(fx, tmp_path, monkeypatch, capsys, message):
    fns, count = fake_fns(tmp_path, message)
    monkeypatch.setattr(T, "ISSUE_FNS", fns)
    paused = []
    r = T.tracker(fx.cfg(), "issue_get", "1", sleep=paused.append)
    assert r.returncode == 0 and json.loads(r.stdout)["comments"][0]["body"].startswith("READY")
    assert paused == [T.TRACKER_RETRY_PAUSES[0]] and count.read_text().strip() == "2"
    assert "died in transport (attempt 1 of 4)" in capsys.readouterr().err


def test_tracker_does_not_retry_a_trackers_own_answer(fx, tmp_path, monkeypatch):
    fns, count = fake_fns(tmp_path, "GraphQL: Could not resolve to an Issue with the number of 1. (repository.issue)")
    monkeypatch.setattr(T, "ISSUE_FNS", fns)
    with pytest.raises(RuntimeError, match="exited 1"):
        T.tracker(fx.cfg(), "issue_get", "1", sleep=lambda s: None)
    assert count.read_text().strip() == "1"


@pytest.mark.parametrize("code", [124, 137])
def test_a_call_cut_off_by_timeout_with_no_output_is_retried_like_a_transport_error(fx, tmp_path, monkeypatch, capsys, code):
    fns = tmp_path / "fns.sh"
    count = tmp_path / "count"
    fns.write_text(f"""issue_get() {{
  n=$(cat {count} 2>/dev/null || echo 0); echo $((n + 1)) > {count}
  if [ "$n" -lt 1 ]; then exit {code}; fi
  echo '{{"number": 1, "state": "OPEN", "labels": [], "comments": [{{"body": "READY on `feature/x`"}}]}}'
}}
""")
    monkeypatch.setattr(T, "ISSUE_FNS", fns)
    paused = []
    r = T.tracker(fx.cfg(), "issue_get", "1", sleep=paused.append)
    assert r.returncode == 0 and paused == [T.TRACKER_RETRY_PAUSES[0]] and count.read_text().strip() == "2"
    assert f"exit {code}, no output" in capsys.readouterr().err


def test_a_cut_off_call_that_wrote_a_message_or_exited_otherwise_is_not_retried(fx, tmp_path, monkeypatch):
    fns = tmp_path / "fns.sh"
    count = tmp_path / "count"
    fns.write_text(f"""issue_get() {{
  n=$(cat {count} 2>/dev/null || echo 0); echo $((n + 1)) > {count}
  echo "label not found" >&2; exit 124
}}
""")
    monkeypatch.setattr(T, "ISSUE_FNS", fns)
    with pytest.raises(RuntimeError, match="exited 124"):
        T.tracker(fx.cfg(), "issue_get", "1", sleep=lambda s: None)
    assert count.read_text().strip() == "1"           # a message is the tracker's answer, not a stall


def test_a_listing_that_stalls_is_retried_and_one_that_keeps_failing_ends_the_plan(fx, tmp_path, monkeypatch, capsys):
    fns = tmp_path / "fns.sh"
    count = tmp_path / "count"
    fns.write_text(f"""issue_list() {{
  n=$(cat {count} 2>/dev/null || echo 0); echo $((n + 1)) > {count}
  if [ "$n" -lt "$LIST_STALLS" ]; then exit 124; fi
  echo '[]'
}}
""")
    monkeypatch.setattr(T, "ISSUE_FNS", fns)
    monkeypatch.setattr(T.time, "sleep", lambda s: None)
    monkeypatch.setenv("LIST_STALLS", "1")
    assert T._listing(fx.cfg(), "open") == {}                       # one stall: retried, then the answer
    assert count.read_text().strip() == "2" and "no output (the call was cut off)" in capsys.readouterr().err
    count.unlink()
    monkeypatch.setenv("LIST_STALLS", "99")                         # never answers: no listing, so no plan
    with pytest.raises(RuntimeError, match="issue_list.*exited 124 after 4 attempts"):
        T.plan_queue(fx.cfg())
    assert count.read_text().strip() == str(len(T.TRACKER_RETRY_PAUSES) + 1)


def test_a_listing_that_shrank_against_the_last_complete_one_is_planned_and_names_the_missing_items(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    monkeypatch.setattr(T.time, "sleep", lambda s: None)
    cfg = fx.cfg()
    T.plan_queue(cfg)                                              # a complete listing of two: remembered
    saved = cfg.state_dir / "listing-open.json"
    marks = json.loads(saved.read_text())
    marks[str(b)]["labels"] = sorted(marks[str(b)]["labels"] + ["working"])   # b left for a reason: not put back
    saved.write_text(json.dumps(marks))
    monkeypatch.setattr(T, "tracker", short_listing(T.tracker, b, times=None))
    lines = []
    rows = {r["issue"]: r for r in T.plan_queue(cfg, log=lines.append)}
    assert rows.keys() == {a}                                      # planned from what is there
    assert lines == [f"listing shrank 2 -> 1 (state open); the missing items: #{b}"]


def short_read(real, issue):
    def fake(cfg, *args, **kw):
        if args[0] == "issue_get" and str(args[1]) == str(issue):
            body = json.loads(real(cfg, *args, **kw).stdout)
            body["comments"], body["body"] = [], ""
            return subprocess.CompletedProcess(args, 0, json.dumps(body), "")
        return real(cfg, *args, **kw)
    return fake


def dead_read(real, issue, message, rc=1):
    def fake(cfg, *args, **kw):
        if args[0] == "issue_get" and str(args[1]) == str(issue):
            return subprocess.CompletedProcess(args, rc, "", message)
        return real(cfg, *args, **kw)
    return fake


def test_a_short_read_is_an_unread_row_with_the_count_and_exit_and_the_rest_is_planned(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    monkeypatch.setattr(T, "tracker", short_read(T.tracker, a))
    lines = []
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append)}
    assert rows[a]["state"] == "unread" and rows[a]["branch"] == "-"
    assert rows[a]["note"] == "the READY could not be read: issue_get exited 0 with 0 comment(s) read; not planned this cycle, read again next cycle"
    assert rows[b]["state"] == "queue"
    assert lines == [f"#{a}: unread: issue_get exit 0, 0 comment(s) read; not planned this cycle"]
    out, fault = T.plan_train(fx.cfg(), list(rows.values()))
    assert fault is None
    assert [ln.split("\t")[:2] for ln in out] == [["skip", str(a)], ["train", str(b)]]
    assert out[0].startswith(f"skip\t{a}\t-\tunread: the READY could not be read")
    assert f"1 unread (#{a})" in T.status_line(list(rows.values()), when="W")


def test_a_read_that_still_fails_after_the_retries_is_an_unread_row_and_the_plan_goes_on(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    msg = 'Post "https://api.github.com/graphql": dial tcp 140.82.112.5:443: i/o timeout'
    monkeypatch.setattr(T, "tracker", dead_read(T.tracker, a, msg))
    lines = []
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append)}
    assert rows[a]["state"] == "unread" and rows[b]["state"] == "queue"
    assert rows[a]["note"].startswith("the READY could not be read: issue_get exited 1 with 0 comment(s) read (Post \"https://api.github.com/graphql\": dial tcp")
    assert lines[0].startswith(f"#{a}: unread: issue_get exit 1, 0 comment(s) read: Post")


def test_a_complete_read_with_comments_and_no_ready_is_no_ready_not_unread(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"})
    plain = fx.issue("plain")
    fx.comment(plain, "looks fine to me, nothing to add")
    mention = fx.issue("mention")
    fx.comment(mention, "Status note, nothing to bank yet.\nFor the record, the sibling issue said READY yesterday.")
    lines = []
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append)}
    assert rows[plain]["state"] == "no-ready"
    assert rows[plain]["note"] == "labelled ready-for-review but no comment says READY (1 comment(s) read, issue_get exit 0): not an item until a READY is posted"
    assert rows[mention]["state"] == "no-ready" and rows[mention]["note"] == T.NO_READY_NOTE
    assert sorted(lines) == sorted([f"#{plain}: no-ready: issue_get exit 0, 1 comment(s) read, none says READY",
                                    f"#{mention}: no-ready: issue_get exit 0, 1 comment(s) read, none says READY"])
    out, fault = T.plan_train(fx.cfg(), list(rows.values()))
    assert fault is None and sorted(ln.split("\t")[1] for ln in out) == sorted([str(plain), str(mention)]) and all(ln.startswith("skip\t") for ln in out)


def test_an_expected_item_the_listing_does_not_return_gets_an_unlisted_row(fx):
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.ready("a", "feature/a")
    gone = fx.issue("gone", labels=())           # exists, carries no queue label: the plan's listing does not return it
    lines = []
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), expected=[a, gone, 4242], log=lines.append)}
    assert rows[a]["state"] == "queue"
    assert rows[gone]["state"] == "unlisted" and rows[4242]["state"] == "unlisted"
    assert rows[gone]["note"] == ("launchable at the tick that launched this cycle but absent from the plan's own listing (1 item(s) listed now, "
                                  "3 launchable then): a listing lost in transport or a label change; not planned this cycle, listed again next")
    assert rows[gone]["order"] > rows[a]["order"] and rows[gone]["branch"] == "-"
    assert lines == [f"#{gone}: unlisted: launchable at the tick, absent from the plan's listing (1 listed now, 3 launchable then)",
                     "#4242: unlisted: launchable at the tick, absent from the plan's listing (1 listed now, 3 launchable then)"]
    assert f"2 unlisted (#{gone},#4242)" in T.status_line(list(rows.values()), when="W")
    assert T.plan_queue(fx.cfg(), expected=[a]) == [r for r in T.plan_queue(fx.cfg()) if True]   # nothing missing: no extra row


# ── a short listing is not the whole queue (#452) ─────────────────────────────────────────────────────────
def short_listing(real, drop, times):
    """Wrap the tracker so the first <times> issue_list calls (all of them when None) leave out issue <drop>,
    exit 0: a page sequence that ended early under transport pressure."""
    calls = {"n": 0}

    def fake(cfg, *args, **kw):
        r = real(cfg, *args, **kw)
        if args[0] != "issue_list":
            return r
        calls["n"] += 1
        if times is not None and calls["n"] > times:
            return r
        kept = [it for it in json.loads(r.stdout or "[]") if int(it["number"]) != int(drop)]
        return subprocess.CompletedProcess(args, 0, json.dumps(kept), "")
    fake.calls = calls
    return fake


def test_a_listing_short_once_is_retried_and_the_full_listing_is_planned(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    fake = short_listing(T.tracker, b, times=1)
    monkeypatch.setattr(T, "tracker", fake)
    paused, lines, listing = [], [], {}
    monkeypatch.setattr(T.time, "sleep", paused.append)
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append, listing=listing)}
    assert rows[a]["state"] == "queue" and rows[b]["state"] == "queue"
    assert lines == ["listing short: 1 of 2 listed (state open, label ready-for-review; two listings differ)"]
    assert paused == [T.LISTING_RETRY_PAUSES[0]]
    assert listing == {"open": {"listed": 2, "listings": [1, 2, 2], "agreed": True, "short": 1, "missed": []}}


def test_a_listing_short_the_same_way_every_time_is_caught_by_the_last_complete_listing(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    monkeypatch.setattr(T.time, "sleep", lambda s: None)
    first, lines = {}, []
    T.plan_queue(fx.cfg(), listing=first, log=lines.append)    # a complete listing: remembered for the state
    assert first["open"]["agreed"] and first["open"]["listed"] == 2 and lines == []
    # Every listing now drops b, so two listings agree on the short answer; b's own read says it is still
    # open and labelled, so the shortfall is named and b is planned.
    monkeypatch.setattr(T, "tracker", short_listing(T.tracker, b, times=None))
    lines, listing = [], {}
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append, listing=listing)}
    assert rows[a]["state"] == "queue" and rows[b]["state"] == "queue"
    assert lines == [f"listing short: 1 of 2 listed (state open, label ready-for-review; unchanged since the last complete listing: #{b})"]
    assert listing["open"] == {"listed": 2, "listings": [1, 1], "agreed": True, "short": 1, "missed": [b]}


def test_an_item_whose_labels_changed_since_the_last_complete_listing_is_not_put_back(fx, monkeypatch):
    # b left the state for a reason (here: claimed, so it gained `working`): its absence is not a shortfall.
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    monkeypatch.setattr(T.time, "sleep", lambda s: None)
    cfg = fx.cfg()
    T.plan_queue(cfg)
    saved = cfg.state_dir / "listing-open.json"
    marks = json.loads(saved.read_text())
    marks[str(b)]["labels"] = sorted(marks[str(b)]["labels"] + ["working"])   # as it was listed then
    saved.write_text(json.dumps(marks))
    monkeypatch.setattr(T, "tracker", short_listing(T.tracker, b, times=None))
    lines, listing = [], {}
    rows = {r["issue"]: r for r in T.plan_queue(cfg, log=lines.append, listing=listing)}
    assert rows.keys() == {a} and lines == [f"listing shrank 2 -> 1 (state open); the missing items: #{b}"] and listing["open"]["missed"] == []
    assert list(json.loads(saved.read_text())) == [str(a)]


def test_a_listing_that_never_agrees_plans_from_the_union_never_the_short_one(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    a, b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    real, calls = T.tracker, {"n": 0}

    def alternate(cfg, *args, **kw):   # odd listings drop a, even ones drop b: no two consecutive agree
        r = real(cfg, *args, **kw)
        if args[0] != "issue_list":
            return r
        calls["n"] += 1
        drop = a if calls["n"] % 2 else b
        return subprocess.CompletedProcess(args, 0, json.dumps([it for it in json.loads(r.stdout) if int(it["number"]) != drop]), "")
    monkeypatch.setattr(T, "tracker", alternate)
    paused, lines, listing = [], [], {}
    monkeypatch.setattr(T.time, "sleep", paused.append)
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg(), log=lines.append, listing=listing)}
    assert rows[a]["state"] == "queue" and rows[b]["state"] == "queue"
    assert paused == list(T.LISTING_RETRY_PAUSES)
    assert len(lines) == len(T.LISTING_RETRY_PAUSES) + 1 and all(ln.endswith("two listings differ)") for ln in lines)
    assert listing["open"] == {"listed": 2, "listings": [1] * (len(T.LISTING_RETRY_PAUSES) + 2), "agreed": False,
                               "short": len(T.LISTING_RETRY_PAUSES) + 1, "missed": []}


def test_an_item_that_left_the_queue_since_the_last_complete_listing_is_not_put_back(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.ready("a", "feature/a")
    gone = fx.issue("gone", labels=())           # in the last complete listing, since lost its ready label
    cfg = fx.cfg()
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    then = {"labels": ["ready-for-review"], "state": "OPEN"}
    (cfg.state_dir / "listing-open.json").write_text(json.dumps({str(gone): then, "98765": then}))   # 98765: no such issue
    lines, listing = [], {}
    rows = {r["issue"]: r for r in T.plan_queue(cfg, log=lines.append, listing=listing)}
    assert rows.keys() == {a} and listing["open"]["missed"] == []
    assert lines == [f"listing shrank 2 -> 1 (state open); the missing items: #{gone}, #98765"]
    assert list(json.loads((cfg.state_dir / "listing-open.json").read_text())) == [str(a)]


def test_a_row_for_every_labelled_item_whatever_its_read(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.ready("a", "feature/a")
    silent = fx.issue("silent")                    # labelled, no comment at all: unread (a short read and no comments look alike)
    rows = {r["issue"]: r for r in T.plan_queue(fx.cfg())}
    assert set(rows) == {a, silent} and rows[silent]["state"] == "unread"


def test_adjacent_replacement_proof_checks_removed_line_counts(fx):
    cfg = fx.cfg()
    path = "notes.txt"
    fx.commit_on("master", {path: "unchanged\nold label\nseparator\nold label\n"})
    fx.branch("feature/update-label", {path: "unchanged\nnew label\nseparator\nold label\n"})
    tip = "origin/feature/update-label"

    fx.commit_on("master", {path: "unchanged\nold label\nnew label\nseparator\nold label\n"})
    assert T.landing_proof(cfg, tip) == ""
    assert T.landing_gap(cfg, tip) == f"{path}: retained removed line old label"

    fx.commit_on("master", {path: "unchanged\nnew label\nadjacent edit\nseparator\nold label\n"})
    assert T.landing_proof(cfg, tip).startswith("lines (")
    assert T.landing_gap(cfg, tip) == ""


# ── a READY with an open dependency has a row (#458) ──────────────────────────────────────────────────────
def test_a_ready_with_an_open_dependency_is_listed_held_and_never_planned(fx):
    """issue_list's open state is the claimable queue, which drops an issue whose dependency is open; the planner
    lists without that filter, so the READY gets a `dep-held` row naming the dependency instead of no row at all."""
    blocker = fx.issue("the dependency", labels=())
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on an open issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    rows = fx.queue()
    assert rows[a]["state"] == "dep-held"
    assert rows[a]["note"] == (f"depends on #{blocker} (open): not planned until it closes; "
                               f"a `first {a}` override admits it now")
    assert rows[a]["deps"] == [blocker]
    assert f"1 dep-held (#{a})" in T.status_line(list(rows.values()), when="W")
    out, fault = fx.plan()
    assert fault is None and not [ln for ln in out if ln.startswith("train\t")]


def test_a_dep_held_ready_is_planned_once_the_dependency_closes(fx):
    blocker = fx.issue("the dependency", labels=())
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on an open issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    assert fx.queue()[a]["state"] == "dep-held"
    sh(sys.executable, str(ISSUES_FILE), "close", str(blocker), cwd=fx.work)
    row = fx.queue()[a]
    assert row["state"] == "queue" and row["deps"] == []


def test_a_first_override_admits_a_dep_held_ready(fx):
    blocker = fx.issue("the dependency", labels=())
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on an open issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    fx.cfg().overrides.parent.mkdir(parents=True, exist_ok=True)
    fx.cfg().overrides.write_text(f"first {a}\n")
    assert fx.queue()[a]["state"] == "queue"


def test_a_dependency_check_that_fails_plans_nothing_never_everything(fx, monkeypatch):
    """The check is one call per plan; when it fails the queue is not planned at all (like a failed listing), so a
    transient error never lets an item land ahead of its open dependency."""
    blocker = fx.issue("the dependency", labels=())
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on an open issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    real = T.tracker

    def broken(cfg, *args, **kw):
        if args[0] == "_ideps_filter":
            return real(cfg, "false", **kw)
        return real(cfg, *args, **kw)
    monkeypatch.setattr(T, "tracker", broken)
    with pytest.raises(RuntimeError):
        T.plan_queue(fx.cfg())


def test_one_dependency_check_per_plan_however_many_readys(fx, monkeypatch):
    blocker = fx.issue("the dependency", labels=())
    for x in "abc":
        fx.branch(f"feature/{x}", {f"{x}.txt": "x\n"})
        n = fx.issue(f"item {x}", body=f"Depends on: #{blocker}\n" if x == "a" else "")
        fx.comment(n, f"READY on `feature/{x}`")
    real, calls = T.tracker, []

    def count(cfg, *args, **kw):
        calls.append(args[0])
        return real(cfg, *args, **kw)
    monkeypatch.setattr(T, "tracker", count)
    rows = fx.queue()
    assert calls.count("_ideps_filter") == 1
    assert sorted(r["state"] for r in rows.values()) == ["dep-held", "queue", "queue"]


# ── #544: a dependency the tracker could not read is not "open" ─────────────────────────────────────────
def _unreadable_filter(real, a, blocker, times):
    """A tracker whose dependency filter reports <blocker> unreadable <times> times (the batched read died in transport
    while the filter exited 0), then answers for real."""
    seen = []

    def fake(cfg, *args, **kw):
        if args[0] == "_ideps_filter" and len(seen) < times:
            seen.append(1)
            return subprocess.CompletedProcess(args, 0, "", f"⏳ #{blocker} could not be read (a tracker error): counted as unmet until it can be\n"
                                                         f"⏳ #{a} waits on #{blocker}\n")
        return real(cfg, *args, **kw)
    return fake, seen


def test_an_unreadable_dependency_is_read_again_before_it_holds_anything(fx, monkeypatch):
    blocker = fx.issue("the dependency", labels=())
    sh(sys.executable, str(ISSUES_FILE), "close", str(blocker), cwd=fx.work)
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on a closed issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    fake, seen = _unreadable_filter(T.tracker, a, blocker, times=2)
    monkeypatch.setattr(T, "tracker", fake)
    monkeypatch.setattr(T, "TRACKER_RETRY_PAUSES", (0, 0, 0))
    row = fx.queue()[a]
    assert len(seen) == 2 and row["state"] == "queue" and row["deps"] == []


def test_a_dependency_that_stays_unreadable_is_held_as_unreadable_not_open(fx, monkeypatch):
    blocker = fx.issue("the dependency", labels=())
    sh(sys.executable, str(ISSUES_FILE), "close", str(blocker), cwd=fx.work)
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("depends on a closed issue", body=f"Depends on: #{blocker}\n")
    fx.comment(a, "READY on `feature/a`")
    fake, seen = _unreadable_filter(T.tracker, a, blocker, times=99)
    monkeypatch.setattr(T, "tracker", fake)
    monkeypatch.setattr(T, "TRACKER_RETRY_PAUSES", (0, 0, 0))
    row = fx.queue()[a]
    assert len(seen) == 4   # the first read and one per pause
    assert row["state"] == "dep-held"
    assert row["note"] == (f"depends on #{blocker} (state unreadable: the tracker read failed): not planned until the tracker "
                           f"can be read again; a `first {a}` override admits it now")


# ── #601: an issue a kept blocked-by scan does not list waits on its own unreadable record ──────────────
def _kept_scan_filter(real, a, times):
    """A tracker whose dependency filter, <times> times, served a kept blocked-by scan that does not list <a>
    (filed since it was taken), then answers for real."""
    seen = []

    def fake(cfg, *args, **kw):
        if args[0] == "_ideps_filter" and len(seen) < times:
            seen.append(1)
            return subprocess.CompletedProcess(args, 0, "", f"⏳ #{a} waits on GitHub blocked-by (not in the kept scan)\n")
        return real(cfg, *args, **kw)
    return fake, seen


def test_an_issue_missing_from_a_kept_blocked_by_scan_is_held_not_planned(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("filed after the kept scan")
    fx.comment(a, "READY on `feature/a`")
    fake, seen = _kept_scan_filter(T.tracker, a, times=99)
    monkeypatch.setattr(T, "tracker", fake)
    monkeypatch.setattr(T, "TRACKER_RETRY_PAUSES", (0, 0, 0))
    row = fx.queue()[a]
    assert len(seen) == 4   # read again after each pause, as an unreadable dependency is
    assert row["state"] == "dep-held"
    assert row["note"] == (f"its GitHub blocked-by links could not be read (not in the kept scan): not planned until the "
                           f"tracker can be read again; a `first {a}` override admits it now")


def test_an_issue_missing_from_a_kept_scan_is_planned_once_a_fresh_scan_reads(fx, monkeypatch):
    fx.branch("feature/a", {"a.txt": "a\n"})
    a = fx.issue("filed after the kept scan")
    fx.comment(a, "READY on `feature/a`")
    fake, seen = _kept_scan_filter(T.tracker, a, times=1)
    monkeypatch.setattr(T, "tracker", fake)
    monkeypatch.setattr(T, "TRACKER_RETRY_PAUSES", (0, 0, 0))
    row = fx.queue()[a]
    assert len(seen) == 1 and row["state"] == "queue" and row["deps"] == []


def test_dep_held_note_names_open_and_unreadable_dependencies_apart():
    assert T.dep_held_note([4, 5], set(), 9) == "depends on #4, #5 (open): not planned until they close; a `first 9` override admits it now"
    assert T.dep_held_note([4, 5], {5}, 9) == ("depends on #4 (open); #5 (state unreadable: the tracker read failed): not planned until "
                                               "they close and the tracker can be read again; a `first 9` override admits it now")


# ── #531: a READY naming a bare branch (no `/`) ──────────────────────────────────────────
def test_branch_candidates_take_a_bare_name_only_in_the_branch_position():
    assert T.branch_candidates("READY `issue-1234-stacked` @ 4e990480b6 (prebank 5s)") == ["issue-1234-stacked"]
    assert T.branch_candidates("READY `issue-1234-stacked` at `4e990480b6`") == ["issue-1234-stacked"]
    # a stray backticked word, a file and a sha are no branch, wherever they sit
    assert T.branch_candidates("READY: label `working` kept; see `notes.md` @ 4e990480b6") == []
    assert T.branch_candidates("READY `4e990480b6` @ 1234567abc") == []
    # the sha must be on the same line as the name
    assert T.branch_candidates("READY `issue-12-x`\n@ 4e990480b6") == []
    assert T.branch_candidates("READY `master` @ 4e990480b6") == []
    # a run number after a word is no tip: the separator is required
    assert T.branch_candidates("READY `prebank` 12345678 green") == []
    assert T.branch_candidates("READY `origin/` @ 4e990480b6") == []
    # a slashed name is still taken anywhere
    assert T.branch_candidates("READY `issue-1-x` then `feature/y`") == ["feature/y"]


def test_no_branch_note_names_a_bare_name_the_pattern_refused():
    note = T.no_branch_note("READY `issue-1234-stacked` (prebank green)", [])
    assert "`issue-1234-stacked` did not match the branch pattern (no `/`)" in note
    assert T.no_branch_note("READY on `feature/gone`", ["feature/gone"]) == "feature/gone"
    assert T.no_branch_note("READY, nothing named", []) == "the READY names no backticked branch"
    assert T.no_branch_note("READY `master`", []) == "the READY names no backticked branch"


def test_a_ready_naming_a_bare_branch_and_its_tip_is_planned(fx):
    fx.branch("issue-7-stacked", {"s.txt": "1\n"})
    n = ready_at(fx, "bare", "issue-7-stacked")
    row = fx.queue()[n]
    assert (row["state"], row["branch"]) == ("queue", "issue-7-stacked")
    rc, out = pick_cli(fx, str(n))
    assert rc == 0 and out["branch"] == "issue-7-stacked"


def test_a_ready_naming_a_bare_branch_without_a_tip_says_why_it_is_skipped(fx):
    fx.branch("issue-8-stacked", {"t.txt": "1\n"})
    n = fx.issue("bare, no sha")
    fx.comment(n, "READY `issue-8-stacked`")
    row = fx.queue()[n]
    assert row["state"] == "no-branch" and "`issue-8-stacked` did not match the branch pattern (no `/`)" in row["note"]
    rc, out = pick_cli(fx, str(n))
    assert rc == 1 and out["reason"] == "no-branch" and "no `/`" in out["note"]


def test_default_scratch_lives_in_the_per_user_state_dir_not_tmp(fx):
    # #592: with no train.scratch, the scratch sits in the per-user state dir, never at a guessable /tmp path
    env = {k: v for k, v in os.environ.items() if k != "AUTOCODER_TRAIN_SCRATCH"}
    cfg = T.load_config(fx.work, env=env)
    assert cfg.scratch == cfg.state_dir / "scratch"
    assert str(cfg.scratch).startswith(str(fx.root / "state"))


def test_scratch_prepare_refuses_a_symlinked_scratch(fx):
    # #592: a planted symlink at the scratch path is refused before anything is reset, cleaned or removed in it
    target = fx.root / "elsewhere"
    target.mkdir()
    (target / "keep.txt").write_text("not the train's\n")
    (fx.root / "scratch").symlink_to(target)
    with pytest.raises(SystemExit, match="symlink"):
        T.scratch_prepare(fx.cfg())
    assert (target / "keep.txt").read_text() == "not the train's\n"


def test_scratch_prepare_refuses_a_scratch_under_another_users_parent(fx, monkeypatch):
    # #593: the leaf check alone passed /tmp/x/scratch when /tmp/x was another user's; every parent is checked
    fake = os.getuid() + 4242
    monkeypatch.setattr(T.os, "getuid", lambda: fake)
    with pytest.raises(SystemExit, match=r"its parent .* is not safe: it is owned by uid"):
        T._scratch_owned(fx.root / "nested" / "scratch")


def test_scratch_prepare_refuses_a_parent_anyone_can_write_without_a_sticky_bit(fx):
    # #593: a world-writable parent without the sticky bit lets anyone swap the scratch's directory
    shared = fx.root / "shared"
    shared.mkdir()
    shared.chmod(0o777)
    try:
        with pytest.raises(SystemExit, match="anyone can write to it and it has no sticky bit"):
            T._scratch_owned(shared / "scratch")
        shared.chmod(0o1777)  # sticky, as /tmp is: others cannot rename or remove what you own in it
        T._scratch_owned(shared / "scratch")
    finally:
        shared.chmod(0o755)


def test_scratch_prepare_checks_the_resolved_parent_of_a_symlink(fx):
    # #593: a parent symlink of your own is followed, and the directory it resolves to is checked too
    shared = fx.root / "shared"
    shared.mkdir()
    shared.chmod(0o777)
    (fx.root / "link").symlink_to(shared)
    try:
        with pytest.raises(SystemExit, match=r"its parent .*shared is not safe"):
            T._scratch_owned(fx.root / "link" / "scratch")
    finally:
        shared.chmod(0o755)


def test_scratch_prepare_refuses_your_own_symlink_in_a_directory_anyone_can_write(fx):
    # #593 review: the directory holding a symlink is checked too, or anyone could swap the symlink
    ww, real = fx.root / "ww", fx.root / "real"
    ww.mkdir()
    real.mkdir()
    (ww / "link").symlink_to(real)
    ww.chmod(0o777)
    try:
        with pytest.raises(SystemExit, match=r"its parent .*ww is not safe: anyone can write"):
            T._scratch_owned(ww / "link" / "scratch")
        # `..` after a symlink is taken as the kernel takes it: ww/link/.. is fx.root, not ww
        with pytest.raises(SystemExit, match="anyone can write"):
            T._scratch_owned(ww / "link" / ".." / "real" / "scratch")
    finally:
        ww.chmod(0o755)
    T._scratch_owned(ww / "link" / ".." / "real" / "scratch")


def test_scratch_prepare_reads_dotdot_after_a_symlink_as_the_kernel_does(fx):
    # #593 review: safe/link/.. is where link points, then up; read lexically it would be `safe` and pass
    safe, ww = fx.root / "safe", fx.root / "ww"
    safe.mkdir()
    (ww / "inner").mkdir(parents=True)
    (safe / "link").symlink_to(ww / "inner")
    ww.chmod(0o777)
    try:
        with pytest.raises(SystemExit, match=r"its parent .*ww is not safe"):
            T._scratch_owned(safe / "link" / ".." / "scratch")
        # a `..` after a missing part would climb into directories the walk never saw
        with pytest.raises(SystemExit, match="a later `..` would leave it"):
            T._scratch_owned(safe / "missing" / ".." / ".." / "ww" / "scratch")
    finally:
        ww.chmod(0o755)


def test_scratch_prepare_refuses_a_parent_that_is_a_file_with_a_message(fx):
    # #593 review: an unusable parent is refused with the train's message, not a traceback
    (fx.root / "afile").write_text("x\n")
    with pytest.raises(SystemExit, match=r"afile is not safe: it is not a directory"):
        T._scratch_owned(fx.root / "afile" / "scratch")


def test_scratch_prepare_refuses_your_own_scratch_that_anyone_can_write(fx):
    # #594: a scratch of your own with mode 0777 and no sticky bit lets others plant entries before the reset
    s = fx.root / "scratch"
    s.mkdir()
    s.chmod(0o777)
    try:
        with pytest.raises(SystemExit, match="refusing the scratch .*anyone can write to it"):
            T.scratch_prepare(fx.cfg())
    finally:
        s.chmod(0o755)
    T._scratch_owned(s)


def test_load_config_refuses_your_own_state_dir_that_anyone_can_write(fx):
    # #594: the same leaf check for an explicitly configured state dir
    state = fx.root / "mystate"
    state.mkdir()
    state.chmod(0o777)
    env = {**os.environ, "AUTOCODER_TRAIN_STATE": str(state)}
    try:
        with pytest.raises(SystemExit, match="refusing the state dir .*anyone can write to it"):
            T.load_config(fx.work, env=env)
    finally:
        state.chmod(0o755)
    assert T.load_config(fx.work, env=env).state_dir == state


def test_scratch_prepare_accepts_a_scratch_under_your_own_directories(fx):
    # #593: the ordinary case (every parent yours, or root's and sticky) is untouched; a missing tail is fine
    T._scratch_owned(fx.root / "not" / "yet" / "made" / "scratch")
    assert T.scratch_prepare(fx.cfg()).is_dir()


def test_load_config_refuses_an_explicit_state_dir_in_an_unsafe_parent(fx):
    # #593: train.stateDir / AUTOCODER_TRAIN_STATE in a shared directory get the same parent check
    shared = fx.root / "shared"
    shared.mkdir()
    shared.chmod(0o777)
    try:
        env = {**os.environ, "AUTOCODER_TRAIN_STATE": str(shared / "state")}
        with pytest.raises(SystemExit, match="refusing the state dir"):
            T.load_config(fx.work, env=env)
        (fx.root / "elsewhere").mkdir()
        (shared / "state").symlink_to(fx.root / "elsewhere")
        shared.chmod(0o1777)
        with pytest.raises(SystemExit, match="it is a symlink or not yours"):
            T.load_config(fx.work, env=env)
    finally:
        shared.chmod(0o755)


# ── human-held: a person holds the issue under the `assignment` policy (#616, part of #613) ────────────────────
def _assignment(fx, block):
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    if block is None:
        cfg.pop("assignment", None)
    else:
        cfg["assignment"] = block
    (fx.work / ".autocoder.json").write_text(json.dumps(cfg))


def _assign(fx, n, who):
    sh(sys.executable, str(ISSUES_FILE), "update", str(n), "--assignee", who, cwd=fx.work)


def _label(fx, n, label):
    sh(sys.executable, str(ISSUES_FILE), "update", str(n), "--add-label", label, cwd=fx.work)


@pytest.fixture
def held_fx(fx, monkeypatch):
    monkeypatch.delenv("AUTOCODER_CONFIG", raising=False)
    monkeypatch.setenv("AUTOCODER_BOT_LOGIN", "swarm-bot")   # never ask `gh api user`
    fx.branch("feature/a", {"a.txt": "a\n"}); fx.branch("feature/b", {"b.txt": "b\n"})
    fx.a, fx.b = fx.ready("a", "feature/a"), fx.ready("b", "feature/b")
    _assign(fx, fx.a, "alice")
    return fx


def test_no_assignment_block_leaves_an_assigned_item_planned(held_fx):
    fx = held_fx
    q = fx.queue()
    assert q[fx.a]["state"] == "queue" and q[fx.b]["state"] == "queue"
    assert "human-held" not in T.status_line(list(q.values()), when="W")


def test_a_human_assigned_item_is_human_held_and_never_on_a_train(held_fx):
    fx = held_fx
    _assignment(fx, {"humanHolds": ["assignee"], "handoffLabel": "swarm"})
    lines = []
    rows = T.plan_queue(fx.cfg(), log=lines.append)
    q = {r["issue"]: r for r in rows}
    assert q[fx.a]["state"] == "human-held" and q[fx.a]["branch"] == "-"
    assert q[fx.a]["note"] == "human-held: alice (assignee): a person holds this issue, so it is not an item until they add the `swarm` label or unassign themselves"
    assert q[fx.b]["state"] == "queue"
    assert f"#{fx.a}: human-held: alice (assignee)" in lines
    assert f"| 1 human-held (#{fx.a})" in T.status_line(rows, when="W")
    out, fault = T.plan_train(fx.cfg(), rows)
    assert fault is None
    assert [ln.split("\t")[:2] for ln in out if ln.startswith("train\t")] == [["train", str(fx.b)]]
    assert any(ln.startswith(f"skip\t{fx.a}\t") for ln in out)


def test_the_handoff_label_makes_a_held_item_an_item_again(held_fx):
    fx = held_fx
    _assignment(fx, {"humanHolds": ["assignee"], "handoffLabel": "swarm"})
    assert fx.queue()[fx.a]["state"] == "human-held"
    _label(fx, fx.a, "swarm")
    assert fx.queue()[fx.a]["state"] == "queue"


def test_a_bot_assignee_is_not_a_human_hold(held_fx):
    fx = held_fx
    _assignment(fx, {"humanHolds": ["assignee"], "botLogins": ["alice"]})
    assert fx.queue()[fx.a]["state"] == "queue"
    _assign(fx, fx.b, "swarm-bot")   # the swarm's own login
    assert fx.queue()[fx.b]["state"] == "queue"
