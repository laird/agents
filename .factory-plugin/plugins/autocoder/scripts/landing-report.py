#!/usr/bin/env python3
"""Landing report: where the time and the gate-minutes of landing changes go. WASTE FIRST.

Reads landing-timings.jsonl (landing-timings.py). With --history it also reconstructs the same
rows for the period BEFORE the writer existed, from the issue tracker (through issue-fns.sh's
source abstraction), git history of the integration branch and, when present, the plugin's own
merge-events.jsonl, so a project can reproduce its baseline.

  landing-report.py [--since DATE | --week [DATE|last]] [--until DATE] [--bucket day|week] [--batches]
                    [--log PATH] [--json] [--repo DIR] [--repo-id ID | --all-repos] [--train-gate-issue N]
                    [--train-ticks PATH] [--ci auto|off] [--ci-runs-cmd CMD] [--ci-workflow NAME ...] [--integration BRANCH]
                    [--issue-events PATH] [--merge-events PATH] [--progress-stall-hours H] [--loop on|off] [--eval-results PATH] [--eval-decisions PATH]
                    [--harness-track PATH] [--harness-repo DIR]
                    [--history [--integration BRANCH]
                               [--batch-subject-regex RE] [--skip-subject-regex RE] [--ready-regex RE] [--claim-regex RE]
                               [--rules JSON] [--export-rows PATH] [--limit N]]

Sections, in order: waste (gate-minutes thrown away; changes returned by cause; rebases and
pre-checks per change), then build time (claim to READY), wait after READY, cycle time, batch
size distribution, capacity against demand, rejected pushes, red batches by cause.
A figure the rows do not carry prints n/a, never 0.

ONE REPOSITORY PER REPORT. Every row names its repository (`repo`, repo-id-fns.sh's id; null in
rows written before the field existed). Two repositories on one host share the default file, and a
test run from a checkout without the private path once left fixture rows beside the real ones, which
the week's page counted as returns and a red batch. The report keeps the rows of ONE repository: the
`--repo-id` given, else the id of `--repo DIR` (default: the current directory) when the ledger holds
rows of it, and says on stderr how many rows of which other ids it ignored. A ledger holding no row of
the derived id is reported whole, with a notice naming the ids it does hold (a copy read on another
host, or an older ledger), so a page is never empty by accident; `--all-repos` keeps every row.

A TRAIN'S OWN GATE PASSES ARE NOT BATCHES. Before the gate learned the train's id (AUTOCODER_LANDING_BATCH),
every gate pass of a train wrote a solo batch of the issue the gate runs under (`train.gateIssue` in the
repository's .autocoder.json) beside the train's own row: on one week's page that issue was half the
batches and the landings, and every gate-minute counted twice. A batch row whose only member is that
issue, and that issue's change and plan rows, are dropped (`--train-gate-issue N` names it, default the
configured one; `0` keeps them), and the train rows own the passes. Rows the fixed gate writes never
have that shape.

WEEK MODE (`--week`): the weekly report. The window is one calendar week, Monday 00:00Z to the next
Monday: `--week 2026-11-16` is the week holding that date, a bare `--week` (or `--week last`) the
last COMPLETED week, so a Monday run reports the week that just ended. It adds, before the sections
above, "Week in numbers" (batches and members, changes landed, returned by cause and dropped at
planning, gate-minutes wasted by cause, median READY-to-landed, planning time, re-gates by reason)
and a table of every batch with each member's outcome (`--batches` adds that table to any window).
Train idle minutes use consecutive observations in the daemon tick journal. Each gap contributes at
most one polling interval, clipped to the reporting week, and gaps across daemon restarts are omitted.
The numbers describe daemon observations. A manually started batch between ticks may go unobserved.
A RE-GATE is a batch that gates again a change an earlier, non-green batch of the window already
gated (the same members after an infrastructure red, the halves of a bisection after a red): its
reason is that earlier batch's verdict and cause, so the gate-minutes a red costs beyond its own
run are visible.

THE PROGRESS WATCHDOG on the week page (#602): the lifecycle ledger's `progress-flagged` (detail: verdict,
evidence, cost), `progress-nudged`, `progress-refreshed`, `progress-restaffed` and `progress-escalated` events
of the week, counted per kind; the flagged issues split STUCK (LOOPING, OVERSPENDING, OVERBUDGET) from FULL
(CONTEXT_SATURATED) by each issue's last flag; and an ESTIMATE of the hours saved, labelled as one: each flagged
issue the ladder then acted on is taken to have ended a stall of `--progress-stall-hours` (default 4), less the
time from its first flag to the first action. A week with no such event says none.

THE SELF-IMPROVEMENT LOOP on the week page (#395): a harness change is kept only when its evaluations
improve, and the week page is where a reader sees whether the loop ran and what it kept. "Week in
numbers" ends with three figures. Findings: trace-build.py over the same ledgers this report reads
(`--log`, `--issue-events`, `--merge-events`), for attempts started in the week, then analyze-traces.py
--json: the finding classes, the traces they cover and the top three. Evals: the rows of `--eval-results`
(the eval runner's) dated in the week, per split, passes of runs over distinct cases. Changes: the rows of
`--eval-decisions` (eval-decide.py's) dated in the week, accepted, rejected and inconclusive, each with
the findings it names. Accepted changes (#440): each change accepted in the week or the four weeks
before it, through four stages kept apart: accepted (the decision), merged (eval-track.py's `merged` row
for its sha, with the pull request), deployed (the first `deployed` row after the acceptance whose commit
is, or in `--harness-repo` contains, the merged commit) and observed (the target finding's failing
attempts, and the attempts eligible, in the seven days before the deployment and the seven after, cut at
the week's end). A stage with no row says "not recorded".
A missing script or file reads n/a, never 0; `--loop off` drops the block.

LANDING TO CI VERDICT. The gate is not the last word on a landing: the integration branch's own CI
runs on the landed commit, and when its runners queue, a red surfaces hours after the landing while
further landings stack on top of it. Every `landed` row names its commit (`sha`); the report groups
the window's landed rows by commit (one LANDING per commit, however many members), and for each
landing with no cached verdict asks the forge ONCE for that commit's runs on `--integration`
(`gh api .../actions/runs?head_sha=` in `--repo DIR`, or `--ci-runs-cmd` / `$AUTOCODER_CI_RUNS_CMD`,
a command given SHA and BRANCH that prints the runs as a JSON array, for another forge or a test).
The verdict is `failure` (or `timed_out` ...) at the time the FIRST failing run completed (when the
red surfaced), `success` at the time the last judged run completed, `cancelled` when every run was
superseded; a run still queued or running is `pending`, a commit with no run is `no run`, and a
forge that cannot be reached is `unknown`, never 0. A terminal verdict is cached in the ledger as a
`ci-verdict` row (landing-timings.py), so each commit is asked about once; pending and unknown are
asked again next time. `--ci off` asks nothing and reads the cache. `--ci-workflow NAME` (default:
`ciWorkflows` in the repository's .autocoder.json) judges only the named workflows: a repository
whose every push also runs a workflow that is red for reasons of its own, or a code scan that takes
an hour, names the judging ones; the cached row records the selection it was judged over. THE JOB
THAT BOUNDS THE VERDICT is read from the judging run's jobs (`gh api .../actions/runs/<id>/jobs`,
or `--ci-jobs-cmd` / `$AUTOCODER_CI_JOBS_CMD`, a command given RUN_ID that prints the jobs as a JSON
array): for a red, the first job to complete red (where the red surfaced); for a green, the last job
to complete (what the lag waited for). It is cached on the row (`job`) and counted, so the week page
says which job the landing-to-verdict lag IS, and a job that takes hours is a number every Monday, not
a guess; a run whose jobs cannot be read leaves it `not read`, never a name. The figures: landing to CI
verdict (p50, p75, max), the bounding jobs with their counts, the landings CI judged red, and how
many other landings happened between a red landing and its verdict (the ones that stacked on a red
nobody had seen yet); each batch row carries its landing's verdict, lag and bounding job.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
USEFUL_CAUSE = "defect"
RED_CONCLUSIONS = ("failure", "timed_out", "startup_failure", "action_required")
NO_VERDICT_CONCLUSIONS = ("cancelled", "skipped", "neutral", "stale")   # terminal, but no judgement of the commit
CI_NOT_JUDGED = ("pending", "none", "unknown", "not-queried")
CI_RUNS_TIMEOUT_S = 600   # one forge call; generous by doctrine, a dead forge reads unknown either way
DEFAULT_RULES = {
    # first match wins; evaluated on a comment that already matched the return pattern
    "return_pattern": r"(?i)needs-rebase|dropped from|train.*(dropped|failed|returned)|gate (failed|red)|returned to|bounced|rejected",
    "causes": [
        ["docs-resync", r"(?i)docs-resync|documents-only re-?sync"],
        ["red-integration", r"(?i)red (master|main|integration)|master is red"],
        ["infra", r"(?i)INFRASTRUCTURE|ENOSPC|disk (full|space)|out of memory|OOM|host condition"],
        ["conflict", r"(?i)conflict"],
        ["stale-base", r"(?i)stale|needs-rebase|behind (master|main|origin)|re-?sync"],
        ["defect", r"(?i)fail|red|regress|broke"],
    ],
}


# ── time helpers ───────────────────────────────────────────────────────────
def parse_ts(s):
    if not s:
        return None
    s = s.strip().replace("Z", "+00:00")
    try:
        d = datetime.fromisoformat(s)
    except ValueError:
        try:
            d = datetime.fromisoformat(s + "T00:00:00+00:00")
        except ValueError:
            return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def iso(d):
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def human(sec):
    if sec is None:
        return "n/a"
    sec = float(sec)
    if sec < 90:
        return f"{sec:.0f}s"
    if sec < 5400:
        return f"{sec / 60:.1f}m"
    if sec < 172800:
        return f"{sec / 3600:.1f}h"
    return f"{sec / 86400:.1f}d"


def pct(part, whole):
    return "n/a" if not whole else f"{100.0 * part / whole:.0f}%"


def quant(vals, q):
    if not vals:
        return None
    vals = sorted(vals)
    k = (len(vals) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(vals) - 1)
    return vals[lo] + (vals[hi] - vals[lo]) * (k - lo)


def dist(vals):
    if not vals:
        return {"n": 0, "p50": None, "p90": None, "max": None}
    return {"n": len(vals), "p50": quant(vals, 0.5), "p90": quant(vals, 0.9), "max": max(vals)}


def bucket_key(d, bucket):
    if bucket == "day":
        return d.strftime("%Y-%m-%d")
    monday = (d - timedelta(days=d.weekday())).strftime("%Y-%m-%d")
    return f"wk {monday}"


def week_window(spec, today=None):
    """(since, until) of one calendar week, Monday 00:00Z to the next Monday.

    `spec` is a date inside the wanted week, or `last`/empty for the last COMPLETED week before
    `today` (UTC now by default): on a Monday that is the week that just ended. None when the spec
    is not a date."""
    today = today or datetime.now(timezone.utc)
    if spec in (None, "", "last"):
        ref = today - timedelta(days=7)
    else:
        ref = parse_ts(spec)
        if ref is None:
            return None
    monday = ref.astimezone(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0)
    monday -= timedelta(days=monday.weekday())
    return monday, monday + timedelta(days=7)


# ── reading rows ───────────────────────────────────────────────────────────
def load_rows(path):
    rows, bad = [], 0
    if path and Path(path).exists():
        for line in Path(path).read_text(errors="replace").splitlines():
            if not line.strip():
                continue
            try:
                r = json.loads(line)
                if isinstance(r, dict) and parse_ts(r.get("ts")) and r.get("kind") in ("change", "batch", "plan", "ci-verdict"):
                    rows.append(r)
                else:
                    bad += 1
            except json.JSONDecodeError:
                bad += 1
    return rows, bad


def repo_id_of(directory):
    """repo-id-fns.sh's id of a directory (`<basename>-<8 hex>` over the git common dir), or None when
    the helper is missing or the directory does not exist."""
    fns = Path(__file__).resolve().parent / "repo-id-fns.sh"
    if not fns.is_file() or not Path(directory).is_dir():
        return None
    r = subprocess.run(["bash", "-c", f'source "$1" && autocoder_repo_id "$2"', "_", str(fns), str(directory)],
                       capture_output=True, text=True)
    out = r.stdout.strip()
    return out if r.returncode == 0 and out else None


def autocoder_config(directory):
    """The repository's main-worktree .autocoder.json as a dict ({} when there is none or it cannot be read)."""
    try:
        r = subprocess.run(["git", "-C", str(directory), "rev-parse", "--git-common-dir"], capture_output=True, text=True)
        main = (Path(directory) / r.stdout.strip()).resolve().parent if r.returncode == 0 and r.stdout.strip() else Path(directory)
        raw = json.loads((main / ".autocoder.json").read_text())
        return raw if isinstance(raw, dict) else {}
    except (OSError, ValueError, TypeError):
        return {}


def train_gate_issue(directory):
    """`train.gateIssue` of the repository's main-worktree .autocoder.json (the issue a train's gate runs
    under, train_run's gate_issue), or None when there is none."""
    try:
        n = int((autocoder_config(directory).get("train") or {}).get("gateIssue") or 0)
        return n or None
    except (ValueError, TypeError):
        return None


def configured_ci_workflows(directory):
    """`ciWorkflows` of the repository's .autocoder.json: the workflow names whose runs on the integration branch are
    its CI verdict (a repository whose every push also runs a workflow that is red for reasons of its own, or a
    code scan that takes an hour, names the judging ones). Empty = every run on the branch."""
    raw = autocoder_config(directory).get("ciWorkflows")
    return [str(w) for w in raw if str(w).strip()] if isinstance(raw, list) else []


def without_train_gate_rows(rows, gate_issue, log=lambda m: print(m, file=sys.stderr)):
    """Drops the rows that were a train's own gate passes recorded as batches of their own: a batch whose only
    member is the train gate issue, and that issue's change and plan rows. The train rows own those passes."""
    if not gate_issue:
        return rows
    kept, batches, others = [], 0, 0
    for r in rows:
        if r["kind"] == "batch" and list(r.get("members") or []) == [gate_issue]:
            batches += 1
        elif r["kind"] in ("change", "plan") and r.get("issue") == gate_issue:
            others += 1
        else:
            kept.append(r)
    if batches or others:
        log(f"landing-report: dropped {batches} batch row(s) that were a train's own gate passes (members [{gate_issue}], the train gate issue) "
            f"and {others} change/plan row(s) of that issue; the train rows own those passes (--train-gate-issue 0 keeps them)")
    return kept


