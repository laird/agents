#!/usr/bin/env python3
"""progress_ladder.py: verdicts and the action ladder of the worker progress watchdog (#604, part of #602).

The watchdog (worker-progress-watchdog.sh, #606) builds one progress RECORD per claimed issue
from read-only sources and hands it here. This module decides, without any I/O of its own
beyond the explicit state load/save below:

  classify(record, config, now)          -> (verdict, evidence)
  next_action(state, verdict, priority, now, config) -> (action, new_state)

RECORD (input; every field optional except `issue`):
  issue                      issue number
  priority                   "P0".."P3" (or None)
  claimed_at                 when the claim was taken (ISO-8601 or epoch seconds)
  last_comment_at            the worker's last comment on the issue
  last_commit_at             the newest commit in the worker's worktree
  ready                      true when a READY comment exists (work banked, waiting on the queue)
  dirty                      count of dirty files in the worktree (reported, never decisive)
  transcript                 progress_transcript.py's result (#603) or null; this module reads:
                               unreadable (bool), max_identical_calls, max_file_rereads,
                               failure_streak, context_pct (0-100), compactions
  heartbeat                  the worker's live heartbeat (worker-heartbeat-lib.sh) or null; this module
                               reads mode, agent, state, turn_started_at, last_error_class
  precheck_same_stage_fails  FAILs on the same pre-check stage inside the window
  cost                       what the issue has spent so far (any unit, same as median_cost)
  median_cost                the fleet's rolling median cost per landed issue (null: ceilings off)

VERDICTS, highest rank first:
  OVERBUDGET         cost past the hard ceiling (hard_x * median); needs no transcript
  UNKNOWN            no readable transcript: a status line, never an action. The exception is a worker
                     whose live `headless` heartbeat says it is claiming, working, testing or compacting:
                     it is PROGRESSING or LONG_BUT_HONEST by its artifacts. It is never flagged, because
                     repetition cannot be seen without a transcript and a nudge would type at a loop.
  CONTEXT_SATURATED  no artifact in the window, a repetition pattern, and context occupancy at or over
                     context_pct or a compaction in the window (outranks LOOPING)
  LOOPING            no artifact in the window and a repetition pattern
  OVERSPENDING       cost past the soft ceiling (soft_x * median; soft_x_p0p1 for P0/P1)
                     (ranked above PROGRESSING on purpose: a worker that commits but spends past
                     the ceiling is still worth a look, and a nudge costs one prompt)
  PROGRESSING        an artifact (commit, comment, READY) inside the window
  LONG_BUT_HONEST    no artifact and no repetition: a status line
A repetition pattern is `repeat` identical tool calls, `repeat` re-reads of one file, a streak of
`repeat` failing commands with the same exit, or `precheck_fails` same-stage pre-check FAILs.

LADDER (per issue; state survives a manager restart through the state file):
  LOOPING / OVERSPENDING at rung none     -> nudge     (the manager diagnoses from the evidence packet)
  CONTEXT_SATURATED at rung none          -> refresh   (handoff, fresh session, same claim and branch)
  still flagged after a nudge or refresh  -> wait until the nudge's deadline (one window) passes,
                                             then restaff (once per issue)
  still flagged after a restaff           -> wait one window for the new worker, then escalate
  OVERBUDGET at any rung                  -> escalate
  P0/P1 at the first flag                 -> escalate
  PROGRESSING                             -> none; the rung resets (the restaff count does not)
  LONG_BUT_HONEST / UNKNOWN               -> status
  escalated                               -> none until the issue progresses again
A record whose claimed_at differs from the one in the state is a new claim: its ladder starts afresh.
Actions: none, status, wait (inside a deadline: do nothing yet), nudge, refresh, restaff, escalate.
One action per issue per tick: a second call with the same `now` returns `none` and the same state.
The state is saved before the caller acts, so an action is taken at most once: a manager that
dies between the save and the action loses that action, and the next tick moves on from there.

CLI (the watchdog's entry point):
  progress_ladder.py tick --state FILE [--config .autocoder.json] [--now T] [--dry-run] < records.json
reads a JSON array of records and prints a JSON array of rows
  {issue, verdict, evidence, action, reason, rung}
saving the updated state unless --dry-run. Pass --now explicitly to replay a tick: the default
is the wall clock, and only the same `now` is recognised as the same tick.
"""

