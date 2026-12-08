"""scripts/check-changelog-edit.py: a branch records its change in a fragment, never in CHANGELOG.md (#465)."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
GUARD = ROOT / "scripts" / "check-changelog-edit.py"
LOG = "# Changelog\n\n## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n### Added\n\n- first\n"


def sh(repo, *args):
    env = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e", "PATH": "/usr/bin:/bin"}
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True, env=env)


@pytest.fixture
def repo(tmp_path):
    sh(tmp_path, "init", "-q", "-b", "master")
    (tmp_path / "plugins/p/changelog.d").mkdir(parents=True)
    (tmp_path / "plugins/p/CHANGELOG.md").write_text(LOG)
    (tmp_path / "plugins/p/changelog.d/README.md").write_text("fragments\n")
    sh(tmp_path, "add", "-A"); sh(tmp_path, "commit", "-q", "-m", "base")
    sh(tmp_path, "checkout", "-q", "-b", "feature")
    return tmp_path


def run(repo, *extra):
    return subprocess.run([sys.executable, str(GUARD), "--repo", str(repo), "--base", "master", *extra], capture_output=True, text=True)


def commit(repo):
    sh(repo, "add", "-A"); sh(repo, "commit", "-q", "-m", "work")


def test_a_branch_with_no_changelog_change_passes(repo):
    (repo / "code.txt").write_text("x\n"); commit(repo)
    r = run(repo)
    assert r.returncode == 0 and "ok" in r.stdout


def test_a_fragment_only_branch_passes(repo):
    (repo / "plugins/p/changelog.d/my-change.md").write_text("### Fixed\n\n- a thing\n"); commit(repo)
    assert run(repo).returncode == 0


def test_a_hand_edit_of_unreleased_fails_and_names_the_remedy(repo):
    p = repo / "plugins/p/CHANGELOG.md"
    p.write_text(p.read_text().replace("## [Unreleased]\n", "## [Unreleased]\n\n### Fixed\n\n- by hand\n")); commit(repo)
    r = run(repo)
    assert r.returncode == 1
    assert "edits CHANGELOG.md by hand" in r.stderr and "plugins/p/CHANGELOG.md" in r.stderr
    assert "git checkout master -- plugins/p/CHANGELOG.md" in r.stderr and "plugins/p/changelog.d/<short-name>.md" in r.stderr


def test_a_line_added_anywhere_in_a_changelog_fails(repo):
    p = repo / "plugins/p/CHANGELOG.md"
    p.write_text(p.read_text() + "- a late line\n"); commit(repo)
    assert run(repo).returncode == 1


def test_a_line_removed_from_a_changelog_fails(repo):
    p = repo / "plugins/p/CHANGELOG.md"
    p.write_text(p.read_text().replace("- first\n", "")); commit(repo)
    assert run(repo).returncode == 1


def test_a_release_fold_passes(repo):
    (repo / "plugins/p/changelog.d/my-change.md").write_text("### Fixed\n\n- a thing\n"); commit(repo)
    sh(repo, "checkout", "-q", "master"); sh(repo, "merge", "-q", "--ff-only", "feature"); sh(repo, "checkout", "-q", "-b", "release")
    folded = subprocess.run([sys.executable, str(ROOT / "scripts/fold-changelog.py"), "--plugin-dir", str(repo / "plugins/p"), "--release", "1.1.0"],
                            capture_output=True, text=True)
    assert folded.returncode == 0, folded.stderr
    assert "## [1.1.0] - " in (repo / "plugins/p/CHANGELOG.md").read_text()
    commit(repo)
    r = run(repo)
    assert r.returncode == 0 and "release fold" in r.stdout


def test_with_no_base_to_compare_it_passes_and_says_so(repo):
    r = subprocess.run([sys.executable, str(GUARD), "--repo", str(repo), "--base", "origin/nothing"], capture_output=True, text=True)
    assert r.returncode == 0 and "skipped" in r.stdout


def test_this_branch_does_not_edit_a_changelog_by_hand():
    # the enforcement: the suite fails on a branch that touches CHANGELOG.md (skipped with no origin/master, as in a bare export)
    r = subprocess.run([sys.executable, str(GUARD), "--repo", str(ROOT)], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
