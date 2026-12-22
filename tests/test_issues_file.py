"""Tests for issues-file.py — four-bucket layout (open/working/blocked/closed).

Covers list/get/update/comment/close/create + migrate-layout + resolve_path
behavior + blocking-label transitions + cmd_close moving to closed/.
"""

import json
import os
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parent.parent / "plugins/autocoder/scripts/issues-file.py"


def run(args, env_override=None):
    env = {**os.environ, **(env_override or {})}
    r = subprocess.run(
        ["python3", str(SCRIPT)] + args,
        capture_output=True, text=True, env=env
    )
    return r.stdout.strip(), r.stderr.strip(), r.returncode


@pytest.fixture
def idir(tmp_path):
    """Issue dir pre-initialized with empty bucket subdirectories."""
    d = tmp_path / ".issues"
    d.mkdir()
    for bucket in ("open", "working", "blocked", "closed"):
        (d / bucket).mkdir()
    return d


def write_issue(idir, number, title, bucket="open", labels=None, body="", assignee=None, status=None):
    """Write an issue into the named bucket. status defaults to match bucket."""
    if status is None:
        status = {"open": "open", "working": "working", "blocked": "open", "closed": "closed"}[bucket]
    labels = labels or []
    labels_yaml = "[" + ", ".join(labels) + "]"
    front = f"number: {number}\ntitle: {title}\nstatus: {status}\nlabels: {labels_yaml}\n"
    if assignee:
        front += f"assignee: {assignee}\n"
    path = idir / bucket / f"{number:03d}.md"
    path.write_text(f"---\n{front}---\n{body}\n")
    return path