def one_repo(rows, repo_id, derived, log=lambda m: print(m, file=sys.stderr)):
    """The rows of one repository: `repo_id` when given (strict: rows of other ids are dropped, however
    many are left), else `derived` when at least one row names it. Rows naming no repository are kept.
    Returns the rows kept; says what was ignored, or why nothing was."""
    ids = Counter(r.get("repo") for r in rows if r.get("repo"))
    want = repo_id or (derived if derived in ids else None)
    if not want:
        if derived and ids:
            log(f"landing-report: no row names this repository ({derived}); the ledger holds rows of {', '.join(sorted(ids))}: "
                f"reporting every row (name one with --repo-id ID)")
        return rows
    kept = [r for r in rows if r.get("repo") in (None, want)]
    dropped = Counter(r.get("repo") for r in rows if r.get("repo") not in (None, want))
    if dropped:
        log(f"landing-report: ignored {sum(dropped.values())} row(s) of other repositories "
            f"({', '.join(f'{k} {v}' for k, v in sorted(dropped.items()))}); reporting {want} (--all-repos keeps them)")
    return kept


def state_file(env_var, name):
    """The writer's path for a ledger: its environment override, else the file under ${XDG_STATE_HOME:-~/.local/state}/autocoder."""
    if os.environ.get(env_var):
        return os.environ[env_var]
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return os.path.join(state, "autocoder", name)


def default_log():
    return state_file("AUTOCODER_LANDING_TIMINGS", "landing-timings.jsonl")


# ── analysis ───────────────────────────────────────────────────────────────
def merge_batches(batches):
    """One row per batch id, in time order. A train's gate (merge-to-integration.sh under
    AUTOCODER_LANDING_BATCH) and the train itself both write the train's id: the gate the seconds and
    re-syncs it measured, the train the verdict it judged. Later non-null fields win; members and stages
    are unioned; a field only one side carries is kept."""
    by = {}
    for b in sorted(batches, key=lambda b: parse_ts(b["ts"])):
        cur = by.get(b["batch"])
        if cur is None:
            by[b["batch"]] = dict(b)
            continue
        for k, v in b.items():
            if k == "members":
                cur[k] = sorted(set(cur.get(k) or []) | set(v or []))
            elif k in ("stages", "stage_load"):
                cur[k] = {**(cur.get(k) or {}), **(v or {})}
            elif v is not None:
                cur[k] = v
    return list(by.values())


def load_claims(path, repo_id=None):
    """The lifecycle ledger's `claimed` events (issue-events-lib.sh: one per `issue_claim`, naming the worker
    that claimed), as [(ts, worker, issue)]: the only record of WHICH worker took an issue. Rows of another
    repository are dropped when `repo_id` is known and the file names repositories; a missing file is []."""
    out = []
    if not path or not Path(path).exists():
        return out
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(e, dict) or e.get("event") != "claimed" or not parse_ts(e.get("ts")):
            continue
        if repo_id and e.get("repo") and e.get("repo") != repo_id:
            continue
        try:
            out.append((parse_ts(e["ts"]), str(e.get("worker") or ""), int(e.get("issue"))))
        except (TypeError, ValueError):
            continue
    return sorted(out)


def load_lifecycle_landings(path, repo_id=None):
    """The lifecycle ledger's `landed` events (merge-to-integration.sh: one per landing, with the branch the gate
    landed and the commit), as {issue: [(ts, branch, sha)]}. The branch names a hotfix lane landing (`hotfix/<n>`)
    where the landing-timings rows carry no branch. Same repository rule as load_claims; a missing file is {}."""
    out = defaultdict(list)
    if not path or not Path(path).exists():
        return out
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(e, dict) or e.get("event") != "landed" or not parse_ts(e.get("ts")):
            continue
        if repo_id and e.get("repo") and e.get("repo") != repo_id:
            continue
        try:
            n = int(e.get("issue"))
        except (TypeError, ValueError):
            continue
        d = e.get("detail") if isinstance(e.get("detail"), dict) else {}
        out[n].append((parse_ts(e["ts"]), str(e.get("branch") or ""), str(d.get("sha") or "")))
    for v in out.values():
        v.sort()
    return out


HOTFIX_THRESHOLD_S = 15 * 60


def hotfix_ready_to_landed(ev, lifecycle, since, until, label=None, labels_of=None, readies_of=None, threshold_s=HOTFIX_THRESHOLD_S):
    """Per hotfix landing in the window: READY to landed, the lane's whole lead time (a hotfix is the change that
    must not wait). A landing is a hotfix when a lifecycle event of the issue carries a `hotfix/` branch, or the
    tracker says the issue carries `label` (labels_of(issue) -> set | None, None when the tracker was not asked).
    The READY is the newest one before the landing: a READY comment naming the landed branch when readies_of(issue)
    gives the tracker's READY comments as [(ts, text)], else the newest READY comment, else the newest `ready` row.
    The landing is the lifecycle `landed` event's time (the push), else the landed row's. Over `threshold_s` is a
    finding; the worst landing is named. Measures nothing for a hotfix with no READY before its landing."""
    gaps, over, worst, hotfixes, unmeasured = [], [], None, 0, []
    for issue, es in ev.items():
        landed_rows = [t for t, e, r in es if e == "landed" and (since is None or t >= since) and (until is None or t < until)]
        if not landed_rows:
            continue
        lt_row = max(landed_rows)
        life = [(t, b, sha) for t, b, sha in lifecycle.get(issue, []) if until is None or t < until]
        life_branches = {b for _, b, _ in life if b}
        is_hotfix = any(b.startswith("hotfix/") for b in life_branches)
        if not is_hotfix and labels_of is not None and label:
            labels = labels_of(issue)
            is_hotfix = bool(labels) and label in labels
        if not is_hotfix:
            continue
        hotfixes += 1
        near = [t for t, _, _ in life if abs((t - lt_row).total_seconds()) <= 3600]
        lt = max(near) if near else lt_row
        landed_branch = next((b for t, b, _ in reversed(life) if b and t == lt), "") or next((b for b in life_branches if b.startswith("hotfix/")), "")
        ready_t = None
        if readies_of is not None:
            comments = [(t, text) for t, text in (readies_of(issue) or []) if t <= lt]
            naming = [t for t, text in comments if landed_branch and landed_branch in text]
            ready_t = max(naming) if naming else (max((t for t, _ in comments), default=None))
        if ready_t is None:
            rows = [t for t, e, r in es if e == "ready" and t <= lt]
            ready_t = max(rows) if rows else None
        if ready_t is None:
            unmeasured.append(issue)
            continue
        gap = (lt - ready_t).total_seconds()
        gaps.append(gap)
        if gap > threshold_s:
            over.append(issue)
        if worst is None or gap > worst[0]:
            worst = (gap, issue)
    return {"ready_to_landed_s": dist(gaps), "hotfixes": hotfixes, "over_threshold": sorted(over), "threshold_s": threshold_s,
            "worst": {"s": worst[0], "issue": worst[1]} if worst else None, "unmeasured": sorted(unmeasured)}


def worker_idle_gaps(claims, ev, since, until):
    """Per worker, the gap from the READY of the issue it claimed last to its NEXT claim: the time a worker sat
    between banking one task and starting the next (a manager's dispatch it waited for, or nothing to pick).
    A previous issue with no READY before the next claim (released, blocked, still open) measures nothing;
    the next claim must be in the window. Returns the distribution, the workers and the claims counted."""
    by = defaultdict(list)
    for ts, worker, issue in claims:
        if worker:
            by[worker].append((ts, issue))
    gaps, workers = [], set()
    for worker, items in by.items():
        items.sort()
        for (pt, pi), (nt, ni) in zip(items, items[1:]):
            if (since is not None and nt < since) or (until is not None and nt >= until):
                continue
            ready = [t for t, e, r in ev.get(pi, []) if e == "ready" and pt <= t <= nt]
            if not ready:
                continue
            gaps.append((nt - max(ready)).total_seconds())
            workers.add(worker)
    return {"idle_gap_s": dist(gaps), "workers": len(workers), "claims": len(claims)}


def load_verdicts(path, repo_id=None):
    """The lifecycle ledger's `verdict` and `verdict-nudged` events (worker-verdict-watchdog.sh, #7134): a
    pre-check verdict the watchdog saw (detail: verdict, at, log) and a pane it nudged because the verdict
    sat unread past the stale window (detail: verdict, idle_s). Same repository rule as load_claims."""
    out = {"verdicts": [], "nudges": []}
    if not path or not Path(path).exists():
        return out
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(e, dict) or e.get("event") not in ("verdict", "verdict-nudged") or not parse_ts(e.get("ts")):
            continue
        if repo_id and e.get("repo") and e.get("repo") != repo_id:
            continue
        d = e.get("detail") if isinstance(e.get("detail"), dict) else {}
        try:
            issue = int(e.get("issue"))
        except (TypeError, ValueError):
            continue
        if e["event"] == "verdict":
            at = parse_ts(d.get("at")) or parse_ts(e["ts"])
            out["verdicts"].append((at, str(e.get("worker") or ""), issue, str(d.get("verdict") or "")))
        else:
            try:
                idle = float(d.get("idle_s"))
            except (TypeError, ValueError):
                idle = None
            out["nudges"].append((parse_ts(e["ts"]), str(e.get("worker") or ""), issue, idle))
    out["verdicts"].sort(); out["nudges"].sort()
    return out


PROGRESS_EVENTS = ("progress-flagged", "progress-nudged", "progress-refreshed", "progress-restaffed", "progress-escalated")
PROGRESS_STUCK = ("LOOPING", "OVERSPENDING", "OVERBUDGET")   # busy going nowhere
PROGRESS_FULL = ("CONTEXT_SATURATED",)                       # context too full to hold the task
PROGRESS_STALL_HOURS = 4.0   # the unattended stall an intervention is taken to end; --progress-stall-hours overrides


def load_progress(path, repo_id=None):
    """The lifecycle ledger's progress-watchdog events (#602): `progress-flagged` (detail: verdict, evidence,
    cost) and the ladder's `progress-nudged`, `-refreshed`, `-restaffed`, `-escalated`, as
    [(ts, event, issue, verdict)], verdict "" where the event carries none. Same repository rule as
    load_claims; a missing file is []."""
    out = []
    if not path or not Path(path).exists():
        return out
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(e, dict) or e.get("event") not in PROGRESS_EVENTS or not parse_ts(e.get("ts")):
            continue
        if repo_id and e.get("repo") and e.get("repo") != repo_id:
            continue
        try:
            issue = int(e.get("issue"))
        except (TypeError, ValueError):
            continue
        d = e.get("detail") if isinstance(e.get("detail"), dict) else {}
        out.append((parse_ts(e["ts"]), e["event"], issue, str(d.get("verdict") or "").upper()))
    return sorted(out)


def progress_watchdog(events, since, until, stall_hours=PROGRESS_STALL_HOURS):
    """The progress watchdog's week: events per kind; the flagged issues split into STUCK (LOOPING,
    OVERSPENDING, OVERBUDGET) and FULL (CONTEXT_SATURATED) by each issue's last flag in the window; and an
    ESTIMATE of the hours saved. The estimate is not measured: each flagged issue the ladder then acted on
    (nudged, refreshed, re-staffed or escalated) is taken to have ended a stall of `stall_hours`, less the
    time from its first flag to that first action. A ledger with no progress event yields zero counts."""
    win = [(t, e, i, v) for t, e, i, v in events if (since is None or t >= since) and (until is None or t < until)]
    win.sort(key=lambda r: (r[0], r[1] != "progress-flagged"))   # a flag and its action in one tick share a second
    counts = {e: 0 for e in PROGRESS_EVENTS}
    last_verdict, first_flag, first_action = {}, {}, {}
    for t, e, i, v in win:
        counts[e] += 1
        if e == "progress-flagged":
            last_verdict[i] = v
            first_flag.setdefault(i, t)
        elif i in first_flag:
            first_action.setdefault(i, t)
    stuck = sorted(i for i, v in last_verdict.items() if v in PROGRESS_STUCK)
    full = sorted(i for i, v in last_verdict.items() if v in PROGRESS_FULL)
    other = sorted(i for i, v in last_verdict.items() if v not in PROGRESS_STUCK + PROGRESS_FULL)
    saved = sum(max(0.0, stall_hours - (first_action[i] - first_flag[i]).total_seconds() / 3600) for i in first_action)
    return {"events": counts, "total": len(win), "flagged_issues": len(last_verdict),
            "stuck": stuck, "full": full, "other": other, "acted_on": len(first_action),
            "hours_saved_estimate": round(saved, 1), "stall_hours": stall_hours}


def verdict_idle(verdicts, ev, since, until):
    """Per PASS pre-check verdict, the gap to the issue's first READY after it: the time a worker sat on a
    green result before banking it (#7134: an unseen background verdict). A verdict with no READY after it
    (a FAIL, a run re-done, an issue still open) measures nothing; the READY must be in the window. Also the
    nudges the watchdog sent in the window and the idle seconds they found."""
    gaps, workers = [], set()
    for at, worker, issue, verdict in verdicts.get("verdicts", []):
        if verdict != "PASS":
            continue
        ready = [t for t, e, r in ev.get(issue, []) if e == "ready" and t >= at]
        if not ready:
            continue
        t = min(ready)
        if (since is not None and t < since) or (until is not None and t >= until):
            continue
        gaps.append((t - at).total_seconds())
        workers.add(worker)
    nudges = [(t, w, i, idle) for t, w, i, idle in verdicts.get("nudges", [])
              if (since is None or t >= since) and (until is None or t < until)]
    idle_known = [idle for _, _, _, idle in nudges if idle is not None]
    return {"after_verdict_s": dist(gaps), "workers": len(workers), "verdicts": len(verdicts.get("verdicts", [])),
            "nudges": len(nudges), "nudged_idle_s_total": sum(idle_known) if idle_known else None}