import argparse
import datetime as _dt
import json
import math
import os
import re
import sys
import tempfile

DEFAULTS = {
    "window_min": 90,       # the look-back window, and the nudge's deadline
    "repeat": 3,            # identical calls / re-reads / failure streak that count as repetition
    "precheck_fails": 2,    # same-stage pre-check FAILs that count as repetition
    "context_pct": 80,      # context occupancy that counts as saturated
    "soft_x": 3.0,          # soft ceiling, times the median cost per landed issue
    "soft_x_p0p1": 5.0,     # soft ceiling for P0/P1 issues
    "hard_x": 8.0,          # hard ceiling: escalate at any rung
}

VERDICTS = ("PROGRESSING", "LONG_BUT_HONEST", "LOOPING", "CONTEXT_SATURATED",
            "OVERSPENDING", "OVERBUDGET", "UNKNOWN")
FLAGGED = ("LOOPING", "CONTEXT_SATURATED", "OVERSPENDING")
BUSY_STATES = ("claiming", "working", "testing", "compact_requested")   # heartbeat states of a worker at work
RUNGS = ("none", "nudged", "refreshed", "restaffed", "escalated")


# ── config ────────────────────────────────────────────────────────────────────

def merge_config(overrides):
    """DEFAULTS overlaid with `workers.progress`-shaped overrides; a value of the wrong type is ignored."""
    cfg = dict(DEFAULTS)
    for key, value in (overrides or {}).items():
        if key not in DEFAULTS or isinstance(value, bool):
            continue
        if isinstance(value, (int, float)) and value > 0:
            cfg[key] = value
    return cfg


def load_config(path):
    """The merged config from an .autocoder.json's `workers.progress`; defaults when absent or unreadable."""
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return dict(DEFAULTS)
    workers = data.get("workers") if isinstance(data, dict) else None
    progress = workers.get("progress") if isinstance(workers, dict) else None
    return merge_config(progress if isinstance(progress, dict) else None)


# ── time ──────────────────────────────────────────────────────────────────────

def to_epoch(value):
    """Epoch seconds from an epoch number or an ISO-8601 string (a trailing Z allowed); None otherwise."""
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value) if math.isfinite(value) else None
    if isinstance(value, str) and value.strip():
        text = value.strip()
        try:
            number = float(text)
            return number if math.isfinite(number) else None
        except ValueError:
            pass
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        # Before Python 3.11 fromisoformat refuses an offset without a colon (Jira: +0000) and a fraction
        # that is not 3 or 6 digits (Azure DevOps: .88), so both are rewritten first (#743).
        text = re.sub(r"(:\d\d)[.,](\d+)", lambda m: f"{m.group(1)}.{m.group(2)[:6]:0<6}", text)
        text = re.sub(r"([:.]\d+[+-]\d\d)(\d\d)$", r"\1:\2", text)
        try:
            parsed = _dt.datetime.fromisoformat(text)
        except ValueError:
            return None
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=_dt.timezone.utc)
        return parsed.timestamp()
    return None


def _finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _num(value):
    return value if _finite(value) else 0


# ── classify ──────────────────────────────────────────────────────────────────

def _is_high_priority(priority):
    return str(priority or "").upper() in ("P0", "P1")


def heartbeat_note(hb, now_s):
    """One line saying what a live heartbeat reports, e.g. 'codex heartbeat (headless): working, turn 12 min old'."""
    parts = [f"{hb.get('agent') or 'unknown'} heartbeat ({hb.get('mode')}): {hb.get('state')}"]
    started = to_epoch(hb.get("turn_started_at"))
    if started is not None and now_s is not None:
        parts.append(f"turn {int(max(0, now_s - started) // 60)} min old")
    if hb.get("last_exit_code") is not None:
        parts.append(f"last exit {hb['last_exit_code']}")
    if hb.get("last_error_class"):
        parts.append(f"last error {hb['last_error_class']}")
    return ", ".join(parts)


