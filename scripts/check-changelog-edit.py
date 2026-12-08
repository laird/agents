#!/usr/bin/env python3
"""Fail when a branch edits a plugin's CHANGELOG.md by hand (#465).

An issue branch records its change in `<plugin>/changelog.d/<name>.md`; only the
release fold (`scripts/fold-changelog.py --release <version>`) writes CHANGELOG.md.
Every branch that appended to `## [Unreleased]` made it a merge hotspot, and the
README alone did not stop it, so this check does.

    python3 scripts/check-changelog-edit.py [--base origin/master] [--head HEAD]

It diffs HEAD against its merge base with <base>. Any added or removed line in a
`CHANGELOG.md` fails, unless the diff adds a dated version heading
(`## [4.73.0] - 2026-12-08`): that is the release fold. With no <base> to compare
against it passes and says so. Exit 0 pass, 1 hand edit, 2 usage.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys

RELEASE_HEADING = re.compile(r"^\+## \[\d+\.\d+\.\d+[^\]]*\] - \d{4}-\d{2}-\d{2}")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)


def changelog_edits(repo, base, head):
    """({path: [diff lines]}, note): the +/- lines per CHANGELOG.md between the merge base and head."""
    mb = git(repo, "merge-base", base, head)
    if mb.returncode != 0:
        return {}, f"no merge base with {base}; nothing to compare"
    d = git(repo, "diff", "--unified=0", "--no-color", mb.stdout.strip(), head, "--", "*CHANGELOG.md")
    edits, path = {}, None
    for ln in d.stdout.splitlines():
        if ln.startswith("+++ "):
            path = ln[6:] if ln.startswith("+++ b/") else None
            if path:
                edits.setdefault(path, [])
        elif ln.startswith("--- "):
            continue
        elif path and ln[:1] in "+-":
            edits[path].append(ln)
    return {p: v for p, v in edits.items() if v}, ""


def is_release_fold(edits):
    return any(RELEASE_HEADING.match(ln) for lines in edits.values() for ln in lines)


def remedy(path, base):
    plugin = path.rsplit("/", 1)[0] if "/" in path else "."
    return (f"  restore it:        git checkout {base} -- {path}\n"
            f"  record the change: add {plugin}/changelog.d/<short-name>.md, starting with a section heading\n"
            f"                     (### Added / Changed / Fixed ...) then the entry; format in {plugin}/changelog.d/README.md\n"
            f"  the release fold folds it into CHANGELOG.md: scripts/fold-changelog.py --release <version>")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--base", default="origin/master")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--repo", default=".")
    a = ap.parse_args(argv)
    if git(a.repo, "rev-parse", "--verify", "--quiet", a.base + "^{commit}").returncode != 0:
        print(f"check-changelog-edit: no {a.base} to compare against; skipped")
        return 0
    edits, note = changelog_edits(a.repo, a.base, a.head)
    if note:
        print(f"check-changelog-edit: {note}; skipped")
        return 0
    if not edits or is_release_fold(edits):
        print("check-changelog-edit: ok" + (" (release fold)" if edits else ""))
        return 0
    print("check-changelog-edit: FAIL: this branch edits CHANGELOG.md by hand. Branches never do (#465); the release fold writes it.", file=sys.stderr)
    for path, lines in edits.items():
        print(f"\n{path}: {len(lines)} changed line(s), first: {lines[0][:100]}", file=sys.stderr)
        print(remedy(path, a.base), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