def analyze(rows, since, until, bucket="week", ci=None, claims=None, verdicts=None, hotfix=None, progress=None, stall_hours=PROGRESS_STALL_HOURS):
    def inwin(r):
        t = parse_ts(r["ts"])
        return (since is None or t >= since) and (until is None or t < until)

    ev = defaultdict(list)  # issue -> [(t, event, row)] up to `until`
    for r in rows:
        if r["kind"] == "change" and (until is None or parse_ts(r["ts"]) < until):
            ev[r["issue"]].append((parse_ts(r["ts"]), r["event"], r))
    for v in ev.values():
        v.sort(key=lambda x: x[0])
    batches = merge_batches(r for r in rows if r["kind"] == "batch" and inwin(r))
    # planning: the train planner's candidate probes (one `plan` row each; seconds and verdict)
    plans = [r for r in rows if r["kind"] == "plan" and inwin(r) and isinstance(r.get("seconds"), (int, float))]
    plan_by = {}
    for r in plans:
        d = plan_by.setdefault(r.get("verdict") or "unknown", {"n": 0, "s": 0.0})
        d["n"] += 1
        d["s"] += r["seconds"]

    # waste: gate-minutes
    measured = [b for b in batches if b.get("gate_s") is not None]
    total_gate = sum(b["gate_s"] for b in measured)
    wasted = 0.0
    waste_by = Counter()
    for b in measured:
        if b.get("verdict") in ("red", "aborted", "infra"):
            wasted += b["gate_s"]
            waste_by[f"{b['verdict']}:{b.get('cause') or 'unknown'}"] += b["gate_s"]
        elif b.get("discarded_gate_s"):
            wasted += b["discarded_gate_s"]
            waste_by["re-gate after re-sync"] += b["discarded_gate_s"]

    # returned
    seen = {i for i, es in ev.items() if any(inwin(e[2]) and e[1] in ("ready", "batched", "landed", "returned") for e in es)}
    ret_by = defaultdict(set)
    for i, es in ev.items():
        for t, e, r in es:
            if e == "returned" and inwin(r):
                ret_by[r.get("cause") or "unknown"].add(i)
    returned = set().union(*ret_by.values()) if ret_by else set()

    # per-change timings
    build, wait, cycle, total, launch = [], [], [], [], []
    landed_issues = []
    for i, es in ev.items():
        landed = [t for t, e, r in es if e == "landed" and inwin(r)]
        claimed = [t for t, e, r in es if e == "claimed"]
        ready = [t for t, e, r in es if e == "ready"]
        if ready and claimed and any(since is None or t >= since for t in ready) and min(claimed) <= min(ready):
            build.append((min(ready) - min(claimed)).total_seconds())
        # READY to launch: every `launched` row in the window (a cycle took the change), measured from the
        # newest READY before it; the same change relaunched after a return counts once per launch.
        for lt_, e_, r_ in es:
            if e_ == "launched" and inwin(r_):
                before = [t for t in ready if t <= lt_]
                if before:
                    launch.append((lt_ - max(before)).total_seconds())
        if not landed:
            continue
        lt = max(landed)
        landed_issues.append(i)
        rdy = [t for t in ready if t <= lt]
        bat = [t for t, e, r in es if e == "batched" and t <= lt]
        if rdy:
            fr = max(rdy)
            wait.append(((max(bat) if bat and max(bat) >= fr else lt) - fr).total_seconds())
            cycle.append((lt - fr).total_seconds())
        if claimed and min(claimed) <= lt:
            total.append((lt - min(claimed)).total_seconds())
    rebases = [sum(1 for t, e, r in ev[i] if e == "rebase") for i in landed_issues]
    prechecks = [sum(1 for t, e, r in ev[i] if e == "precheck") for i in landed_issues]
    rebase_recorded = any(e == "rebase" for es in ev.values() for t, e, r in es)
    precheck_recorded = any(e == "precheck" for es in ev.values() for t, e, r in es)

    sizes = Counter(len(b["members"]) for b in batches)
    stage_tot = Counter()
    for b in batches:
        for k, v in (b.get("stages") or {}).items():
            stage_tot[k] += v
    stage_load_max = stage_load_peaks(batches)
    asm = [b["assembly_s"] for b in batches if b.get("assembly_s") is not None]
    pub = [b["publish_s"] for b in batches if b.get("publish_s") is not None]
    fill = [b["fill_wait_s"] for b in batches if b.get("fill_wait_s") is not None]   # #555: only a batch that waited
    red = Counter(b.get("cause") or "unknown" for b in batches if b.get("verdict") in ("red", "aborted", "infra"))
    pushrej = sum(b.get("push_rejected") or 0 for b in batches)
    resyncs = sum(b.get("resyncs") or 0 for b in batches)
    batch_rows, regates = batch_outcomes(ev, batches)
    ci_res = ci_figures(*(ci or ci_inputs(rows, since, until, {}, {"mode": "not-queried", "queried": 0, "cached": 0, "error": None})))
    annotate_batches_ci(batch_rows, rows, since, until, ci_res)

    # buckets: waste, returns and capacity vs demand
    bk = defaultdict(lambda: {"ready": 0, "landed": 0, "batches": 0, "gate_s": 0.0, "wasted_s": 0.0, "plan_s": 0.0,
                              "returned": set(), "seen": set()})
    for i, es in ev.items():
        for t, e, r in es:
            if not inwin(r):
                continue
            b = bk[bucket_key(t, bucket)]
            if e == "ready":
                b["ready"] += 1
            elif e == "landed":
                b["landed"] += 1
            if e in ("ready", "batched", "landed", "returned"):
                b["seen"].add(i)
            if e == "returned":
                b["returned"].add(i)
    for r in batches:
        b = bk[bucket_key(parse_ts(r["ts"]), bucket)]
        b["batches"] += 1
        if r.get("gate_s") is not None:
            b["gate_s"] += r["gate_s"]
            if r.get("verdict") in ("red", "aborted", "infra"):
                b["wasted_s"] += r["gate_s"]
            elif r.get("discarded_gate_s"):
                b["wasted_s"] += r["discarded_gate_s"]
    for r in plans:
        bk[bucket_key(parse_ts(r["ts"]), bucket)]["plan_s"] += r["seconds"]

    return {
        "window": {"since": iso(since) if since else None, "until": iso(until) if until else None},
        "waste": {
            "gate_s_total": total_gate if measured else None, "gate_s_wasted": wasted if measured else None,
            "share": (wasted / total_gate) if measured and total_gate else None,
            "batches_measured": len(measured), "batches_unmeasured": len(batches) - len(measured),
            "by": dict(waste_by),
            "changes_seen": len(seen), "changes_returned": len(returned),
            "returned_by_cause": {k: len(v) for k, v in ret_by.items()},
            "useful_returned": len(ret_by.get(USEFUL_CAUSE, set())),
            "rebases_per_change": dist(rebases) if rebase_recorded else None,
            "prechecks_per_change": dist(prechecks) if precheck_recorded else None,
        },
        "timings": {"build_s": dist(build), "wait_s": dist(wait), "cycle_s": dist(cycle), "claim_to_landed_s": dist(total),
                    "ready_to_launch_s": dist(launch)},
        "batches": {"count": len(batches), "size_distribution": {str(k): v for k, v in sorted(sizes.items())},
                    "assembly_s": dist(asm), "publish_s": dist(pub), "stage_s_total": dict(stage_tot),
                    "stage_load_max": stage_load_max,
                    "fill_wait_s": dist(fill), "fill_wait_s_total": sum(fill) if fill else None, "resyncs": resyncs, "push_rejected": pushrej, "red_by_cause": dict(red)},
        "planning": {"candidates": len(plans), "s_total": sum(r["seconds"] for r in plans) if plans else None,
                     "per_candidate_s": dist([r["seconds"] for r in plans]), "by_verdict": plan_by},
        "buckets": {k: {**v, "returned": len(v["returned"]), "seen": len(v["seen"])} for k, v in sorted(bk.items())},
        "landed": len(landed_issues),
        "batch_rows": batch_rows,
        "regates": regates,
        "ci": ci_res,
        "workers": worker_idle_gaps(claims or [], ev, since, until),
        "verdicts": verdict_idle(verdicts or {}, ev, since, until),
        "progress": progress_watchdog(progress or [], since, until, stall_hours),
        "hotfix": hotfix_ready_to_landed(ev, (hotfix or {}).get("lifecycle") or {}, since, until, label=(hotfix or {}).get("label"),
                                         labels_of=(hotfix or {}).get("labels_of"), readies_of=(hotfix or {}).get("readies_of"),
                                         threshold_s=(hotfix or {}).get("threshold_s") or HOTFIX_THRESHOLD_S),
    }


# ── CI verdict per landing ─────────────────────────────────────────────────
def landings_of(rows, since, until):
    """One landing per landed COMMIT in the window ({sha: {"sha", "ts" (the first landed row's time), "issues",
    "batch"}}) and the number of landed rows in the window that name no commit (an older writer)."""
    by, unrecorded = {}, 0
    for r in rows:
        if r["kind"] != "change" or r.get("event") != "landed":
            continue
        t = parse_ts(r["ts"])
        if (since is not None and t < since) or (until is not None and t >= until):
            continue
        sha = r.get("sha")
        if not sha:
            unrecorded += 1
            continue
        # a hand-written row may carry a prefix of a commit another row names in full: one landing, under the full name
        for known in list(by):
            if known != sha and (known.startswith(sha) or sha.startswith(known)):
                longer = max(known, sha, key=len)
                if longer != known:
                    by[longer] = by.pop(known)
                    by[longer]["sha"] = longer
                sha = longer
                break
        d = by.setdefault(sha, {"sha": sha, "ts": t, "issues": [], "batch": r.get("batch")})
        d["ts"] = min(d["ts"], t)
        if r["issue"] not in d["issues"]:
            d["issues"].append(r["issue"])
    return by, unrecorded


BATCH_ID_RE = re.compile(r"(?i)\b(?:train|batch)[/-]([A-Za-z0-9._-]+)")
SOLO_WINDOW_BEFORE_S, SOLO_WINDOW_AFTER_S = 24 * 3600, 600
RESOLVE_LOG_MAX = 20000   # first-parent commits read to resolve old rows' commits (a busy branch lands a few hundred a day)


def resolve_landed_commits(rows, repo_dir, integration, since, log=lambda m: print(m, file=sys.stderr)):
    """Gives a `landed` row written before the writer named its commit the commit the integration branch's
    first-parent log shows for it: a commit whose subject names the row's batch id (`train/<id>`, `batch/<id>`),
    else the newest commit starting `#<issue>` committed within a day before the row and ten minutes after it (the
    gate lands a rebased series; its committer time is before the push). Read-time only: the rows in the file are not
    rewritten, and a row nothing matches stays without a commit. Returns the number resolved."""
    todo = [r for r in rows if r["kind"] == "change" and r.get("event") == "landed" and not r.get("sha")]
    if not todo or not repo_dir or not (Path(repo_dir) / ".git").exists() and subprocess.run(["git", "-C", str(repo_dir), "rev-parse", "--git-dir"], capture_output=True).returncode != 0:
        return 0
    oldest = min(parse_ts(r["ts"]) for r in todo) - timedelta(seconds=SOLO_WINDOW_BEFORE_S)
    ref = f"origin/{integration}"
    if subprocess.run(["git", "-C", str(repo_dir), "rev-parse", "--verify", "-q", ref], capture_output=True).returncode != 0:
        ref = integration
    # No `--since`: git stops walking at the first commit older than it, and a fast-forwarded commit with an old date hides
    # every landing behind it. The walk is bounded by count and the cutoff is applied to each commit here.
    r = subprocess.run(["git", "-C", str(repo_dir), "log", "--first-parent", f"--max-count={RESOLVE_LOG_MAX}", "--format=%H%x1f%cI%x1f%s", ref],
                       capture_output=True, text=True)
    if r.returncode != 0:
        log(f"landing-report: could not read {ref} in {repo_dir} to resolve the commits of {len(todo)} landed row(s): {r.stderr.strip()[:200]}")
        return 0
    by_batch, by_issue = {}, defaultdict(list)
    for i, line in enumerate(r.stdout.splitlines()):
        h, cdate, subj = (line.split("\x1f") + ["", "", ""])[:3]
        t = parse_ts(cdate)
        if not t or t < oldest:
            continue
        m = BATCH_ID_RE.search(subj)
        if m:
            by_batch.setdefault(m.group(1), h)      # the newest commit naming the id (the log is newest first)
        m = re.match(r"#(\d+)\b", subj)
        if m:
            by_issue[int(m.group(1))].append((t, -i, h))   # a rebased series shares one second: the newest in the log wins the tie
    n = 0
    for row in todo:
        t = parse_ts(row["ts"])
        m = BATCH_ID_RE.search(str(row.get("batch") or ""))
        sha = by_batch.get(m.group(1)) if m else None
        if not sha:
            cands = [c for c in by_issue.get(row["issue"], []) if t - timedelta(seconds=SOLO_WINDOW_BEFORE_S) <= c[0] <= t + timedelta(seconds=SOLO_WINDOW_AFTER_S)]
            sha = max(cands)[2] if cands else None
        if sha:
            row["sha"] = sha
            n += 1
    if n:
        log(f"landing-report: resolved the commit of {n} of {len(todo)} landed row(s) that named none from {ref} (by batch id, else the issue's own commit)")
    return n


def cached_verdicts(rows, workflows=()):
    """The ledger's `ci-verdict` rows by commit (the last written wins), only those judged over the same workflow
    selection as this run (`workflows`, empty = every run on the branch): a verdict cached under another
    selection is not this one's."""
    want = sorted(set(workflows)) or None
    out = {}
    for r in rows:
        if r["kind"] == "ci-verdict" and r.get("sha") and parse_ts(r.get("verdict_ts")) and r.get("conclusion") \
                and r["conclusion"] not in CI_NOT_JUDGED and (sorted(set(r.get("workflows") or [])) or None) == want:
            out[r["sha"]] = {"status": r["conclusion"], "verdict_ts": parse_ts(r["verdict_ts"]), "run_id": r.get("run_id"),
                             "job": r.get("job") or None, "source": "cached"}
    return out


def run_time(r):
    return parse_ts(r.get("updated_at") or r.get("completed_at") or r.get("run_started_at"))