def _classify_heartbeat(record, artifacts, cfg, now_s):
    """The verdict for a worker with no readable transcript, from its live heartbeat when it has one."""
    hb = record.get("heartbeat")
    if not isinstance(hb, dict):
        return "UNKNOWN", ["no readable transcript"]
    note = heartbeat_note(hb, now_s)
    if hb.get("mode") != "headless" or hb.get("state") not in BUSY_STATES:
        # An interactive session outlives a turn that died, so its `working` proves nothing.
        return "UNKNOWN", ["no readable transcript", note]
    if artifacts:
        return "PROGRESSING", artifacts + [note]
    fails = _num(record.get("precheck_same_stage_fails"))
    if fails >= cfg["precheck_fails"]:
        return "UNKNOWN", ["no readable transcript", f"{fails} pre-check FAILs on the same stage", note]
    return "LONG_BUT_HONEST", ["no commit, comment or READY in the window; no transcript to check for repetition", note]


def classify(record, config, now):
    """(verdict, evidence) for one record. `evidence` is a list of short strings naming what decided it."""
    cfg = merge_config(config)
    now_s = to_epoch(now)
    window_s = cfg["window_min"] * 60
    transcript = record.get("transcript")

    # The hard ceiling needs no transcript: spend alone is the evidence, so it is checked first.
    cost, median = record.get("cost"), record.get("median_cost")
    ceilings = (_finite(cost) and _finite(median) and median > 0)
    if ceilings:
        ratio = cost / median
        if ratio >= cfg["hard_x"]:
            return "OVERBUDGET", [f"cost {cost:g} is {ratio:.1f}x the median {median:g} (hard ceiling {cfg['hard_x']:g}x)"]

    artifacts = []
    if record.get("ready"):
        artifacts.append("READY posted")
    for key, label in (("last_commit_at", "commit"), ("last_comment_at", "comment")):
        at = to_epoch(record.get(key))
        if at is not None and now_s is not None and now_s - at <= window_s:
            artifacts.append(f"{label} {int((now_s - at) // 60)} min ago")

    if not isinstance(transcript, dict) or transcript.get("unreadable"):
        return _classify_heartbeat(record, artifacts, cfg, now_s)

    repetition = []
    if _num(transcript.get("max_identical_calls")) >= cfg["repeat"]:
        repetition.append(f"{transcript['max_identical_calls']} identical tool calls")
    if _num(transcript.get("max_file_rereads")) >= cfg["repeat"]:
        repetition.append(f"one file read {transcript['max_file_rereads']} times")
    if _num(transcript.get("failure_streak")) >= cfg["repeat"]:
        repetition.append(f"{transcript['failure_streak']} failing commands in a row with the same exit")
    if _num(record.get("precheck_same_stage_fails")) >= cfg["precheck_fails"]:
        repetition.append(f"{record['precheck_same_stage_fails']} pre-check FAILs on the same stage")

    if not artifacts and repetition:
        saturation = []
        if _num(transcript.get("context_pct")) >= cfg["context_pct"]:
            saturation.append(f"context {transcript['context_pct']:g}% full (threshold {cfg['context_pct']:g}%)")
        if _num(transcript.get("compactions")) > 0:
            saturation.append(f"{transcript['compactions']} compaction(s) in the window")
        evidence = ["no commit, comment or READY in the window"] + repetition
        if saturation:
            return "CONTEXT_SATURATED", evidence + saturation
        return "LOOPING", evidence

    if ceilings:
        soft = cfg["soft_x_p0p1"] if _is_high_priority(record.get("priority")) else cfg["soft_x"]
        if cost / median >= soft:
            return "OVERSPENDING", [f"cost {cost:g} is {cost / median:.1f}x the median {median:g} (soft ceiling {soft:g}x)"]

    if artifacts:
        return "PROGRESSING", artifacts
    return "LONG_BUT_HONEST", ["no commit, comment or READY in the window, and no repetition"]


# ── ladder ────────────────────────────────────────────────────────────────────

def _fresh_state():
    return {"rung": "none", "restaffs": 0, "acted_at": None, "last_tick": None,
            "last_action": None, "last_verdict": None}


