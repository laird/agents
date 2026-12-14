#!/usr/bin/env python3
"""worker_progress.py -- judge whether a claimed issue's worker is progressing.

The detector half of worker-progress-watchdog.sh. It reads, per claimed issue, only
read-only facts (tracker times, the worktree's last commit, the worker session's
transcript for the last window, optional pre-check logs) and returns a verdict with
the evidence that decided it, plus a short evidence packet a manager can read instead
of the transcript. It never reads a pane capture.

Verdicts: PROGRESSING, LONG_BUT_HONEST, LOOPING, CONTEXT_SATURATED (outranks LOOPING),
OVERSPENDING, OVERBUDGET, UNKNOWN (no readable transcript: a status line, never an action).

The row shape is a contract with the ladder that consumes it:
  {issue, verdict, evidence[], tokens_per_hour, context_pct, last_artifact_at, packet[]}
"""
from __future__ import annotations

import datetime as dt
import glob
import hashlib
import json
import os
import re
import sys
from collections import Counter

VERDICTS = ("PROGRESSING", "LONG_BUT_HONEST", "LOOPING", "CONTEXT_SATURATED",
            "OVERSPENDING", "OVERBUDGET", "UNKNOWN")
PACKET_MAX_LINES = 40

DEFAULTS = {
    "windowMin": 90,
    "repetition": 3,            # identical calls (or failing commands, or re-reads) in the window
    "prechecksRepeat": 2,       # same-stage pre-check FAILs in the window
    "contextThresholdPct": 80,
    "contextWindowTokens": 200000,
    "softMultiple": 3,
    "hardMultiple": 8,
    "highPrioritySoftMultiple": 5,
    "highPriorities": ["P0", "P1"],
    "medianCostTokens": 0,      # the fleet's rolling median tokens per landed issue; 0 = ceilings off
    "failStageRegex": r"^(?:\[FAIL\]|FAIL:?|::error::)\s*([\w.\-]+)",
}


def parse_ts(value) -> float:
    """Epoch seconds from an ISO-8601 string or a number; 0 when unreadable."""
    if isinstance(value, (int, float)):
        return float(value)
    if not isinstance(value, str) or not value:
        return 0.0
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


