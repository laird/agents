#!/bin/bash
# worker-progress-watchdog.sh — judge whether each claimed issue's worker is making progress (#606, part of #602).
#
# WHY THIS EXISTS (#602):
#   The monitor loop sees a worker that has STOPPED (worker-idle, worker-health, the verdict and auth
#   watchdogs). Nothing saw a worker that is BUSY GOING NOWHERE: retrying the same failing command,
#   re-reading the same files, failing a pre-check on the same stage again and again, or holding a
#   context too full to hold the task. One consumer measured such workers holding an issue for hours
#   with no commit and no comment, at full token spend. This is the detector: it reports. The ladder's
#   actions (nudge, refresh, re-staff, escalate) belong to the monitor loop, not to this script.
#
# WHAT ONE TICK DOES, per open issue labelled `working`:
#   1. Tracker: the claim time (this worktree's claim record, else the newest `🔒 claim` comment), the
#      last comment's time (autocoder's claim and work-started comments, and the ladder's own nudge,
#      refresh, re-staff and escalate comments, left out), and whether a READY
#      comment exists (--ready-regex, the queue's own rule).
#   2. Worktree: the worktree whose branch names the issue (worker-pane-lib.sh), its last commit time
#      and dirty file count, and its pane in the swarm manifest.
#   3. Transcript: the worker session's Claude Code transcript on this host: the session the worktree's
#      claim record names (<git dir>/autocoder-worker-state), else a swarm manifest worker's `sessionId`,
#      else the newest session in the project directory for the worktree's path. progress_transcript.py
#      (#603) reads its last window. None found: the verdict is UNKNOWN, with the reason, unless the
#      heartbeat below answers. A pane capture is never read.
#      Heartbeat (worker-heartbeat-lib.sh, #688): the worktree's live heartbeat, when it has one, is in the
#      row and the packet. A `headless` one is trusted: a worker without a transcript (codex, gemini, ...)
#      is judged on it and on its artifacts, and a Claude transcript left by an earlier session is not read
#      as another agent's (its tokens still count as the issue's spend). An `interactive` one is only shown.
#      A heartbeat naming another issue is dropped from the row, but its mode stays in `worker_mode`
#      (#697): the loop or session it describes is still the one in the worktree. Null means unknown
#      (no live heartbeat, or no recognised mode), never headless.
#   4. Pre-check logs (`workers.verdictLogs`, as the verdict watchdog reads them): runs that FAILed on
#      the same stage, one run per log (its last verdict line), in logs naming the issue written inside the window.
#   5. Spend, in tokens: the transcript's tokens since the claim (capped at a week), against the median
#      cost of the last 50 landed issues of the past 30 days. A landed issue's cost is the last cost this
#      watchdog saw for it before it went (a `landed` ledger event after that tick), or a numeric `cost`
#      in the `landed` event's own detail. `workers.progress.medianCost` (or --median-cost) sets the
#      median outright. No median: the ceilings are off and the row says so.
#   6. Classifies the record and picks the ladder's next action (progress_ladder.py, #604), saving the
#      per-issue ladder state. One row per issue: verdict, evidence, the action the ladder chose.
#   7. Records `progress-flagged` (issue-events-lib.sh; detail: verdict, evidence, cost, rung) the first
#      time an issue is flagged (LOOPING, CONTEXT_SATURATED, OVERSPENDING, OVERBUDGET) in a rung of the
#      ladder (the rung after this tick's action). A repeated tick with nothing new records nothing.
#
# Usage:
#   worker-progress-watchdog.sh [--once]   one tick (the default; a monitor-loop step)
#   worker-progress-watchdog.sh --loop     tick forever, sleeping --interval (default 300)
#   worker-progress-watchdog.sh --dry-run  judge and print; write no state and record no event
#   worker-progress-watchdog.sh --json     the rows as a JSON array, one object per claimed issue
#   worker-progress-watchdog.sh --packet   each row's evidence packet (~40 lines) instead of the table
#   Options: --repo DIR (default: this checkout's main worktree), --issue N (only that issue; repeatable),
#            --now T (ISO-8601 or epoch: the tick's time, to replay one), --logs GLOB (repeatable),
#            --pattern RE, --issue-regex RE, --ready-regex RE, --median-cost N, --mux tmux|cmux|herdr
#
# Thresholds (window, repetition, context, ceilings) are `workers.progress` in .autocoder.json; see
# progress_ladder.py for the keys and defaults.
#
# Environment:
#   AUTOCODER_CLAUDE_PROJECTS_DIR  where transcripts live (default ${CLAUDE_CONFIG_DIR:-~/.claude}/projects)
#   AUTOCODER_VERDICT_LOGS         space-separated pre-check log globs (below the config)
#   PROGRESS_WATCHDOG_STATE_DIR    default ${XDG_STATE_HOME:-~/.local/state}/autocoder/progress-watchdog
#
# Exit status: 0 on a completed tick; 2 on bad usage, an unreadable repo or a tracker that cannot list.
# Read-only apart from the state files and the ledger events.

