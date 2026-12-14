#!/bin/bash
# worker-progress-watchdog.sh — recognise a worker that is running but not progressing.
#
# WHY THIS EXISTS:
#   The monitor loop already detects workers that are STOPPED (worker-idle, worker-health, the
#   verdict and auth watchdogs). Nothing detected a worker that is BUSY going nowhere: retrying
#   the same failing command, re-reading the same files, a pre-check failing on the same stage
#   again and again, or a session whose context is too full to hold the task. A consumer measured
#   workers of this kind holding an issue for hours with no commit and no comment at full spend.
#
# WHAT ONE TICK DOES, per claimed issue (an open issue labelled `working`), from READ-ONLY sources:
#   tracker   claim time, the newest comment, a READY comment;
#   worktree  last commit time, dirty file count (the worktree whose branch names the issue);
#   transcript the worker session's JSONL for the last window only: tool calls (name + argument
#              hash), per-turn token usage, the last assistant text, compactions;
#   pre-check logs the config names (workers.verdictLogs): a FAIL on the same stage twice.
#   It never reads a pane capture.
#
# VERDICTS, each with the evidence that decided it:
#   PROGRESSING        an artifact (commit, comment, READY) inside the window
#   LONG_BUT_HONEST    no artifact, no repetition pattern
#   LOOPING            no artifact AND a repetition pattern
#   CONTEXT_SATURATED  occupancy over the threshold, or a compaction in the window, with the
#                      repetition pattern; outranks LOOPING
#   OVERSPENDING       spend since the claim past the soft ceiling
#   OVERBUDGET         spend since the claim past the hard ceiling
#   UNKNOWN            no readable transcript: a status line, never an action
#
# JSON ROW (stable; the escalation ladder consumes it):
#   {issue, verdict, evidence[], tokens_per_hour, context_pct, last_artifact_at, packet[]}
#   `packet` is the ~40-line evidence packet: repeated calls with counts, the last failing call and
#   its tail, files re-read, spend, the worker's last words.
#
# Usage:
#   worker-progress-watchdog.sh --once [--json]      one tick over every claimed issue
#   Options: --repo DIR (default: this checkout's main worktree), --transcript-dir DIR,
#            --claims FILE (judge these claims instead of reading the tracker; a JSON array),
#            --now EPOCH (testing)
#
# Config, `workers.progress` in .autocoder.json (values live in the consumer, defaults here):
#   windowMin 90, repetition 3, prechecksRepeat 2, contextThresholdPct 80, contextWindowTokens
#   200000, softMultiple 3, hardMultiple 8, highPrioritySoftMultiple 5, highPriorities [P0,P1],
#   medianCostTokens 0 (the fleet's rolling median cost per landed issue; 0 turns the ceilings off).
#   `workers.verdictLogs` names the pre-check log globs.
#
# Exit status: 0 on a completed tick; 2 on bad usage or unreadable input. Writes nothing.

set -u

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"

usage() { sed -n '2,/^set -u$/p' "$SOURCE_PATH" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "worker-progress-watchdog: $*" >&2; exit 2; }

JSON=false; REPO=""; TRANSCRIPT_DIR=""; CLAIMS=""; NOW=0
while [ $# -gt 0 ]; do
  case "$1" in
    --once) ;;
    --json) JSON=true ;;
    --repo) REPO="${2:-}"; shift ;;
    --transcript-dir) TRANSCRIPT_DIR="${2:-}"; shift ;;
    --claims) CLAIMS="${2:-}"; shift ;;
    --now) NOW="${2:-0}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
command -v python3 >/dev/null 2>&1 || die "python3 is required"
[ -n "$REPO" ] || REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null | sed 's#/\.git$##')"
[ -n "$REPO" ] && [ -d "$REPO" ] || die "no repository: pass --repo DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Config: workers.progress, plus workers.verdictLogs.
python3 - "$REPO/.autocoder.json" "$TMP/config.json" <<'PY'
import json, sys
try:
    w = json.load(open(sys.argv[1])).get("workers") or {}
except (OSError, ValueError):
    w = {}
cfg = dict(w.get("progress") or {})
cfg["_verdictLogs"] = w.get("verdictLogs") or []
json.dump(cfg, open(sys.argv[2], "w"))
PY

if [ -z "$CLAIMS" ]; then
  # shellcheck source=issue-fns.sh
  source "$SCRIPT_DIR/issue-fns.sh"
  # shellcheck source=worker-pane-lib.sh
  source "$SCRIPT_DIR/worker-pane-lib.sh"
  export REPO
  open_json="$(issue_list_open_labelled working 2>/dev/null)" || die "the tracker's working issues could not be read"
  : > "$TMP/claims.ndjson"
  for n in $(printf '%s' "$open_json" | jq -r '.[].number'); do
    wt="$(worktree_of_issue "$n" 2>/dev/null || true)"
    commit_at=""; dirty=0
    if [ -n "$wt" ]; then
      commit_at="$(git -C "$wt" log -1 --format=%cI 2>/dev/null || true)"
      dirty="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    fi
    transcript=""
    [ -n "$wt" ] && transcript="$(python3 -c '
import sys; sys.path.insert(0, sys.argv[1])
import worker_progress as w
print(w.find_transcript(sys.argv[2], sys.argv[3]))' "$SCRIPT_DIR" "$wt" "$TRANSCRIPT_DIR" 2>/dev/null)"
    issue_get "$n" 2>/dev/null | CLAIM_N="$n" WT="$wt" COMMIT_AT="$commit_at" DIRTY="$dirty" TRANSCRIPT="$transcript" \
      python3 -c '
import json, os, re, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    d = {}
cs = d.get("comments") or []
def at(c): return str(c.get("createdAt") or c.get("created_at") or "")
ready = re.compile(r"^\W*(\[[^\]]*\]\s*)?(\w+:\s*)?READY\b")
claim = next((at(c) for c in cs if "claim" in str(c.get("body") or "").lower()[:40]), "")
prio = next((l.get("name", l) if isinstance(l, dict) else l for l in d.get("labels") or []
             if re.fullmatch(r"P[0-3]", str(l.get("name", l) if isinstance(l, dict) else l))), "")
print(json.dumps({"issue": int(os.environ["CLAIM_N"]), "priority": prio, "claimed_at": claim,
  "last_comment_at": at(cs[-1]) if cs else "",
  "ready_at": next((at(c) for c in reversed(cs) if ready.search(str(c.get("body") or ""))), ""),
  "last_commit_at": os.environ["COMMIT_AT"], "dirty_files": int(os.environ["DIRTY"] or 0),
  "transcript": os.environ["TRANSCRIPT"]}))' >> "$TMP/claims.ndjson"
  done
  jq -s '.' "$TMP/claims.ndjson" > "$TMP/claims.json"
  CLAIMS="$TMP/claims.json"
fi

# Attach the pre-check log globs from the config to every claim, then judge.
python3 - "$CLAIMS" "$TMP/config.json" "$TMP/claims-final.json" <<'PY' || die "cannot read claims"
import json, sys
claims = json.load(open(sys.argv[1])); cfg = json.load(open(sys.argv[2]))
for c in claims:
    c.setdefault("verdict_logs", cfg.get("_verdictLogs") or [])
json.dump(claims, open(sys.argv[3], "w"))
PY
args=(--claims "$TMP/claims-final.json" --config "$TMP/config.json")
[ "$NOW" != "0" ] && args+=(--now "$NOW")
$JSON && args+=(--json)
exec python3 "$SCRIPT_DIR/worker_progress.py" "${args[@]}"
