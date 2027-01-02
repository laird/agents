#!/usr/bin/env python3
"""Per-member changed-path trailers for a train's squash commit.

A merge train lands as ONE squash commit, so the history no longer says which member changed which kind of file.
This helper recovers that: for each member merge in the squashed range it takes the member's OWN changed paths
against the train base, matches them against the path classes the consumer configured, and prints one trailer line
per member and distinct match. The caller appends the lines to the squash message.

    train-path-trailers.py --base <sha> [--head <sha>] [--repo <dir>] [--config <.autocoder.json>]

Configuration is the consumer's `.autocoder.json`, `train.pathTrailers`, a list of path classes:

    {"class": "<name>", "pattern": "<regex matched with re.search against each changed path>", "template": "<trailer>"}

The template is rendered with `{member}` (the member's issue number), `{class}`, `{path}` and every named group of the
pattern. This helper only matches paths and renders text: it does not know what a class means or what a trailer says.
No `pathTrailers` (or no `train` object, or no file) prints nothing, and a train lands exactly as before.

A member is a merge commit on the first-parent line of <base>..<head> whose subject is `member #<n>` (the train's own
assembly message). Never fatal: a bad entry or an unreadable repo is a warning on stderr and fewer lines (or none),
because a trailer is a record of the landing, never a reason to refuse one. Exit status is 0 unless the arguments are wrong.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

MEMBER_SUBJECT = re.compile(r"^member #(\S+)$")


def warn(msg):
    print(f"train-path-trailers: {msg}", file=sys.stderr)


def git(repo, *args):
    r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def load_classes(config_file):
    """The valid `train.pathTrailers` entries as (class, compiled pattern, template); a bad one is warned about and skipped."""
    path = Path(config_file)
    if not path.is_file():
        return []
    try:
        raw = ((json.loads(path.read_text()) or {}).get("train") or {}).get("pathTrailers") or []
    except (OSError, ValueError) as e:
        warn(f"cannot read {path}: {e}")
        return []
    if not isinstance(raw, list):
        warn(f"train.pathTrailers in {path} must be a list; no trailers added")
        return []
    classes = []
    for i, entry in enumerate(raw):
        try:
            name, pattern, template = str(entry["class"]), re.compile(entry["pattern"]), str(entry["template"])
        except (KeyError, TypeError, re.error) as e:
            warn(f"train.pathTrailers[{i}] ignored ({type(e).__name__}: {e})")
            continue
        classes.append((name, pattern, template))
    return classes


def members(repo, base, head):
    """(issue, member tip) for each member merge on the first-parent line of base..head, oldest first."""
    out = git(repo, "log", "--merges", "--first-parent", "--reverse", "--format=%H %P%x09%s", f"{base}..{head}")
    found = []
    for line in (out or "").splitlines():
        head_part, _, subject = line.partition("\t")
        m = MEMBER_SUBJECT.match(subject)
        shas = head_part.split()
        if m and len(shas) >= 3:
            found.append((m.group(1), shas[2]))
    return found


def render(template, values):
    try:
        return template.format_map(values)
    except (KeyError, IndexError, ValueError) as e:
        warn(f"template {template!r} not rendered ({type(e).__name__}: {e})")
        return None


def trailers(repo, base, head, classes):
    lines = []
    for issue, tip in members(repo, base, head):
        out = git(repo, "diff", "--name-only", "--no-renames", f"{base}...{tip}")
        if out is None:
            warn(f"member #{issue}: could not list its changed paths against {base[:10]}; no trailer for it")
            continue
        paths = out.splitlines()
        for name, pattern, template in classes:
            for path in paths:
                m = pattern.search(path)
                if not m:
                    continue
                line = render(template, {**m.groupdict(), "member": issue, "class": name, "path": path})
                if line and line not in lines:
                    lines.append(line)
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--base", required=True)
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--repo", default=".")
    ap.add_argument("--config", default=None, help="default: <repo>/.autocoder.json")
    args = ap.parse_args(argv)
    classes = load_classes(args.config or Path(args.repo) / ".autocoder.json")
    if not classes:
        return 0
    for line in trailers(args.repo, args.base, args.head, classes):
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