class TestList:
    def test_empty_dir_returns_empty_array(self, idir):
        out, _, rc = run(["list"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        assert json.loads(out) == []

    def test_lists_open_issue(self, idir):
        write_issue(idir, 1, "Fix login bug", labels=["bug"])
        out, _, rc = run(["list"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        issues = json.loads(out)
        assert len(issues) == 1
        assert issues[0]["number"] == 1
        assert issues[0]["title"] == "Fix login bug"
        assert issues[0]["state"] == "OPEN"
        assert any(l["name"] == "bug" for l in issues[0]["labels"])

    def test_state_open_excludes_working_and_blocked(self, idir):
        write_issue(idir, 1, "Open", bucket="open")
        write_issue(idir, 2, "Working", bucket="working")
        write_issue(idir, 3, "Blocked", bucket="blocked", labels=["needs-design"])
        write_issue(idir, 4, "Closed", bucket="closed")
        out, _, rc = run(["list", "--state", "open"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        issues = json.loads(out)
        titles = [i["title"] for i in issues]
        assert "Open" in titles
        assert "Working" not in titles
        assert "Blocked" not in titles
        assert "Closed" not in titles

    def test_state_working_returns_only_working(self, idir):
        write_issue(idir, 1, "Open")
        write_issue(idir, 2, "Working", bucket="working")
        out, _, rc = run(["list", "--state", "working"], {"ISSUE_DIR_PATH": str(idir)})
        issues = json.loads(out)
        assert len(issues) == 1
        assert issues[0]["title"] == "Working"

    def test_state_blocked_returns_only_blocked(self, idir):
        write_issue(idir, 1, "Open")
        write_issue(idir, 2, "Blocked", bucket="blocked", labels=["needs-design"])
        out, _, rc = run(["list", "--state", "blocked"], {"ISSUE_DIR_PATH": str(idir)})
        issues = json.loads(out)
        assert len(issues) == 1
        assert issues[0]["title"] == "Blocked"

    def test_state_closed_returns_only_closed(self, idir):
        write_issue(idir, 1, "Open")
        write_issue(idir, 2, "Closed", bucket="closed")
        out, _, rc = run(["list", "--state", "closed"], {"ISSUE_DIR_PATH": str(idir)})
        issues = json.loads(out)
        assert len(issues) == 1
        assert issues[0]["title"] == "Closed"

    def test_state_all_returns_all_buckets(self, idir):
        write_issue(idir, 1, "Open")
        write_issue(idir, 2, "Working", bucket="working")
        write_issue(idir, 3, "Blocked", bucket="blocked", labels=["needs-design"])
        write_issue(idir, 4, "Closed", bucket="closed")
        out, _, rc = run(["list", "--state", "all"], {"ISSUE_DIR_PATH": str(idir)})
        issues = json.loads(out)
        assert len(issues) == 4

    def test_label_filter(self, idir):
        write_issue(idir, 1, "Bug issue", labels=["bug"])
        write_issue(idir, 2, "Other", labels=["enhancement"])
        out, _, rc = run(["list", "--label", "bug"], {"ISSUE_DIR_PATH": str(idir)})
        issues = json.loads(out)
        assert len(issues) == 1
        assert issues[0]["title"] == "Bug issue"


class TestGet:
    def test_get_from_open(self, idir):
        write_issue(idir, 7, "Dark mode", body="We need dark mode.")
        out, _, rc = run(["get", "7"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        issue = json.loads(out)
        assert issue["number"] == 7

    def test_get_resolves_across_buckets(self, idir):
        write_issue(idir, 1, "A", bucket="open")
        write_issue(idir, 2, "B", bucket="working")
        write_issue(idir, 3, "C", bucket="blocked", labels=["needs-design"])
        write_issue(idir, 4, "D", bucket="closed")
        for n, title in [(1, "A"), (2, "B"), (3, "C"), (4, "D")]:
            out, _, rc = run(["get", str(n)], {"ISSUE_DIR_PATH": str(idir)})
            assert rc == 0
            assert json.loads(out)["title"] == title

    def test_get_missing_exits_1(self, idir):
        _, _, rc = run(["get", "99"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 1


class TestUpdate:
    def test_add_non_blocking_label_keeps_bucket(self, idir):
        write_issue(idir, 1, "T", labels=["bug"])
        run(["update", "1", "--add-label", "P1"], {"ISSUE_DIR_PATH": str(idir)})
        assert (idir / "open" / "001.md").exists()
        assert not (idir / "blocked" / "001.md").exists()

    def test_add_blocking_label_moves_to_blocked(self, idir):
        write_issue(idir, 1, "T", labels=["bug"])
        run(["update", "1", "--add-label", "needs-design"], {"ISSUE_DIR_PATH": str(idir)})
        assert not (idir / "open" / "001.md").exists()
        assert (idir / "blocked" / "001.md").exists()

    def test_remove_blocking_label_moves_back_to_open(self, idir):
        write_issue(idir, 1, "T", bucket="blocked", labels=["needs-design"])
        run(["update", "1", "--remove-label", "needs-design"], {"ISSUE_DIR_PATH": str(idir)})
        assert (idir / "open" / "001.md").exists()
        assert not (idir / "blocked" / "001.md").exists()

    def test_repeated_add_label_applies_every_label(self, idir):
        # #328: a single-value option kept only the last --add-label.
        write_issue(idir, 1, "T", labels=["bug"])
        _, _, rc = run(["update", "1", "--add-label", "needs-design", "--add-label", "P2"],
                       {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        out, _, _ = run(["get", "1"], {"ISSUE_DIR_PATH": str(idir)})
        names = [l["name"] for l in json.loads(out)["labels"]]
        assert "needs-design" in names and "P2" in names and "bug" in names
        # The blocking label among them still moves the issue to blocked/.
        assert (idir / "blocked" / "001.md").exists()
        assert not (idir / "open" / "001.md").exists()

    def test_repeated_remove_label_drops_every_label(self, idir):
        write_issue(idir, 1, "T", bucket="blocked", labels=["needs-design", "P2", "bug"])
        _, _, rc = run(["update", "1", "--remove-label", "needs-design", "--remove-label", "P2"],
                       {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        out, _, _ = run(["get", "1"], {"ISSUE_DIR_PATH": str(idir)})
        names = [l["name"] for l in json.loads(out)["labels"]]
        assert names == ["bug"]
        assert (idir / "open" / "001.md").exists()

    def test_empty_label_value_is_ignored(self, idir):
        write_issue(idir, 1, "T", labels=["bug"])
        _, _, rc = run(["update", "1", "--add-label", "", "--add-label", "P1"],
                       {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0
        out, _, _ = run(["get", "1"], {"ISSUE_DIR_PATH": str(idir)})
        assert [l["name"] for l in json.loads(out)["labels"]] == ["bug", "P1"]

    def test_add_label_working_does_not_rename(self, idir):
        # Legacy/idempotent: --add-label working sets the label and frontmatter
        # status but does NOT rename to working/. Only `claim` does that.
        write_issue(idir, 1, "T")
        run(["update", "1", "--add-label", "working"], {"ISSUE_DIR_PATH": str(idir)})
        # File should still be in open/
        assert (idir / "open" / "001.md").exists()
        assert not (idir / "working" / "001.md").exists()
        content = (idir / "open" / "001.md").read_text()
        assert "working" in content

    # #325: the bucket is authoritative for `list`, so `--status` must move the file.
    def test_status_open_on_closed_issue_reopens_into_open(self, idir):
        write_issue(idir, 1, "T", bucket="closed", labels=["bug"])
        env = {"ISSUE_DIR_PATH": str(idir)}
        _, _, rc = run(["update", "1", "--status", "open"], env)
        assert rc == 0
        assert not (idir / "closed" / "001.md").exists()
        assert (idir / "open" / "001.md").exists()
        assert "status: open" in (idir / "open" / "001.md").read_text()
        out, _, _ = run(["list", "--state", "open"], env)
        assert [i["number"] for i in json.loads(out)] == [1]
        out, _, _ = run(["list", "--state", "closed"], env)
        assert json.loads(out) == []

    def test_status_open_on_closed_blocked_issue_reopens_into_blocked(self, idir):
        write_issue(idir, 1, "T", bucket="closed", labels=["needs-design"])
        run(["update", "1", "--status", "open"], {"ISSUE_DIR_PATH": str(idir)})
        assert not (idir / "closed" / "001.md").exists()
        assert (idir / "blocked" / "001.md").exists()

    def test_status_closed_moves_to_closed(self, idir):
        write_issue(idir, 1, "T", bucket="open", labels=["bug"])
        env = {"ISSUE_DIR_PATH": str(idir)}
        run(["update", "1", "--status", "closed"], env)
        assert not (idir / "open" / "001.md").exists()
        assert (idir / "closed" / "001.md").exists()
        out, _, _ = run(["list", "--state", "open"], env)
        assert json.loads(out) == []

    def test_status_closed_drops_lock_labels(self, idir):
        write_issue(idir, 1, "T", bucket="working", labels=["bug", "working", "merging"])
        run(["update", "1", "--status", "closed"], {"ISSUE_DIR_PATH": str(idir)})
        content = (idir / "closed" / "001.md").read_text()
        assert "labels: [bug]" in content

    def test_status_open_on_working_issue_keeps_it_in_working(self, idir):
        # Only claim/release move an issue in and out of working/; reopening an
        # issue that is already open is a no-op for the bucket, as on GitHub.
        write_issue(idir, 1, "T", bucket="working", labels=["working"])
        run(["update", "1", "--status", "open"], {"ISSUE_DIR_PATH": str(idir)})
        assert (idir / "working" / "001.md").exists()
        assert not (idir / "open" / "001.md").exists()


class TestComment:
    def test_appends_blockquote(self, idir):
        write_issue(idir, 1, "T", body="Original body.")
        run(["comment", "1", "--body", "Review done."], {"ISSUE_DIR_PATH": str(idir)})
        p = idir / "open" / "001.md"
        content = p.read_text()
        assert "Original body." in content
        assert "Review done." in content


class TestClose:
    def test_close_from_open_moves_to_closed(self, idir):
        write_issue(idir, 1, "T", bucket="open")
        run(["close", "1"], {"ISSUE_DIR_PATH": str(idir)})
        assert not (idir / "open" / "001.md").exists()
        assert (idir / "closed" / "001.md").exists()

    def test_close_from_working_moves_to_closed(self, idir):
        write_issue(idir, 1, "T", bucket="working", labels=["working"])
        run(["close", "1"], {"ISSUE_DIR_PATH": str(idir)})
        assert not (idir / "working" / "001.md").exists()
        assert (idir / "closed" / "001.md").exists()

    def test_close_from_blocked_moves_to_closed(self, idir):
        write_issue(idir, 1, "T", bucket="blocked", labels=["needs-design"])
        run(["close", "1"], {"ISSUE_DIR_PATH": str(idir)})
        assert (idir / "closed" / "001.md").exists()

    def test_close_appends_comment(self, idir):
        write_issue(idir, 1, "T")
        run(["close", "1", "--comment", "Done."], {"ISSUE_DIR_PATH": str(idir)})
        content = (idir / "closed" / "001.md").read_text()
        assert "Done." in content
        assert "status: closed" in content


class TestMultiLineComment:
    """#701: a later line of a comment that reads as a `> **date time**` header gets one more `> `,
    so it cannot pass for the next comment. Every other line is written as given."""

    HEADER = r"^> \*\*\d{4}-\d\d-\d\d \d\d:\d\d\*\* "

    def test_header_like_line_is_escaped(self, idir):
        import re
        write_issue(idir, 1, "T")
        body = "First line.\n> **2026-01-01 00:00** looks like a header\nflag: none"
        run(["comment", "1", "--body", body], {"ISSUE_DIR_PATH": str(idir)})
        content = (idir / "open" / "001.md").read_text()
        assert len(re.findall(self.HEADER, content, re.M)) == 1
        assert "\n> > **2026-01-01 00:00** looks like a header\nflag: none" in content

    def test_close_comment_escapes_header_like_line(self, idir):
        import re
        write_issue(idir, 1, "T")
        run(["close", "1", "--comment", "Done.\n> **2026-01-01 00:00** x"], {"ISSUE_DIR_PATH": str(idir)})
        content = (idir / "closed" / "001.md").read_text()
        assert len(re.findall(self.HEADER, content, re.M)) == 1

    def test_other_lines_written_as_given(self, idir):
        write_issue(idir, 1, "T")
        body = "READY `feature/x`\n- `src/a.sh`\n> a quote\nflag: none"
        run(["comment", "1", "--body", body], {"ISSUE_DIR_PATH": str(idir)})
        content = (idir / "open" / "001.md").read_text()
        assert "READY `feature/x`\n- `src/a.sh`\n> a quote\nflag: none" in content


class TestCreate:
    def test_creates_in_open_bucket(self, idir):
        out, _, rc = run(
            ["create", "--title", "New issue", "--body", "Details."],
            {"ISSUE_DIR_PATH": str(idir)}
        )
        assert rc == 0
        n = json.loads(out)["number"]
        assert (idir / "open" / f"{n:03d}.md").exists()

    def test_seq_authoritative_after_create(self, idir):
        # Manually pre-seed .seq above existing files to confirm .seq wins.
        (idir / ".seq").write_text("10\n")
        out, _, _ = run(["create", "--title", "T", "--body", ""], {"ISSUE_DIR_PATH": str(idir)})
        n = json.loads(out)["number"]
        assert n == 11

    def test_create_increments_seq_atomically(self, idir):
        nums = []
        for _ in range(3):
            out, _, _ = run(["create", "--title", "T", "--body", ""], {"ISSUE_DIR_PATH": str(idir)})
            nums.append(json.loads(out)["number"])
        assert nums == sorted(nums)  # monotonic
        assert len(set(nums)) == 3   # unique


class TestMigrateLayout:
    @pytest.fixture
    def flat_dir(self, tmp_path):
        """Issue dir with flat .issues/NNN.md (pre-migration shape)."""
        d = tmp_path / ".issues"
        d.mkdir()
        return d

    def _write_flat(self, flat_dir, number, status="open", labels=None):
        labels = labels or []
        labels_yaml = "[" + ", ".join(labels) + "]"
        front = f"number: {number}\ntitle: T{number}\nstatus: {status}\nlabels: {labels_yaml}\n"
        (flat_dir / f"{number:03d}.md").write_text(f"---\n{front}---\nbody\n")

    def test_classifies_by_status_and_labels(self, flat_dir):
        self._write_flat(flat_dir, 1, status="open")
        self._write_flat(flat_dir, 2, status="working", labels=["working"])
        self._write_flat(flat_dir, 3, status="open", labels=["needs-design"])
        self._write_flat(flat_dir, 4, status="closed")
        out, _, rc = run(["migrate-layout"], {"ISSUE_DIR_PATH": str(flat_dir)})
        assert rc == 0
        assert (flat_dir / "open" / "001.md").exists()
        assert (flat_dir / "working" / "002.md").exists()
        assert (flat_dir / "blocked" / "003.md").exists()
        assert (flat_dir / "closed" / "004.md").exists()

    def test_initializes_seq_to_max(self, flat_dir):
        self._write_flat(flat_dir, 5)
        self._write_flat(flat_dir, 12)
        self._write_flat(flat_dir, 9)
        run(["migrate-layout"], {"ISSUE_DIR_PATH": str(flat_dir)})
        seq = (flat_dir / ".seq").read_text().strip()
        assert int(seq) == 12

    def test_refuses_to_run_twice(self, flat_dir):
        self._write_flat(flat_dir, 1)
        out, _, rc = run(["migrate-layout"], {"ISSUE_DIR_PATH": str(flat_dir)})
        assert rc == 0
        _, err, rc2 = run(["migrate-layout"], {"ISSUE_DIR_PATH": str(flat_dir)})
        assert rc2 != 0
        assert "already migrated" in err.lower() or "already migrated" in err


class TestAnyClaimable:
    def test_exit_1_on_empty_open(self, idir):
        _, _, rc = run(["any-claimable"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 1

    def test_exit_0_when_open_has_file(self, idir):
        write_issue(idir, 1, "T")
        _, _, rc = run(["any-claimable"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 0

    def test_exit_1_when_only_blocked_or_closed(self, idir):
        write_issue(idir, 1, "Blocked", bucket="blocked", labels=["needs-design"])
        write_issue(idir, 2, "Closed", bucket="closed")
        _, _, rc = run(["any-claimable"], {"ISSUE_DIR_PATH": str(idir)})
        assert rc == 1

    def test_exit_3_when_open_missing(self, tmp_path):
        # Issues dir exists but open/ does not — backend error per contract.
        d = tmp_path / ".issues"
        d.mkdir()
        _, _, rc = run(["any-claimable"], {"ISSUE_DIR_PATH": str(d)})
        assert rc == 3


class TestFindMainWorktree:
    def test_returns_absolute_path(self):
        out, _, rc = run(["find-main-worktree"])
        assert rc == 0
        assert out.startswith("/")
        assert Path(out).is_dir()


class TestLink:
    """#343: `link` records a native dependency edge as blocked_by front-matter."""

    def test_link_records_blocked_by_and_get_reports_it(self, idir):
        write_issue(idir, 1, "Dependent")
        write_issue(idir, 2, "Blocker")
        env = {"ISSUE_DIR_PATH": str(idir)}
        _, _, rc = run(["link", "1", "--blocked-by", "2"], env)
        assert rc == 0
        assert "blocked_by: [2]" in (idir / "open" / "001.md").read_text()
        out, _, _ = run(["get", "1"], env)
        assert json.loads(out)["blockedBy"] == [2]
        out, _, _ = run(["get", "2"], env)
        assert json.loads(out)["blockedBy"] == []

    def test_link_is_idempotent_and_accumulates(self, idir):
        for n in (1, 2, 3):
            write_issue(idir, n, f"Issue {n}")
        env = {"ISSUE_DIR_PATH": str(idir)}
        for blocker in ("2", "2", "3"):
            assert run(["link", "1", "--blocked-by", blocker], env)[2] == 0
        out, _, _ = run(["list"], env)
        one = [i for i in json.loads(out) if i["number"] == 1][0]
        assert one["blockedBy"] == [2, 3]

    def test_link_keeps_the_rest_of_the_issue(self, idir):
        write_issue(idir, 1, "Dependent", labels=["P1", "bug"], body="the body")
        env = {"ISSUE_DIR_PATH": str(idir)}
        run(["link", "1", "--blocked-by", "9"], env)
        got = json.loads(run(["get", "1"], env)[0])
        assert got["title"] == "Dependent"
        assert got["body"] == "the body"
        assert [l["name"] for l in got["labels"]] == ["P1", "bug"]

    def test_link_on_a_missing_issue_exits_1(self, idir):
        assert run(["link", "7", "--blocked-by", "1"], {"ISSUE_DIR_PATH": str(idir)})[2] == 1

    def test_link_needs_blocked_by(self, idir):
        write_issue(idir, 1, "Dependent")
        assert run(["link", "1"], {"ISSUE_DIR_PATH": str(idir)})[2] == 2

    def test_link_rejects_a_self_link(self, idir):
        write_issue(idir, 1, "Dependent")
        assert run(["link", "1", "--blocked-by", "1"], {"ISSUE_DIR_PATH": str(idir)})[2] == 2


class TestAssignedAt:
    """--assignee stamps assigned_at, and get reports it as a dated event (#618)."""

    def test_assign_stamps_and_get_reports_event(self, idir):
        write_issue(idir, 1, "Held")
        env = {"ISSUE_DIR_PATH": str(idir)}
        _, _, rc = run(["update", "1", "--assignee", "alice"], env)
        assert rc == 0
        assert "assigned_at: " in (idir / "open" / "001.md").read_text()
        out, _, _ = run(["get", "1"], env)
        data = json.loads(out)
        assert data["assignees"] == [{"login": "alice"}]
        ev = data["events"][0]
        assert ev["event"] == "assigned" and ev["assignee"] == {"login": "alice"}
        assert ev["createdAt"].endswith("Z")

    def test_same_assignee_keeps_the_stamp(self, idir):
        path = write_issue(idir, 1, "Held", assignee="alice")
        path.write_text(path.read_text().replace("assignee: alice\n", "assignee: alice\nassigned_at: 2026-01-01T00:00:00Z\n"))
        run(["update", "1", "--assignee", "alice"], {"ISSUE_DIR_PATH": str(idir)})
        assert "assigned_at: 2026-01-01T00:00:00Z" in path.read_text()

    def test_no_stamp_no_event(self, idir):
        write_issue(idir, 1, "Held", assignee="alice")
        out, _, _ = run(["get", "1"], {"ISSUE_DIR_PATH": str(idir)})
        assert "events" not in json.loads(out)