def judge_runs(runs, integration, workflows):
    """(status, verdict time, run id) from one commit's runs: a red conclusion at the FIRST failing run's end (when the
    red surfaced); `pending` while any kept run is not completed; `success` at the LAST successful run's end; `cancelled`
    when every completed run was superseded or skipped, `inconclusive` when none carries a conclusion; `none` when the
    commit has no run on the branch."""
    keep = [r for r in runs or [] if isinstance(r, dict)
            and not (integration and r.get("head_branch") and r["head_branch"] != integration)
            and not (workflows and r.get("name") not in workflows)]
    if not keep:
        return "none", None, None
    far = datetime.max.replace(tzinfo=timezone.utc)
    done = [r for r in keep if r.get("status") == "completed"]
    red = sorted((r for r in done if r.get("conclusion") in RED_CONCLUSIONS), key=lambda r: run_time(r) or far)   # a timed one first
    if red:
        return red[0]["conclusion"], run_time(red[0]), str(red[0].get("id") or "") or None
    if len(done) < len(keep):
        return "pending", None, None
    judged = [r for r in done if r.get("conclusion") == "success"]           # a completed run with no conclusion judged nothing
    timed = [r for r in (judged or done) if run_time(r)]
    last = max(timed, key=run_time) if timed else (judged or done)[-1]      # no run carries a time: the verdict stands, its time is unknown
    status = "success" if judged else ("cancelled" if any(r.get("conclusion") in NO_VERDICT_CONCLUSIONS for r in done) else "inconclusive")
    return status, run_time(last), str(last.get("id") or "") or None


def fetch_runs(cmd, repo_dir, sha, integration):
    """One commit's runs from the forge: `cmd` (SHA and BRANCH on its argv, a JSON array on stdout), else `gh api` in
    `repo_dir`. Returns (runs, None) or (None, error)."""
    if cmd:
        argv = ["bash", "-c", f'{cmd} "$@"', "_", sha, integration]
    else:
        argv = ["gh", "api", "-X", "GET", "repos/{owner}/{repo}/actions/runs", "-f", f"head_sha={sha}", "-f", f"branch={integration}",
                "-f", "per_page=100", "--jq", ".workflow_runs"]
    try:
        r = subprocess.run(argv, cwd=repo_dir if Path(repo_dir).is_dir() else None, capture_output=True, text=True, timeout=CI_RUNS_TIMEOUT_S)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, f"{argv[0]}: {e}"
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:300]
    try:
        runs = json.loads(r.stdout or "[]")
    except json.JSONDecodeError as e:
        return None, f"unreadable runs JSON: {e}"
    if isinstance(runs, dict):
        runs = runs.get("workflow_runs") or []
    return (runs, None) if isinstance(runs, list) else (None, "the runs JSON is not a list")


def job_time(j):
    return parse_ts(j.get("completed_at") or j.get("updated_at"))


def bounding_job(jobs, status):
    """The job of the judging run that bounds the verdict: for a red verdict the FIRST job to complete with a red
    conclusion (where the red surfaced; a job carrying no time is last); for any other verdict the LAST job to
    complete (what the lag waited for; a job carrying no time is first). None when the run has no completed job."""
    done = [j for j in jobs or [] if isinstance(j, dict) and j.get("name") and j.get("status") == "completed"]
    if not done:
        return None
    far = datetime.max.replace(tzinfo=timezone.utc)
    near = datetime.min.replace(tzinfo=timezone.utc)
    if status in RED_CONCLUSIONS:
        red = [j for j in done if j.get("conclusion") in RED_CONCLUSIONS]
        return min(red, key=lambda j: job_time(j) or far)["name"] if red else None
    judged = [j for j in done if j.get("conclusion") == "success"] or done
    return max(judged, key=lambda j: job_time(j) or near)["name"]


def fetch_jobs(cmd, repo_dir, run_id):
    """One run's jobs from the forge: `cmd` (RUN_ID on its argv, a JSON array on stdout), else `gh api` in
    `repo_dir`. Returns (jobs, None) or (None, error)."""
    if cmd:
        argv = ["bash", "-c", f'{cmd} "$@"', "_", str(run_id)]
    else:
        argv = ["gh", "api", "-X", "GET", f"repos/{{owner}}/{{repo}}/actions/runs/{run_id}/jobs", "-f", "per_page=100", "--jq", ".jobs"]
    try:
        r = subprocess.run(argv, cwd=repo_dir if Path(repo_dir).is_dir() else None, capture_output=True, text=True, timeout=CI_RUNS_TIMEOUT_S)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, f"{argv[0]}: {e}"
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:300]
    try:
        jobs = json.loads(r.stdout or "[]")
    except json.JSONDecodeError as e:
        return None, f"unreadable jobs JSON: {e}"
    if isinstance(jobs, dict):
        jobs = jobs.get("jobs") or []
    return (jobs, None) if isinstance(jobs, list) else (None, "the jobs JSON is not a list")


def resolve_ci(landings, cached, mode, fetch, judge, write, log=lambda m: print(m, file=sys.stderr), jobs_of=None):
    """Each landing's verdict: the cached one, else (mode `auto`) the forge's answer (`fetch(sha)` -> (runs, error)),
    judged by `judge(runs)`, its bounding job read by `jobs_of(run_id)` -> (jobs, error) when given, and cached by
    `write(sha, status, verdict_ts, run_id, job)` when terminal. Returns (verdicts by sha, meta: mode, queried,
    cached, unknown, error, jobs_unread)."""
    out, meta = {}, {"mode": mode, "queried": 0, "cached": 0, "error": None, "unknown": 0, "jobs_unread": 0, "jobs_error": None}
    for sha, L in sorted(landings.items(), key=lambda kv: kv[1]["ts"]):
        if sha in cached:
            out[sha] = cached[sha]
            meta["cached"] += 1
            continue
        if mode == "off":
            out[sha] = {"status": "not-queried", "verdict_ts": None, "run_id": None, "source": None}
            continue
        runs, err = fetch(sha)
        meta["queried"] += 1
        if err is not None:
            out[sha] = {"status": "unknown", "verdict_ts": None, "run_id": None, "source": "queried", "error": err}
            meta["error"] = meta["error"] or err
            meta["unknown"] += 1
            continue
        status, vts, rid = judge(runs)
        job = None
        if status not in CI_NOT_JUDGED and rid and jobs_of is not None:
            jobs, jerr = jobs_of(rid)
            if jerr is not None:
                meta["jobs_unread"] += 1
                meta["jobs_error"] = meta["jobs_error"] or jerr
            else:
                job = bounding_job(jobs, status)
        out[sha] = {"status": status, "verdict_ts": vts, "run_id": rid, "job": job, "source": "queried"}
        if status not in CI_NOT_JUDGED and vts is not None:     # an untimed verdict is reported, not cached: asked again
            write(sha, status, vts, rid, job)
    if meta["unknown"]:
        log(f"landing-report: the forge could not be reached for {meta['unknown']} landed commit(s) (CI verdict unknown, nothing cached): {meta['error']}")
    if meta["jobs_unread"]:
        log(f"landing-report: the jobs of {meta['jobs_unread']} judging run(s) could not be read (bounding job not read, the verdict cached without it): {meta['jobs_error']}")
    return out, meta


def every_landing(rows):
    """Every landing the ledger knows, in or out of the window, recorded commit or not: [(key, ts)], one per landed
    commit (key = the commit), and one per batch, else per row, for landed rows that name no commit (key = the batch
    id, else `issue@ts`). What a red verdict's "landings before it" are counted over: a landing just past the window's
    end, or one whose row carries no commit, still stacked on the red."""
    by = {}
    for r in rows:
        if r["kind"] != "change" or r.get("event") != "landed":
            continue
        t = parse_ts(r["ts"])
        key = r.get("sha") or (f"batch:{r['batch']}" if r.get("batch") else f"{r['issue']}@{r['ts']}")
        by[key] = min(by.get(key, t), t)
    return list(by.items())


def ci_inputs(rows, since, until, verdicts, meta):
    landings, unrecorded = landings_of(rows, since, until)
    return landings, unrecorded, verdicts, meta, every_landing(rows)


def ci_figures(landings, unrecorded, verdicts, meta, universe=None):
    """The CI figures of the window's landings. n/a and unknown are told apart from 0: a figure is None when the
    forge was not asked or could not answer for every landing that lacks a verdict. `universe` is every landing the
    ledger knows ([(key, ts)], every_landing), the set a red's stacked landings are counted over."""
    universe = universe if universe is not None else [(sha, L["ts"]) for sha, L in landings.items()]
    counts = Counter()
    jobs = Counter()
    lag, red = [], []
    for sha, L in landings.items():
        v = verdicts.get(sha) or {"status": "not-queried", "verdict_ts": None, "run_id": None}
        L["status"], L["verdict_ts"], L["run_id"], L["lag_s"], L["job"] = v["status"], v.get("verdict_ts"), v.get("run_id"), None, v.get("job") or None
        if v["status"] in CI_NOT_JUDGED:
            counts[v["status"]] += 1
            continue
        counts["judged"] += 1
        if L["job"]:
            jobs[L["job"]] += 1
        else:
            counts["job_unread"] += 1
        if v.get("verdict_ts") is None:
            counts["untimed"] += 1            # a terminal verdict whose runs carry no time: judged, lag unknown
            continue
        L["lag_s"] = (v["verdict_ts"] - L["ts"]).total_seconds()
        if L["lag_s"] < 0:                    # the row is written after the push; a verdict faster than that is a lag of 0
            counts["clamped"] += 1
            L["lag_s"] = 0.0
        lag.append(L["lag_s"])
    stacked = set()
    for L in sorted(landings.values(), key=lambda x: x["ts"]):
        L["landings_before_verdict"] = None
        if L["status"] not in RED_CONCLUSIONS or L["status"] in CI_NOT_JUDGED:
            continue
        if L["verdict_ts"] is not None:
            before = {k for k, t in universe if k != L["sha"] and L["ts"] <= t < L["verdict_ts"]}   # rows are second-resolution
            L["landings_before_verdict"] = len(before)
            stacked |= before
        red.append({"sha": L["sha"], "issues": L["issues"], "landed_ts": iso(L["ts"]), "verdict_ts": iso(L["verdict_ts"]) if L["verdict_ts"] else None,
                    "conclusion": L["status"], "lag_s": L["lag_s"], "run_id": L["run_id"], "job": L["job"], "landings_before_verdict": L["landings_before_verdict"]})
    unanswered = counts["unknown"] + counts["not-queried"]
    known = bool(counts["judged"]) or not unanswered     # nothing is known of the reds when every landing went unanswered
    return {"landings": len(landings), "unrecorded": unrecorded, "judged": counts["judged"], "pending": counts["pending"],
            "none": counts["none"], "unknown": counts["unknown"], "not_queried": counts["not-queried"],
            "untimed": counts["untimed"], "lag_clamped": counts["clamped"], "complete": not unanswered,
            "queried": meta.get("queried", 0), "cached": meta.get("cached", 0), "mode": meta.get("mode"), "forge_error": meta.get("error"),
            "off_reason": meta.get("off_reason"), "workflows": sorted(meta.get("workflows") or []),
            "lag_s": {"n": len(lag), "p50": quant(lag, 0.5), "p75": quant(lag, 0.75), "max": max(lag) if lag else None},
            "bounding_jobs": [{"job": j, "n": n} for j, n in jobs.most_common()], "job_unread": counts["job_unread"],
            "red": red, "red_count": len(red) if known else None,
            "landings_before_red_verdicts": sum(r["landings_before_verdict"] or 0 for r in red) if known else None,
            "landings_before_red_verdicts_distinct": len(stacked) if known else None,
            "by_sha": {sha: {"status": L["status"], "lag_s": L.get("lag_s"), "job": L.get("job"), "landings_before_verdict": L.get("landings_before_verdict")}
                       for sha, L in landings.items()}}


def annotate_batches_ci(batch_rows, rows, since, until, ci_res):
    """Each batch row gets the CI verdict of the commit its landed members landed in (`ci`: status, lag, landings
    before the verdict), None when no landed member names a commit."""
    by_issue_batch, by_issue = {}, defaultdict(list)
    for r in rows:
        if r["kind"] == "change" and r.get("event") == "landed" and r.get("sha"):
            by_issue_batch[(r["issue"], r.get("batch"))] = r["sha"]
            by_issue[r["issue"]].append((parse_ts(r["ts"]), r["sha"]))

    def nearest(n, bt):   # the issue's landed row closest to the batch's time, at or after it first (a re-landing is a later row)
        rows_ = by_issue.get(n) or []
        after = [(t, sha) for t, sha in rows_ if t >= bt]
        return min(after)[1] if after else (max(rows_)[1] if rows_ else None)

    for row in batch_rows:
        row["ci"] = None
        bt = parse_ts(row["ts"])
        for n in row["landed"]:
            sha = by_issue_batch.get((n, row["batch"])) or nearest(n, bt)
            if sha and sha in ci_res["by_sha"]:
                row["ci"] = dict(ci_res["by_sha"][sha], sha=sha)
                break


def ci_cell(c):
    """The Batches table cell: `success 1.7h`, `failure 2.5h (2 landed before the verdict)`, `pending`, `no run`, `unknown`, `-`."""
    if not c:
        return "-"
    st = c["status"]
    if st in CI_NOT_JUDGED:
        return {"none": "no run", "not-queried": "not queried"}.get(st, st)
    if c.get("lag_s") is None:
        return f"{st} (time unknown)"
    before = c.get("landings_before_verdict")
    return f"{st} {human(c['lag_s'])}" + (f" in {c['job']}" if c.get("job") else "") + (f" ({before} landed before the verdict)" if before else "")


def ci_lag_text(ci, with_max=False):
    """`p50 X, p75 Y[, max Z] (n=.. of .. landed commits; pending ..; ...)`, or the n/a / unknown that applies."""
    n = ci["landings"]
    if n == 0:
        return "n/a (no landed row carries its commit)" if ci["unrecorded"] else "n/a (nothing landed)"
    if ci["judged"] == 0 and ci["not_queried"] == n:
        return f"n/a (not queried, {ci.get('off_reason') or '--ci off'}; {n} landed commits)"
    if ci["judged"] == 0 and ci["unknown"] and ci["unknown"] + ci["not_queried"] == n:
        return f"unknown (the forge could not be reached for {ci['unknown']} landed commits: {ci['forge_error'] or 'no answer'})"
    d = ci["lag_s"]
    head = "n/a" if not d["n"] else f"p50 {human(d['p50'])}, p75 {human(d['p75'])}" + (f", max {human(d['max'])}" if with_max else "")
    parts = [f"n={d['n']} of {n} landed commits"]
    for key, label in (("pending", "pending"), ("none", "no run"), ("unknown", "unknown"), ("not_queried", "not queried")):
        if ci[key]:
            parts.append(f"{label} {ci[key]}")
    if ci["untimed"]:
        parts.append(f"{ci['untimed']} judged without a time")
    if ci["lag_clamped"]:
        parts.append(f"{ci['lag_clamped']} verdict{'s' if ci['lag_clamped'] != 1 else ''} before the row (lag 0)")
    if ci["unrecorded"]:
        parts.append(f"{ci['unrecorded']} landed row{'s carry' if ci['unrecorded'] != 1 else ' carries'} no commit")
    return head + " (" + "; ".join(parts) + ")"


