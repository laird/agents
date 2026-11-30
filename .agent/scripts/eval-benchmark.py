#!/usr/bin/env python3
"""eval-benchmark.py: compare the self-improvement loop with a fixed harness and an equal-budget retry baseline (#437).

WHY THIS EXISTS:
  eval-decide.py and eval-confirm.py say whether one change was worth keeping. They do not say
  whether the loop beats the cheaper things a team could do instead: keep the harness as it is,
  or spend the same money re-running a failed fix. This puts the three side by side on one set of
  cases, under one worker, one grader and one set of settings, and reports success, regressions,
  cost and elapsed time per arm.

THE ARMS, all read from rows eval-run.py wrote under one --comparison id:
  fixed  the rows on the --fixed harness sha: one run per trial, the harness never changes.
  loop   the rows on the --loop sha (the harness the loop kept), one run per trial. Its cost and
         elapsed time also carry --loop-cost and --loop-elapsed: what the loop itself spent
         authoring cases and proposing changes to reach that sha.
  retry  the --fixed harness again, but a failed run is retried until a run passes or the trial's
         budget is spent. A trial's budget is the matching loop run's cost plus an even share of
         --loop-cost, so the retry arm may spend what the loop spent; --retry-attempts N sets the
         budget in runs instead. Retries are drawn from further --fixed rows of the same case, in
         ledger order: run eval-run.py on the fixed sha with a --repeat large enough to cover them.

  Each case runs as many trials as it has loop rows. The fixed arm uses the case's first that
  many fixed rows, and every retry chain starts at a fixed row the earlier chains did not use.

INPUT: the dev and held-out rows (--results, default ${AUTOCODER_EVAL_RESULTS:-
  ${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/eval-results.jsonl}) and the confirmation rows
  (--confirm-results, default ${AUTOCODER_EVAL_CONFIRM_RESULTS:-.../eval-confirm-results.jsonl}).
  Historical-failure cases are the dev and held-out splits; fresh cases are the confirm split.

HELD FIXED: every row of a split, on both shas, must carry the same settings (eval-run.py's
  `settings`, or `suite` for the confirm split) apart from the repeat count. A row with no such
  stamp, a split whose rows disagree, or a loop case with too few fixed rows makes the report
  inconclusive: nothing is compared.

OUTPUT: one line per arm and split, then a total per arm: runs passed, regressions (cases that
  passed fewer trials than under the fixed arm), cost and elapsed seconds. Cost is `-` when a run
  has no cost_usd. --json prints the report. Exit 0 when every arm was computed; 3 when the report
  is inconclusive or the retry arm could not be computed (the reason is printed).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

SPLITS = ("dev", "heldout", "confirm")
ARMS = ("fixed", "loop", "retry")


class Inconclusive(Exception):
    pass


def state_path(env_var: str, name: str) -> Path:
    if os.environ.get(env_var):
        return Path(os.environ[env_var])
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return Path(state) / "autocoder" / name


def read_rows(path: Path) -> list[dict]:
    if not path.exists():
        return []
    rows = []
    for line in path.read_text().splitlines():
        try:
            row = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(row, dict) and row.get("case") and row.get("split") in SPLITS:
            rows.append(row)
    return rows


def sha_of(row: dict) -> str:
    harness = row.get("harness")
    return str(harness.get("sha") or "") if isinstance(harness, dict) else ""


def held(row: dict):
    """The settings a row must share with every other row of its split, the repeat count left out."""
    stamp = row.get("suite") if row["split"] == "confirm" else row.get("settings")
    if not isinstance(stamp, dict):
        return None
    out = {k: v for k, v in stamp.items() if k != "repeat"}
    if isinstance(out.get("timeout"), float) and out["timeout"].is_integer():
        out["timeout"] = int(out["timeout"])
    return json.dumps(out, sort_keys=True)


def number(value) -> float | None:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def sides(rows: list[dict], fixed: str, loop: str, comparison: str | None) -> tuple[dict, dict]:
    """{split: {case: [rows in ledger order]}} for the fixed and the loop sha."""
    if fixed.startswith(loop) or loop.startswith(fixed):
        raise Inconclusive("--fixed and --loop name the same harness")
    out: tuple[dict, dict] = ({}, {})
    for row in rows:
        if comparison is not None and row.get("comparison") != comparison:
            continue
        sha = sha_of(row)
        side = 0 if sha.startswith(fixed) else 1 if sha.startswith(loop) else None
        if side is not None:
            out[side].setdefault(row["split"], {}).setdefault(str(row["case"]), []).append(row)
    if not out[1]:
        raise Inconclusive(f"no rows for the loop harness {loop}")
    for split in sorted(set(out[0]) | set(out[1])):
        stamps = {held(r) for side in out for runs in side.get(split, {}).values() for r in runs}
        if None in stamps:
            raise Inconclusive(f"{split} rows without a settings stamp: run eval-run.py with --comparison")
        if len(stamps) != 1:
            raise Inconclusive(f"{split} rows differ on worker, cases, grader or timeout")
    return out


def trial_budgets(loop_runs: list[dict], share: float, attempts: int | None):
    """One budget per trial: ('runs', N) or ('usd', cost of the loop run plus its share of the loop's cost)."""
    if attempts is not None:
        return [("runs", attempts)] * len(loop_runs)
    budgets = []
    for r in loop_runs:
        cost = number(r.get("cost_usd"))
        if cost is None:
            return None
        budgets.append(("usd", cost + share))
    return budgets


def retry_chain(pool: list[dict], start: int, budget) -> tuple[list[dict], bool]:
    """The fixed rows one trial spends, from pool[start], and whether one of them passed.
    The first run is always made; a retry follows a failure only while it fits the budget."""
    kind, limit = budget
    used, spent = [], 0.0
    i = start
    while True:
        # A spent budget ends the trial before the pool is consulted: the last fixed row
        # failing on the last allowed attempt is a failed trial, not a shortage of rows.
        if used and ((kind == "runs" and len(used) >= limit) or (kind == "usd" and spent >= limit - 1e-9)):
            return used, False
        if i >= len(pool):
            raise Inconclusive("retry")
        row = pool[i]
        cost = number(row.get("cost_usd"))
        if used and kind == "usd" and (cost is None or spent + cost > limit + 1e-9):
            return used, False
        used.append(row)
        spent += cost or 0.0
        if row.get("pass") is True:
            return used, True
        i += 1


def benchmark(rows: list[dict], fixed: str, loop: str, comparison: str | None, loop_cost: float,
              loop_elapsed: float, attempts: int | None) -> dict:
    fixed_side, loop_side = sides(rows, fixed, loop, comparison)
    total_trials = sum(len(runs) for cases in loop_side.values() for runs in cases.values())
    share = loop_cost / total_trials if total_trials else 0.0
    arms = {arm: {"splits": {}} for arm in ARMS}
    retry_problem = None
    for split, cases in sorted(loop_side.items()):
        per = {arm: {"runs": 0, "passes": 0, "regressions": [], "cost": 0.0, "costed": True, "elapsed": 0.0}
               for arm in ARMS}
        retry_split = True
        for case, loop_runs in sorted(cases.items()):
            pool = fixed_side.get(split, {}).get(case, [])
            trials = len(loop_runs)
            if len(pool) < trials:
                raise Inconclusive(f"{split} case {case} has {len(pool)} fixed run(s) for {trials} loop trial(s)")
            spent = {"fixed": pool[:trials], "loop": loop_runs}
            wins = {arm: sum(r.get("pass") is True for r in spent[arm]) for arm in ("fixed", "loop")}
            budgets = trial_budgets(loop_runs, share, attempts) if retry_problem is None else None
            if budgets is None and retry_problem is None:
                retry_problem = "a loop run has no cost_usd, so no budget can be matched: pass --retry-attempts"
            if budgets is not None:
                try:
                    chains, at = [], 0
                    for budget in budgets:
                        used, won = retry_chain(pool, at, budget)
                        chains.append((used, won))
                        at += len(used)
                    spent["retry"] = [r for used, _ in chains for r in used]
                    wins["retry"] = sum(won for _, won in chains)
                except Inconclusive:
                    retry_problem = (f"{split} case {case} needs more fixed runs for its retries: "
                                     "run eval-run.py on the fixed harness with a larger --repeat")
            if "retry" not in spent:
                retry_split = False
            for arm, used in spent.items():
                a = per[arm]
                a["runs"] += trials
                a["passes"] += wins[arm]
                if arm != "fixed" and wins[arm] < wins["fixed"]:
                    a["regressions"].append(case)
                costs = [number(r.get("cost_usd")) for r in used]
                a["costed"] = a["costed"] and None not in costs
                a["cost"] += sum(c or 0.0 for c in costs)
                a["elapsed"] += sum(number(r.get("duration_s")) or 0.0 for r in used)
        per["loop"]["cost"] += share * sum(len(r) for r in cases.values())
        for arm in ARMS:
            if arm == "retry" and not retry_split:
                continue
            a = per[arm]
            arms[arm]["splits"][split] = {"runs": a["runs"], "passes": a["passes"], "regressions": a["regressions"],
                                          "cost_usd": round(a["cost"], 4) if a["costed"] else None,
                                          "elapsed_s": round(a["elapsed"], 1)}
    for arm in ARMS:
        splits = arms[arm]["splits"].values()
        costs = [s["cost_usd"] for s in splits]
        arms[arm]["total"] = {"runs": sum(s["runs"] for s in splits), "passes": sum(s["passes"] for s in splits),
                              "regressions": sum(len(s["regressions"]) for s in splits),
                              "cost_usd": round(sum(costs), 4) if costs and None not in costs else None,
                              "elapsed_s": round(sum(s["elapsed_s"] for s in splits)
                                                 + (loop_elapsed if arm == "loop" else 0.0), 1)}
    if retry_problem:
        arms["retry"] = {"splits": {}, "total": None, "problem": retry_problem}
    return {"fixed": fixed, "loop": loop, "comparison": comparison, "loop_cost_usd": loop_cost,
            "loop_elapsed_s": loop_elapsed, "retry_budget": f"{attempts} runs" if attempts else "loop cost",
            "verdict": "incomplete" if retry_problem else "complete", "arms": arms}


def money(value) -> str:
    return "-" if value is None else f"${value:,.2f}"


def table(report: dict) -> str:
    lines = [f"{'ARM':<6}  {'SPLIT':<8}  {'PASSED':>9}  {'REGRESSED':>9}  {'COST':>9}  {'ELAPSED':>9}"]
    for arm in ARMS:
        a = report["arms"][arm]
        if a.get("problem"):
            lines.append(f"{arm:<6}  not computed: {a['problem']}")
            continue
        rows = [*a["splits"].items(), ("total", a["total"])]
        for split, s in rows:
            regressed = len(s["regressions"]) if isinstance(s["regressions"], list) else s["regressions"]
            lines.append(f"{arm:<6}  {split:<8}  {s['passes']:>4}/{s['runs']:<4}  {regressed:>9}  "
                         f"{money(s['cost_usd']):>9}  {s['elapsed_s']:>8.0f}s")
    regressions = [f"{arm} regressed in {split}: {', '.join(s['regressions'])}" for arm in ARMS
                   for split, s in report["arms"][arm]["splits"].items() if s["regressions"]]
    return "\n".join(lines + regressions)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    p.add_argument("--fixed", required=True, help="harness sha of the fixed arm (the baseline)")
    p.add_argument("--loop", required=True, help="harness sha the improvement loop kept")
    p.add_argument("--comparison", default=None, help="only rows eval-run stamped with this id")
    p.add_argument("--results", type=Path, default=state_path("AUTOCODER_EVAL_RESULTS", "eval-results.jsonl"))
    p.add_argument("--confirm-results", type=Path,
                   default=state_path("AUTOCODER_EVAL_CONFIRM_RESULTS", "eval-confirm-results.jsonl"))
    p.add_argument("--loop-cost", type=float, default=0.0, help="USD the loop spent reaching --loop")
    p.add_argument("--loop-elapsed", type=float, default=0.0, help="seconds the loop spent reaching --loop")
    p.add_argument("--retry-attempts", type=int, default=None, help="budget each retry trial in runs, not USD")
    p.add_argument("--json", action="store_true")
    args = p.parse_args(argv)
    if not args.fixed.strip() or not args.loop.strip():
        p.error("--fixed and --loop must name a harness sha")
    if args.retry_attempts is not None and args.retry_attempts < 1:
        p.error("--retry-attempts must be at least 1")
    if args.loop_cost < 0 or args.loop_elapsed < 0:
        p.error("--loop-cost and --loop-elapsed cannot be negative")
    rows = read_rows(args.results) + read_rows(args.confirm_results)
    try:
        report = benchmark(rows, args.fixed, args.loop, args.comparison, args.loop_cost, args.loop_elapsed,
                           args.retry_attempts)
    except Inconclusive as e:
        report = {"fixed": args.fixed, "loop": args.loop, "comparison": args.comparison,
                  "verdict": "inconclusive", "reason": str(e)}
    if args.json:
        print(json.dumps(report, indent=2))
    elif report["verdict"] == "inconclusive":
        print(f"inconclusive {report['reason']}")
    else:
        print(table(report))
    return 0 if report["verdict"] == "complete" else 3


if __name__ == "__main__":
    sys.exit(main())
