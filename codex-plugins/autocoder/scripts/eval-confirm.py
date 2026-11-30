#!/usr/bin/env python3
"""eval-confirm.py: check a selected harness change on the confirmation suite, apart from its selection (#438).

WHY THIS EXISTS:
  eval-decide.py keeps a change by its dev and held-out cases. Those cases come from the same
  findings, the same window of traces and the same repository the proposer studied, and a loop
  that selects on them again and again fits them. The confirmation suite is drawn from a later
  window or another repository and kept outside the proposer's workspace (eval-author.py, eval-run.py
  --split confirm). This reads its runs for the two harness shas and says whether the change holds
  up there. It never edits the selection decision: its verdict goes to its own ledger, with the
  suite version it was measured on and a pointer to the decision it confirms.

INPUT: the confirm rows eval-run.py --split confirm appends (--results, default
  ${AUTOCODER_EVAL_CONFIRM_RESULTS:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-confirm-results.jsonl}),
  split by `harness.sha` into --before and --after (a prefix matches); --comparison keeps only rows
  stamped with that id. The selection decision is the newest row of --decisions (eval-decide.py's
  ledger) for the same finding, shas and comparison.

THE RULE:
  inconclusive  a side has no rows; the rows of a side disagree on `suite`; the two sides differ on
                the suite version, its cases, the grader, the worker, the repeats or the timeout; or a
                suite case has fewer than --min-runs runs on a side, or different counts on the two.
  not-confirmed a confirmation case passed fewer runs after than before, or the pass rate fell.
  confirmed     anything else.

OUTPUT: `confirmed <detail>`, `not-confirmed <reason>` or `inconclusive <reason>` on stdout (--json
  prints the row); one row appended to --confirmations (default ${AUTOCODER_EVAL_CONFIRMATIONS:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-confirmations.jsonl}).
  Exit 0 confirmed, 1 not-confirmed, 3 inconclusive.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

_spec = importlib.util.spec_from_file_location("eval_decide", Path(__file__).resolve().parent / "eval-decide.py")
DECIDE = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(DECIDE)

SPLIT = "confirm"
EXIT = {"confirmed": 0, "not-confirmed": 1, "inconclusive": 3}
SUITE_KEYS = ("version", "cases", "grader", "worker", "repeat", "timeout")


def side_rows(rows: list[dict], sha: str, comparison: str | None) -> list[dict]:
    return [r for r in rows if r.get("split") == SPLIT and r.get("case") and DECIDE.row_sha(r).startswith(sha)
            and (comparison is None or r.get("comparison") == comparison)]


def side_suite(rows: list[dict]):
    """(suite, problem): the one `suite` every row of a side carries."""
    marks = {DECIDE._norm(r.get("suite")) if isinstance(r.get("suite"), dict) else None for r in rows}
    if None in marks:
        return None, "rows without a suite stamp"
    if len(marks) != 1:
        return None, "rows disagree on the suite"
    return rows[0]["suite"], None


def tally(rows: list[dict]) -> dict:
    cells: dict = {}
    for r in rows:
        cell = cells.setdefault(str(r["case"]), [0, 0])
        cell[0] += r.get("pass") is True
        cell[1] += 1
    return cells


def judge(before_rows: list[dict], after_rows: list[dict], min_runs: int) -> tuple[str, str, dict | None, dict]:
    """(verdict, reason, suite, per-case evidence)."""
    suites = {}
    for side, rows in (("before", before_rows), ("after", after_rows)):
        if not rows:
            return "inconclusive", f"no confirm run {side}", None, {}
        suite, problem = side_suite(rows)
        if problem:
            return "inconclusive", f"{side}: {problem}", None, {}
        suites[side] = suite
    differ = [k for k in SUITE_KEYS
              if DECIDE._norm(suites["before"].get(k)) != DECIDE._norm(suites["after"].get(k))]
    if differ:
        return "inconclusive", f"before and after differ on the suite's {', '.join(differ)}", None, {}
    suite = suites["before"]
    before, after = tally(before_rows), tally(after_rows)
    names = sorted(set(suite.get("cases") or []) | set(before) | set(after))
    cases = {c: {"before": before.get(c, [0, 0]), "after": after.get(c, [0, 0])} for c in names}
    short = [c for c, e in cases.items() if min(e["before"][1], e["after"][1]) < min_runs]
    if short:
        return "inconclusive", f"confirm case(s) with fewer than {min_runs} runs: {', '.join(short)}", suite, cases
    unmatched = [c for c, e in cases.items() if e["before"][1] != e["after"][1]]
    if unmatched:
        return "inconclusive", f"confirm case(s) with unmatched repeats: {', '.join(unmatched)}", suite, cases
    for e in cases.values():
        e["status"] = ("improved" if e["after"][0] > e["before"][0]
                       else "regressed" if e["after"][0] < e["before"][0] else "unchanged")
    tb = [sum(e["before"][0] for e in cases.values()), sum(e["before"][1] for e in cases.values())]
    ta = [sum(e["after"][0] for e in cases.values()), sum(e["after"][1] for e in cases.values())]
    regressed = [c for c, e in cases.items() if e["status"] == "regressed"]
    if regressed:
        return "not-confirmed", f"confirm case(s) regressed: {', '.join(regressed)}", suite, cases
    if ta[0] * tb[1] < tb[0] * ta[1]:
        return "not-confirmed", f"confirm pass rate fell ({DECIDE.fmt(tb, ta)})", suite, cases
    return "confirmed", f"confirm {DECIDE.fmt(tb, ta)} on suite {suite.get('version')}", suite, cases


def selection(path: Path, finding: str, before: str, after: str, comparison: str | None) -> dict | None:
    """The newest eval-decide.py row this confirmation answers, as a pointer, or None."""
    rows = [r for r in DECIDE.read_rows(path) if r.get("finding") == finding and r.get("before") == before
            and r.get("after") == after and (comparison is None or r.get("comparison") == comparison)]
    if not rows:
        return None
    last = rows[-1]
    return {"ts": last.get("ts"), "decision": last.get("decision"), "comparison": last.get("comparison")}


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Confirm a selected harness change on the confirmation suite.")
    p.add_argument("--finding", required=True, help="the finding the change was written against")
    p.add_argument("--before", required=True, help="harness sha of the baseline")
    p.add_argument("--after", required=True, help="harness sha of the change")
    p.add_argument("--comparison", default=None, help="only rows eval-run stamped with this id")
    p.add_argument("--results", type=Path,
                   default=DECIDE.state_path("AUTOCODER_EVAL_CONFIRM_RESULTS", "eval-confirm-results.jsonl"))
    p.add_argument("--decisions", type=Path, default=DECIDE.state_path("AUTOCODER_EVAL_DECISIONS", "eval-decisions.jsonl"))
    p.add_argument("--confirmations", type=Path,
                   default=DECIDE.state_path("AUTOCODER_EVAL_CONFIRMATIONS", "eval-confirmations.jsonl"))
    p.add_argument("--min-runs", type=int, default=2, help="runs each confirm case needs on each sha (default 2)")
    p.add_argument("--json", action="store_true", help="print the confirmation row instead of the verdict line")
    args = p.parse_args(argv)
    if args.min_runs < 1:
        p.error("--min-runs must be at least 1")

    rows = DECIDE.read_rows(args.results)
    verdict, reason, suite, cases = judge(side_rows(rows, args.before, args.comparison),
                                          side_rows(rows, args.after, args.comparison), args.min_runs)
    row = {
        "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "finding": args.finding, "comparison": args.comparison, "before": args.before, "after": args.after,
        "suite": suite, "cases": cases,
        "selection": selection(args.decisions, args.finding, args.before, args.after, args.comparison),
        "confirmation": verdict, "confirmed": verdict == "confirmed", "reason": reason,
    }
    DECIDE.append_row(args.confirmations, row)
    print(json.dumps(row, indent=2) if args.json else f"{verdict} {reason}")
    return EXIT[verdict]


if __name__ == "__main__":
    sys.exit(main())