def ci_job_text(ci):
    """`bounding job: Backend Tests (vitest) 41, lint 2 (not read for 1)`: the job that bounds each judged landing's
    verdict, by count, so the lag has a name; `bounding job: not read` when none was, nothing when nothing was judged."""
    if not ci["judged"]:
        return ""
    jobs, unread = ci.get("bounding_jobs") or [], ci.get("job_unread") or 0
    if not jobs:
        return "bounding job: not read"
    return "bounding job: " + ", ".join(f"{j['job']} {j['n']}" for j in jobs) + (f" (not read for {unread})" if unread else "")


def ci_red_text(ci):
    k, before = ci["red_count"], ci["landings_before_red_verdicts"]
    if k is None:
        return "judged red by CI: unknown; landings that happened before those verdicts: unknown"
    gaps = [f"{ci['unknown']} unknown"] * bool(ci["unknown"]) + [f"{ci['not_queried']} not queried"] * bool(ci["not_queried"])
    return f"judged red by CI: {k} landing{'s' if k != 1 else ''}; landings that happened before those verdicts: {before}" \
        + (f" ({ci['landings_before_red_verdicts_distinct']} distinct)" if k > 1 else "") \
        + (f" (both at least: {', '.join(gaps)} of the landed commits)" if gaps else "") \
        + (f"; workflows judged: {', '.join(ci['workflows'])}" if ci.get("workflows") else "")


def member_outcomes(es, bid, batch_ts):
    """One member's outcome in batch `bid`, read from its events: `landed`, `returned:<cause>` or `open`
    (no outcome row yet, or none the writer recorded). The span judged runs from the member's `batched`
    row for this batch (else the batch row's time) to its next `batched` row for another batch, because
    a train's `returned` rows name no batch."""
    starts = [t for t, e, r in es if e == "batched" and r.get("batch") == bid and t <= batch_ts]
    start = max(starts) if starts else batch_ts
    ends = [t for t, e, r in es if e == "batched" and r.get("batch") != bid and t > start]
    end = min(ends) if ends else None
    # rows are second-resolution: an outcome stamped in the same second as the next `batched` row belongs here
    span = [(e, r) for t, e, r in es if t >= start and (end is None or t < end or (t == end and e != "batched"))]
    if any(e == "landed" and r.get("batch") in (bid, None) for e, r in span):
        return "landed"
    returned = [r for e, r in span if e == "returned"]
    return f"returned:{returned[0].get('cause') or 'unknown'}" if returned else "open"


def batch_load_max(b):
    """The highest host 1-minute load any stage of the batch recorded (start or end), or None when the row
    carries no `stage_load` (written before the column existed, or by a gate that read none)."""
    loads = [x for pair in (b.get("stage_load") or {}).values() for x in (pair or []) if x is not None]
    return max(loads) if loads else None


def fill_wait_text(b):
    """#555: the batches whose cycle waited for pre-checks in flight before its plan, and how long; `none` when no
    batch row of the window carries a wait (the feature is off, or never waited)."""
    d = b.get("fill_wait_s") or {"n": 0}
    if not d["n"]:
        return "none"
    return (f"{d['n']} of {b['count']} batches waited, {human(b['fill_wait_s_total'])} in all "
            f"(p50 {human(d['p50'])}, max {human(d['max'])})")


def stage_load_peaks(batches):
    """Per stage name, the highest load recorded over the window's batches: {name: {"start": max|None, "end": max|None, "n": rows}}.
    A stage under a load far above the core count is the host's problem, not the code's; this is where it shows."""
    out = {}
    for b in batches:
        for k, pair in (b.get("stage_load") or {}).items():
            d = out.setdefault(k, {"start": None, "end": None, "n": 0})
            d["n"] += 1
            for side, v in zip(("start", "end"), (pair or [None, None])):
                if v is not None and (d[side] is None or v > d[side]):
                    d[side] = v
    return out


def batch_outcomes(ev, batches):
    """Per-batch rows (members and their outcomes) in time order, and the re-gates among them.

    A re-gate is a batch that gates again a change an earlier NON-GREEN batch of the window already
    gated: the same members after an infrastructure red, the halves of a bisection after a red, a
    member innocent of a red gated again without the culprit. Its reason is the latest such earlier
    batch's `verdict:cause`; counted once per batch with its gate seconds (n/a stays unmeasured).
    The culprit's own next gate after a `defect` return, fixed and re-READY'd, counts too: the ledger
    carries no tip to tell a fixed change from the same one, so the figure is a ceiling the README
    says so about."""
    rows, by, seen_red = [], {}, []
    for b in sorted(batches, key=lambda b: parse_ts(b["ts"])):
        bt, bid, members = parse_ts(b["ts"]), b["batch"], set(b["members"])
        outcomes = {n: member_outcomes(ev.get(n, []), bid, bt) for n in b["members"]}
        row = {"batch": bid, "ts": b["ts"], "members": list(b["members"]), "verdict": b.get("verdict"), "cause": b.get("cause"),
               "gate_s": b.get("gate_s"), "load_max": batch_load_max(b), "landed": [n for n, o in outcomes.items() if o == "landed"],
               "returned": {n: o.split(":", 1)[1] for n, o in outcomes.items() if o.startswith("returned:")},
               "open": [n for n, o in outcomes.items() if o == "open"], "regate_of": None}
        earlier = [(ts, reason) for ts, ms, reason in seen_red if ms & members]
        if earlier:
            reason = earlier[-1][1]
            row["regate_of"] = reason
            d = by.setdefault(reason, {"n": 0, "s": 0.0, "unmeasured": 0})
            d["n"] += 1
            if b.get("gate_s") is None:
                d["unmeasured"] += 1
            else:
                d["s"] += b["gate_s"]
        if b.get("verdict") in ("red", "aborted", "infra"):
            seen_red.append((bt, members, f"{b['verdict']}:{b.get('cause') or 'unknown'}"))
        rows.append(row)
    return rows, {"count": sum(d["n"] for d in by.values()), "gate_s": sum(d["s"] for d in by.values()), "by": by}


# ── the self-improvement loop (week page) ─────────────────────────────────
SPLIT_LABELS = (("dev", "dev"), ("heldout", "held-out"))
DECISIONS = ("accept", "reject", "inconclusive")


def analyst_report(ledgers, since, until, repo_id):
    """analyze-traces.py --json over trace-build.py's traces of the attempts started in [since, until):
    (report, None), or (None, reason) when the trace tooling is missing or fails."""
    build, analyst = HERE / "trace-build.py", HERE / "analyze-traces.py"
    if not build.is_file() or not analyst.is_file():
        return None, "trace tooling not installed"
    with tempfile.TemporaryDirectory() as tmp:
        traces = Path(tmp) / "traces.jsonl"
        steps = (("trace-build", [build, *(x for name, path in ledgers.items() for x in (f"--{name}", path)),
                                  "--out", traces, "--since", iso(since), "--until", iso(until), *(["--repo-id", repo_id] if repo_id else [])]),
                 ("analyze-traces", [analyst, "--traces", traces, "--json"]))
        for name, argv in steps:
            r = subprocess.run([sys.executable, *map(str, argv)], capture_output=True, text=True)
            if r.returncode != 0:
                return None, f"{name} failed: " + (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:200]
    try:
        report = json.loads(r.stdout)
    except json.JSONDecodeError:
        return None, "analyze-traces printed no JSON"
    return (report, None) if isinstance(report, dict) else (None, "analyze-traces printed no JSON")


def loop_findings(ledgers, since, until, repo_id):
    """The analyst's findings over the week's attempts: {classes, traces (covered), corpus, top: [{id, key, count}]},
    or {na: reason} when the trace tooling is missing or fails."""
    report, na = analyst_report(ledgers, since, until, repo_id)
    if report is None:
        return {"na": na}
    findings = report.get("findings") or []
    return {"classes": len(findings), "traces": len({t for f in findings for t in f.get("traces") or []}),
            "corpus": report.get("corpus"), "top": [{"id": f["id"], "key": f.get("key"), "count": f["count"]} for f in findings[:3]]}


def dated_rows(path):
    """(ts, row) for every JSON object line of `path` with a parseable `ts`, or None when the file is missing."""
    if not Path(path).is_file():
        return None
    rows = []
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            r = json.loads(line)
        except json.JSONDecodeError:
            continue
        t = parse_ts(r.get("ts")) if isinstance(r, dict) else None
        if t:
            rows.append((t, r))
    return rows


def week_rows(path, since, until):
    """The JSON rows of `path` whose `ts` is in [since, until), or None when the file is missing."""
    rows = dated_rows(path)
    return None if rows is None else [r for t, r in rows if since <= t < until]


def decision_of(r):
    return r.get("decision") if r.get("decision") in DECISIONS else ("accept" if r.get("accepted") is True else "reject")


def loop_evals(path, since, until):
    """Per split, the week's eval runs: {dev: {passes, runs, cases} | None, heldout: ...}, or {na: reason}."""
    rows = week_rows(path, since, until)
    if rows is None:
        return {"na": "no eval results file"}
    if not rows:
        return {"na": "no eval run in the week"}
    out = {}
    for split, _ in SPLIT_LABELS:
        mine = [r for r in rows if r.get("split") == split]
        out[split] = {"passes": sum(r.get("pass") is True for r in mine), "runs": len(mine),
                      "cases": len({r.get("case") for r in mine})} if mine else None
    return out


def decision_cases(value):
    """Read optional case evidence without invalidating a decision with a partial record."""
    if not isinstance(value, dict):
        return {}
    cases = {}
    for split, items in value.items():
        if not isinstance(items, dict):
            continue
        for case, item in items.items():
            if not isinstance(item, dict) or item.get("status") not in ("improved", "regressed", "unchanged", "insufficient"):
                continue
            counts = (item.get("before"), item.get("after"))
            if all(isinstance(pair, list) and len(pair) == 2 and all(type(n) is int for n in pair) for pair in counts):
                cases.setdefault(split, {})[case] = item
    return cases


def loop_changes(path, since, until):
    """The week's harness-change decisions: {accept|reject|inconclusive: {n, findings}}, or {na: reason}."""
    rows = week_rows(path, since, until)
    if rows is None:
        return {"na": "no eval decisions file"}
    out = {d: {"n": 0, "findings": []} for d in DECISIONS}
    for r in rows:
        d = decision_of(r)
        out[d]["n"] += 1
        cases = decision_cases(r.get("cases"))
        if cases:
            items = [item for split in cases.values() for item in split.values()]
            counts = Counter(item["status"] for item in items)
            counts["conflicting"] = sum(item.get("conflicting") is True for item in items)
            protected = r.get("protected_regressions")
            out[d].setdefault("case_outcomes", []).append({
                "finding": r.get("finding"), "counts": dict(counts), "cases": cases,
                "protected_regressions": [case for case in protected if isinstance(case, str)] if isinstance(protected, list) else [], "reason": r.get("reason"),
            })
        if isinstance(r.get("finding"), str) and r["finding"] and r["finding"] not in out[d]["findings"]:
            out[d]["findings"].append(r["finding"])
    return out


# An accepted change, followed through merge and deployment to the failure it targets (#440).
TRACK_LOOKBACK_WEEKS = 4
OBSERVE_WINDOW = timedelta(days=7)


def same_sha(a, b):
    """One sha names the other: equal, or one a prefix (of at least 7 characters) of the other."""
    a, b = str(a or "").lower(), str(b or "").lower()
    return min(len(a), len(b)) >= 7 and (a.startswith(b) or b.startswith(a))


def git_contains(repo, ancestor, descendant):
    """True when the harness checkout `repo` has `ancestor` in `descendant`'s history; False when it can tell it does not."""
    if not repo or not all(re.fullmatch(r"[0-9a-fA-F]{7,64}", str(x)) for x in (ancestor, descendant)):
        return False
    try:
        r = subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", str(ancestor), str(descendant)],
                           capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return False
    return r.returncode == 0


def finding_matches(target, f):
    """A decision's finding (`id` or `id:key`) names this analyst finding."""
    fid, sep, key = str(target or "").partition(":")
    return f.get("id") == fid and (not sep or str(f.get("key")) == key)


def observe(finding, ledgers, deployed, until, repo_id):
    """The target failure in the attempts started in the OBSERVE_WINDOW before the deployment and in the one after
    it (cut at the report's end): {before|after: {since, until, failures, eligible}}, or {na: reason}."""
    out = {}
    for side, lo, hi in (("before", deployed - OBSERVE_WINDOW, deployed), ("after", deployed, min(deployed + OBSERVE_WINDOW, until))):
        report, na = analyst_report(ledgers, lo, hi, repo_id)
        if report is None:
            return {"na": na}
        failed = {t for f in report.get("findings") or [] if finding_matches(finding, f) for t in f.get("traces") or []}
        out[side] = {"since": iso(lo), "until": iso(hi), "failures": len(failed),
                     "eligible": (report.get("corpus") or 0) - (report.get("ticks") or 0)}
    # a name that matches nothing reads as "0 failing": say so, unless there was nothing to observe
    out["seen"] = any(o["failures"] for o in out.values()) or not any(o["eligible"] for o in out.values())
    return out