def next_action(state, verdict, priority, now, config=None):
    """(action, new_state) for one issue. Actions: none, status, wait, nudge, refresh, restaff, escalate.

    `state` is this issue's entry from the state file (None for a new issue); it is not modified.
    """
    cfg = merge_config(config)
    st = dict(_fresh_state(), **(state or {}))
    st["restaffs"] = int(_num(st.get("restaffs")))  # a corrupt entry must not crash the tick
    now_s = to_epoch(now)
    tick = now_s if now_s is not None else now
    if st["last_tick"] is not None and st["last_tick"] == tick:
        return "none", st  # this tick already acted for this issue: idempotent

    action = "none"
    rung = st["rung"] if st["rung"] in RUNGS else "none"
    if verdict == "PROGRESSING":
        rung, action = "none", "none"
    elif verdict in ("LONG_BUT_HONEST", "UNKNOWN") or verdict not in VERDICTS:
        action = "status"
    elif rung == "escalated":
        action = "none"
    elif verdict == "OVERBUDGET":
        action = "escalate"
    elif verdict in FLAGGED:
        acted = to_epoch(st["acted_at"])
        within_deadline = acted is not None and now_s is not None and now_s - acted < cfg["window_min"] * 60
        if _is_high_priority(priority) or (rung == "none" and st["restaffs"] >= 1):
            action = "escalate"
        elif rung == "none":
            action = "refresh" if verdict == "CONTEXT_SATURATED" else "nudge"
        elif within_deadline:
            # A nudged, refreshed or re-staffed worker gets one window before the next rung.
            action = "wait"
        elif rung == "restaffed" or st["restaffs"] >= 1:
            action = "escalate"
        else:  # nudged or refreshed, and still flagged after the deadline
            action = "restaff"

    if action in ("nudge", "refresh", "restaff", "escalate"):
        rung = {"nudge": "nudged", "refresh": "refreshed", "restaff": "restaffed", "escalate": "escalated"}[action]
        st["acted_at"] = now
        if action == "restaff":
            st["restaffs"] = st["restaffs"] + 1
    st.update(rung=rung, last_tick=tick, last_action=action, last_verdict=verdict)
    return action, st


# ── state file ────────────────────────────────────────────────────────────────

def load_state(path):
    """{issue (str): state}; empty when the file is missing or unreadable."""
    try:
        with open(path) as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as exc:
        print(f"progress_ladder: state file {path} is unreadable ({exc}); starting every issue afresh",
              file=sys.stderr)
        return {}
    issues = data.get("issues") if isinstance(data, dict) else None
    return {str(k): v for k, v in issues.items() if isinstance(v, dict)} if isinstance(issues, dict) else {}


def save_state(path, states):
    """Write the state file atomically (a temp file renamed over it)."""
    directory = os.path.dirname(os.path.abspath(path))
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".progress-state.", dir=directory)
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump({"version": 1, "issues": states}, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def tick(records, states, config, now):
    """Classify every record and take its next action. Returns (rows, new_states); pure."""
    states = dict(states)
    rows = []
    for record in records:
        if not isinstance(record, dict) or record.get("issue") is None:
            continue
        key = str(record["issue"])
        prior = states.get(key)
        claimed = to_epoch(record.get("claimed_at"))
        prior_claim = to_epoch(prior.get("claimed_at")) if prior is not None else None
        if prior_claim is not None and claimed is not None and prior_claim != claimed:
            prior = None  # a new claim on the issue starts a fresh ladder
        verdict, evidence = classify(record, config, now)
        action, new_state = next_action(prior, verdict, record.get("priority"), now, config)
        if claimed is not None:
            new_state["claimed_at"] = claimed
        states[key] = new_state
        reason = "; ".join(evidence)
        rows.append({"issue": record["issue"], "verdict": verdict, "evidence": evidence,
                     "action": action, "reason": reason, "rung": states[key]["rung"]})
    return rows, states


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("tick", help="classify records on stdin and take each issue's next action")
    t.add_argument("--state", required=True, help="the per-issue ladder state file")
    t.add_argument("--config", default=".autocoder.json", help="where to read workers.progress")
    t.add_argument("--now", help="the tick time (ISO-8601 or epoch); default: now")
    t.add_argument("--dry-run", action="store_true", help="print the rows; do not save the state")
    args = parser.parse_args(argv)

    try:
        records = json.load(sys.stdin)
    except ValueError as exc:
        print(f"progress_ladder: stdin is not JSON: {exc}", file=sys.stderr)
        return 2
    if not isinstance(records, list):
        print("progress_ladder: stdin must be a JSON array of records", file=sys.stderr)
        return 2
    now = to_epoch(args.now) if args.now else _dt.datetime.now(_dt.timezone.utc).timestamp()
    if now is None:
        print(f"progress_ladder: --now is not a time: {args.now}", file=sys.stderr)
        return 2
    config = load_config(args.config)
    rows, states = tick(records, load_state(args.state), config, now)
    if not args.dry_run:
        save_state(args.state, states)
    json.dump(rows, sys.stdout, indent=2)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
