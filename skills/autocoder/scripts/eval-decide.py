#!/usr/bin/env python3
"""eval-decide.py: keep or drop one harness change by its evaluation results (#395, slice 4).

WHY THIS EXISTS:
  A harness change is written against the dev cases of one finding. A change that fixes those cases
  and breaks behaviour elsewhere looks like progress when only the dev pass rate is read, so the
  held-out cases the proposer never saw decide too. Making that call by eye invites reading the
  numbers the way one hopes; this states the rule once and records every decision, so the week page
  can count what the loop kept and what it threw away.

INPUT: the result rows eval-run.py appends (--results, default ${AUTOCODER_EVAL_RESULTS:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-results.jsonl}), split by `harness.sha`
  into the rows of --before and of --after (a given sha matches a row whose sha starts with it).
  --comparison keeps only rows stamped with that id, so a later run that reused the same sha
  cannot move this verdict (#434).

THE RULE, per split (dev, heldout), on pass rates:
  inconclusive  a split has no rows on either sha, or a case has fewer than --min-runs rows on
                either sha (a case run on one sha only has 0 on the other); or the two sides
                disagree on settings (case manifest, grader, worker, planned repeats); or a
                case's repeat counts do not match, or both sides have mixed outcomes for a case.
                Never accept on that.
  reject        an individual held-out case regresses, even when aggregate rates improve.
  accept        the dev pass rate rose, and the held-out pass rate did not fall (and rose, when
                it was below 1); or both pass rates are unchanged and the mean tool_calls of the
                rows that carry it fell.
  reject        anything else, with the reason.

REJECTED PROPOSALS (#439): a rejected change is usually never pushed, and its worktree is removed,
  so the decision row is the only record of what was tried. Every row names the candidate
  (`candidate.sha`) and the evidence it was judged on (`evidence`: the results ledger and, per run
  of either sha, the case, split, verdict, kept root and that root's traces.jsonl). With --harness
  (a git checkout holding both shas) a reject also writes the candidate's commits as a patch
  (`git format-patch --stdout before..after`) under --archive (default ${AUTOCODER_EVAL_ARCHIVE:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-rejected}) and records its path and sha256 in
  `candidate.patch`, with `candidate.sha` resolved to the full sha. An archive that fails (no such
  commit, git missing, a full or read-only disk) records `{path: null, error}`; the row is still
  written and the verdict stands. analyze-traces.py reads these rows back as the finding's `attempts`.

OUTPUT: `accept`, `reject <reason>` or `inconclusive <reason>` on stdout (--json prints the
  decision row instead); one row appended to --decisions (default ${AUTOCODER_EVAL_DECISIONS:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-decisions.jsonl}) in one O_APPEND write.
  Exit 0 on accept, 1 on reject, 3 on inconclusive.

COST (#441): the row's `cost` is {proposal, before, after}. before and after hold, per split, the
  totals of the comparison's rows on that sha (eval-cost.py: cost_usd, tokens, tool_calls and
  elapsed_s, each {total, measured, missing}). proposal is what making the change cost, apart from
  running it: --proposal-cost USD, --proposal-tokens N, --proposal-tool-calls N and
  --proposal-elapsed S, each null when not given, never 0. Without --json the totals go to stderr
  after the verdict, one line per side and one for the proposal; the cost never changes the verdict.
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import math
import os
import re
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

_spec = importlib.util.spec_from_file_location("eval_cost", Path(__file__).resolve().parent / "eval-cost.py")
COST = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(COST)

SPLITS = ("dev", "heldout")
EXIT = {"accept": 0, "reject": 1, "inconclusive": 3}


def state_path(env_var: str, name: str) -> Path:
    if os.environ.get(env_var):
        return Path(os.environ[env_var])
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return Path(state) / "autocoder" / name


def read_rows(path: Path) -> list[dict]:
    try:
        lines = path.read_text(errors="replace").splitlines()
    except OSError:
        return []
    rows, malformed = [], 0
    for line in lines:
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            malformed += 1
            continue
        if isinstance(row, dict):
            rows.append(row)
        else:
            malformed += 1
    if malformed:
        print(f"eval-decide: skipped {malformed} malformed line(s) in {path}", file=sys.stderr)
    return rows


def row_sha(row: dict) -> str:
    harness = row.get("harness")
    return str(harness.get("sha") or "") if isinstance(harness, dict) else ""


def selected(row: dict, sha: str, comparison: str | None, split: str | None = None) -> bool:
    if comparison is not None and row.get("comparison") != comparison:
        return False
    if not row_sha(row).startswith(sha) or row.get("split") not in SPLITS or not row.get("case"):
        return False
    return split is None or row.get("split") == split


def tally(rows: list[dict], sha: str, comparison: str | None = None) -> tuple[dict, list[float]]:
    """({split: {case: [passes, runs]}}, the tool_calls of the rows that carry it) for one sha."""
    by_split: dict = {s: defaultdict(lambda: [0, 0]) for s in SPLITS}
    calls = []
    for row in rows:
        if not selected(row, sha, comparison):
            continue
        cell = by_split[row["split"]][str(row["case"])]
        cell[0] += row.get("pass") is True
        cell[1] += 1
        if isinstance(row.get("tool_calls"), (int, float)):
            calls.append(float(row["tool_calls"]))
    return by_split, calls


def totals(cases: dict) -> list[int]:
    return [sum(c[0] for c in cases.values()), sum(c[1] for c in cases.values())]


def mean(values: list[float]) -> float | None:
    return sum(values) / len(values) if values else None


def rate(pair: list[int]) -> float:
    return pair[0] / pair[1]


def fmt(before: list[int], after: list[int]) -> str:
    return f"{before[0]}/{before[1]} -> {after[0]}/{after[1]}"


def decide(before: dict, after: dict, mean_b: float | None, mean_a: float | None, min_runs: int) -> tuple[str, str]:
    """(decision, reason) from the per-case tallies of the two shas."""
    for split in SPLITS:
        cases = sorted(set(before[split]) | set(after[split]))
        if not cases:
            return "inconclusive", f"no {split} case was run"
        for side, tallies in (("before", before), ("after", after)):
            short = [c for c in cases if tallies[split].get(c, [0, 0])[1] < min_runs]
            if short:
                return "inconclusive", f"{split} case(s) with fewer than {min_runs} runs {side}: {', '.join(short)}"
        unmatched = [c for c in cases
                     if before[split].get(c, [0, 0])[1] != after[split].get(c, [0, 0])[1]]
        if unmatched:
            detail = ", ".join(
                f"{c} ({before[split].get(c, [0, 0])[1]} vs {after[split].get(c, [0, 0])[1]})"
                for c in unmatched)
            return "inconclusive", f"{split} case(s) with unmatched repeats: {detail}"
    dev_b, dev_a = totals(before["dev"]), totals(after["dev"])
    ho_b, ho_a = totals(before["heldout"]), totals(after["heldout"])
    if rate(dev_a) == rate(dev_b) and rate(ho_a) == rate(ho_b):
        if mean_b is None or mean_a is None:
            return "reject", f"pass rates unchanged (dev {fmt(dev_b, dev_a)}, heldout {fmt(ho_b, ho_a)}) and tool calls not recorded"
        if mean_a < mean_b:
            return "accept", f"pass rates unchanged; mean tool calls fell {mean_b:.1f} -> {mean_a:.1f}"
        return "reject", f"pass rates unchanged and mean tool calls did not fall ({mean_b:.1f} -> {mean_a:.1f})"
    if rate(dev_a) <= rate(dev_b):
        return "reject", f"dev pass rate did not rise ({fmt(dev_b, dev_a)})"
    if rate(ho_a) < rate(ho_b):
        return "reject", f"heldout pass rate fell ({fmt(ho_b, ho_a)})"
    if rate(ho_b) < 1 and rate(ho_a) == rate(ho_b):
        return "reject", f"heldout pass rate did not rise from below 1 ({fmt(ho_b, ho_a)})"
    return "accept", f"dev {fmt(dev_b, dev_a)}, heldout {fmt(ho_b, ho_a)}"


def _canon(value):
    """Ints and whole floats compare equal: argparse leaves the default timeout as an int and a passed one as a float."""
    if isinstance(value, dict):
        return {k: _canon(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_canon(v) for v in value]
    if isinstance(value, float) and value.is_integer():
        return int(value)
    return value


def _norm(value) -> str:
    canon = _canon(value)
    return json.dumps(canon, sort_keys=True) if isinstance(canon, dict) else str(canon)


def uniform(rows: list[dict], key: str):
    """(value, ok). value is None when no row carries key. ok is False when the carried values differ."""
    if not rows:
        return None, True
    seen: list = []
    for row in rows:
        value = row.get(key)
        marker = None if value is None else _norm(value)
        if marker not in seen:
            seen.append(marker)
    present = [m for m in seen if m is not None]
    if not present:
        return None, True
    if len(present) != 1 or len(seen) != 1:
        return None, False
    for row in rows:
        if row.get(key) is not None:
            return row[key], True
    return None, True


def belonging(rows: list[dict], sha: str, comparison: str | None, split: str | None = None) -> list[dict]:
    return [row for row in rows if selected(row, sha, comparison, split)]


def alignment_problem(rows: list[dict], before_sha: str, after_sha: str, comparison: str | None) -> str | None:
    """Why the two sides are not one comparison, or None when they are.

    Untagged rows (no settings) stay comparable: that is every ledger written before #434.
    A stamped comparison must agree, per split, on the settings eval-run recorded.
    """
    if comparison is None and not any(isinstance(row.get("settings"), dict) for row in rows):
        return None
    for split in SPLITS:
        before_rows = belonging(rows, before_sha, comparison, split)
        after_rows = belonging(rows, after_sha, comparison, split)
        # A side with no rows is a missing case. decide() names it; it is not a settings mismatch.
        if not before_rows or not after_rows:
            continue
        for side, side_rows in (("before", before_rows), ("after", after_rows)):
            _value, ok = uniform(side_rows, "settings")
            if not ok:
                return f"{side} {split} rows disagree on settings"
        before, _ = uniform(before_rows, "settings")
        after, _ = uniform(after_rows, "settings")
        if before is None and after is None:
            continue
        if before is None or after is None or _norm(before) != _norm(after):
            return f"different {split} settings between before and after"
    return None


def planned_repeat(settings) -> int | None:
    if not isinstance(settings, dict):
        return None
    value = settings.get("repeat")
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if isinstance(value, float) and not value.is_integer():
        return None
    return int(value)


def plan_problem(rows: list[dict], before_sha: str, after_sha: str, comparison: str | None,
                 before: dict, after: dict) -> str | None:
    """Inconclusive when a side's runs do not match the repeat count its settings record.

    A second batch under the same comparison id pools into the rate. Counts that differ
    between the two sides are left to decide(), which names them as unmatched repeats.
    """
    tallies = {"before": before, "after": after}
    shas = {"before": before_sha, "after": after_sha}
    for split in SPLITS:
        for side in ("before", "after"):
            settings, ok = uniform(belonging(rows, shas[side], comparison, split), "settings")
            planned = planned_repeat(settings) if ok else None
            if planned is None:
                continue
            bad = [f"{case} ({pair[1]} vs planned {planned})"
                   for case, pair in sorted(tallies[side][split].items()) if pair[1] != planned]
            if bad:
                return f"{split} case(s) whose runs do not match the planned repeats {side}: {', '.join(bad)}"
    return None


def side_field(rows: list[dict], sha: str, comparison: str | None, key: str, split: str | None = None):
    value, ok = uniform(belonging(rows, sha, comparison, split), key)
    return value if ok else None


def repeat_counts(tallies: dict) -> dict:
    return {split: {case: pair[1] for case, pair in sorted(cases.items())} for split, cases in tallies.items()}


def compare_cases(before, after, min_runs):
    """Keep the counts and direction even when the repeats leave the comparison uncertain."""
    cases = {split: {} for split in SPLITS}
    for split in SPLITS:
        for case in sorted(before[split].keys() | after[split].keys()):
            b = before[split].get(case, [0, 0])
            a = after[split].get(case, [0, 0])
            status = "insufficient"
            conflicting = False
            if b[1] == a[1] and b[1] >= min_runs:
                status = "improved" if a[0] > b[0] else "regressed" if a[0] < b[0] else "unchanged"
                conflicting = 0 < b[0] < b[1] and 0 < a[0] < a[1]
            evidence = {"before": b, "after": a, "status": status}
            if conflicting:
                evidence["conflicting"] = True
            cases[split][case] = evidence
    return cases


def evidence(rows: list[dict], shas: dict[str, str], comparison: str | None, results: Path) -> dict:
    """Where the verdict's runs live: one entry per result row of either side, in ledger order.
    A kept root (a failing run, or any run under --keep) holds that run's traces.jsonl."""
    runs = []
    for row in rows:
        for side, sha in shas.items():
            if selected(row, sha, comparison):
                root = row.get("root")
                runs.append({"side": side, "split": row["split"], "case": str(row["case"]),
                             "repeat": row.get("repeat"), "ts": row.get("ts"), "pass": row.get("pass") is True,
                             "root": root, "traces": str(Path(root) / "traces.jsonl") if root else None})
                break
    return {"results": str(results), "runs": runs}