def iso(epoch: float) -> str:
    if not epoch:
        return ""
    return dt.datetime.fromtimestamp(epoch, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def arg_hash(args) -> str:
    return hashlib.sha1(json.dumps(args, sort_keys=True, default=str).encode()).hexdigest()[:10]


def _text_of(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(str(b.get("text") or b.get("content") or "") for b in content if isinstance(b, dict))
    return ""


def read_transcript(path: str, since: float):
    """Parse a Claude Code JSONL transcript. Returns None when unreadable, else a dict of
    the events at or after `since`, and the whole-file latest context occupancy."""
    try:
        fh = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return None
    calls, results, turns, compactions, last_text = [], [], [], [], ""
    pending = {}
    seen_any = False
    with fh:
        for raw in fh:
            raw = raw.strip()
            if not raw:
                continue
            try:
                e = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(e, dict):
                continue
            seen_any = True
            ts = parse_ts(e.get("timestamp"))
            msg = e.get("message") if isinstance(e.get("message"), dict) else {}
            if e.get("subtype") == "compact_boundary" or e.get("isCompactSummary"):
                compactions.append({"at": ts, "failed": bool(e.get("failed") or e.get("error"))})
                continue
            if e.get("type") == "assistant":
                usage = msg.get("usage") or {}
                inp = int(usage.get("input_tokens") or 0)
                cread = int(usage.get("cache_read_input_tokens") or 0)
                ccre = int(usage.get("cache_creation_input_tokens") or 0)
                out = int(usage.get("output_tokens") or 0)
                turns.append({"at": ts, "occupancy": inp + cread + ccre, "spend": inp + ccre + out})
                content = msg.get("content")
                if isinstance(content, list):
                    for b in content:
                        if not isinstance(b, dict):
                            continue
                        if b.get("type") == "tool_use":
                            inp_args = b.get("input") or {}
                            call = {"at": ts, "name": str(b.get("name") or ""), "hash": arg_hash(inp_args),
                                    "args": inp_args, "id": b.get("id")}
                            calls.append(call)
                            if b.get("id"):
                                pending[b["id"]] = call
                        elif b.get("type") == "text" and str(b.get("text") or "").strip():
                            last_text = str(b["text"]).strip()
            elif e.get("type") == "user":
                content = msg.get("content")
                if isinstance(content, list):
                    for b in content:
                        if isinstance(b, dict) and b.get("type") == "tool_result":
                            call = pending.get(b.get("tool_use_id"))
                            results.append({"at": ts, "error": bool(b.get("is_error")),
                                            "call": call, "text": _text_of(b.get("content"))})
    if not seen_any:
        return None
    return {
        "calls": [c for c in calls if c["at"] >= since],
        "results": [r for r in results if r["at"] >= since],
        "turns": turns,
        "compactions": [c for c in compactions if c["at"] >= since],
        "last_text": last_text,
    }


def find_transcript(worktree: str, transcript_dir: str = "") -> str:
    """The newest session transcript for a worktree: Claude Code keeps them under
    <dir>/<worktree path with / and . as ->/*.jsonl."""
    roots = [transcript_dir] if transcript_dir else [os.path.expanduser("~/.claude/projects")]
    key = re.sub(r"[/.]", "-", os.path.realpath(worktree)) if worktree else ""
    best, best_m = "", 0.0
    for root in roots:
        pats = [os.path.join(root, "*.jsonl")] if transcript_dir and not key else []
        if key:
            pats += [os.path.join(root, key, "*.jsonl")]
            if transcript_dir:
                pats += [os.path.join(root, "*.jsonl")]
        for pat in pats:
            for p in glob.glob(pat):
                try:
                    m = os.path.getmtime(p)
                except OSError:
                    continue
                if m > best_m:
                    best, best_m = p, m
    return best


def precheck_repeats(globs, window_start: float, pattern: str):
    """Stage name -> FAIL count over pre-check logs written inside the window."""
    rx = re.compile(pattern)
    counts: Counter = Counter()
    for g in globs or []:
        for p in glob.glob(g):
            try:
                if os.path.getmtime(p) < window_start:
                    continue
                with open(p, encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        m = rx.search(line)
                        if m:
                            counts[m.group(1)] += 1
            except OSError:
                continue
    return counts


def judge(claim: dict, cfg: dict, now: float) -> dict:
    """One claim -> one row. `claim` keys: issue, priority, claimed_at, last_comment_at,
    ready_at, last_commit_at, dirty_files, transcript, verdict_logs."""
    c = {**DEFAULTS, **(cfg or {})}
    issue = claim.get("issue")
    window = float(c["windowMin"]) * 60
    start = now - window
    row = {"issue": issue, "verdict": "UNKNOWN", "evidence": [], "tokens_per_hour": 0,
           "context_pct": 0.0, "last_artifact_at": "", "packet": []}

    artifacts = [parse_ts(claim.get(k)) for k in ("last_commit_at", "last_comment_at", "ready_at")]
    last_artifact = max(artifacts) if artifacts else 0.0
    row["last_artifact_at"] = iso(last_artifact)

    tr = read_transcript(claim.get("transcript") or "", 0.0) if claim.get("transcript") else None
    if tr is None:
        row["evidence"].append("no readable transcript for this worker's session")
        row["packet"] = ["issue %s: UNKNOWN" % issue, "no readable transcript; nothing judged"]
        return row

    calls = [x for x in tr["calls"] if x["at"] >= start]
    results = [x for x in tr["results"] if x["at"] >= start]
    turns_win = [t for t in tr["turns"] if t["at"] >= start]
    compactions = [x for x in tr["compactions"] if x["at"] >= start]

    window_spend = sum(t["spend"] for t in turns_win)
    row["tokens_per_hour"] = int(window_spend * 3600 / window) if window else 0
    claimed_at = parse_ts(claim.get("claimed_at"))
    total_spend = sum(t["spend"] for t in tr["turns"] if t["at"] >= claimed_at)
    occupancy = tr["turns"][-1]["occupancy"] if tr["turns"] else 0
    ctx_window = float(c["contextWindowTokens"]) or 1.0
    row["context_pct"] = round(100.0 * occupancy / ctx_window, 1)

    # Repetition patterns, each with its count.
    rep = int(c["repetition"])
    ident = Counter((x["name"], x["hash"]) for x in calls)
    top_calls = [(k, n) for k, n in ident.most_common(5) if n >= 2]
    reads = Counter(str((x["args"] or {}).get("file_path") or (x["args"] or {}).get("path") or "")
                    for x in calls if x["name"] in ("Read", "cat") and (x["args"] or {}))
    reads.pop("", None)
    failing = Counter((r["call"]["name"], r["call"]["hash"]) for r in results if r["error"] and r["call"])
    stages = precheck_repeats(claim.get("verdict_logs"), start, c["failStageRegex"])
    patterns = []
    for (name, _h), n in ident.most_common():
        if n >= rep:
            patterns.append("%s called %d times with identical arguments" % (name, n))
            break
    for f, n in reads.most_common(1):
        if n >= rep:
            patterns.append("%s read %d times" % (f, n))
    for (name, _h), n in failing.most_common(1):
        if n >= rep:
            patterns.append("%s failed %d times with the same arguments" % (name, n))
    for s, n in stages.most_common(1):
        if n >= int(c["prechecksRepeat"]):
            patterns.append("pre-check stage %s failed %d times" % (s, n))
    repeating = bool(patterns)

    artifact_in_window = last_artifact >= start
    prio = str(claim.get("priority") or "")
    median = float(c["medianCostTokens"] or 0)
    soft_mult = float(c["highPrioritySoftMultiple"] if prio in c["highPriorities"] else c["softMultiple"])
    soft, hard = median * soft_mult, median * float(c["hardMultiple"])
    saturated = occupancy / ctx_window * 100 >= float(c["contextThresholdPct"]) or bool(compactions)

    if median and total_spend >= hard:
        verdict = "OVERBUDGET"
        row["evidence"].append("spend %d tokens is past the hard ceiling %d (%gx the median %d)"
                               % (total_spend, hard, c["hardMultiple"], median))
    elif saturated and repeating:
        verdict = "CONTEXT_SATURATED"
        row["evidence"].append("context at %.1f%% (threshold %s%%)%s with a repetition pattern"
                               % (row["context_pct"], c["contextThresholdPct"],
                                  ", %d compaction(s) in the window" % len(compactions) if compactions else ""))
    elif median and total_spend >= soft:
        verdict = "OVERSPENDING"
        row["evidence"].append("spend %d tokens is past the soft ceiling %d (%gx the median %d)"
                               % (total_spend, soft, soft_mult, median))
    elif repeating and not artifact_in_window:
        verdict = "LOOPING"
    elif artifact_in_window:
        verdict = "PROGRESSING"
        row["evidence"].append("artifact at %s is inside the %d-minute window" % (row["last_artifact_at"], c["windowMin"]))
    else:
        verdict = "LONG_BUT_HONEST"
        row["evidence"].append("no artifact in the window and no repetition pattern")
    if verdict in ("LOOPING", "CONTEXT_SATURATED", "OVERBUDGET", "OVERSPENDING"):
        row["evidence"].extend(patterns)
        if not artifact_in_window:
            row["evidence"].append("no commit, comment or READY in the last %d minutes" % c["windowMin"])
    row["verdict"] = verdict

    # The evidence packet a manager reads instead of the transcript.
    pk = ["issue %s: %s" % (issue, verdict), "window: %d min; tokens/hour: %d; context: %.1f%%; spend since claim: %d"
          % (c["windowMin"], row["tokens_per_hour"], row["context_pct"], total_spend),
          "last artifact: %s; dirty files: %s" % (row["last_artifact_at"] or "none", claim.get("dirty_files", "?"))]
    if top_calls:
        pk.append("repeated calls:")
        for (name, h), n in top_calls:
            sample = next((x["args"] for x in calls if x["name"] == name and x["hash"] == h), {})
            pk.append("  %dx %s %s" % (n, name, json.dumps(sample, sort_keys=True)[:100]))
    if reads and reads.most_common(1)[0][1] >= 2:
        pk.append("files re-read:")
        pk.extend("  %dx %s" % (n, f) for f, n in reads.most_common(5) if n >= 2)
    last_fail = next((r for r in reversed(results) if r["error"]), None)
    if last_fail:
        pk.append("last failing call: %s" % (last_fail["call"]["name"] if last_fail["call"] else "?"))
        pk.extend("  | " + ln[:120] for ln in last_fail["text"].strip().splitlines()[-6:])
    if stages:
        pk.append("pre-check FAIL stages: " + ", ".join("%s x%d" % kv for kv in stages.most_common(5)))
    if compactions:
        pk.append("compactions in window: %d (%d failed)" % (len(compactions), sum(1 for x in compactions if x["failed"])))
    if tr["last_text"]:
        pk.append("worker's last words:")
        pk.extend("  > " + ln[:140] for ln in tr["last_text"].splitlines()[:5])
    row["packet"] = pk[:PACKET_MAX_LINES]
    return row


def main(argv):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--claims", required=True, help="JSON file: array of claim objects")
    ap.add_argument("--config", default="", help="JSON file: workers.progress overrides")
    ap.add_argument("--now", type=float, default=0.0)
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    try:
        claims = json.load(open(a.claims))
        cfg = json.load(open(a.config)) if a.config else {}
    except (OSError, ValueError) as err:
        print("worker-progress-watchdog: cannot read input: %s" % err, file=sys.stderr)
        return 2
    now = a.now or dt.datetime.now(dt.timezone.utc).timestamp()
    rows = [judge(c, cfg, now) for c in claims]
    if a.json:
        print(json.dumps(rows, indent=2))
    else:
        for r in rows:
            print("#%s %-17s tokens/h=%-8d context=%5.1f%%  %s" % (
                r["issue"], r["verdict"], r["tokens_per_hour"], r["context_pct"], "; ".join(r["evidence"][:1])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
