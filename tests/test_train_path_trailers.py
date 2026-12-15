"""train-path-trailers.py: per-member changed-path trailers for a train's squash commit.

A three-member fixture train (member merges carry the train's own `member #<n>` subject) is classified against the
consumer's configured path classes. The helper only matches paths and renders text, so every class here is made up."""
import json
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "plugins" / "autocoder" / "scripts" / "train-path-trailers.py"
GIT = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]


def git(repo, *args):
    return subprocess.run(["git", *GIT, "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()


def write(repo, rel, text="x\n"):
    p = Path(repo) / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


def member(repo, base, number, files):
    """A member branch off `base` touching `files`, merged into the train the way the assembly does."""
    git(repo, "checkout", "-q", "-b", f"m{number}", base)
    for f in files:
        write(repo, f, f"member {number}\n")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", f"work {number}")
    tip = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "train")
    git(repo, "merge", "--no-ff", "-q", "-m", f"member #{number}", tip)


@pytest.fixture
def train(tmp_path):
    repo = tmp_path / "repo"
    repo.mkdir()
    git(repo, "init", "-q", "-b", "main")
    write(repo, "README.md")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "init")
    base = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "-b", "train")
    member(repo, base, 11, ["docs/alpha/guide.md", "docs/beta/guide.md", "src/code.py"])
    member(repo, base, 12, ["src/other.py"])
    member(repo, base, 13, ["docs/alpha/extra.md"])
    return repo, base


CLASSES = [{"class": "doc", "pattern": r"^docs/(?P<area>[^/]+)/", "template": "Doc-Change: #{member} {area} {class}"}]


def run(repo, base, classes=CLASSES, config="auto", extra=()):
    cfg = Path(repo) / "cfg.json"
    if config == "auto":
        cfg.write_text(json.dumps({"train": {"pathTrailers": classes}}))
    elif config is not None:
        cfg.write_text(config)
    args = [sys.executable, str(SCRIPT), "--repo", str(repo), "--base", base, "--head", "HEAD", "--config", str(cfg), *extra]
    return subprocess.run(args, capture_output=True, text=True)


def test_three_member_train_gives_one_trailer_per_member_and_match_and_none_for_a_member_touching_no_class(train):
    repo, base = train
    r = run(repo, base)
    assert r.returncode == 0, r.stderr
    assert r.stdout.splitlines() == [
        "Doc-Change: #11 alpha doc",
        "Doc-Change: #11 beta doc",
        "Doc-Change: #13 alpha doc",
    ]
    assert "#12" not in r.stdout  # touched src/other.py only: no class matches, no trailer


def test_a_second_path_with_the_same_rendered_match_adds_no_duplicate_line(train):
    repo, base = train
    write(repo, "docs/alpha/third.md")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "plain commit on the train, not a member")
    r = run(repo, base, classes=[{"class": "doc", "pattern": r"^docs/", "template": "Doc-Change: #{member} {class}"}])
    assert r.stdout.splitlines() == ["Doc-Change: #11 doc", "Doc-Change: #13 doc"]


@pytest.mark.parametrize("config", [None, "{}", json.dumps({"train": {}}), json.dumps({"train": {"pathTrailers": []}})])
def test_no_configuration_prints_nothing(train, config):
    repo, base = train
    r = run(repo, base, config=config)
    assert (r.returncode, r.stdout) == (0, "")


def test_a_missing_config_file_prints_nothing(train):
    repo, base = train
    r = subprocess.run([sys.executable, str(SCRIPT), "--repo", str(repo), "--base", base, "--config", str(repo / "nope.json")], capture_output=True, text=True)
    assert (r.returncode, r.stdout, r.stderr) == (0, "", "")


def test_the_path_is_available_to_the_template_and_a_class_may_match_several_files(train):
    repo, base = train
    r = run(repo, base, classes=[{"class": "src", "pattern": r"^src/", "template": "Src: {member} {path}"}])
    assert r.stdout.splitlines() == ["Src: 11 src/code.py", "Src: 12 src/other.py"]


def test_a_bad_entry_is_warned_about_and_skipped_while_the_good_ones_still_render(train):
    repo, base = train
    bad = [{"class": "x", "pattern": "([", "template": "t"}, {"class": "y"}, "nope", {"class": "doc", "pattern": r"^docs/(?P<area>[^/]+)/", "template": "D: {member} {area} {unknown}"}] + CLASSES
    r = run(repo, base, classes=bad)
    assert r.returncode == 0
    assert r.stdout.splitlines() == ["Doc-Change: #11 alpha doc", "Doc-Change: #11 beta doc", "Doc-Change: #13 alpha doc"]
    assert r.stderr.count("train-path-trailers:") >= 4


def test_unparseable_config_warns_and_prints_nothing(train):
    repo, base = train
    r = run(repo, base, config="{not json")
    assert (r.returncode, r.stdout) == (0, "") and "cannot read" in r.stderr


def test_an_unknown_base_prints_nothing_and_does_not_fail(train):
    repo, _ = train
    r = run(repo, "0" * 40)
    assert (r.returncode, r.stdout) == (0, "")
