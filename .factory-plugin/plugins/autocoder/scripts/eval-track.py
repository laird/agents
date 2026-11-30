#!/usr/bin/env python3
"""eval-track.py: record where an accepted harness change went after its eval decision (#440).

WHY THIS EXISTS:
  eval-decide.py records that a change was ACCEPTED on its evaluations. That is not the same as
  the change being merged, and a merged change does nothing until the harness that runs the
  workers is updated to a version that carries it. The week page (landing-report.py --week)
  follows each accepted change through those stages and then compares the target failure before
  and after the deployment. This writes the two rows it needs. Nothing infers them, because the
  merged commit can differ from the evaluated one (a rebase) and only the operator knows when a
  harness was rolled out.

  eval-track.py merged   --after SHA [--pr REF] [--sha MERGED_SHA] [--finding F] [--ts ISO] [--track PATH]
  eval-track.py deployed --sha SHA [--version V] [--ts ISO] [--track PATH]

  merged    the change eval-decide.py accepted as --after SHA landed as --sha (default: SHA itself),
            through the pull request --pr (a number or a URL).
  deployed  the harness at commit --sha (version --version) went live at --ts (default: now). Every
            accepted change whose merged commit that one contains counts as deployed by it.

OUTPUT: one JSON row appended to --track (default ${AUTOCODER_HARNESS_TRACK:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/harness-track.jsonl}) in one O_APPEND write, and
  printed. Exit 0, or 2 for a bad argument.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path


def default_track() -> Path:
    if os.environ.get("AUTOCODER_HARNESS_TRACK"):
        return Path(os.environ["AUTOCODER_HARNESS_TRACK"])
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return Path(state) / "autocoder" / "harness-track.jsonl"


def timestamp(value: str | None) -> str:
    if value is None:
        return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        d = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        raise argparse.ArgumentTypeError(f"not an ISO time: {value}")
    d = d if d.tzinfo else d.replace(tzinfo=timezone.utc)
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def append_row(path: Path, row: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, (json.dumps(row, separators=(",", ":")) + "\n").encode())
    finally:
        os.close(fd)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Record that an accepted harness change merged, or that a harness version deployed.")
    sub = p.add_subparsers(dest="event", required=True)
    m = sub.add_parser("merged", help="an accepted change landed")
    m.add_argument("--after", required=True, help="the sha eval-decide.py accepted (its --after)")
    m.add_argument("--pr", help="the pull request it landed through")
    m.add_argument("--sha", help="the commit it landed as (default: --after)")
    m.add_argument("--finding", help="the finding it was written against")
    d = sub.add_parser("deployed", help="a harness version went live")
    d.add_argument("--sha", required=True, help="the harness commit now running")
    d.add_argument("--version", help="the harness version name")
    for s in (m, d):
        s.add_argument("--ts", type=timestamp, default=None, help="when it happened (default: now)")
        s.add_argument("--track", type=Path, default=None, help="the ledger (default: $AUTOCODER_HARNESS_TRACK)")
    a = p.parse_args(argv)
    row = {"ts": a.ts or timestamp(None), "event": a.event}
    if a.event == "merged":
        row.update({"after": a.after, "sha": a.sha or a.after, "pr": a.pr, "finding": a.finding})
    else:
        row.update({"sha": a.sha, "version": a.version})
    append_row(a.track or default_track(), row)
    print(json.dumps(row))
    return 0


if __name__ == "__main__":
    sys.exit(main())