set -u

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"
# shellcheck source=worker-pane-lib.sh
source "$SCRIPT_DIR/worker-pane-lib.sh"
# shellcheck source=worker-heartbeat-lib.sh
source "$SCRIPT_DIR/worker-heartbeat-lib.sh"

usage() { sed -n '2,/^set -u$/p' "$SOURCE_PATH" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "worker-progress-watchdog: $*" >&2; exit 2; }

MODE=once; DRY=false; OUT=table; INTERVAL=300
REPO=""; ONLY=(); NOW=""; LOG_GLOBS=(); PATTERN=""; ISSUE_RE='[0-9]{3,}'; MUX="${AUTOCODER_MUX:-}"
READY_RE='^\W*(\[[^\]]*\]\s*)?(\w+:\s*)?READY\b'; MEDIAN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --once) MODE=once; shift ;;
    --loop) MODE=loop; shift ;;
    --dry-run) DRY=true; shift ;;
    --json) OUT=json; shift ;;
    --packet) OUT=packet; shift ;;
    --interval) INTERVAL="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    --issue) ONLY+=("${2:-}"); shift 2 ;;
    --now) NOW="${2:-}"; shift 2 ;;
    --logs) LOG_GLOBS+=("${2:-}"); shift 2 ;;
    --pattern) PATTERN="${2:-}"; shift 2 ;;
    --issue-regex) ISSUE_RE="${2:-}"; shift 2 ;;
    --ready-regex) READY_RE="${2:-}"; shift 2 ;;
    --median-cost) MEDIAN="${2:-}"; shift 2 ;;
    --mux) MUX="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1' (--help lists them)" ;;
  esac