def loop_tracked(decisions_path, track_path, ledgers, since, until, repo_id, harness_repo):
    """Every change accepted in the week or the TRACK_LOOKBACK_WEEKS before it, with the stages it reached:
    {changes: [{finding, after, accepted, merged, deployed, observed}]}, a stage not recorded being None; or {na: reason}."""
    rows = dated_rows(decisions_path)
    if rows is None:
        return {"na": "no eval decisions file"}
    start = since - timedelta(weeks=TRACK_LOOKBACK_WEEKS)
    accepted = {}
    for t, r in rows:
        finding, after = r.get("finding"), r.get("after")
        if decision_of(r) == "accept" and start <= t < until:
            # a field of the wrong type is a partial record: show it unnamed rather than fail the week page
            key = (finding if isinstance(finding, str) else None, after if isinstance(after, str) else "")
            if key not in accepted or t < accepted[key]:
                accepted[key] = t
    if not accepted:
        return {"na": f"no change accepted in the week or the {TRACK_LOOKBACK_WEEKS} weeks before it"}
    track = [(t, r) for t, r in (dated_rows(track_path) or []) if t < until]
    merges = sorted(((t, r) for t, r in track if r.get("event") == "merged"), key=lambda x: x[0])
    deploys = sorted(((t, r) for t, r in track if r.get("event") == "deployed" and isinstance(r.get("sha"), str) and r["sha"]), key=lambda x: x[0])
    out = []
    for (finding, after), t in sorted(accepted.items(), key=lambda kv: kv[1]):
        item = {"finding": finding, "after": after or None, "accepted": iso(t), "merged": None, "deployed": None, "observed": None}
        merged = next(((mt, mr) for mt, mr in merges if after and same_sha(mr.get("after"), after)), None)
        if merged:
            item["merged"] = {"ts": iso(merged[0]), "pr": merged[1].get("pr"), "sha": merged[1].get("sha") or merged[1].get("after")}
        shas = [x for x in ((item["merged"] or {}).get("sha"), after) if x]
        deployed = next(((dt, dr) for dt, dr in deploys if dt >= t
                         and any(same_sha(dr["sha"], x) or git_contains(harness_repo, x, dr["sha"]) for x in shas)), None)
        if deployed:
            item["deployed"] = {"ts": iso(deployed[0]), "version": deployed[1].get("version"), "sha": deployed[1]["sha"]}
            item["observed"] = observe(finding, ledgers, deployed[0], until, repo_id)
        out.append(item)
    return {"changes": out}


def short_ts(s):
    return s[:16].replace("T", " ") + "Z" if s else "n/a"


def tracked_text(tr):
    if "na" in tr:
        return [f"  - Accepted changes: n/a ({tr['na']})"]
    out = [f"  - Accepted changes (the week and the {TRACK_LOOKBACK_WEEKS} weeks before it): {len(tr['changes'])}"]
    for c in tr["changes"]:
        stages = [f"accepted {short_ts(c['accepted'])}"]
        m, d, o = c["merged"], c["deployed"], c["observed"]
        stages.append("merged: not recorded" if m is None else
                      f"merged {short_ts(m['ts'])}" + (f" via {m['pr']}" if m.get("pr") else " (no pull request recorded)") + f" as {str(m['sha'])[:10]}")
        stages.append("deployed: not recorded" if d is None else
                      f"deployed {short_ts(d['ts'])} as " + (d["version"] or "an unnamed version") + f" ({str(d['sha'])[:10]})")
        if o is None:
            stages.append("observed: n/a (not deployed)")
        elif "na" in o:
            stages.append(f"observed: n/a ({o['na']})")
        else:
            sides = []
            for side in ("before", "after"):
                x = o[side]
                sides.append(f"{side} {x['failures']} failing of {x['eligible']} attempts" if x["eligible"]
                             else f"{side}: no attempt observed")
            stages.append(f"observed (attempts started within {OBSERVE_WINDOW.days} days of the deployment): " + ", ".join(sides)
                          + ("" if o["after"]["eligible"] else ", so the after-count is not a result yet")
                          + ("" if o["seen"] else "; the finding was seen in neither window, so check its name"))
        out.append(f"    - {c['finding'] or 'Unnamed finding'} ({str(c['after'] or 'no sha')[:10]}): " + "; ".join(stages))
    return out


def findings_text(f):
    if "na" in f:
        return f"n/a ({f['na']})"
    top = "; ".join(f"{x['id']}: {x['key']}, {x['count']}" if x["key"] is not None else f"{x['id']}, {x['count']}" for x in f["top"])
    return f"{f['classes']} class{'es' if f['classes'] != 1 else ''} covering {f['traces']} of {f['corpus']} traces" + (f"; top {top}" if top else "")


def evals_text(e):
    if "na" in e:
        return f"n/a ({e['na']})"
    return "; ".join(f"{label} n/a" if e[split] is None else f"{label} {e[split]['passes']}/{e[split]['runs']} passing over {e[split]['cases']} case{'s' if e[split]['cases'] != 1 else ''}"
                     for split, label in SPLIT_LABELS)


def changes_text(c):
    if "na" in c:
        return f"n/a ({c['na']})"
    summary = "; ".join(f"{label} {c[d]['n']}" + (f" ({', '.join(c[d]['findings'])})" if c[d]["findings"] else "")
                        for d, label in zip(DECISIONS, ("accepted", "rejected", "inconclusive")))
    lines = [summary]
    for d in DECISIONS:
        for evidence in c[d].get("case_outcomes", []):
            counts = evidence["counts"]
            outcomes = ", ".join(f"{counts.get(k, 0)} {k}" for k in ("improved", "regressed", "unchanged", "insufficient", "conflicting"))
            lines.append(f"    - {evidence['finding'] or 'Unnamed finding'} ({d}): {outcomes}")
            if evidence["protected_regressions"]:
                lines.append("      - Protected regressions: " + ", ".join(evidence["protected_regressions"]))
            if d == "inconclusive" and evidence["reason"]:
                lines.append(f"      - {evidence['reason']}")
            for split, cases in evidence["cases"].items():
                for case, item in cases.items():
                    b, a = item["before"], item["after"]
                    status = item["status"] + (", conflicting repeats" if item.get("conflicting") is True else "")
                    lines.append(f"      - {split}/{case}: {b[0]}/{b[1]} → {a[0]}/{a[1]} ({status})")
    return "\n".join(lines)


# ── markdown ───────────────────────────────────────────────────────────────
def ready_to_launch_text(t):
    """The READY-to-launch gap, or why it is n/a: a ledger written before the `launched` event existed carries none."""
    d = t.get("ready_to_launch_s") or {"n": 0}
    if not d["n"]:
        return "n/a (no `launched` row: the cycle that writes it is not installed, or nothing was launched)"
    return f"p50 {human(d['p50'])}, p90 {human(d['p90'])}, max {human(d['max'])} (n={d['n']})"


def idle_gap_text(a):
    """A worker's wait between banking and its next claim, or why it is n/a (no `claimed` lifecycle event
    names a worker: the issue-events ledger is missing, or every claim was the first of its worker)."""
    w = a.get("workers") or {"idle_gap_s": {"n": 0}, "workers": 0, "claims": 0}
    d = w["idle_gap_s"]
    if not d["n"]:
        return ("n/a (no worker claimed a second issue after a READY in the window"
                + ("; no `claimed` lifecycle event read: pass --issue-events" if not w["claims"] else "") + ")")
    return f"p50 {human(d['p50'])}, p90 {human(d['p90'])}, max {human(d['max'])} (n={d['n']} over {w['workers']} workers)"


def verdict_idle_text(a):
    """A worker's wait between a green pre-check verdict and its READY, with the watchdog's nudges, or why n/a."""
    v = a.get("verdicts") or {"after_verdict_s": {"n": 0}, "workers": 0, "verdicts": 0, "nudges": 0, "nudged_idle_s_total": None}
    d = v["after_verdict_s"]
    nudged = (f"; nudged {v['nudges']}" + (f" ({human(v['nudged_idle_s_total'])} idle when nudged)" if v["nudged_idle_s_total"] is not None else "")) if v["nudges"] else ""
    if not d["n"]:
        return ("n/a (no PASS verdict lifecycle event followed by a READY in the window"
                + ("; the verdict watchdog records them: pass --issue-events" if not v["verdicts"] else "") + ")" + nudged)
    return f"p50 {human(d['p50'])}, p90 {human(d['p90'])}, max {human(d['max'])} (n={d['n']} over {v['workers']} workers){nudged}"


def progress_text(a):
    """The progress watchdog's events, its stuck/full split and the hours-saved estimate with its basis, or none."""
    pw = a.get("progress") or {"total": 0}
    if not pw["total"]:
        return "none (no progress-watchdog lifecycle event in the window)"
    ev = pw["events"]
    ids = lambda xs: (" (" + ", ".join(f"#{i}" for i in xs) + ")") if xs else ""
    other = f"; other {len(pw['other'])}{ids(pw['other'])}" if pw["other"] else ""
    return (f"flagged {ev['progress-flagged']}, nudged {ev['progress-nudged']}, refreshed {ev['progress-refreshed']}, "
            f"re-staffed {ev['progress-restaffed']}, escalated {ev['progress-escalated']}; "
            f"flagged issues {pw['flagged_issues']}: stuck {len(pw['stuck'])}{ids(pw['stuck'])}, full {len(pw['full'])}{ids(pw['full'])}{other}; "
            f"hours saved (estimate): {pw['hours_saved_estimate']:.1f} h, assuming each of the {pw['acted_on']} flagged issue(s) "
            f"the ladder acted on would otherwise have stalled {pw['stall_hours']:g} h, less the time from flag to action, "
            f"and that the action ended the stall; an action whose flag fell before the window is counted but credits nothing")


def hotfix_text(a):
    """A hotfix's READY to landed, median and worst, with the landings over the threshold (a finding), or why n/a."""
    h = a.get("hotfix") or {"ready_to_landed_s": {"n": 0}, "hotfixes": 0, "over_threshold": [], "threshold_s": HOTFIX_THRESHOLD_S, "worst": None, "unmeasured": []}
    d = h["ready_to_landed_s"]
    limit = human(h["threshold_s"])
    if not d["n"]:
        why = ("no hotfix landed in the window" if not h["hotfixes"]
               else f"{h['hotfixes']} hotfix landing(s) with no READY before the landing: " + ", ".join(f"#{i}" for i in h["unmeasured"]))
        return f"n/a ({why}; a hotfix is a lifecycle `landed` event from a hotfix/ branch or an issue the tracker labels hotfix; over {limit} is a finding)"
    worst = f"worst {human(h['worst']['s'])} (#{h['worst']['issue']})" if h.get("worst") else "worst n/a"
    over = h["over_threshold"]
    finding = (f"over {limit}: {len(over)} ({', '.join(f'#{i}' for i in over)}), a finding" if over else f"none over {limit}")
    tail = f"; {len(h['unmeasured'])} with no READY before the landing: " + ", ".join(f"#{i}" for i in h["unmeasured"]) if h["unmeasured"] else ""
    return f"median {human(d['p50'])}, {worst} (n={d['n']}; {finding}){tail}"


def train_idle_minutes(path, since, until):
    """Count time between observed daemon ticks, capped at the polling interval."""
    seconds = dict.fromkeys(("red_hold", "no_launchable_item", "paused"), 0.0)
    previous = None
    try:
        with Path(path or os.devnull).open(encoding="utf-8", errors="replace") as journal:
            for line in journal:
                try:
                    row = json.loads(line)
                    ts = parse_ts(row["ts"])
                    pid, interval = row["pid"], row["interval"]
                    if ts is None or type(pid) is not int or type(interval) is not int or interval < 0:
                        raise ValueError("invalid tick")
                    reason = None
                    if row["verdict"] == "paused":
                        reason = "paused"
                    elif row["verdict"] == "idle":
                        reason = "red_hold" if "held: red master" in row.get("note", "") else "no_launchable_item"
                except (ValueError, KeyError, TypeError, AttributeError):
                    previous = None
                    continue
                if previous:
                    start, prior_pid, prior_interval, prior_reason = previous
                    if prior_reason and pid == prior_pid:
                        end = min(ts, until, start + timedelta(seconds=prior_interval))
                        seconds[prior_reason] += max(0, (end - max(start, since)).total_seconds())
                previous = ts, pid, interval, reason
    except FileNotFoundError:
        pass
    return {reason: value / 60 for reason, value in seconds.items()}


def render_week(a):
    """The weekly summary: one bullet per figure the week is judged by; n/a where the rows carry none."""
    w, t, b, p, rg = a["waste"], a["timings"], a["batches"], a["planning"], a["regates"]
    members = sum(len(r["members"]) for r in a["batch_rows"])
    returned_total = sum(w["returned_by_cause"].values())
    drop = (p["by_verdict"].get("drop") or {}).get("n", 0)
    out = ["## Week in numbers", "",
           f"- Batches: {b['count']}; members: {members}" + (f" ({members / b['count']:.1f} per batch)" if b["count"] else "")
           + "; sizes " + (", ".join(f"{k}: {v}" for k, v in b["size_distribution"].items()) or "n/a"),
           f"- Changes landed: {a['landed']}; returned: {returned_total} (useful, a defect in the change: {w['useful_returned']}; "
           f"waste: {returned_total - w['useful_returned']})" + ("; by cause " + ", ".join(f"{k} {v}" for k, v in sorted(w["returned_by_cause"].items(), key=lambda kv: -kv[1])) if returned_total else "")
           + f"; dropped at planning: {drop}"]
    if w["share"] is None:
        out.append("- Gate-minutes: n/a (no batch row carries gate seconds)")
    else:
        out.append(f"- Gate-minutes: {human(w['gate_s_total'])} in {w['batches_measured']} measured batches; wasted {human(w['gate_s_wasted'])} "
                   f"({w['share'] * 100:.0f}%)" + ("; by cause " + ", ".join(f"{k} {human(v)}" for k, v in sorted(w["by"].items(), key=lambda kv: -kv[1])) if w["by"] else ""))
    idle = a["train_idle_minutes"]
    out.append(f"- Train idle minutes: red hold {idle['red_hold']:.2f}, "
               f"no launchable item {idle['no_launchable_item']:.2f}, paused {idle['paused']:.2f}")
    c = t["cycle_s"]
    out.append("- Median READY to landed: " + ("n/a" if not c["n"] else f"{human(c['p50'])} (p90 {human(c['p90'])}, n={c['n']})"))
    out.append("- READY to launch (a cycle took it): " + ready_to_launch_text(t))
    out.append("- Planning: " + ("n/a (not recorded)" if p["s_total"] is None else f"{human(p['s_total'])} over {p['candidates']} candidate probes"))
    out.append(f"- Landing to CI verdict: {ci_lag_text(a['ci'])}; {ci_red_text(a['ci'])}" + (f"; {ci_job_text(a['ci'])}" if ci_job_text(a['ci']) else ""))
    if rg["count"]:
        out.append(f"- Re-gates: {rg['count']} batches, {human(rg['gate_s'])} of gate time; by reason "
                   + ", ".join(f"{k} {v['n']} ({human(v['s'])}{', ' + str(v['unmeasured']) + ' unmeasured' if v['unmeasured'] else ''})"
                               for k, v in sorted(rg["by"].items(), key=lambda kv: -kv[1]["n"])))
    else:
        out.append("- Re-gates: 0")
    out.append("- Worker idle gap (READY of the previous issue to the next claim): " + idle_gap_text(a))
    out.append("- Worker idle after a verdict (a PASS pre-check verdict to the issue's READY): " + verdict_idle_text(a))
    out.append("- Progress watchdog: " + progress_text(a))
    if "loop" in a:
        out += ["- Self-improvement loop:", "  - Findings: " + findings_text(a["loop"]["findings"]),
                "  - Evals: " + evals_text(a["loop"]["evals"]), "  - Changes: " + changes_text(a["loop"]["changes"])]
        if "tracked" in a["loop"]:
            out += tracked_text(a["loop"]["tracked"])
    out.append("- Hotfix READY to landed (the lane's lead time): " + hotfix_text(a))
    return out + [""]


