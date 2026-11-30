"""eval-benchmark.py (#437): the loop against a fixed harness and an equal-budget retry baseline."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "plugins" / "autocoder" / "scripts" / "eval-benchmark.py"
FIXED, LOOP = "aaaa1111", "bbbb2222"
SETTINGS = {"manifest": "m1", "grader": "g1", "worker": "claude -p", "repeat": 2, "timeout": 3600}
SUITE = {"version": "s1", "cases": ["c-confirm"], "grader": "g2", "worker": "claude -p", "repeat": 2,
         "timeout": 3600.0}


def row(sha, split, case, passed, cost=0.5, duration=60.0, comparison="cmp", **over):
    r = {"case": case, "split": split, "pass": passed, "cost_usd": cost, "duration_s": duration,
         "harness": {"sha": sha}, "comparison": comparison}
    if split == "confirm":
        r["suite"] = dict(SUITE)
    else:
        r["settings"] = dict(SETTINGS)
    r.update(over)
    return r


def write(path: Path, rows):
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    return path


def bench(tmp_path, rows, *extra, confirm_rows=()):
    results = write(tmp_path / "results.jsonl", rows)
    confirm = write(tmp_path / "confirm.jsonl", confirm_rows)
    r = subprocess.run([sys.executable, str(SCRIPT), "--fixed", FIXED, "--loop", LOOP, "--comparison", "cmp",
                        "--results", str(results), "--confirm-results", str(confirm), "--json", *extra],
                       capture_output=True, text=True)
    return r.returncode, json.loads(r.stdout)


def standard():
    """case a: fixed fails then passes, loop passes twice. case h: both arms pass both trials."""
    return [row(FIXED, "dev", "a", False), row(FIXED, "dev", "a", True), row(FIXED, "dev", "a", True),
            row(FIXED, "dev", "a", True),
            row(LOOP, "dev", "a", True), row(LOOP, "dev", "a", True),
            row(FIXED, "heldout", "h", True), row(FIXED, "heldout", "h", True),
            row(LOOP, "heldout", "h", True), row(LOOP, "heldout", "h", True)]


def test_each_arm_reports_success_regressions_cost_and_elapsed(tmp_path):
    code, report = bench(tmp_path, standard(), "--loop-cost", "2", "--loop-elapsed", "300")
    assert code == 0 and report["verdict"] == "complete"
    fixed, loop, retry = (report["arms"][a] for a in ("fixed", "loop", "retry"))
    assert fixed["splits"]["dev"] == {"runs": 2, "passes": 1, "regressions": [], "cost_usd": 1.0, "elapsed_s": 120.0}
    assert loop["splits"]["dev"]["passes"] == 2
    # The loop arm carries its own runs plus what the loop spent: 4 runs x $0.50 + $2.
    assert loop["total"] == {"runs": 4, "passes": 4, "regressions": 0, "cost_usd": 4.0, "elapsed_s": 540.0}
    # Each retry trial may spend $0.50 + $0.50 (its share of the loop's $2 over 4 trials): the
    # failed first run of case a is retried once, so the retry arm also passes both trials.
    assert retry["splits"]["dev"] == {"runs": 2, "passes": 2, "regressions": [], "cost_usd": 1.5, "elapsed_s": 180.0}


def test_a_case_the_loop_passes_less_often_is_a_regression(tmp_path):
    rows = [row(FIXED, "heldout", "h", True), row(FIXED, "heldout", "h", True),
            row(LOOP, "heldout", "h", False), row(LOOP, "heldout", "h", True)]
    code, report = bench(tmp_path, rows)
    assert code == 0
    assert report["arms"]["loop"]["splits"]["heldout"]["regressions"] == ["h"]
    assert report["arms"]["loop"]["total"]["regressions"] == 1


def test_without_loop_cost_a_retry_has_no_budget_beyond_one_run(tmp_path):
    # Loop runs cost the same as fixed runs, so with no loop overhead a retry never fits.
    code, report = bench(tmp_path, standard())
    assert code == 0
    assert report["arms"]["retry"]["splits"]["dev"]["passes"] == 1


def test_retry_attempts_sets_the_budget_in_runs(tmp_path):
    rows = [row(r["harness"]["sha"], r["split"], r["case"], r["pass"], cost=None) for r in standard()]
    code, report = bench(tmp_path, rows, "--retry-attempts", "2")
    assert code == 0 and report["retry_budget"] == "2 runs"
    assert report["arms"]["retry"]["splits"]["dev"]["passes"] == 2
    assert report["arms"]["fixed"]["total"]["cost_usd"] is None  # unknown, never $0


def test_no_cost_and_no_retry_attempts_leaves_the_retry_arm_uncomputed(tmp_path):
    rows = [row(r["harness"]["sha"], r["split"], r["case"], r["pass"], cost=None) for r in standard()]
    code, report = bench(tmp_path, rows)
    assert code == 3 and report["verdict"] == "incomplete"
    assert "--retry-attempts" in report["arms"]["retry"]["problem"]
    assert report["arms"]["loop"]["total"]["passes"] == 4


def test_too_few_fixed_runs_for_the_retries_leaves_the_retry_arm_uncomputed(tmp_path):
    rows = [row(FIXED, "dev", "a", False), row(FIXED, "dev", "a", False),
            row(LOOP, "dev", "a", True), row(LOOP, "dev", "a", True)]
    code, report = bench(tmp_path, rows, "--retry-attempts", "3")
    assert code == 3 and "larger --repeat" in report["arms"]["retry"]["problem"]


def test_confirmation_cases_are_an_arm_split_of_their_own(tmp_path):
    confirm = [row(FIXED, "confirm", "c-confirm", False), row(FIXED, "confirm", "c-confirm", True),
               row(LOOP, "confirm", "c-confirm", True), row(LOOP, "confirm", "c-confirm", True)]
    code, report = bench(tmp_path, standard(), confirm_rows=confirm)
    assert code == 0
    assert report["arms"]["fixed"]["splits"]["confirm"]["passes"] == 1
    assert report["arms"]["loop"]["splits"]["confirm"]["passes"] == 2


def test_different_worker_or_grader_between_arms_is_inconclusive(tmp_path):
    rows = standard()
    rows[4] = row(LOOP, "dev", "a", True, settings={**SETTINGS, "worker": "claude -p --model other"})
    code, report = bench(tmp_path, rows)
    assert code == 3 and report["verdict"] == "inconclusive"
    assert "differ on worker" in report["reason"]


def test_a_different_repeat_count_is_not_a_settings_difference(tmp_path):
    rows = standard()
    rows[0] = row(FIXED, "dev", "a", False, settings={**SETTINGS, "repeat": 4})
    code, _ = bench(tmp_path, rows)
    assert code == 0


def test_unstamped_rows_are_inconclusive(tmp_path):
    rows = standard()
    del rows[0]["settings"]
    code, report = bench(tmp_path, rows)
    assert code == 3 and "--comparison" in report["reason"]


def test_a_loop_case_with_too_few_fixed_runs_is_inconclusive(tmp_path):
    rows = [row(FIXED, "dev", "a", True), row(LOOP, "dev", "a", True), row(LOOP, "dev", "a", True)]
    code, report = bench(tmp_path, rows)
    assert code == 3 and "1 fixed run(s) for 2 loop trial(s)" in report["reason"]


def test_rows_of_another_comparison_are_ignored(tmp_path):
    rows = standard() + [row(LOOP, "dev", "a", False, comparison="other")]
    code, report = bench(tmp_path, rows)
    assert code == 0 and report["arms"]["loop"]["splits"]["dev"]["runs"] == 2


def test_the_table_names_every_arm_and_the_regressions(tmp_path):
    rows = [row(FIXED, "heldout", "h", True), row(FIXED, "heldout", "h", True),
            row(LOOP, "heldout", "h", False), row(LOOP, "heldout", "h", True)]
    results = write(tmp_path / "results.jsonl", rows)
    r = subprocess.run([sys.executable, str(SCRIPT), "--fixed", FIXED, "--loop", LOOP, "--results", str(results),
                        "--confirm-results", str(tmp_path / "none.jsonl")], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    lines = r.stdout.splitlines()
    assert lines[0].split() == ["ARM", "SPLIT", "PASSED", "REGRESSED", "COST", "ELAPSED"]
    assert any(line.split()[:3] == ["loop", "heldout", "1/2"] for line in lines)
    assert lines[-1] == "loop regressed in heldout: h"


def test_the_same_sha_for_both_arms_is_inconclusive(tmp_path):
    code, report = bench(tmp_path, standard(), "--loop", FIXED)
    assert code == 3 and "same harness" in report["reason"]


def test_a_failed_last_run_on_a_spent_budget_is_a_failed_trial_not_a_shortage(tmp_path):
    rows = [row(FIXED, "dev", "x", False, cost=1.0), row(LOOP, "dev", "x", False, cost=1.0)]
    for extra in (("--retry-attempts", "1"), ()):
        code, report = bench(tmp_path, rows, *extra)
        assert code == 0, report
        assert report["arms"]["retry"]["splits"]["dev"] == {"runs": 1, "passes": 0, "regressions": [],
                                                           "cost_usd": 1.0, "elapsed_s": 60.0}


def test_a_malformed_harness_field_is_skipped_and_an_empty_sha_refused(tmp_path):
    code, report = bench(tmp_path, standard() + [row(FIXED, "dev", "a", True, harness="zzz")])
    assert code == 0 and report["arms"]["fixed"]["splits"]["dev"]["runs"] == 2
    results = write(tmp_path / "r.jsonl", standard())
    r = subprocess.run([sys.executable, str(SCRIPT), "--fixed", "", "--loop", LOOP, "--results", str(results)],
                       capture_output=True, text=True)
    assert r.returncode == 2 and "must name a harness sha" in r.stderr