def resolve_sha(harness: Path, rev: str) -> str | None:
    """The full commit sha `rev` names in the harness checkout, or None."""
    if not rev or rev.startswith("-"):
        return None
    try:
        r = subprocess.run(["git", "-C", str(harness), "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"],
                           capture_output=True, text=True)
    except OSError:
        return None
    if r.returncode != 0:
        return None
    return r.stdout.strip() or None


def archive_patch(harness: Path, before: str, after: str, archive: Path, finding: str,
                  comparison: str | None) -> dict:
    """Write the candidate's commits as a patch; {path, sha256}, or {path: None, error}.
    Never raises: the decision row is the audit record and must be written whatever happens here."""
    full_before, full_after = resolve_sha(harness, before), resolve_sha(harness, after)
    if not full_before or not full_after:
        missing = before if not full_before else after
        return {"path": None, "error": f"{harness} has no commit {missing}"}
    try:
        r = subprocess.run(["git", "-C", str(harness), "format-patch", "--stdout", f"{full_before}..{full_after}"],
                           capture_output=True)
        if r.returncode != 0 or not r.stdout:
            why = r.stderr.decode(errors="replace").strip() or f"no commits in {before}..{after}"
            return {"path": None, "error": why.splitlines()[-1]}
        # The readable part can collide (a/b and a_b), so a digest of the exact names keeps rows apart.
        tag = hashlib.sha256(f"{finding}\0{comparison or ''}".encode()).hexdigest()[:8]
        name = f"{re.sub(r'[^A-Za-z0-9._-]+', '_', finding)[:80]}-{full_after[:12]}-{tag}.patch"
        archive.mkdir(parents=True, exist_ok=True)
        path = archive / name
        path.write_bytes(r.stdout)
    except OSError as e:
        return {"path": None, "error": f"{type(e).__name__}: {e}"}
    return {"path": str(path), "sha256": hashlib.sha256(r.stdout).hexdigest(), "sha": full_after}