def render_batches(a):
    """Every batch of the window with each member's outcome: the row a reader checks a number against."""
    out = ["## Batches", "", "| batch | gated (UTC) | members | verdict | gate | host load | landed | returned | no outcome | re-gate of | CI verdict |",
           "|---|---|---|---|---|---|---|---|---|---|---|"]
    for r in a["batch_rows"]:
        verdict = (r["verdict"] or "n/a") + (f":{r['cause']}" if r["cause"] else "")
        load = "n/a" if r.get("load_max") is None else f"{r['load_max']:.1f}"
        out.append(f"| {r['batch']} | {r['ts']} | {' '.join('#' + str(n) for n in r['members'])} | {verdict} | {human(r['gate_s'])} | {load} | "
                   f"{' '.join('#' + str(n) for n in r['landed']) or '-'} | "
                   f"{' '.join(f'#{n} ({c})' for n, c in r['returned'].items()) or '-'} | "
                   f"{' '.join('#' + str(n) for n in r['open']) or '-'} | {r['regate_of'] or '-'} | {ci_cell(r.get('ci'))} |")
    if not a["batch_rows"]:
        out.append("| (no batch in the window) | | | | | | | | | | |")
    return out + [""]


def render(a, week=None, batches=False):
    w, t, b = a["waste"], a["timings"], a["batches"]
    title = f"# Landing report: week of {week}" if week else "# Landing report"
    out = [title, "", f"Window: {a['window']['since'] or 'start'} to {a['window']['until'] or 'now'}", ""]
    if week:
        out += render_week(a)
    if week or batches:
        out += render_batches(a)
    out += ["## Waste (leads: only a defect in the change is a useful rejection)", ""]
    if w["share"] is None:
        out.append("- Gate-minutes thrown away: n/a (no batch row carries gate seconds)")
    else:
        out.append(f"- Gate-minutes thrown away: {human(w['gate_s_wasted'])} of {human(w['gate_s_total'])} = "
                   f"{w['share'] * 100:.0f}% ({w['batches_measured']} batches measured, {w['batches_unmeasured']} not)")
        for k, v in sorted(w["by"].items(), key=lambda kv: -kv[1]):
            out.append(f"  - {k}: {human(v)}")
    out.append(f"- Changes returned at least once: {w['changes_returned']} of {w['changes_seen']} = "
               f"{pct(w['changes_returned'], w['changes_seen'])}; useful (defect in the change): {w['useful_returned']}")
    for k, v in sorted(w["returned_by_cause"].items(), key=lambda kv: -kv[1]):
        out.append(f"  - {k}: {v}" + ("" if k == USEFUL_CAUSE else "  (waste)"))
    for label, d in (("Rebases per landed change", w["rebases_per_change"]), ("Pre-checks per landed change", w["prechecks_per_change"])):
        out.append(f"- {label}: " + ("n/a (not recorded)" if d is None else
                   f"p50 {d['p50']:.0f}, p90 {d['p90']:.0f}, max {d['max']:.0f} over {d['n']} changes"))
    out += ["", "## Time", ""]
    for label, key in (("Build (claim to READY)", "build_s"), ("Wait after READY (to taken into a batch)", "wait_s"),
                       ("Cycle (READY to landed)", "cycle_s"), ("Claim to landed", "claim_to_landed_s")):
        d = t[key]
        out.append(f"- {label}: " + ("n/a" if not d["n"] else f"p50 {human(d['p50'])}, p90 {human(d['p90'])}, max {human(d['max'])} (n={d['n']})"))
    out.append("- READY to launch (a cycle took it): " + ready_to_launch_text(t))
    out.append(f"- Landing to CI verdict: {ci_lag_text(a['ci'], with_max=True)}; {ci_red_text(a['ci'])}" + (f"; {ci_job_text(a['ci'])}" if ci_job_text(a['ci']) else ""))
    out.append("- Worker idle gap (READY of the previous issue to the next claim): " + idle_gap_text(a))
    out.append("- Worker idle after a verdict (a PASS pre-check verdict to the issue's READY): " + verdict_idle_text(a))
    out.append("- Hotfix READY to landed (the lane's lead time): " + hotfix_text(a))
    out += ["", "## Batches", "", f"- Batches: {b['count']}; landed changes: {a['landed']}",
            "- Size distribution (members: batches): " + (", ".join(f"{k}: {v}" for k, v in b["size_distribution"].items()) or "n/a"),
            f"- Assembly: " + ("n/a" if not b["assembly_s"]["n"] else f"p50 {human(b['assembly_s']['p50'])}, p90 {human(b['assembly_s']['p90'])}"),
            f"- Publish: " + ("n/a" if not b["publish_s"]["n"] else f"p50 {human(b['publish_s']['p50'])}, p90 {human(b['publish_s']['p90'])}"),
            "- Fill wait before the plan (pre-checks in flight, #555): " + fill_wait_text(b),
            f"- Re-syncs: {b['resyncs']}; rejected pushes: {b['push_rejected']}",
            "- Red batches by cause: " + (", ".join(f"{k}: {v}" for k, v in sorted(b["red_by_cause"].items())) or "none"),
            "- Re-gates by reason: " + (", ".join(f"{k}: {v['n']} ({human(v['s'])})" for k, v in sorted(a["regates"]["by"].items(), key=lambda kv: -kv[1]["n"])) or "none")]
    if b["stage_s_total"]:
        tot = sum(b["stage_s_total"].values())
        out.append("- Gate stage time: " + ", ".join(f"{k} {human(v)} ({pct(v, tot)})" for k, v in sorted(b["stage_s_total"].items(), key=lambda kv: -kv[1])))
    if b.get("stage_load_max"):
        def _l(v):
            return "-" if v is None else f"{v:.1f}"
        out.append("- Host 1-minute load at gate stages (max start->end over the window's batches; a stage slow under a load far "
                   "above the core count is the host, not the code): "
                   + ", ".join(f"{k} {_l(d['start'])}->{_l(d['end'])}" for k, d in sorted(b["stage_load_max"].items(), key=lambda kv: -((kv[1]["end"] or kv[1]["start"] or 0)))))
    p = a["planning"]
    if p["s_total"] is None:
        out.append("- Planning (candidate probes): n/a (not recorded)")
    else:
        d = p["per_candidate_s"]
        out.append(f"- Planning (candidate probes): {human(p['s_total'])} over {p['candidates']} candidates "
                   f"(p50 {human(d['p50'])}, p90 {human(d['p90'])}, max {human(d['max'])}); by verdict: "
                   + ", ".join(f"{k} {v['n']} ({human(v['s'])})" for k, v in sorted(p["by_verdict"].items(), key=lambda kv: -kv[1]["s"])))
    out += ["", "## Capacity against demand", "",
            "| period | READY (demand) | landed (capacity) | backlog change | batches | gate time | planning | wasted | returned/seen |",
            "|---|---|---|---|---|---|---|---|---|"]
    for k, v in a["buckets"].items():
        out.append(f"| {k} | {v['ready']} | {v['landed']} | {v['ready'] - v['landed']:+d} | {v['batches']} | "
                   f"{human(v['gate_s']) if v['gate_s'] else 'n/a'} | {human(v['plan_s']) if v['plan_s'] else 'n/a'} | "
                   f"{pct(v['wasted_s'], v['gate_s'])} | {v['returned']}/{v['seen']} |")
    return "\n".join(out) + "\n"


# ── history mode ───────────────────────────────────────────────────────────
def sh(cmd, cwd):
    r = subprocess.run(cmd, cwd=cwd, shell=True, capture_output=True, text=True, executable="/bin/bash")
    return r.returncode, r.stdout, r.stderr


def classify(text, rules):
    for cause, pat in rules["causes"]:
        if re.search(pat, text):
            return cause
    return "other"


def tracker_rows(repo, rules, ready_re, claim_re, limit, only=None):
    """Change rows from the issue tracker's comments. `only` is the set of issue numbers to read (the
    ones that landed in the window): one tracker call each, so a big tracker is not read whole;
    None reads every issue issue_list returns. A tracker call that fails is reported, never silent."""
    from concurrent.futures import ThreadPoolExecutor

    fns = HERE / "issue-fns.sh"
    if only is None:
        rc, out, err = sh(f'source "{fns}" && issue_list --state all --limit {int(limit)}', repo)
        if rc != 0:
            raise RuntimeError(f"issue_list failed in {repo} (rc {rc}): {err.strip()[:300]}")
        only = {it["number"] for it in json.loads(out or "[]")}

    def one(n):
        rc, out, err = sh(f'source "{fns}" && issue_get {int(n)}', repo)
        if rc != 0:
            print(f"landing-report: issue_get {n} failed (rc {rc}): {err.strip()[:200]}", file=sys.stderr)
            return []
        rows, first_claim = [], True
        for c in (json.loads(out).get("comments") or []):
            ts, body = c.get("createdAt") or c.get("created_at"), c.get("body") or ""
            if not parse_ts(ts):
                continue
            head = body.strip()[:400]
            if ready_re.search(head):
                rows.append({"v": 1, "ts": ts, "kind": "change", "issue": n, "event": "ready", "batch": None, "cause": None})
            elif first_claim and claim_re.search(head):
                first_claim = False
                rows.append({"v": 1, "ts": ts, "kind": "change", "issue": n, "event": "claimed", "batch": None, "cause": None})
            elif re.search(rules["return_pattern"], head):
                rows.append({"v": 1, "ts": ts, "kind": "change", "issue": n, "event": "returned", "batch": None,
                             "cause": classify(head, rules)})
        return rows

    with ThreadPoolExecutor(8) as ex:
        return [r for part in ex.map(one, sorted(only)) for r in part]


def tracker_issue_reader(repo, ready_re):
    """One tracker read per issue asked, cached: its labels (a set, or None when the tracker could not answer) and its
    READY comments as [(ts, head)] (the first 400 characters, where a READY names its branch). A tracker that is not
    configured or fails is reported once and read as None, never as "no labels"."""
    fns = HERE / "issue-fns.sh"
    cache, said = {}, [False]

    def fetch(n):
        if n in cache:
            return cache[n]
        rc, out, err = sh(f'source "{fns}" && issue_get {int(n)}', repo)
        if rc != 0:
            if not said[0]:
                print(f"landing-report: issue_get {n} failed (rc {rc}): {err.strip()[:200]}; hotfixes are read from the lifecycle ledger alone", file=sys.stderr)
                said[0] = True
            cache[n] = None
            return None
        try:
            data = json.loads(out)
        except json.JSONDecodeError:
            cache[n] = None
            return None
        labels = {(l.get("name") if isinstance(l, dict) else str(l)) for l in (data.get("labels") or [])}
        readies = []
        for c in (data.get("comments") or []):
            ts, body = parse_ts(c.get("createdAt") or c.get("created_at")), c.get("body") or ""
            head = body.strip()[:400]
            if ts and ready_re.search(head):
                readies.append((ts, head))
        cache[n] = {"labels": labels, "readies": readies}
        return cache[n]

    return {"labels_of": lambda n: (fetch(n) or {}).get("labels"), "readies_of": lambda n: (fetch(n) or {}).get("readies") or []}


def git_rows(repo, integration, since, batch_re, skip_re):
    """Landings and batches from first-parent history of the integration branch.

    A commit whose subject matches batch_re (group 1 the batch id, group 2 the issue number) is one
    member of that batch; every commit of one batch id forms ONE batch (the train's single gate). A
    commit starting `#N` that skip_re does not exclude is a batch of one. Commit time stands in for
    landing time, so wait and cycle read slightly short of a push-time record."""
    ref = f"origin/{integration}"
    if sh(f"git rev-parse --verify -q {ref}", repo)[0] != 0:
        ref = integration
    since_arg = f'--since="{iso(since)}"' if since else ""
    rc, out, err = sh(f'git log --first-parent {since_arg} --format="%H%x1f%cI%x1f%s" {ref}', repo)
    if rc != 0:
        raise RuntimeError(f"git log {ref} failed in {repo}: {err.strip()[:300]}")
    rows, groups = [], {}
    for line in out.splitlines():
        h, cdate, subj = (line.split("\x1f") + ["", "", ""])[:3]
        ts = iso(parse_ts(cdate))
        m = batch_re.search(subj)
        if m:
            g = groups.setdefault(m.group(1), {"ts": ts, "members": [], "tip": h})   # newest first: the first seen is the pushed tip
            g["ts"] = max(g["ts"], ts)
            g["members"].append((int(m.group(2)), ts))
            continue
        m = re.match(r"#(\d+)\b", subj)
        if m and not skip_re.search(subj):
            groups[f"solo-{h[:10]}"] = {"ts": ts, "members": [(int(m.group(1)), ts)], "tip": h}
    for bid, g in groups.items():
        members = sorted({n for n, _ in g["members"]})
        rows.append({"v": 1, "ts": g["ts"], "kind": "batch", "batch": bid, "members": members, "assembly_s": None,
                     "stages": {}, "gate_s": None, "discarded_gate_s": None, "publish_s": None, "verdict": "green",
                     "cause": None, "resyncs": None, "push_rejected": None})
        for n, ts in g["members"]:   # every member of one push landed in its tip, the commit CI ran on
            rows.append({"v": 1, "ts": ts, "kind": "change", "issue": n, "event": "landed", "batch": bid, "cause": None, "sha": g["tip"]})
    return rows