done
for n in ${ONLY[@]+"${ONLY[@]}"}; do [[ "$n" =~ ^[0-9]+$ ]] || die "--issue takes an issue number, not '$n'"; done
[[ "$INTERVAL" =~ ^[0-9]+$ ]] || die "--interval takes whole seconds"
[ -z "$MEDIAN" ] || [[ "$MEDIAN" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--median-cost takes a positive number"

# ── The repository and its configuration ────────────────────────────────────
if [ -z "$REPO" ]; then
  REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && REPO="$(dirname "$REPO")"
  [ -n "$REPO" ] && [ -d "$REPO" ] || die "not inside a git checkout; name the repository with --repo DIR"
fi
REPO="$(cd "$REPO" && pwd -P)" || die "cannot enter --repo $REPO"
[ -f "$REPO/.git" ] || [ -d "$REPO/.git" ] || die "--repo $REPO is not a git checkout"

config_value() { # config_value <json-expression over d> <default>
  python3 -I - "$REPO/.autocoder.json" "$1" "$2" <<'PY' 2>/dev/null
import json, sys
path, expr, default = sys.argv[1:]
try:
    d = json.load(open(path))
except Exception:
    print(default); sys.exit(0)
try:
    v = eval(expr, {"__builtins__": {}}, {"d": d})
except Exception:
    v = None
if v is None:
    print(default)
elif isinstance(v, list):
    print(" ".join(str(x) for x in v))
else:
    print(v)
PY
}
if [ ${#LOG_GLOBS[@]} -eq 0 ]; then
  globs="${AUTOCODER_VERDICT_LOGS:-$(config_value 'd["workers"]["verdictLogs"]' '')}"
  # shellcheck disable=SC2206  # the globs are split on spaces by design; they expand in Python
  LOG_GLOBS=($globs)
fi
[ -n "$PATTERN" ] || PATTERN="${AUTOCODER_VERDICT_PATTERN:-$(config_value 'd["workers"]["verdictPattern"]' '^=== (prebank|pre-check|pre-gate-check)[^:]*: (PASS|FAIL)')}"
[ -n "$MEDIAN" ] || MEDIAN="$(config_value 'd["workers"]["progress"]["medianCost"]' '')"
PROJECTS="${AUTOCODER_CLAUDE_PROJECTS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"
STATE_DIR="${PROGRESS_WATCHDOG_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/progress-watchdog}"

pane_lib_detect_mux

# The tracker and the lifecycle ledger, sourced from the repository root so the backend is the project's.
cd "$REPO" || die "cannot enter $REPO"
# shellcheck source=issue-fns.sh
source "$SCRIPT_DIR/issue-fns.sh" 2>/dev/null || die "cannot source issue-fns.sh beside this script"
REPO_ID="$(autocoder_repo_id "$REPO" 2>/dev/null || basename "$REPO")"
# One ladder per repository: a host shared by two swarms has two issue #12s.
STATE_KEY="$(printf '%s' "$REPO_ID" | tr -c 'A-Za-z0-9_-' '_')"

# ── Gather: one JSON line per claimed issue ──────────────────────────────────
# Everything that needs the tracker, git or the pane library is read here; the judging is in Python.
gather() { # prints JSON lines on stdout; exit 2 when the tracker cannot list
  local listing n prio wt pane gd state_line head_ts dirty issue_json heartbeat
  listing="$(issue_list_open_labelled working)" || { echo "worker-progress-watchdog: the tracker could not list the issues labelled working" >&2; return 2; }
  while IFS=$'\t' read -r n prio; do
    [ -n "$n" ] || continue
    if [ ${#ONLY[@]} -gt 0 ]; then
      case " ${ONLY[*]} " in *" $n "*) ;; *) continue ;; esac
    fi
    wt="$(worktree_of_issue "$n" || true)"
    pane=""; gd=""; state_line=""; head_ts=""; dirty=""; heartbeat=""
    if [ -n "$wt" ]; then
      pane="$(pane_of_worktree "$wt" || true)"
      gd="$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null || true)"
      [ -n "$gd" ] && [ -f "$gd/autocoder-worker-state" ] && state_line="$(head -1 "$gd/autocoder-worker-state" 2>/dev/null || true)"
      head_ts="$(git -C "$wt" log -1 --format=%ct 2>/dev/null || true)"
      heartbeat="$(heartbeat_read "$wt" 2>/dev/null || true)"
      dirty="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    fi
    issue_json="$(issue_get "$n" 2>/dev/null || echo '{}')"
    ISSUE_JSON="$issue_json" HEARTBEAT="$heartbeat" python3 -I -c '
import json, os, sys
n, prio, wt, pane, state_line, head_ts, dirty = sys.argv[1:]
try:
    issue = json.loads(os.environ.get("ISSUE_JSON") or "{}")
except ValueError:
    issue = {}
try:
    heartbeat = json.loads(os.environ.get("HEARTBEAT") or "null")
except ValueError:
    heartbeat = None
if not isinstance(heartbeat, dict):
    heartbeat = None
# What runs in the worktree (a headless loop or an interactive session) holds whichever issue it is on.
mode = heartbeat.get("mode") if heartbeat else None
if heartbeat and heartbeat.get("issue") not in (None, int(n)):
    heartbeat = None   # the worker is on another issue: it says nothing about this one
print(json.dumps({"issue": int(n), "priority": prio or None, "worktree": wt or None, "pane": pane or None,
                  "worker_state": state_line or None, "head_ts": int(head_ts) if head_ts.isdigit() else None,
                  "dirty": int(dirty) if dirty.isdigit() else None, "heartbeat": heartbeat,
                  "worker_mode": mode if mode in ("headless", "interactive") else None, "tracker": issue}))
' "$n" "$prio" "$wt" "$pane" "$state_line" "$head_ts" "$dirty"
  done < <(printf '%s' "$listing" | jq -r '.[] | [(.number|tostring), ([.labels[]?.name? // empty | select(test("^P[0-3]$"))] | first // "")] | @tsv')
}

# ── Judge: records -> ladder -> rows, events and state ───────────────────────
judge() { # judge <gathered-file>: prints {"rows": [...], "events": [...]} on stdout
  python3 -I - "$1" "$SCRIPT_DIR" <<'PY'
import datetime as dt, glob, json, os, re, statistics, sys
sys.path.insert(0, sys.argv[2])   # -I drops PYTHONPATH and the working directory
import progress_ladder as pl
import progress_transcript as pt

gathered = sys.argv[1]
env = os.environ
REPO, REPO_ID = env["PW_REPO"], env["PW_REPO_ID"]
DRY = env["PW_DRY"] == "true"
STATE_DIR, KEY = env["PW_STATE_DIR"], env["PW_STATE_KEY"]
PROJECTS = env["PW_PROJECTS"]
LOG_GLOBS = [g for g in env.get("PW_LOGS", "").split("\n") if g]
PATTERN = re.compile(env["PW_PATTERN"])
ISSUE_RE = re.compile(env["PW_ISSUE_RE"])
READY_RE = re.compile(env["PW_READY_RE"])
EVENTS_FILE = env["PW_EVENTS_FILE"]
now = pl.to_epoch(env["PW_NOW"]) if env.get("PW_NOW") else dt.datetime.now(dt.timezone.utc).timestamp()
if now is None:
    print(f"worker-progress-watchdog: --now is not a time: {env['PW_NOW']}", file=sys.stderr)
    sys.exit(2)
now_dt = dt.datetime.fromtimestamp(now, dt.timezone.utc)
config = pl.load_config(os.path.join(REPO, ".autocoder.json"))
window_min = int(config["window_min"])
window_s = window_min * 60
ladder_path = os.path.join(STATE_DIR, f"ladder-{KEY}.json")
costs_path = os.path.join(STATE_DIR, f"costs-{KEY}.json")
SAMPLE_DAYS, SAMPLE_MAX = 30, 50


def iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts is not None else None


# ── the tracker ──
def comments_of(issue):
    """[(epoch, body)] from the backend's comments, or the file backend's `> **date time** text` quotes."""
    out = []
    for c in issue.get("comments") or []:
        if isinstance(c, dict):
            at = pl.to_epoch(c.get("createdAt") or c.get("created_at"))
            if at is not None:
                out.append((at, str(c.get("body") or "")))
    # A file-backend comment is its `> **date time** ` line and the lines after it, up to the next such
    # line. issues-file.py quotes each later line with `> ` (#701), so none can pass for a header; older
    # comments left them unquoted, and read the same way.
    text = str(issue.get("body") or "")
    heads = list(re.finditer(r"^> \*\*(\d{4}-\d\d-\d\d) (\d\d:\d\d)\*\* ?", text, re.M))
    for i, m in enumerate(heads):
        at = pl.to_epoch(f"{m.group(1)}T{m.group(2)}:00Z")
        end = heads[i + 1].start() if i + 1 < len(heads) else len(text)
        first, *rest = text[m.end():end].split("\n")
        body = "\n".join([first] + [re.sub(r"^> ?", "", line) for line in rest]).strip()
        if at is not None:
            out.append((at, body))
    return sorted(out)


CLAIM_RE = re.compile(r"🔒 claim \S+ (\d{10,})")
# autocoder's own claim and work-started comments (issue-spec.sh's BOOKKEEPING_RE): not the worker speaking.
BOOKKEEPING_RE = re.compile(r"^🔒 \[autocoder-claim\]|^🔒 claim [^ ]+ [0-9]+( start=[0-9]+)?( wt=.*)?$"
                            r"|^🤖 \*\*Automated Fix Started|^🚀 \*\*Enhancement Implementation Started"
                            r"|^🤖 \*\*Implementation Started")
# The ladder's own comments (worker-progress-act.sh): a nudge read as the worker's comment resets the ladder (#695).
WATCHDOG_RE = re.compile(r"^\S+ \*\*Progress watchdog: (nudge|refresh|re-staff|escalated)\*\*")


def claim_time(rec, comments):
    """Epoch seconds of the claim: this worktree's claim record for the issue, else the newest claim comment."""
    parts = (rec.get("worker_state") or "").split()
    if len(parts) >= 2 and parts[0] == str(rec["issue"]) and parts[1].isdigit():
        return int(parts[1]) / 1000.0
    times = [int(m.group(1)) / 1000.0 for _, body in comments for m in [CLAIM_RE.search(body)] if m]
    return max(times) if times else None


# ── the transcript ──
def encode(path):
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def transcript_of(rec):
    """(path, how) for the worker's session transcript, or (None, reason)."""
    wt = rec.get("worktree")
    if not wt:
        return None, f"no worktree checks out a branch naming #{rec['issue']}"
    sessions = []
    parts = (rec.get("worker_state") or "").split()
    if len(parts) >= 3 and parts[0] == str(rec["issue"]) and parts[2] != "-":
        sessions.append((parts[2], "the worktree's claim record"))
    for f in sorted(glob.glob(os.path.join(REPO, ".autocoder", "swarm", "*.json"))):
        try:
            workers = json.load(open(f)).get("workers") or []
        except (OSError, ValueError, AttributeError):
            continue
        for w in workers:
            if isinstance(w, dict) and os.path.realpath(str(w.get("worktree") or "")) == os.path.realpath(wt):
                sid = w.get("sessionId") or w.get("session_id")
                if sid:
                    sessions.append((str(sid), f"swarm manifest {os.path.basename(f)}"))
    for sid, how in sessions:
        if not re.fullmatch(r"[A-Za-z0-9_-]+", sid):
            continue
        hits = glob.glob(os.path.join(PROJECTS, "*", f"{sid}.jsonl"))
        if hits:
            return max(hits, key=os.path.getmtime), f"session {sid} ({how})"
    # Claude Code names a project directory after the path it runs in, every other character a dash.
    candidates = []
    for p in {wt, os.path.realpath(wt)}:
        candidates += glob.glob(os.path.join(PROJECTS, encode(p), "*.jsonl"))
    if candidates:
        newest = max(candidates, key=os.path.getmtime)
        return newest, f"newest session in {os.path.dirname(newest)}"
    return None, f"no transcript for {wt} under {PROJECTS}"


# ── the pre-check logs ──
def precheck_fails(issue):
    """(max same-stage FAIL count, stage) over the issue's logs written inside the window."""
    stages = {}
    for g in LOG_GLOBS:
        for f in glob.glob(g):
            m = ISSUE_RE.search(os.path.basename(f))
            if not m or m.group(0) != str(issue) or not os.path.isfile(f):
                continue
            try:
                if now - os.path.getmtime(f) > window_s:
                    continue
                lines = open(f, errors="replace").read().splitlines()
            except OSError:
                continue
            # One run per log: its last verdict line (the log's mtime dates it; earlier lines may be older
            # than the window). The verdict is the first PASS or FAIL after the stage's colon.
            verdicts = [line for line in lines if PATTERN.search(line)]
            if not verdicts:
                continue
            stage, _, rest = verdicts[-1].partition(":")
            tok = re.search(r"PASS|FAIL", rest) or re.search(r"PASS|FAIL", verdicts[-1])
            if tok and tok.group(0) == "FAIL":
                stage = stage.strip("= ").strip()
                stages[stage] = stages.get(stage, 0) + 1
    if not stages:
        return 0, None
    stage = max(stages, key=lambda s: (stages[s], s))
    return stages[stage], stage


# ── spend ──
def load_json(path, default):
    try:
        with open(path) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default


def ledger_landed():
    """{issue: [(epoch, detail)]} of this repository's `landed` events."""
    out = {}
    try:
        lines = open(EVENTS_FILE, errors="replace").read().splitlines()
    except OSError:
        return out
    for line in lines:
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if not isinstance(e, dict) or e.get("event") != "landed" or (e.get("repo") and e.get("repo") != REPO_ID):
            continue
        at = pl.to_epoch(e.get("ts"))
        try:
            n = int(e.get("issue"))
        except (TypeError, ValueError):
            continue
        if at is not None:
            out.setdefault(n, []).append((at, e.get("detail") if isinstance(e.get("detail"), dict) else {}))
    return out


costs = load_json(costs_path, {})
seen = costs.get("seen") if isinstance(costs.get("seen"), dict) else {}
samples = [s for s in costs.get("samples") or [] if isinstance(s, dict)]
landed = ledger_landed()
# A tracked issue whose `landed` event came after the last tick that saw it is a landed sample.
for key, last in list(seen.items()):
    try:
        n = int(key)
    except ValueError:
        continue
    for at, _ in landed.get(n, []):
        if isinstance(last, dict) and pl._finite(last.get("cost")) and pl._finite(last.get("at")) and at >= last["at"]:
            samples.append({"issue": n, "cost": last["cost"], "at": at})
            seen.pop(key, None)
            break
for n, evs in landed.items():
    for at, detail in evs:
        cost = pl.to_epoch(detail.get("cost"))   # a number, or the string issue_event writes
        if cost is not None and cost > 0:
            samples.append({"issue": n, "cost": cost, "at": at})
by_issue = {}
for s in samples:
    if pl._finite(s.get("at")) and pl._finite(s.get("cost")) and now - s["at"] <= SAMPLE_DAYS * 86400:
        by_issue[s.get("issue")] = s   # one sample per issue: its latest landing
samples = sorted(by_issue.values(), key=lambda s: s["at"])[-SAMPLE_MAX:]
override = pl.to_epoch(env.get("PW_MEDIAN") or None)
if override is not None and override > 0:
    median, median_note = override, f"median {override:g} tokens (configured)"
elif samples:
    median = statistics.median(s["cost"] for s in samples)
    median_note = f"median {median:g} tokens over {len(samples)} landed issue(s)"
else:
    median, median_note = None, "ceilings off: no landed issue's cost in the last 30 days"


# ── records ──
records, extra = [], {}
for line in open(gathered):
    line = line.strip()
    if not line:
        continue
    g = json.loads(line)
    n = g["issue"]
    comments = comments_of(g.get("tracker") or {})
    claimed = claim_time(g, comments)
    record = {"issue": n, "priority": g.get("priority"), "claimed_at": claimed,
              "last_comment_at": next((at for at, body in reversed(comments)
                                       if not BOOKKEEPING_RE.search(body.strip())
                                       and not WATCHDOG_RE.search(body.strip())), None),
              "last_commit_at": g.get("head_ts"),
              "ready": any(READY_RE.search(body) for _, body in comments),
              "dirty": g.get("dirty"), "heartbeat": g.get("heartbeat")}
    hb = record["heartbeat"] or {}
    other_agent = hb.get("mode") == "headless" and hb.get("agent") not in (None, "unknown", "claude")
    path, how = transcript_of(g)
    result = None
    if path:
        result = pt.analyze(path, window_min=window_min, now=now_dt)
        if result.get("unreadable"):
            how, result = f"{path}: {result.get('reason', 'unreadable')}", None
    readable = result is not None
    if other_agent:
        how, result = f"a headless {hb['agent']} worker writes no Claude transcript", None
    record["transcript"] = result
    fails, stage = precheck_fails(n)
    record["precheck_same_stage_fails"] = fails
    cost = None
    if readable:
        since = (now - claimed) / 60.0 if claimed is not None and claimed <= now else pt.MAX_WINDOW_MIN
        spend = pt.analyze(path, window_min=max(1, min(int(since) + 1, pt.MAX_WINDOW_MIN)), now=now_dt)
        cost = (spend.get("tokens") or {}).get("total")
    record["cost"] = cost
    record["median_cost"] = median
    records.append(record)
    extra[n] = {"g": g, "how": how, "result": result, "stage": stage}

# ── the ladder ──
states = pl.load_state(ladder_path)
before = {}
for r in records:
    prior = states.get(str(r["issue"]))
    pc = pl.to_epoch(prior.get("claimed_at")) if prior else None
    c = pl.to_epoch(r.get("claimed_at"))
    before[r["issue"]] = None if (prior is None or (pc is not None and c is not None and pc != c)) else prior
ladder_rows, new_states = pl.tick(records, states, config, now)

FLAG = ("LOOPING", "CONTEXT_SATURATED", "OVERSPENDING", "OVERBUDGET")
rows, events = [], []
for r, lr in zip(records, ladder_rows):
    n = r["issue"]
    x = extra[n]
    st = new_states[str(n)]
    prior = before[n] or {}
    evidence = list(lr["evidence"])
    if lr["verdict"] == "UNKNOWN" and r["transcript"] is None:
        evidence.append(x["how"])
    # Keyed on the rung the issue is in after this tick's action: the first flag records one event, a
    # tick that waits out a deadline (or repeats the same `now`) records none, and a climb records one.
    if lr["verdict"] in FLAG:
        if prior.get("flagged_in") != st["rung"]:
            events.append({"issue": n, "verdict": lr["verdict"], "evidence": "; ".join(evidence)[:300],
                           "cost": r["cost"], "rung": st["rung"], "worktree": x["g"].get("worktree")})
        st["flagged_in"] = st["rung"]
    else:
        st.pop("flagged_in", None)
    t, hb = x["result"], r["heartbeat"]
    turn_at = pl.to_epoch(hb.get("turn_started_at")) if hb else None
    if turn_at is not None and turn_at > 1e11:   # milliseconds by mistake: iso() would end the whole tick
        turn_at = None
    rows.append({
        "issue": n, "priority": r["priority"], "verdict": lr["verdict"], "evidence": evidence,
        "action": lr["action"], "rung": lr["rung"], "acted_at": st.get("acted_at"), "tick": now,
        "worktree": x["g"].get("worktree"), "pane": x["g"].get("pane"), "worker_mode": x["g"].get("worker_mode"),
        "claimed_at": iso(r["claimed_at"]), "last_comment_at": iso(r["last_comment_at"]),
        "last_commit_at": iso(r["last_commit_at"]), "ready": r["ready"], "dirty": r["dirty"],
        "transcript": t["transcript"] if t else None, "transcript_note": x["how"],
        "heartbeat": {
            "agent": hb.get("agent"), "mode": hb.get("mode"), "state": hb["state"],
            "turn_started_at": iso(turn_at), "turn_age_s": int(max(0, now - turn_at)) if turn_at is not None else None,
            "last_exit_code": hb.get("last_exit_code"), "last_error_class": hb.get("last_error_class"),
        } if hb else None,
        "precheck_same_stage_fails": r["precheck_same_stage_fails"], "precheck_stage": x["stage"],
        "cost": r["cost"], "median_cost": median, "spend_note": median_note,
    })
    if r["cost"] is not None:
        seen[str(n)] = {"cost": r["cost"], "at": now}

if not DRY:
    pl.save_state(ladder_path, new_states)
    tmp = costs_path + ".tmp"
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(tmp, "w") as fh:
        json.dump({"version": 1, "seen": seen, "samples": samples}, fh, indent=2, sort_keys=True)
    os.replace(tmp, costs_path)

packets = {}
if env.get("PW_OUT") == "packet":
    for row in rows:
        x = extra[row["issue"]]
        head = [f"#{row['issue']} {row['verdict']} -> {row['action']} (rung {row['rung']})",
                "Evidence: " + "; ".join(row["evidence"]),
                f"Claimed {row['claimed_at'] or 'unknown'}; last commit {row['last_commit_at'] or 'none'}; "
                f"last comment {row['last_comment_at'] or 'none'}; READY {'yes' if row['ready'] else 'no'}; "
                f"dirty files {row['dirty'] if row['dirty'] is not None else 'unknown'}",
                f"Pre-check: {row['precheck_same_stage_fails']} same-stage FAIL(s)"
                + (f" on '{row['precheck_stage']}'" if row["precheck_stage"] else "") + f" in the last {window_min} min",
                f"Cost since claim: {row['cost'] if row['cost'] is not None else 'unknown'} tokens; {median_note}",
                "Heartbeat: " + (pl.heartbeat_note(x["g"]["heartbeat"], now)
                                 + f", turn started {row['heartbeat']['turn_started_at'] or 'unknown'}"
                                 if x["g"].get("heartbeat") else "none")]
        body = pt.render_packet(x["result"]) if x["result"] else f"Transcript: none ({x['how']})"
        packets[row["issue"]] = "\n".join(head) + "\n" + body
json.dump({"rows": rows, "events": [] if DRY else events, "packets": packets}, sys.stdout)
PY
}

tick() {
  local gathered judged rc
  gathered="$(mktemp "${TMPDIR:-/tmp}/progress-watchdog.XXXXXX")" || die "cannot make a temp file"
  gather > "$gathered"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -f "$gathered"; return "$rc"; fi
  [ "$DRY" = true ] || mkdir -p "$STATE_DIR"
  judged="$(PW_REPO="$REPO" PW_REPO_ID="$REPO_ID" PW_DRY="$DRY" PW_STATE_DIR="$STATE_DIR" PW_STATE_KEY="$STATE_KEY" \
    PW_PROJECTS="$PROJECTS" PW_LOGS="$(printf '%s\n' ${LOG_GLOBS[@]+"${LOG_GLOBS[@]}"})" PW_PATTERN="$PATTERN" \
    PW_ISSUE_RE="$ISSUE_RE" PW_READY_RE="$READY_RE" PW_EVENTS_FILE="$(issue_events_file)" PW_NOW="$NOW" \
    PW_MEDIAN="$MEDIAN" PW_OUT="$OUT" judge "$gathered")"; rc=$?
  rm -f "$gathered"
  [ "$rc" -eq 0 ] || return 2

  # The first flag of an issue at a rung of the ladder, for the weekly report (landing-report.py).
  local ev
  while IFS= read -r ev; do
    [ -n "$ev" ] || continue
    local n verdict evidence cost rung wt
    n="$(jq -r .issue <<<"$ev")"; verdict="$(jq -r .verdict <<<"$ev")"; evidence="$(jq -r .evidence <<<"$ev")"
    cost="$(jq -r '.cost // ""' <<<"$ev")"; rung="$(jq -r .rung <<<"$ev")"; wt="$(jq -r '.worktree // ""' <<<"$ev")"
    AUTOCODER_WORKER="${wt:+$(basename "$wt")}" AUTOCODER_EVENT_BRANCH="$(git -C "${wt:-$REPO}" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" \
      issue_event progress-flagged "$n" verdict="$verdict" evidence="$evidence" cost="$cost" rung="$rung" || true
  done < <(jq -c '.events[]' <<<"$judged")

  case "$OUT" in
    json) jq '.rows' <<<"$judged" ;;
    packet) jq -r '.packets | to_entries[] | .value + "\n"' <<<"$judged" ;;
    *)
      local stamp; stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      if [ "$(jq '.rows | length' <<<"$judged")" -eq 0 ]; then echo "[$stamp] OK no claimed issue"; return 0; fi
      jq -r --arg s "$stamp" '.rows[] | "[\($s)] #\(.issue) \(.verdict) -> \(.action) (rung \(.rung)) wt=\(.worktree // "none") pane=\(.pane // "none"): \(.evidence | join("; "))"' <<<"$judged"
      ;;
  esac
  return 0
}

case "$MODE" in
  once) tick; exit $? ;;
  loop) while :; do tick; sleep "$INTERVAL"; done ;;
esac
