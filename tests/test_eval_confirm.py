"""The confirmation suite (#438): authored outside the selection cycle, run apart, judged on its own ledger."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "plugins" / "autocoder" / "scripts"
_spec = importlib.util.spec_from_file_location("eval_run_tests", Path(__file__).resolve().parent / "test_eval_run.py")
RUN_TESTS = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(RUN_TESTS)
env = RUN_TESTS.env  # the fixture: a private state dir and a dev/heldout case set
SHA = RUN_TESTS.SHA
FINDING = json.dumps({"id": "conflict-escalated-early", "rules": ["B02"], "traces": ["t:1:1"]})


def py(script: str, env: dict, *args):
    return subprocess.run([sys.executable, str(SCRIPTS / script), *args], capture_output=True, text=True, env=env)


def confirm_case(confirm: Path, case_id: str, source=None):
    d = RUN_TESTS.write_case(confirm, "confirm", case_id)
    data = json.loads((d / "case.json").read_text())
    data["source"] = source if source is not None else {"repo": "other-repo"}
    (d / "case.json").write_text(json.dumps(data))
    return d


# ── authoring and checking ─────────────────────────────────────────────────────
def test_new_confirm_case_needs_a_source_and_lands_outside_the_cases(tmp_path, env):
    confirm = tmp_path / "confirm"
    env = {**env, "AUTOCODER_EVAL_CONFIRM": str(confirm)}
    r = py("eval-author.py", env, "new", "--finding", FINDING, "--split", "confirm")
    assert r.returncode == 2 and "--source-repo or --source-after" in r.stderr
    r = py("eval-author.py", env, "new", "--finding", FINDING, "--split", "dev", "--source-repo", "x")
    assert r.returncode == 2
    r = py("eval-author.py", env, "new", "--finding", FINDING, "--split", "confirm", "--source-after", "2026-11-25")
    assert r.returncode == 2 and "not later than the newest dev/heldout case (2026-11-25)" in r.stderr
    r = py("eval-author.py", env, "new", "--finding", FINDING, "--split", "confirm", "--source-after", "2026-12-01")
    assert r.returncode == 0, r.stderr
    made = Path(r.stdout.strip())
    assert made.parent == confirm / "confirm"
    assert json.loads((made / "case.json").read_text())["source"] == {"after": "2026-12-01"}
    listed = py("eval-author.py", env, "list", "--split", "confirm").stdout
    assert listed.startswith(f"confirm\t{made.name}\t")
    assert made.name not in py("eval-author.py", env, "list").stdout


def test_check_refuses_confirm_cases_without_a_fresh_source(tmp_path, env):
    confirm = tmp_path / "confirm"
    env = {**env, "AUTOCODER_EVAL_CONFIRM": str(confirm)}
    confirm_case(confirm, "c-none", source={})
    confirm_case(confirm, "c-stale", source={"after": "2026-11-25"})  # the dev cases were authored that day
    confirm_case(confirm, "c-later", source={"after": "2026-11-26"})
    confirm_case(confirm, "c-repo", source={"repo": "other-repo", "after": "2026-01-01"})
    RUN_TESTS.write_case(Path(env["AUTOCODER_EVAL_CASES"]), "confirm", "c-leaked")
    # A dev case written after the confirm cases does not make their window stale.
    later = RUN_TESTS.write_case(Path(env["AUTOCODER_EVAL_CASES"]), "dev", "case-later")
    data = json.loads((later / "case.json").read_text())
    (later / "case.json").write_text(json.dumps({**data, "authored": "2026-12-05"}))
    r = py("eval-author.py", env, "check")
    assert r.returncode == 1
    bad = {line.split(":")[0] for line in r.stdout.splitlines()}
    assert bad == {"confirm/c-none", "confirm/c-stale", "confirm/c-leaked"}, r.stdout
    assert "not later than the newest dev/heldout case (2026-11-25)" in r.stdout
    assert "where the proposer can read it" in r.stdout


# ── running ────────────────────────────────────────────────────────────────────
def test_confirm_runs_apart_with_a_suite_stamp(tmp_path, env):
    confirm = tmp_path / "confirm"
    confirm_case(confirm, "c-1")
    confirm_case(confirm, "c-2")
    env = {**env, "AUTOCODER_EVAL_CONFIRM": str(confirm),
           "AUTOCODER_EVAL_CONFIRM_RESULTS": str(tmp_path / "confirm-results.jsonl")}
    worker = RUN_TESTS.fake(tmp_path, "lands", RUN_TESTS.LANDS)
    every = RUN_TESTS.run_json(env, "--split", "all", "--worker", worker)
    assert {r["split"] for r in every["rows"]} == {"dev", "heldout"}  # confirm is never in `all`
    report = RUN_TESTS.run_json(env, "--split", "confirm", "--case", "c-1", "--worker", worker)
    (row,) = report["rows"]
    assert (row["case"], row["split"], row["pass"]) == ("c-1", "confirm", True)
    suite = row["suite"]
    assert suite["cases"] == ["c-1", "c-2"] and suite["worker"] == worker and suite["repeat"] == 1
    assert len(suite["version"]) == 16 and len(suite["grader"]) == 16
    ledger = [json.loads(x) for x in (tmp_path / "confirm-results.jsonl").read_text().splitlines()]
    assert ledger == [row]
    main = [json.loads(x) for x in Path(env["AUTOCODER_EVAL_RESULTS"]).read_text().splitlines()]
    assert {r["split"] for r in main} == {"dev", "heldout"}  # eval-decide.py's ledger never sees them
    # Editing a confirm case moves the suite version.
    (confirm / "confirm" / "c-2" / "task.md").write_text("A different task.\n")
    again = RUN_TESTS.run_json(env, "--split", "confirm", "--case", "c-1", "--worker", worker)
    assert again["rows"][0]["suite"]["version"] != suite["version"]


def test_confirm_refuses_a_suite_or_grader_inside_the_workspace(tmp_path, env):
    confirm = tmp_path / "ws" / "confirm"
    confirm_case(confirm, "c-1")
    env = {**env, "AUTOCODER_EVAL_CONFIRM": str(confirm)}
    worker = RUN_TESTS.fake(tmp_path, "lands", RUN_TESTS.LANDS)
    r = RUN_TESTS.run(env, "--split", "confirm", "--worker", worker, "--workspace", str(tmp_path / "ws"))
    assert r.returncode == 2 and "the confirmation suite" in r.stderr
    r = RUN_TESTS.run(env, "--split", "confirm", "--worker", worker, "--workspace", str(ROOT))
    assert r.returncode == 2 and "the grading scripts" in r.stderr and "the spec" in r.stderr
    assert not (tmp_path / "lands.ran").exists()


# ── judging ────────────────────────────────────────────────────────────────────
SUITE = {"version": "v1", "cases": ["c-1", "c-2"], "grader": "g1", "worker": "w", "repeat": 2, "timeout": 60.0}


def rows_for(sha: str, passes: dict, suite=None, comparison="cmp-1") -> list[dict]:
    return [{"case": case, "split": "confirm", "pass": i < n, "harness": {"sha": sha},
             "comparison": comparison, "suite": suite or SUITE}
            for case, n in passes.items() for i in range(2)]


def judge(tmp_path, rows, *extra):
    results, decisions = tmp_path / "confirm-results.jsonl", tmp_path / "decisions.jsonl"
    results.write_text("".join(json.dumps(r) + "\n" for r in rows))
    decisions.write_text(json.dumps({"ts": "2026-11-29T00:00:00Z", "finding": "f", "before": "aaa", "after": "bbb",
                                     "comparison": "cmp-1", "decision": "accept"}) + "\n")
    before = decisions.read_text()
    r = py("eval-confirm.py", {"PATH": "/usr/bin:/bin"}, "--finding", "f", "--before", "aaa", "--after", "bbb",
           "--comparison", "cmp-1", "--results", str(results), "--decisions", str(decisions),
           "--confirmations", str(tmp_path / "confirmations.jsonl"), *extra)
    assert decisions.read_text() == before  # the selection decision is never rewritten
    recorded = [json.loads(x) for x in (tmp_path / "confirmations.jsonl").read_text().splitlines()]
    return r, recorded[-1]


def test_confirmed_when_no_case_regresses(tmp_path):
    r, row = judge(tmp_path, rows_for("aaa", {"c-1": 1, "c-2": 2}) + rows_for("bbb", {"c-1": 2, "c-2": 2}))
    assert r.returncode == 0 and r.stdout.startswith("confirmed confirm 3/4 -> 4/4 on suite v1")
    assert row["suite"] == SUITE and row["confirmed"] is True
    assert row["selection"] == {"ts": "2026-11-29T00:00:00Z", "decision": "accept", "comparison": "cmp-1"}
    assert row["cases"]["c-1"]["status"] == "improved"


def test_not_confirmed_when_a_case_regresses(tmp_path):
    r, row = judge(tmp_path, rows_for("aaa", {"c-1": 2, "c-2": 0}) + rows_for("bbb", {"c-1": 1, "c-2": 2}))
    assert r.returncode == 1 and "confirm case(s) regressed: c-1" in r.stdout
    assert row["confirmation"] == "not-confirmed"


def test_inconclusive_when_the_suite_or_grader_moved(tmp_path):
    moved = {**SUITE, "grader": "g2"}
    r, row = judge(tmp_path, rows_for("aaa", {"c-1": 1, "c-2": 1}) + rows_for("bbb", {"c-1": 2, "c-2": 2}, moved))
    assert r.returncode == 3 and "differ on the suite's grader" in r.stdout
    r, _ = judge(tmp_path, rows_for("aaa", {"c-1": 1}) + rows_for("bbb", {"c-1": 2}))
    assert r.returncode == 3 and "fewer than 2 runs: c-2" in r.stdout
    r, _ = judge(tmp_path, rows_for("aaa", {"c-1": 1, "c-2": 1}))
    assert r.returncode == 3 and "no confirm run after" in r.stdout
