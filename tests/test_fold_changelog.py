"""fold-changelog.py: changelog fragments fold into CHANGELOG.md without a content conflict (#465)."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "fold-changelog.py"

BASE = """# Changelog

Intro.

## [Unreleased]

### Fixed

- Existing fix (#1).

## [1.0.0] - 2026-01-01

### Added

- Old feature.
"""


def load():
    spec = importlib.util.spec_from_file_location("fold_changelog", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def plugin(tmp_path: Path, frags: dict[str, str], changelog: str = BASE) -> Path:
    (tmp_path / "CHANGELOG.md").write_text(changelog)
    d = tmp_path / "changelog.d"
    d.mkdir()
    (d / "README.md").write_text("# not a fragment\n")
    for name, text in frags.items():
        (d / name).write_text(text)
    return tmp_path


def run(*args: str):
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


def test_two_fragments_from_parallel_branches_combine(tmp_path):
    # Two branches made from the same base each add a file; git merges them with no conflict
    # because neither touches CHANGELOG.md, and the fold keeps both entries.
    repo = tmp_path / "repo"
    repo.mkdir()
    git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True)
    git("init", "-q", "-b", "main")
    git("config", "user.email", "t@example.invalid")
    git("config", "user.name", "t")
    plugin(repo, {})
    git("add", "-A")
    git("commit", "-qm", "base")
    for branch, name, text in [("a", "12.md", "### Fixed\n\n- Fix from a (#12).\n"),
                               ("b", "9.md", "### Added\n\n- Feature from b (#9).\n\n### Fixed\n\n- Fix from b (#9).\n")]:
        git("checkout", "-qb", branch, "main")
        (repo / "changelog.d" / name).write_text(text)
        git("add", "-A")
        git("commit", "-qm", branch)
    git("checkout", "-q", "main")
    git("merge", "-q", "--no-edit", "a")
    git("merge", "-q", "--no-edit", "b")  # raises on a conflict

    r = run("--plugin-dir", str(repo))
    assert r.returncode == 0, r.stderr
    text = (repo / "CHANGELOG.md").read_text()
    unreleased = text.split("## [1.0.0]")[0]
    assert unreleased.index("### Added") < unreleased.index("### Fixed")
    assert "- Feature from b (#9)." in unreleased
    # Existing entries first, then fragments in issue-number order (9 before 12).
    fixed = unreleased.split("### Fixed")[1]
    assert fixed.index("#1)") < fixed.index("#9)") < fixed.index("#12)")
    assert sorted(p.name for p in (repo / "changelog.d").iterdir()) == ["README.md"]
    assert text.endswith("- Old feature.\n")


def test_release_closes_unreleased_and_opens_a_new_one(tmp_path):
    p = plugin(tmp_path, {"5.md": "### Changed\n\n- A change (#5).\n"})
    r = run("--plugin-dir", str(p), "--release", "1.1.0", "--date", "2026-02-02")
    assert r.returncode == 0, r.stderr
    text = (p / "CHANGELOG.md").read_text()
    assert "## [Unreleased]\n\n## [1.1.0] - 2026-02-02\n\n### Changed\n\n- A change (#5).\n\n### Fixed\n\n- Existing fix (#1).\n\n## [1.0.0]" in text


def test_no_fragments_leaves_the_changelog_byte_identical(tmp_path):
    p = plugin(tmp_path, {})
    assert run("--plugin-dir", str(p)).returncode == 0
    assert (p / "CHANGELOG.md").read_text() == BASE


def test_dry_run_changes_nothing(tmp_path):
    p = plugin(tmp_path, {"3.md": "### Added\n\n- New (#3).\n"})
    r = run("--plugin-dir", str(p), "--dry-run")
    assert r.returncode == 0 and "- New (#3)." in r.stdout
    assert (p / "CHANGELOG.md").read_text() == BASE
    assert (p / "changelog.d" / "3.md").exists()


@pytest.mark.parametrize("text, message", [
    ("- no heading (#4).\n", "before the first"),
    ("### Improved\n\n- x (#4).\n", "unknown section"),
    ("### Fixed\n\n", "no entries"),
])
def test_a_bad_fragment_fails_and_changes_nothing(tmp_path, text, message):
    p = plugin(tmp_path, {"4.md": text})
    r = run("--plugin-dir", str(p))
    assert r.returncode == 1 and message in r.stderr
    assert (p / "CHANGELOG.md").read_text() == BASE
    assert (p / "changelog.d" / "4.md").exists()


def test_the_repo_changelog_and_fragments_fold_cleanly():
    mod = load()
    plugin_dir = ROOT / "plugins" / "autocoder"
    frags = [(str(f), f.read_text()) for f in mod.fragments(plugin_dir / "changelog.d")]
    changelog = (plugin_dir / "CHANGELOG.md").read_text()
    assert mod.fold(changelog, []) == changelog
    try:
        mod.fold(changelog, frags, "9.9.9", "2026-01-01")  # raises on a malformed fragment
    except mod.FoldError as e:
        # A release commit leaves Unreleased empty and no fragments behind; that is the
        # one FoldError a clean repo may raise here (the malformed-fragment errors say what
        # is wrong with which file).
        assert not frags and "nothing to release" in str(e), e


def test_headings_inside_a_fenced_block_are_entry_text(tmp_path):
    # Unindented on purpose: an indented "### Fixed" is never read as a heading anyway.
    fence = "```markdown\n### Fixed\n## [2.0.0]\n### Bogus\n```"
    p = plugin(tmp_path, {"6.md": f"### Added\n\n- Example (#6):\n\n{fence}\n"})
    r = run("--plugin-dir", str(p))
    assert r.returncode == 0, r.stderr
    text = (p / "CHANGELOG.md").read_text()
    assert f"- Example (#6):\n\n{fence}\n\n### Fixed\n\n- Existing fix (#1).\n\n## [1.0.0]" in text
    # The fenced "## [2.0.0]" in Unreleased does not end the section on the next fold.
    assert run("--plugin-dir", str(p)).returncode == 0
    assert (p / "CHANGELOG.md").read_text() == text


@pytest.mark.parametrize("args, frags, message", [
    (["--release", "1.0.0"], {"7.md": "### Fixed\n\n- x (#7).\n"}, "already has"),
    (["--release", "v1.2"], {}, "MAJOR.MINOR.PATCH"),
])
def test_release_refuses_a_bad_or_duplicate_version(tmp_path, args, frags, message):
    p = plugin(tmp_path, frags)
    r = run("--plugin-dir", str(p), *args)
    assert r.returncode != 0 and message in r.stderr
    assert (p / "CHANGELOG.md").read_text() == BASE


def test_release_with_nothing_to_release_fails(tmp_path):
    empty = BASE.replace("### Fixed\n\n- Existing fix (#1).\n\n", "")
    p = plugin(tmp_path, {}, changelog=empty)
    r = run("--plugin-dir", str(p), "--release", "1.1.0")
    assert r.returncode == 1 and "nothing to release" in r.stderr


def test_a_longer_fence_holds_a_shorter_one(tmp_path):
    fence = "````markdown\n```\n### Fixed\n```\n````"
    p = plugin(tmp_path, {"8.md": f"### Added\n\n- Nested (#8):\n\n{fence}\n"})
    r = run("--plugin-dir", str(p))
    assert r.returncode == 0, r.stderr
    assert f"- Nested (#8):\n\n{fence}\n\n### Fixed\n\n- Existing fix (#1)." in (p / "CHANGELOG.md").read_text()


def test_an_unclosed_fence_fails_and_changes_nothing(tmp_path):
    p = plugin(tmp_path, {"9.md": "### Added\n\n- Open (#9):\n\n```\n### Fixed\n"})
    r = run("--plugin-dir", str(p))
    assert r.returncode == 1 and "unclosed code fence" in r.stderr
    assert (p / "CHANGELOG.md").read_text() == BASE