def merge_event_rows(path):
    """The plugin's merge-events.jsonl: one attempt = one gate run with its duration and outcome."""
    rows = []
    if not path or not Path(path).exists():
        return rows
    for line in Path(path).read_text(errors="replace").splitlines():
        try:
            e = json.loads(line)
        except json.JSONDecodeError:
            continue
        if e.get("event") == "push-retry" and e.get("issue") is not None:
            continue
        if e.get("event") != "attempt" or e.get("issue") is None or not parse_ts(e.get("ts")):
            continue
        oc, n = e.get("outcome"), e["issue"]
        green = oc in ("landed", "parked")
        cause = {"conflict": "conflict", "gate-failed": "defect"}.get(oc, "other")
        bid = f"attempt-{n}-{e.get('attempt') or 0}-{e['ts']}"
        if oc not in ("skipped", "conflict"):
            rows.append({"v": 1, "ts": e["ts"], "kind": "batch", "batch": bid, "members": [n], "assembly_s": None, "stages": {},
                         "gate_s": e.get("duration_s"), "discarded_gate_s": None, "publish_s": None,
                         "verdict": "green" if green else ("red" if oc == "gate-failed" else "aborted"),
                         "cause": None if green else cause, "resyncs": e.get("push_retries"), "push_rejected": e.get("push_retries")})
        if oc == "landed":
            rows.append({"v": 1, "ts": e["ts"], "kind": "change", "issue": n, "event": "landed", "batch": bid, "cause": None})
        elif not green and oc != "skipped":
            rows.append({"v": 1, "ts": e["ts"], "kind": "change", "issue": n, "event": "returned", "batch": bid, "cause": cause})
    return rows


def history_rows(args, since, until, first_written):
    rules = json.loads(Path(args.rules).read_text()) if args.rules else DEFAULT_RULES
    ready_re = re.compile(args.ready_regex)
    claim_re = re.compile(args.claim_regex)
    batch_re = re.compile(args.batch_subject_regex)
    skip_re = re.compile(args.skip_subject_regex)
    repo = args.repo or os.getcwd()
    rows = git_rows(repo, args.integration, since, batch_re, skip_re)
    rows += merge_event_rows(args.merge_events)
    landed = {r["issue"] for r in rows if r["kind"] == "change" and (since is None or parse_ts(r["ts"]) >= since)
              and (until is None or parse_ts(r["ts"]) < until)}
    rows += tracker_rows(repo, rules, ready_re, claim_re, args.limit, None if args.all_issues else landed)
    # History covers only the time before the writer existed: never double count.
    if first_written:
        rows = [r for r in rows if parse_ts(r["ts"]) < first_written]
    return rows


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--since")
    p.add_argument("--until")
    p.add_argument("--week", nargs="?", const="last", help="one calendar week, Monday to Monday: a date inside it, or `last` (the default) for the last completed week")
    p.add_argument("--batches", action="store_true", help="list every batch of the window with each member's outcome")
    p.add_argument("--bucket", choices=("day", "week"), default="week")
    p.add_argument("--log", default=None)
    p.add_argument("--json", action="store_true")
    p.add_argument("--history", action="store_true")
    p.add_argument("--repo", help="the repository directory (default: the current directory): its id selects the rows; --history reads its tracker and git log")
    p.add_argument("--repo-id", help="keep only the rows of this repository id (repo-id-fns.sh's `<basename>-<8 hex>`)")
    p.add_argument("--all-repos", action="store_true", help="keep the rows of every repository in the file")
    p.add_argument("--train-gate-issue", type=int, help="the issue a train's gate runs under (default: train.gateIssue of the repository's .autocoder.json); its solo batches are the trains' own gate passes and are dropped; 0 keeps them")
    p.add_argument("--integration", default="master", help="the integration branch: --history reads its log; the CI verdict is its runs on the landed commit")
    p.add_argument("--train-ticks", help="daemon tick journal (default: daemon-ticks.jsonl in the train state directory)")
    p.add_argument("--ci", choices=("auto", "off"), default="auto", help="auto: ask the forge once per landed commit with no cached verdict; off: read the cache only")
    p.add_argument("--ci-runs-cmd", default=os.environ.get("AUTOCODER_CI_RUNS_CMD") or None,
                   help="a command given SHA and BRANCH that prints the commit's CI runs as a JSON array (default: gh api in --repo)")
    p.add_argument("--ci-jobs-cmd", default=os.environ.get("AUTOCODER_CI_JOBS_CMD") or None,
                   help="a command given RUN_ID that prints the run's jobs as a JSON array, for the job that bounds the verdict (default: gh api in --repo)")
    p.add_argument("--ci-workflow", action="append", default=[], help="judge only this workflow name (repeatable; default: `ciWorkflows` of the repository's .autocoder.json, else every run on the branch)")
    p.add_argument("--merge-events", default=os.environ.get("AUTOCODER_MERGE_EVENTS"),
                   help="the merge-attempt ledger: --history reads it when given; the week's traces read it (default: the writer's path)")
    p.add_argument("--loop", choices=("on", "off"), default="on", help="--week: the self-improvement loop's figures (findings, evals, changes)")
    p.add_argument("--eval-results", default=state_file("AUTOCODER_EVAL_RESULTS", "eval-results.jsonl"), help="the eval runner's result rows")
    p.add_argument("--eval-decisions", default=state_file("AUTOCODER_EVAL_DECISIONS", "eval-decisions.jsonl"), help="eval-decide.py's decision rows")
    p.add_argument("--harness-track", default=state_file("AUTOCODER_HARNESS_TRACK", "harness-track.jsonl"), help="eval-track.py's merged and deployed rows")
    p.add_argument("--harness-repo", default=os.environ.get("AUTOCODER_HARNESS_REPO") or str(HERE),
                   help="the harness checkout that tells whether a deployed commit contains a merged one")
    p.add_argument("--issue-events", default=state_file("AUTOCODER_ISSUE_EVENTS", "issue-events.jsonl"),
                   help="the lifecycle ledger (issue-events-lib.sh): its `claimed` events name the worker, for the worker idle gap; its `verdict` and `verdict-nudged` events (worker-verdict-watchdog.sh, #7134) for the idle time after a verdict")
    p.add_argument("--progress-stall-hours", type=float, default=PROGRESS_STALL_HOURS,
                   help="the week page's hours-saved ESTIMATE for the progress watchdog (#602): the unattended stall each flagged issue the ladder acted on is taken to have ended (default %(default)s)")
    p.add_argument("--hotfix-label", default="hotfix", help="the tracker label that marks a hotfix landing (beside a lifecycle `landed` event from a hotfix/ branch); empty: the branch alone")
    p.add_argument("--hotfix-threshold-s", type=int, default=HOTFIX_THRESHOLD_S, help="READY to landed above this is a finding on a hotfix (default 900: fifteen minutes)")
    p.add_argument("--tracker", choices=("auto", "off"), default="auto", help="auto: ask the tracker once per hotfix candidate for its labels and READY comments; off: the ledgers alone")
    p.add_argument("--batch-subject-regex", default=r"(?i)\b(?:train|batch)/([A-Za-z0-9._-]+):\s*#(\d+)")
    p.add_argument("--skip-subject-regex", default=r"(?i)\(mechanical\)|\(documents-only\)|^docs\(|^merge |^re-sync")
    p.add_argument("--ready-regex", default=r"^\W*(\[[^\]]*\]\s*)?(\w+:\s*)?READY\b")
    p.add_argument("--claim-regex", default=r"(?i)^\W*(\[[^\]]*\]\s*)?[^\n]{0,60}\bclaim(ed|ing)?\b")
    p.add_argument("--rules")
    p.add_argument("--export-rows")
    p.add_argument("--all-issues", action="store_true", help="read every tracker issue, not only those that landed in the window")
    p.add_argument("--limit", type=int, default=1000)
    a = p.parse_args(argv)
    since, until, week = parse_ts(a.since), parse_ts(a.until), None
    if (a.since and not since) or (a.until and not until):
        print(f"landing-report: cannot read --since/--until ({a.since!r}, {a.until!r}); use YYYY-MM-DD or ISO-8601", file=sys.stderr)
        return 2
    if a.week is not None:
        if a.since or a.until:
            print("landing-report: --week names the whole window; drop --since/--until", file=sys.stderr)
            return 2
        window = week_window(a.week)
        if window is None:
            print(f"landing-report: cannot read --week {a.week!r}; use YYYY-MM-DD (a date inside the week) or `last`", file=sys.stderr)
            return 2
        since, until = window
        week = since.strftime("%Y-%m-%d")
    if a.repo_id and a.all_repos:
        print("landing-report: --repo-id and --all-repos contradict each other", file=sys.stderr)
        return 2
    rows, bad = load_rows(a.log or default_log())
    if bad:
        print(f"landing-report: skipped {bad} unreadable line(s) in {a.log or default_log()}", file=sys.stderr)
    if not a.all_repos:
        rows = one_repo(rows, a.repo_id, None if a.repo_id else repo_id_of(a.repo or os.getcwd()))
    rows = without_train_gate_rows(rows, a.train_gate_issue if a.train_gate_issue is not None else train_gate_issue(a.repo or os.getcwd()))
    if a.history:
        first = min((parse_ts(r["ts"]) for r in rows), default=None)
        try:
            h = history_rows(a, since, until, first)
        except (RuntimeError, json.JSONDecodeError, OSError) as e:
            print(f"landing-report: history mode failed: {e}", file=sys.stderr)
            return 3
        if a.export_rows:
            Path(a.export_rows).write_text("".join(json.dumps(r, separators=(",", ":")) + "\n" for r in h))
        rows = h + rows
    repo_dir = a.repo or os.getcwd()
    ids = {r.get("repo") for r in rows if r.get("repo")}
    derived = a.repo_id or repo_id_of(repo_dir)
    row_repo = derived if derived in ids else None
    resolve_landed_commits(rows, repo_dir, a.integration, since)
    landings, unrecorded = landings_of(rows, since, until)

    def fetch(sha):
        return fetch_runs(a.ci_runs_cmd, repo_dir, sha, a.integration)

    workflows = sorted(set(a.ci_workflow) or set(configured_ci_workflows(repo_dir)))

    def judge(runs):
        return judge_runs(runs, a.integration, set(workflows))

    def jobs_of(rid):
        return fetch_jobs(a.ci_jobs_cmd, repo_dir, rid)

    def write(sha, status, vts, rid, job=None):
        writer = HERE / "landing-timings.py"
        if not writer.is_file():
            print(f"landing-report: {writer} is missing; the CI verdict of {sha[:10]} is not cached", file=sys.stderr)
            return
        argv = [sys.executable, str(writer), "--log-path", a.log or default_log(), *(["--repo", row_repo] if row_repo else []),
                "ci-verdict", "--sha", sha, "--conclusion", status, "--verdict-ts", iso(vts), *(["--run-id", rid] if rid else []),
                *(["--job", job] if job else []), *(x for w in workflows for x in ("--workflow", w))]
        r = subprocess.run(argv, capture_output=True, text=True)
        if r.returncode != 0:
            print(f"landing-report: could not cache the CI verdict of {sha[:10]}: {r.stderr.strip()[:200]}", file=sys.stderr)
    ci_mode, off_reason = a.ci, "--ci off" if a.ci == "off" else None
    if a.all_repos and ci_mode != "off":
        # A commit's verdict is asked of, and cached under, its own repository; across every repository's rows this
        # checkout could only ask the wrong forge and tag the row with the wrong id.
        ci_mode, off_reason = "off", "--all-repos: the CI verdict is asked of one repository"
        print("landing-report: --all-repos: the CI verdict is not queried (it is asked of one repository); cached verdicts are read", file=sys.stderr)
    verdicts, meta = resolve_ci(landings, cached_verdicts(rows, workflows), ci_mode, fetch, judge, write, jobs_of=jobs_of)
    meta["workflows"], meta["off_reason"] = workflows, off_reason
    # The lifecycle ledger's rows name their repository the same way: strict under --repo-id, else this
    # directory's id (a row naming another repository is dropped), everything under --all-repos.
    claims = load_claims(a.issue_events, None if a.all_repos else (a.repo_id or derived))
    watchdog = load_verdicts(a.issue_events, None if a.all_repos else (a.repo_id or derived))
    progress = load_progress(a.issue_events, None if a.all_repos else (a.repo_id or derived))
    lifecycle = load_lifecycle_landings(a.issue_events, None if a.all_repos else (a.repo_id or derived))
    tracker = tracker_issue_reader(repo_dir, re.compile(a.ready_regex)) if a.tracker == "auto" and not a.all_repos else None
    hotfix = {"lifecycle": lifecycle, "label": a.hotfix_label or None, "threshold_s": a.hotfix_threshold_s,
              "labels_of": tracker["labels_of"] if tracker else None, "readies_of": tracker["readies_of"] if tracker else None}
    res = analyze(rows, since, until, a.bucket, ci=(landings, unrecorded, verdicts, meta, every_landing(rows)), claims=claims, verdicts=watchdog, hotfix=hotfix,
                  progress=progress, stall_hours=a.progress_stall_hours)
    if week:
        res["week"] = week
        tick_path = a.train_ticks
        if (not tick_path and not a.all_repos and (not a.repo_id or a.repo_id == repo_id_of(repo_dir))
                and (HERE / "train_lib.py").is_file()):
            from train_lib import load_config
            try:
                tick_path = load_config(repo_dir).state_dir / "daemon-ticks.jsonl"
            except SystemExit as error:
                print(f"landing-report: could not locate the daemon tick journal ({error})", file=sys.stderr)
        res["train_idle_minutes"] = train_idle_minutes(tick_path, since, until)
        if a.loop == "on":
            ledgers = {"landing-timings": a.log or default_log(), "issue-events": a.issue_events,
                       "merge-events": a.merge_events or state_file("AUTOCODER_MERGE_EVENTS", "merge-events.jsonl")}
            res["loop"] = {"findings": loop_findings(ledgers, since, until, None if a.all_repos else (a.repo_id or row_repo)),
                           "evals": loop_evals(a.eval_results, since, until),
                           "changes": loop_changes(a.eval_decisions, since, until),
                           "tracked": loop_tracked(a.eval_decisions, a.harness_track, ledgers, since, until,
                                                   None if a.all_repos else (a.repo_id or row_repo), a.harness_repo)}
    sys.stdout.write(json.dumps(res, indent=1) + "\n" if a.json else render(res, week=week, batches=a.batches))
    return 0


if __name__ == "__main__":
    sys.exit(main())
