"""train_run_ci.py -- the merge train runner's the integration branch's CI verdict for a lifted hold (gh run queries).

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import json
import re
import subprocess

import train_lib as T


# ── the daemon: launch a cycle whenever the queue has a launchable item ──────────────────
def _lift_pending_line(cfg, sha) -> str:
    """The #428 lift line, unless the CI watch has already judged this sha (then the watch's own line stands)."""
    rec = T.ci_watch_read(cfg).get(sha)
    if isinstance(rec, dict) and rec.get("conclusion"):
        return ""
    return f"hold lifted: fix landed {sha} (CI verdict pending)"


def _runs_from_gh(payload):
    try:
        data = json.loads(payload or "[]")
    except json.JSONDecodeError:
        return None
    if isinstance(data, dict):
        data = data.get("workflow_runs") or data.get("jobs") or []
    return data if isinstance(data, list) else None


def _gh(repo, args, timeout=30):
    """One `gh` invocation. (stdout, None) or (None, error). A missing `gh` is 'no gh', not a failure of the tip."""
    try:
        r = subprocess.run(["gh", *args], cwd=str(repo), capture_output=True, text=True, timeout=timeout)
    except FileNotFoundError:
        return None, "no gh"
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, str(e)
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:300]
    return r.stdout, None


def _run_jobs(repo, run):
    """Jobs of one run: the list payload's `jobs` when it carries them, else `gh run view`."""
    if isinstance(run.get("jobs"), list):
        return run["jobs"], None
    run_id = run.get("databaseId") or run.get("id")
    if not run_id:
        return [], None
    out, err = _gh(repo, ["run", "view", str(run_id), "--json", "jobs"])
    if err:
        return None, err
    jobs = _runs_from_gh(out)
    if jobs is None:
        return None, "unreadable jobs JSON"
    return jobs, None


def _on_branch(run, integration):
    branch = run.get("headBranch") or run.get("head_branch")
    return not (integration and branch and branch != integration)


def _clean_ci_label(value) -> str:
    """Workflow and job names are chosen by whoever can edit the workflow file. Strip what would leave
    a code span, mention someone, or add a new line, the same way ci-watch.sh does, before a comment."""
    return re.sub(r"[`@\[\]<>\r\n\t]", " ", str(value or ""))[:100].strip()


def query_ci(repo, integration, sha, jobs=()) -> dict | None:
    """The CI verdict of `sha` on `integration`, or None when there is no verdict yet (no runs, still
    running, `gh` missing, or the forge could not be read). `jobs` (the ones the red named) judges only
    those jobs, so a different red job does not put the hold back (#429).

    A completed red wins even when another run is still in progress: waiting out that run would leave
    the queue launching onto a tip CI has already failed. Green requires every named job to have
    finished successfully. With no named job, every run must have finished and at least one be a
    success; a skipped or cancelled sibling is not a red.

    Returns {conclusion, run_id, run_name, job}. `conclusion` is `success` or a member of
    `RED_CI_CONCLUSIONS`. Cancelled-only runs are not a verdict. `run_name` and `job` are cleaned."""
    # `jobs` is not a `run list` field (gh rejects the query). A named job is read with `run view`,
    # unless the payload already carries `jobs` (a fixture).
    out, err = _gh(repo, ["run", "list", "--commit", sha, "--branch", integration, "--limit", "100",
                          "--json", "databaseId,conclusion,name,status,headBranch"])
    if err or out is None:
        return None
    runs = _runs_from_gh(out)
    if runs is None:
        return None
    runs = [r for r in runs if isinstance(r, dict) and _on_branch(r, integration)]
    if not runs:
        return None
    if jobs:
        verdict = _judge_named_jobs(repo, runs, list(jobs))
    else:
        verdict = _judge_runs(runs)
    if not verdict:
        return None
    verdict["run_name"] = _clean_ci_label(verdict.get("run_name"))
    verdict["job"] = _clean_ci_label(verdict.get("job"))
    return verdict


def _judge_runs(runs):
    """Commit-level verdict. A completed red is a verdict even if a sibling run has not finished.

    Green is one completed success and no red, once every run has finished. A skipped or cancelled
    sibling judged nothing (ci-watch.sh, landing-report.judge_runs). All skipped or cancelled is no verdict."""
    red = [r for r in runs if (r.get("status") or "") == "completed" and (r.get("conclusion") or "") in T.RED_CI_CONCLUSIONS]
    if red:
        return _ci_record(red[0], red[0].get("conclusion"), "")
    if any((r.get("status") or "") != "completed" for r in runs):
        return None
    green = [r for r in runs if (r.get("conclusion") or "") == "success"]
    if green:
        return _ci_record(green[-1], "success", "")
    return None


def _ci_record(run, conclusion, job):
    return {"conclusion": conclusion, "run_id": str(run.get("databaseId") or run.get("id") or ""),
            "run_name": str(run.get("name") or ""), "job": job or ""}


def _judge_named_jobs(repo, runs, wanted):
    """Verdict over every job the red named. One completed red among them is the verdict, even when
    another named job is still running. Green only when each named job has completed successfully."""
    by_name = {name: [] for name in wanted}
    pending = False
    for run in runs:
        found, err = _run_jobs(repo, run)
        if err:
            return None
        for j in found or []:
            if not isinstance(j, dict) or j.get("name") not in by_name:
                continue
            if (j.get("status") or "") != "completed":
                pending = True
            else:
                by_name[j["name"]].append((run, j))
    for name, pairs in by_name.items():
        reds = [(run, j) for run, j in pairs if (j.get("conclusion") or "") in T.RED_CI_CONCLUSIONS]
        if reds:
            run, _j = reds[0]
            return _ci_record(run, reds[0][1].get("conclusion"), name)
    if pending or any(not pairs for pairs in by_name.values()):
        return None
    greens = []
    for name, pairs in by_name.items():
        ok = [(run, j) for run, j in pairs if (j.get("conclusion") or "") == "success"]
        if not ok:
            return None
        greens.append((name, ok[-1][0]))
    name, run = greens[-1]
    # One comment names every job that had to be green, not only the last.
    return _ci_record(run, "success", ", ".join(n for n, _r in greens))


def _aggregate_ci_watch(per_issue, issue_ids) -> dict:
    """One tip-level record from each red that commit lifted.

    A red on any of them is the tip's verdict immediately (the hold goes back; nobody else is closed).
    Success waits until every one of those reds has a success record, so one issue's close cannot mark
    the sha judged while a sibling is still open (#429)."""
    recs = []
    for number in issue_ids:
        rec = per_issue.get(str(number))
        recs.append(rec if isinstance(rec, dict) and rec.get("conclusion") else None)
    reds = [r for r in recs if r and r.get("conclusion") in T.RED_CI_CONCLUSIONS]
    if reds:
        r = reds[0]
    elif recs and all(r and r.get("conclusion") == "success" for r in recs):
        r = recs[-1]
    else:
        return {}
    return {"conclusion": r["conclusion"], "run_id": str(r.get("run_id") or ""),
            "run_name": str(r.get("run_name") or ""), "job": str(r.get("job") or "")}
