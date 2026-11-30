#!/usr/bin/env python3
"""Fold changelog fragments into a plugin's CHANGELOG.md (#465).

Issue branches never edit CHANGELOG.md: every branch appending to the same
`## [Unreleased]` section made it a merge hotspot. Each change instead adds one
fragment, `<plugin>/changelog.d/<issue>.md`, holding Keep a Changelog section
headings (`### Added`, `### Fixed`, ...) with the entries under them. The
release step runs this script, which is the only writer of CHANGELOG.md:

    python3 scripts/fold-changelog.py --release 4.73.0      # at a version bump
    python3 scripts/fold-changelog.py                       # fold into Unreleased only
    python3 scripts/fold-changelog.py --dry-run             # print, change nothing

Fragments are folded in issue-number order, each entry under its section in
`## [Unreleased]` (a missing section is added in Keep a Changelog order) after
the entries already there. `--release` then turns that section into
`## [VERSION] - DATE` and opens a new, empty `## [Unreleased]` above it. The
folded fragments are deleted; `README.md` in the fragment directory is not a
fragment and stays.
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PLUGIN = ROOT / "plugins" / "autocoder"
ORDER = ["Added", "Changed", "Deprecated", "Removed", "Fixed", "Security"]
UNRELEASED = "## [Unreleased]"


class FoldError(Exception):
    pass


def fragment_key(path: Path):
    m = re.match(r"(\d+)", path.stem)
    return (0, int(m.group(1)), path.name) if m else (1, 0, path.name)


def fragments(directory: Path) -> list[Path]:
    if not directory.is_dir():
        return []
    return sorted((p for p in directory.glob("*.md") if p.name != "README.md"), key=fragment_key)


FENCE = re.compile(r"\s*(`{3,}|~{3,})(.*)$")


def outside_fences(lines: list[str], source: str):
    """Yield (line, is_markdown_structure): False for lines inside a fenced code block.

    A fence closes only on a run of the same character at least as long as the one that
    opened it, with nothing after it, so a ``` line inside a ```` block stays content.
    An unclosed fence is an error: it would swallow every heading after it.
    """
    fence = None
    for line in lines:
        m = FENCE.match(line)
        if fence is None and m:
            fence = m.group(1)
            yield line, False
        elif fence is not None and m and m.group(1)[0] == fence[0] \
                and len(m.group(1)) >= len(fence) and not m.group(2).strip():
            fence = None
            yield line, False
        else:
            yield line, fence is None
    if fence is not None:
        raise FoldError(f"{source}: unclosed code fence ({fence})")


def parse_sections(lines: list[str], source: str) -> list[tuple[str, list[str]]]:
    """Split `### Heading` blocks; text before the first heading is an error."""
    sections: list[tuple[str, list[str]]] = []
    for line, structural in outside_fences(lines, source):
        m = re.match(r"###\s+(.+?)\s*$", line) if structural else None
        if m:
            sections.append((m.group(1), []))
        elif sections:
            sections[-1][1].append(line)
        elif line.strip():
            raise FoldError(f"{source}: text before the first '### <Section>' heading: {line.strip()!r}")
    for name, _ in sections:
        if name not in ORDER:
            raise FoldError(f"{source}: unknown section '### {name}' (use one of {', '.join(ORDER)})")
    return [(name, trim(body)) for name, body in sections]


def trim(body: list[str]) -> list[str]:
    while body and not body[0].strip():
        body = body[1:]
    while body and not body[-1].strip():
        body = body[:-1]
    return body


def fold(changelog: str, frags: list[tuple[str, str]], release: str | None = None, date: str | None = None) -> str:
    lines = changelog.splitlines()
    try:
        start = lines.index(UNRELEASED)
    except ValueError:
        raise FoldError(f"CHANGELOG.md has no '{UNRELEASED}' heading") from None
    rest = list(outside_fences(lines[start + 1:], "CHANGELOG.md"))
    end = next((start + 1 + i for i, (line, structural) in enumerate(rest)
                if structural and line.startswith("## ")), len(lines))

    merged: dict[str, list[str]] = {}
    for name, body in parse_sections(lines[start + 1:end], "CHANGELOG.md [Unreleased]"):
        merged.setdefault(name, []).extend(body)
    for source, text in frags:
        parsed = parse_sections(text.splitlines(), source)
        if not any(body for _, body in parsed):
            raise FoldError(f"{source}: no entries under any '### <Section>' heading")
        for name, body in parsed:
            if not body:
                continue
            bucket = merged.setdefault(name, [])
            if bucket:
                bucket.append("")
            bucket.extend(body)

    out: list[str] = []
    for name in ORDER:
        if merged.get(name):
            out += ["", f"### {name}", "", *merged[name]]
    if release and not out:
        raise FoldError(f"nothing to release as {release}: Unreleased is empty and there are no fragments")
    if release and any(line.startswith(f"## [{release}]") for line in lines):
        raise FoldError(f"CHANGELOG.md already has a '## [{release}]' section")
    heading = UNRELEASED
    if release:
        heading = f"## [{release}] - {date or dt.date.today().isoformat()}"
    section = [heading, *out, ""]
    if release:
        section = [UNRELEASED, "", *section]
    return "\n".join(lines[:start] + section + lines[end:]) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--plugin-dir", type=Path, default=DEFAULT_PLUGIN,
                    help="plugin directory holding CHANGELOG.md and changelog.d/ (default: plugins/autocoder)")
    ap.add_argument("--release", metavar="VERSION", help="close Unreleased as this version and open a new one")
    ap.add_argument("--date", help="release date, YYYY-MM-DD (default: today)")
    ap.add_argument("--dry-run", action="store_true", help="print the folded CHANGELOG.md and change nothing")
    args = ap.parse_args(argv)
    if args.release and not re.fullmatch(r"\d+\.\d+\.\d+", args.release):
        ap.error(f"--release wants MAJOR.MINOR.PATCH, got {args.release!r}")

    changelog = args.plugin_dir / "CHANGELOG.md"
    paths = fragments(args.plugin_dir / "changelog.d")
    try:
        result = fold(changelog.read_text(), [(str(p), p.read_text()) for p in paths], args.release, args.date)
    except (FoldError, OSError) as e:
        print(f"fold-changelog: {e}", file=sys.stderr)
        return 1
    if args.dry_run:
        sys.stdout.write(result)
        return 0
    tmp = changelog.with_name(changelog.name + ".fold-tmp")
    try:
        tmp.write_text(result)
        os.replace(tmp, changelog)  # all or nothing: a crash never leaves a half-written changelog
    except OSError as e:
        tmp.unlink(missing_ok=True)
        print(f"fold-changelog: could not write {changelog}: {e}", file=sys.stderr)
        return 1
    stuck = []
    for p in paths:
        try:
            p.unlink()
        except OSError as e:
            stuck.append(f"{p} ({e.strerror})")
    if stuck:
        print("fold-changelog: CHANGELOG.md is folded but these fragments could not be deleted;"
              " delete them by hand or a re-run folds them twice: " + ", ".join(stuck), file=sys.stderr)
        return 1
    print(f"fold-changelog: folded {len(paths)} fragment(s) into {changelog}"
          + (f" as {args.release}" if args.release else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