def spent(rows: list[dict], before_sha: str, after_sha: str, comparison: str | None, proposal: dict) -> dict:
    """What the proposal and each side's runs cost (#441); a figure no row measured stays null."""
    return {"proposal": proposal,
            **{side: {split: COST.totals(belonging(rows, sha, comparison, split)) for split in SPLITS}
               for side, sha in (("before", before_sha), ("after", after_sha))}}


def cost_lines(cost: dict) -> list[str]:
    lines = [f"{side} {split} runs spent: {COST.fmt(cost[side][split])}"
             for side in ("before", "after") for split in SPLITS]
    labels = {"cost_usd": "cost", "tokens": "tokens", "tool_calls": "tool calls", "elapsed_s": "elapsed"}
    shown = {"cost_usd": "${:.4f}", "elapsed_s": "{:.0f}s", "tokens": "{:.0f}", "tool_calls": "{:.0f}"}
    lines.append("proposal spent: " + ", ".join(
        f"{labels[m]} " + ("not measured" if v is None else shown[m].format(v))
        for m, v in cost["proposal"].items()))
    return lines


def append_row(path: Path, row: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)
    try:
        os.write(fd, (json.dumps(row, separators=(",", ":")) + "\n").encode())
    finally:
        os.close(fd)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Accept, reject or call inconclusive one harness change by its eval results.")
    p.add_argument("--finding", required=True, help="the finding (id[:key]) or case the change was written against")
    p.add_argument("--before", required=True, help="harness sha of the baseline")
    p.add_argument("--after", required=True, help="harness sha of the change")
    p.add_argument("--comparison", default=None, help="only rows eval-run stamped with this id")
    p.add_argument("--results", type=Path, default=state_path("AUTOCODER_EVAL_RESULTS", "eval-results.jsonl"))
    p.add_argument("--decisions", type=Path, default=state_path("AUTOCODER_EVAL_DECISIONS", "eval-decisions.jsonl"))
    p.add_argument("--min-runs", type=int, default=2, help="runs each case needs on each sha (default 2)")
    p.add_argument("--json", action="store_true", help="print the decision row instead of the verdict line")
    p.add_argument("--harness", type=Path, default=None,
                   help="git checkout holding both shas; a reject archives the candidate's patch from it")
    p.add_argument("--archive", type=Path, default=state_path("AUTOCODER_EVAL_ARCHIVE", "eval-rejected"),
                   help="directory for rejected candidates' patches")
    for flag, kind, what in (("--proposal-cost", float, "USD"), ("--proposal-tokens", int, "tokens"),
                             ("--proposal-tool-calls", int, "tool calls"), ("--proposal-elapsed", float, "seconds")):
        p.add_argument(flag, type=kind, default=None, metavar=what.split()[0].upper(),
                       help=f"{what} spent making the proposal; leave it out when not measured (#441)")
    args = p.parse_args(argv)
    if args.min_runs < 1:
        p.error("--min-runs must be at least 1")
    for flag in ("proposal_cost", "proposal_tokens", "proposal_tool_calls", "proposal_elapsed"):
        value = getattr(args, flag)
        if value is not None and (not math.isfinite(value) or value < 0):
            p.error(f"--{flag.replace('_', '-')} must be a finite number, not negative")

    rows = read_rows(args.results)
    before, calls_before = tally(rows, args.before, args.comparison)
    after, calls_after = tally(rows, args.after, args.comparison)
    calls = {"before": mean(calls_before), "after": mean(calls_after)}
    problem = alignment_problem(rows, args.before, args.after, args.comparison)
    if problem:
        decision, reason = "inconclusive", problem
    else:
        decision, reason = decide(before, after, calls["before"], calls["after"], args.min_runs)
        if decision != "inconclusive":
            planned = plan_problem(rows, args.before, args.after, args.comparison, before, after)
            if planned:
                decision, reason = "inconclusive", planned
    cases = compare_cases(before, after, args.min_runs)
    protected = [case for case, item in cases["heldout"].items() if item["status"] == "regressed"]
    conflicting = [f"{split}/{case}" for split in SPLITS for case, item in cases[split].items()
                   if item.get("conflicting")]
    if decision != "inconclusive":
        if conflicting:
            decision, reason = "inconclusive", "conflicting repeat outcomes: " + ", ".join(conflicting)
        elif protected and decision == "accept":
            decision, reason = "reject", "protected heldout case(s) regressed: " + ", ".join(protected)
    row = {
        "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "finding": args.finding, "comparison": args.comparison,
        "before": args.before, "after": args.after,
        **{split: {"before": totals(before[split]), "after": totals(after[split])} for split in SPLITS},
        "manifest": {side: {split: side_field(rows, sha, args.comparison, "manifest", split) for split in SPLITS}
                     for side, sha in (("before", args.before), ("after", args.after))},
        "grader": {side: side_field(rows, sha, args.comparison, "grader")
                   for side, sha in (("before", args.before), ("after", args.after))},
        "worker": {side: side_field(rows, sha, args.comparison, "worker")
                   for side, sha in (("before", args.before), ("after", args.after))},
        "settings": {side: {split: side_field(rows, sha, args.comparison, "settings", split) for split in SPLITS}
                     for side, sha in (("before", args.before), ("after", args.after))},
        "repeats": {"before": repeat_counts(before), "after": repeat_counts(after)},
        "cases": cases, "protected_regressions": protected,
        "tool_calls": calls,
        "cost": spent(rows, args.before, args.after, args.comparison,
                      COST.proposal(args.proposal_cost, args.proposal_tokens, args.proposal_tool_calls,
                                    args.proposal_elapsed)),
        "decision": decision, "accepted": decision == "accept", "reason": reason,
        "candidate": {"sha": args.after, "patch": None},
        "evidence": evidence(rows, {"before": args.before, "after": args.after}, args.comparison, args.results),
    }
    if decision == "reject":
        if args.harness is None:
            print("eval-decide: no --harness, so the rejected candidate's patch is not archived", file=sys.stderr)
        else:
            patch = archive_patch(args.harness, args.before, args.after, args.archive, args.finding, args.comparison)
            if patch.get("sha"):
                row["candidate"]["sha"] = patch.pop("sha")
            row["candidate"]["patch"] = patch
            if row["candidate"]["patch"].get("error"):
                print(f"eval-decide: could not archive the candidate's patch: {row['candidate']['patch']['error']}",
                      file=sys.stderr)
    append_row(args.decisions, row)
    print(json.dumps(row, indent=2) if args.json else ("accept" if decision == "accept" else f"{decision} {reason}"))
    if not args.json:
        print("\n".join(cost_lines(row["cost"])), file=sys.stderr)
    return EXIT[decision]


if __name__ == "__main__":
    sys.exit(main())
