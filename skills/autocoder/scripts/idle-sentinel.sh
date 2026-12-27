#!/bin/bash
# idle-sentinel.sh — zero-spend monitoring between work waves.
#
# Spec: docs/specs/2026-09-16-idle-sentinel-design.md (§1 the sentinel, §2 wake,
# and the sentinel-side halves of §3 quiescence handoff and §4 mux support).
# The spec is the authority; CDR/R2 citations below refer to its findings.
#
# When the swarm is quiescent this script replaces the LLM manager: it polls
# for work every AUTOCODER_SENTINEL_INTERVAL at zero token cost and spawns a
# real manager only when the mechanical wake predicate fires. It never manages
# work itself; anything requiring judgment is grounds to wake the manager.
#
# Modes:
#   --once      run a single tick (the cron/systemd entry point)
#   --loop      run ticks forever, sleeping the interval between them
#   --ensure    idempotent scheduler install/check: inspects crontab, systemd
#               user timers, and running --loop processes; installs a cron
#               entry, a systemd user timer, or (macOS) a launchd agent, the
#               last two calling the version-independent idle-sentinel-shim.sh
#               (#273); starts a loop only when none of them works, and only
#               when NOTHING is scheduled yet (a loop running an older plugin
#               version's script is replaced). It detects the host at run time
#               and prints what it found; records the scheduler mode
#   --dry-run   evaluate the predicate read-only and print, for the detected
#               (or AUTOCODER_MUX-forced) multiplexer, the exact spawn
#               commands a wake WOULD run. No side effects: no lock, no
#               state/log writes, no kills, no spawns.
#   --help      usage
#
# Ownership invariants (CDR #2, #5; R2-F1/F4/F6/F7):
#   - The swarm manifest (.autocoder/swarm/<session>.json, via
#     swarm-manifest-lib.sh and its lock) is the single source of truth for
#     "who is the manager". sentinel-state.json is bookkeeping ONLY.
#   - Manager identity = manifest pid + pid_start_time, corroborated by the
#     AUTOCODER_MANAGER=<session> marker in the process environment. A manager
#     without the marker is still kept when it is the agent running in the
#     manager's recorded pane (a multiplexer restored it, #577): the sentinel
#     adopts it and records its pid. A recorded pid of 0 or 1 is never a manager.
#   - ONLY the sentinel clears a manifest manager entry, and only after
#     verifying the recorded identity is dead (pid gone or start-time
#     mismatch), under the manifest lock.
#   - The whole tick body runs under a non-blocking lock on
#     .autocoder/sentinel.tick.lock; a contended tick SKIPs (logged, counted
#     toward the error tolerance) instead of queueing.
#
# STANDING-CONDITIONS FENCE (read from MANAGER-STATE.md; written by
# /autocoder:manager-handoff — a later unit makes the handoff emit it; the
# format is fixed HERE so both sides agree):
#
#   ```sentinel-standing
#   SENTINEL-STANDING: <issue-number> <updatedAt-iso> <free text reason>
#   SENTINEL-STANDING: 2020 2026-09-14T21:33:12Z cross-repo PR 65, human-gated
#   ```
#
#   One line per condition inside a ```sentinel-standing fenced code block.
#   <updatedAt-iso> is the issue's updatedAt AT DECLARATION TIME (R2-F9): the
#   sentinel drops a condition when the live `gh issue view <n> --json
#   updatedAt` differs, and expires ALL conditions at each duty wake (the next
#   handoff must re-declare them). Standing conditions are subtracted from
#   wake predicates 2 (awaiting-integration) and 3 (stale working claims).
#
# STATE FILE (.autocoder/sentinel-state.json — sentinel-local bookkeeping,
# never pane/process ownership):
#   {
#     "version": 1,
#     "scheduler_mode": "cron" | "systemd" | "launchd" | "loop" | "none",
#     "last_tick_at": "<iso8601>",
#     "last_tick_result": "quiescent"|"wake:<reason>"|"observe"|"error"|
#                         "backoff:<reason>"|"wake-failed:<reason>"|
#                         "wedge-killed"|"stalled:lock-held",
#     "consecutive_errors": <int>,      // errored ticks + contended SKIPs
#     "last_duty_wake_at": "<iso8601>",
#     "last_wake": {"reason": "...", "issues_hash": "...", "at": "<iso>"},
#     "dedup":   {"<reason>": {"hash": "<sha256>", "count": <int>}},
#                // the reserved reason "wake-failed" counts consecutive
#                // FAILED spawn attempts (any reason); reset on success
#     "backoff": {"<reason>": {"until_epoch": <int>, "seconds": <int>}},
#     "consent_dialog_at": "<iso8601>"  // last bootstrap-config failure
#   }
#
#   BOOT WAKE (#275): before each tick (outside the tick lock, so the tick
#   reboot-recover.sh runs for this root can take it) the sentinel compares
#   this boot's id (Linux boot_id, macOS kern.boottime; reboot-lib.sh) with
#   the PER-USER stamp in ${XDG_STATE_HOME:-~/.local/state}/autocoder/
#   last-boot-id, shared with the host boot trigger (reboot-recover.sh
#   --install). On a change it runs one "reboot" wake, a duty wake exempt from
#   dedup: `reboot-recover.sh --boot --project <root>`, which recovers every
#   known swarm and writes the stamp only once it has run. No stamp yet (first
#   run): record it, no wake. No boot id on this host: no boot wake.
#
#   Dedup/backoff semantics: constant-hash reasons (duty, error-escalation,
#   wake-file, heartbeat-respawn) are EXEMPT from dedup — "no observable state
#   change" is trivially true for them by construction, so dedup could only
#   ever mis-fire and permanently silence the safety-net wakes. For hashed
#   reasons, backoff EXPIRY permits exactly ONE probe wake; the backoff
#   re-enters doubled only when that wake again produced no state change.
#   Wakes therefore continue at a degraded cadence — they never stop.
#
# Configuration (defaults per the spec's table; durations accept 900, 15m, 6h):
#   AUTOCODER_SENTINEL_INTERVAL          15m   poll cadence
#   AUTOCODER_SENTINEL_DUTY_INTERVAL     6h    scheduled duty wake
#   AUTOCODER_SENTINEL_ERROR_TOLERANCE   2     consecutive errored ticks before escalation
#   AUTOCODER_SENTINEL_DEDUP_N           3     identical wakes before backoff
#   AUTOCODER_SENTINEL_BACKOFF_BASE      30m   first backoff step
#   AUTOCODER_SENTINEL_BACKOFF_CAP       12h   backoff ceiling
#   AUTOCODER_SENTINEL_STALL_THRESHOLD   2h    working-claim staleness bar
#   AUTOCODER_SENTINEL_WAKE_TIMEOUT      10m   hard ceiling on one wake attempt
#   AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT  60    seconds to see manager activity
#   AUTOCODER_SENTINEL_CONSENT_WATCH     10    seconds to watch a started manager's
#                                              pane for a late consent dialog
#   AUTOCODER_SENTINEL_GIT_LOCK_AGE      10m   minimum age before sweeping .git/*.lock
#   AUTOCODER_GH_USER                    unset pin gh credentials per tick
#   AUTOCODER_MUX / AUTOCODER_AGENT      unset force mux / agent framework
#   AUTOCODER_SESSION                    unset force swarm session name
#   .autocoder/sentinel-env                    sourced each run (cron PATH etc.)
#   .autocoder/sentinel-hooks.sh               sentinel_extra_wake_conditions,
#                                              sentinel_health_probe, sentinel_notify
#   .autocoder/wake                            manual/external force-wake file
#   AUTOCODER_REBOOT_RECOVER_SCRIPT            reboot recovery run by the boot
#                                              wake (default reboot-recover.sh here)
#   AUTOCODER_BOOT_TRIGGER=off                 --ensure installs no host boot trigger
#   AUTOCODER_REBOOT_RECOVER=1                 set by reboot-recover.sh on the tick
#                                              it runs: skip the boot wake
#   .autocoder/stepped-down                    written by the manager's step-down
#                                              (monitor-workers Step 6b); the
#                                              sentinel retires a lingering
#                                              manager process on sight of it

set -o pipefail

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
SELF_PATH="$SCRIPT_DIR/$(basename "$SOURCE_PATH")"

# Checkout that holds the launch scripts. Set AGENTS_REPO_ROOT when this file
# is not three directories under that checkout. Never a fixed home directory.
AGENTS_REPO_ROOT="${AGENTS_REPO_ROOT:-$(cd "$SCRIPT_DIR/../../.." && pwd)}"

# shellcheck source=swarm-manifest-lib.sh
source "$SCRIPT_DIR/swarm-manifest-lib.sh"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"
# Host detection, quoting helpers, the per-user boot stamp and swarm-roots
# registry, shared with reboot-recover.sh (#275).
# shellcheck source=reboot-lib.sh
source "$SCRIPT_DIR/reboot-lib.sh"
# shellcheck source=keep-open-fns.sh
source "$SCRIPT_DIR/keep-open-fns.sh"   # #532: a kept-open landing is not banked work
# Host line and the linger hint. The sentinel's own units stay in this file:
# they run the version-independent shim, which scheduler-ensure.sh's fixed argv
# does not.
# shellcheck source=scheduler-ensure.sh
source "$SCRIPT_DIR/scheduler-ensure.sh"

# The sentinel must never carry the manager identity marker itself (it may
# inherit one when a manager runs `idle-sentinel.sh --ensure`). unset scrubs
# the CHILDREN it spawns; its own /proc environ still shows the inherited
# value, which is why every marker scan below also skips idle-sentinel
# processes by cmdline.
unset AUTOCODER_MANAGER

# ── argument parsing ────────────────────────────────────────────────────────

MODE=""
DRY_RUN=false
PROJECT_ROOT_ARG=""

usage() {
  cat <<'EOF'
Usage: idle-sentinel.sh [--once | --loop | --ensure | --dry-run] [options]

Zero-spend swarm monitoring between work waves. Polls the issue backend and
process state on a timer and spawns a real LLM manager only when the wake
predicate fires. See docs/specs/2026-09-16-idle-sentinel-design.md.

Modes (exactly one; --dry-run may stand alone or modify --once):
  --once        run a single tick (cron/systemd entry point)
  --loop        run ticks forever (only when no cron/systemd schedule exists)
  --ensure      idempotent scheduler install/check (never double-installs)
  --dry-run     evaluate read-only; print the spawn commands a wake would run
  --help        this text

Options:
  --project DIR   project root (default: current directory)

Wake predicate (first true wins, spec order):
  1. claimable open issues        5. project health hook red
  2. awaiting-integration minus   6. duty wake (every 6h)
     standing conditions          7. .autocoder/wake file
  3. stale working claims         8. sentinel_extra_wake_conditions hook
  4. gate/deploy in flight

Key environment (see script header for the full table):
  AUTOCODER_SENTINEL_INTERVAL=15m   AUTOCODER_SENTINEL_DUTY_INTERVAL=6h
  AUTOCODER_SENTINEL_ERROR_TOLERANCE=2   AUTOCODER_GH_USER=<login>
  AUTOCODER_MUX=tmux|cmux|herdr   AUTOCODER_AGENT=claude|...
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --once)    MODE="once"; shift ;;
    --loop)    MODE="loop"; shift ;;
    --ensure)  MODE="ensure"; shift ;;
    --dry-run) DRY_RUN=true; [ -z "$MODE" ] && MODE="once"; shift ;;
    --project) PROJECT_ROOT_ARG="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "❌ Unknown argument: $1" >&2
      echo "   Use --help for usage information" >&2
      exit 1
      ;;
  esac
done

if [ -z "$MODE" ]; then
  usage
  exit 1
fi

PROJECT_ROOT="${PROJECT_ROOT_ARG:-$(pwd)}"
PROJECT_ROOT="$(cd "$PROJECT_ROOT" 2>/dev/null && pwd)" || {
  echo "❌ Project root not found: ${PROJECT_ROOT_ARG:-$(pwd)}" >&2
  exit 1
}
cd "$PROJECT_ROOT" || exit 1
PROJECT_NAME="$(basename "$PROJECT_ROOT")"

AC_DIR="$PROJECT_ROOT/.autocoder"
STATE_FILE="$AC_DIR/sentinel-state.json"
LOG_FILE="$AC_DIR/sentinel.log"
LOCK_FILE="$AC_DIR/sentinel.tick.lock"
SKIP_FILE="$AC_DIR/sentinel.skips"
SKIP_NOTIFIED_FILE="$AC_DIR/sentinel.skips.notified"
WAKE_FILE="$AC_DIR/wake"
STEPDOWN_FILE="$AC_DIR/stepped-down"
HEARTBEAT_FILE="$AC_DIR/manager-heartbeat"
HEALTH_ALERT_FILE="$AC_DIR/health-alert"
QUIESCENT_FILE="$AC_DIR/quiescent-iterations"
ENV_FILE="$AC_DIR/sentinel-env"
HOOKS_FILE="$AC_DIR/sentinel-hooks.sh"
MANAGER_STATE_MD="$PROJECT_ROOT/MANAGER-STATE.md"

# Cron ticks run with a minimal environment; the env file restores PATH
# (gh/tmux/cmux/herdr) and AUTOCODER_* configuration (CDR #7).
if [ -f "$ENV_FILE" ]; then
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

# Project hooks: sentinel_extra_wake_conditions (exit 0 = wake),
# sentinel_health_probe (exit 0 = green), sentinel_notify <message>.
if [ -f "$HOOKS_FILE" ]; then
  # shellcheck source=/dev/null
  source "$HOOKS_FILE"
fi

# ── configuration ───────────────────────────────────────────────────────────

# parse_duration 900 | 15m | 6h | 2d → seconds
parse_duration() {
  local v="$1"
  case "$v" in
    *d) echo $(( ${v%d} * 86400 )) ;;
    *h) echo $(( ${v%h} * 3600 )) ;;
    *m) echo $(( ${v%m} * 60 )) ;;
    *s) echo $(( ${v%s} )) ;;
    ''|*[!0-9]*) echo "❌ Bad duration: '$v'" >&2; return 1 ;;
    *) echo "$v" ;;
  esac
}

INTERVAL_S=$(parse_duration "${AUTOCODER_SENTINEL_INTERVAL:-15m}") || exit 1
DUTY_INTERVAL_S=$(parse_duration "${AUTOCODER_SENTINEL_DUTY_INTERVAL:-6h}") || exit 1
ERROR_TOLERANCE="${AUTOCODER_SENTINEL_ERROR_TOLERANCE:-2}"
DEDUP_N="${AUTOCODER_SENTINEL_DEDUP_N:-3}"
BACKOFF_BASE_S=$(parse_duration "${AUTOCODER_SENTINEL_BACKOFF_BASE:-30m}") || exit 1
BACKOFF_CAP_S=$(parse_duration "${AUTOCODER_SENTINEL_BACKOFF_CAP:-12h}") || exit 1
STALL_THRESHOLD_S=$(parse_duration "${AUTOCODER_SENTINEL_STALL_THRESHOLD:-2h}") || exit 1
WAKE_TIMEOUT_S=$(parse_duration "${AUTOCODER_SENTINEL_WAKE_TIMEOUT:-10m}") || exit 1
ACTIVITY_TIMEOUT_S=$(parse_duration "${AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT:-60}") || exit 1
CONSENT_WATCH_S=$(parse_duration "${AUTOCODER_SENTINEL_CONSENT_WATCH:-10}") || exit 1
GIT_LOCK_AGE_S=$(parse_duration "${AUTOCODER_SENTINEL_GIT_LOCK_AGE:-10m}") || exit 1

AGENT_NAME="${AUTOCODER_AGENT:-claude}"

# ── session / manifest resolution ───────────────────────────────────────────

# Session default matches start-parallel-agents.sh (swarm_session_name).
# If that manifest does not exist but exactly ONE swarm manifest does, adopt
# it (session name = file name, agent from its "agent" field) — an installed
# sentinel must see a hand-launched swarm whatever the operator called it.
resolve_session() {
  SESSION_NAME="${AUTOCODER_SESSION:-}"
  if [ -z "$SESSION_NAME" ]; then
    SESSION_NAME="$(swarm_session_name "$AGENT_NAME" "$PROJECT_NAME" "$PROJECT_ROOT")"
    local old
    if [ -f "$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")" ]; then
      :
    elif old=$(swarm_old_manifest "$PROJECT_ROOT" "$AGENT_NAME" "$PROJECT_NAME"); then
      # Read an earlier version's manifest until use_safe_session_name replaces it (#752).
      SESSION_NAME="$(basename "$old" .json)"
    else
      local candidates=()
      local f
      for f in "$PROJECT_ROOT/$SWARM_STATE_DIR"/*.json; do
        [ -f "$f" ] && candidates+=("$f")
      done
      if [ "${#candidates[@]}" -eq 1 ]; then
        SESSION_NAME="$(basename "${candidates[0]}" .json)"
        local mf_agent
        mf_agent=$(manifest_get "${candidates[0]}" 'm.get("agent")' 2>/dev/null)
        [ -n "$mf_agent" ] && [ -z "${AUTOCODER_AGENT:-}" ] && AGENT_NAME="$mf_agent"
      fi
    fi
  fi
  # A new manifest wins over an old name, also one pinned in AUTOCODER_SESSION (#752).
  local safe
  safe=$(swarm_session_safe "$SESSION_NAME")
  [ ! -f "$(manifest_path_for_session "$PROJECT_ROOT" "$safe")" ] || SESSION_NAME="$safe"
  MANIFEST_PATH="$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")"
  MANAGER_MARKER="AUTOCODER_MANAGER=$SESSION_NAME"
}
resolve_session

# ── small utilities ─────────────────────────────────────────────────────────

now_iso() { now_utc_iso; }
now_epoch() { date +%s; }

file_mtime() {
  local f="$1"
  stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null
}

log_event() {
  # Immediate event line (kills, notifies, wake progress). The per-tick
  # summary is a separate single line written by finish_tick.
  [ "$DRY_RUN" = true ] && { echo "DRY-RUN log: $*"; return 0; }
  mkdir -p "$AC_DIR"
  printf '%s %s\n' "$(now_iso)" "$*" >> "$LOG_FILE"
}

notify() {
  local msg="$1"
  log_event "NOTIFY $msg"
  if declare -F sentinel_notify >/dev/null 2>&1; then
    sentinel_notify "$msg" || true
  fi
}

truncate_log_if_large() {
  [ -f "$LOG_FILE" ] || return 0
  local size
  size=$(wc -c < "$LOG_FILE" 2>/dev/null) || return 0
  if [ "${size:-0}" -gt 1048576 ]; then
    local tmp="$LOG_FILE.tmp.$$"
    tail -n 500 "$LOG_FILE" > "$tmp" && mv "$tmp" "$LOG_FILE"
  fi
}

# ── state file helpers (bookkeeping only, never ownership) ─────────────────

state_get() {
  # state_get <dotted.path> — empty output when missing.
  python3 -I - "$STATE_FILE" "$1" <<'PY' 2>/dev/null
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
cur = data
for part in key.split("."):
    if not isinstance(cur, dict) or part not in cur:
        sys.exit(0)
    cur = cur[part]
if cur is None:
    sys.exit(0)
print(cur)
PY
}

state_merge() {
  # state_merge '<json object>' — deep-merges into the state file, atomically.
  [ "$DRY_RUN" = true ] && return 0
  mkdir -p "$AC_DIR"
  python3 -I - "$STATE_FILE" "$1" <<'PY'
import json, os, sys, tempfile
path, patch_json = sys.argv[1], sys.argv[2]
patch = json.loads(patch_json)
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {"version": 1}
def merge(dst, src):
    for k, v in src.items():
        if isinstance(v, dict) and isinstance(dst.get(k), dict):
            merge(dst[k], v)
        else:
            dst[k] = v
merge(data, patch)
directory = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(prefix=".sentinel-state.", suffix=".json", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
}

sha256_of() {
  printf '%s' "$1" | python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

# ── issue backend probes ────────────────────────────────────────────────────
# Every probe runs the backend in a SUBSHELL so issue-config.sh's
# non-interactive `exit 1` (no configured backend) cannot kill the sentinel;
# it surfaces as a probe error instead — and a probe error is NEVER
# quiescence (CDR #7).

probe_backend() {
  ( cd "$PROJECT_ROOT" && source "$SCRIPT_DIR/issue-fns.sh" >/dev/null 2>&1 && "$@" )
}

issue_source_resolved() {
  probe_backend sh -c 'printf %s "$ISSUE_SOURCE"' 2>/dev/null
}

json_issue_numbers() {
  # stdin: backend list JSON → space-separated OPEN issue numbers. An issue
  # labelled `merging` is owned by a detached merge job that is still running:
  # not banked work, not a stale claim, not claimable, so no probe counts it.
  # $1 (optional, newline-separated): labels that also exclude an issue.
  python3 -I -c '
import json, sys
skip = {"merging"} | {x for x in sys.argv[1].splitlines() if x}
try:
    issues = json.load(sys.stdin)
except Exception:
    sys.exit(3)
def labels(i):
    return {l.get("name") for l in (i.get("labels") or []) if isinstance(l, dict)}
nums = [str(i["number"]) for i in issues
        if str(i.get("state", "OPEN")).upper() != "CLOSED"
        and not (skip & labels(i))]
print(" ".join(nums))
' "${1:-}" 2>/dev/null
}

# Each probe prints its payload and returns 0 (clean) or 1 (probe error).
probe_claimable() {
  local out
  out=$(probe_backend issue_list --state open --limit 50 2>/dev/null) || return 1
  printf '%s' "$out" | json_issue_numbers || return 1
}

probe_awaiting() {
  local out
  out=$(probe_backend issue_list --state all --label awaiting-integration --limit 100 2>/dev/null) || return 1
  # A landing kept open by `keepOpenOnLandLabels` (#532) waits on a person, not a worker.
  printf '%s' "$out" | json_issue_numbers "$(keep_open_config_labels "$PROJECT_ROOT")" || return 1
}

probe_working() {
  local out
  out=$(probe_backend issue_list --state working --limit 100 2>/dev/null) || return 1
  printf '%s' "$out" | json_issue_numbers || return 1
}

# Live updatedAt for one issue (github backend only; other backends print
# nothing — condition validation and staleness degrade gracefully there).
issue_updated_at() {
  local n="$1"
  [ "$ISSUE_SOURCE_KIND" = "github" ] || return 0
  gh issue view "$n" --json updatedAt --jq .updatedAt 2>/dev/null
}

iso_to_epoch() {
  python3 -I -c '
import sys
from datetime import datetime
try:
    print(int(datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00")).timestamp()))
except Exception:
    sys.exit(1)
' "$1" 2>/dev/null
}

# Any branch mentioning issue N with a commit newer than the cutoff?
recent_branch_activity() {
  local n="$1" cutoff="$2"
  git -C "$PROJECT_ROOT" for-each-ref --format='%(refname:short) %(committerdate:unix)' \
      refs/heads refs/remotes 2>/dev/null |
    awk -v n="$n" -v cutoff="$cutoff" '
      $1 ~ ("(^|[^0-9])" n "([^0-9]|$)") && $2 >= cutoff { found = 1 }
      END { exit found ? 0 : 1 }'
}

# ── standing conditions (fence format documented in the header) ────────────

read_standing() {
  # prints one "number updatedAt" pair per line
  [ -f "$MANAGER_STATE_MD" ] || return 0
  awk '/^```sentinel-standing[[:space:]]*$/ { f = 1; next }
       f && /^```/ { f = 0 }
       f' "$MANAGER_STATE_MD" |
    sed -n 's/^SENTINEL-STANDING:[[:space:]]*//p' |
    awk 'NF >= 2 { print $1, $2 }'
}

remove_standing_lines() {
  # remove_standing_lines all | <number>...
  [ -f "$MANAGER_STATE_MD" ] || return 0
  [ "$DRY_RUN" = true ] && return 0
  python3 -I - "$MANAGER_STATE_MD" "$@" <<'PY'
import re, sys
path = sys.argv[1]
targets = sys.argv[2:]
drop_all = targets == ["all"]
with open(path, encoding="utf-8") as f:
    lines = f.readlines()
out, in_fence = [], False
for line in lines:
    if re.match(r"^```sentinel-standing\s*$", line):
        in_fence = True
        out.append(line)
        continue
    if in_fence and line.startswith("```"):
        in_fence = False
        out.append(line)
        continue
    if in_fence:
        m = re.match(r"^SENTINEL-STANDING:\s*(\S+)", line)
        if m and (drop_all or m.group(1) in targets):
            continue
    out.append(line)
with open(path, "w", encoding="utf-8") as f:
    f.writelines(out)
PY
}

# Validate each standing condition against the live tracker (R2-F9): drop it
# when updatedAt changed. Populates STANDING_NUMBERS with the survivors.
STANDING_NUMBERS=""
validate_standing() {
  STANDING_NUMBERS=""
  local line n rec live
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n="${line%% *}"
    rec="${line#* }"
    live=$(issue_updated_at "$n")
    if [ -n "$live" ] && [ "$live" != "$rec" ]; then
      log_event "STANDING drop #$n (updatedAt $rec -> $live)"
      remove_standing_lines "$n"
      continue
    fi
    STANDING_NUMBERS="$STANDING_NUMBERS $n"
  done < <(read_standing)
  STANDING_NUMBERS="${STANDING_NUMBERS# }"
}

subtract_standing() {
  # subtract_standing "<numbers...>" → numbers not standing
  local out="" n s skip
  for n in $1; do
    skip=false
    for s in $STANDING_NUMBERS; do
      [ "$n" = "$s" ] && { skip=true; break; }
    done
    [ "$skip" = false ] && out="$out $n"
  done
  printf '%s' "${out# }"
}

# ── process identity helpers ────────────────────────────────────────────────

pid_cwd() {
  local pid="$1"
  if [ -d /proc/self ]; then
    readlink "/proc/$pid/cwd" 2>/dev/null
  else
    lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1
  fi
}

pid_cwd_in_root() {
  local cwd
  cwd=$(pid_cwd "$1") || return 1
  [ -n "$cwd" ] || return 1
  case "$cwd" in
    "$PROJECT_ROOT"|"$PROJECT_ROOT"/*) return 0 ;;
    *) return 1 ;;
  esac
}

pid_ppid() {
  local pid="$1"
  if [ -d /proc/self ]; then
    awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null
  else
    ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' '
  fi
}

# pid_has_ancestor <pid> <ancestor-pid> — walk the PPid chain (bounded).
pid_has_ancestor() {
  local pid="$1" target="$2" depth=0
  [ -n "$target" ] || return 1
  while [ -n "$pid" ] && [ "$pid" != 0 ] && [ "$pid" != 1 ] && [ "$depth" -lt 64 ]; do
    pid=$(pid_ppid "$pid")
    [ -n "$pid" ] || return 1
    [ "$pid" = "$target" ] && return 0
    depth=$((depth + 1))
  done
  return 1
}

pid_is_sentinel() {
  # A sentinel spawned from a manager pane inherits the marker in its /proc
  # environ (unset cannot rewrite it), so marker scans must skip our own kind.
  local pid="$1" cmdline=""
  if [ -d /proc/self ]; then
    # stderr redirected BEFORE the input redirection so a process vanishing
    # mid-scan stays silent (same trap as manager_pid_by_marker's environ read).
    cmdline=$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline")
  else
    cmdline=$(ps -o command= -p "$pid" 2>/dev/null)
  fi
  case "$cmdline" in *idle-sentinel*) return 0 ;; *) return 1 ;; esac
}

# ALL live pids carrying our session's manager marker (manager_pid_by_marker
# from the manifest lib stops at the first; the orphan sweep needs every one).
marker_pids_all() {
  local marker="$MANAGER_MARKER"
  if [ -d /proc/self ]; then
    local dir pid
    for dir in /proc/[0-9]*; do
      pid="${dir#/proc/}"
      [ "$pid" = "$$" ] && continue
      [ "$pid" = "$PPID" ] && continue
      [ -r "$dir/environ" ] || continue
      if tr '\0' '\n' 2>/dev/null < "$dir/environ" | grep -Fxq "$marker"; then
        pid_is_sentinel "$pid" && continue
        printf '%s\n' "$pid"
      fi
    done
    return 0
  fi
  local snapshot
  snapshot=$(ps -axwwE -o pid= -o command= 2>/dev/null) || return 0
  printf '%s\n' "$snapshot" | awk -v marker="$marker" -v self="$$" -v parent="$PPID" '
    {
      i = index($0, marker)
      if (i && $1 != self && $1 != parent) {
        c = substr($0, i + length(marker), 1)
        if (c == "" || c == " ") print $1
      }
    }' | while IFS= read -r pid; do
      pid_is_sentinel "$pid" && continue
      printf '%s\n' "$pid"
    done
}

# Marker corroboration for one pid. Only our own processes' environ is
# readable; when it is not (or /proc is absent and ps -E hides other users),
# the pid+start-time manifest match stands alone — documented best-effort.
pid_has_marker() {
  local pid="$1"
  if [ -d /proc/self ]; then
    if [ -r "/proc/$pid/environ" ]; then
      tr '\0' '\n' 2>/dev/null < "/proc/$pid/environ" | grep -Fxq "$MANAGER_MARKER"
      return $?
    fi
    return 0  # unreadable environ: cannot disprove; start-time match governs
  fi
  local out
  out=$(ps -wwE -o command= -p "$pid" 2>/dev/null) || return 0
  case "$out" in *"$MANAGER_MARKER"*) return 0 ;; *) return 1 ;; esac
}

kill_pid_verified() {
  # kill_pid_verified <pid> <expected-start-time> — identity-checked kill.
  local pid="$1" expected="$2" cur
  cur=$(process_start_time "$pid") || return 0  # already gone
  if [ -n "$expected" ] && [ "$cur" != "$expected" ]; then
    log_event "KILL refused: pid $pid start-time mismatch (recycled pid)"
    return 1
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would kill: pid $pid"
    return 0
  fi
  kill "$pid" 2>/dev/null
  local tries=5
  while [ "$tries" -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    tries=$((tries - 1))
  done
  kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
  return 0
}

# ── manifest manager entry: verify / refresh / clear ────────────────────────

MANAGER_PID=""
MANAGER_PID_START=""

clear_manifest_manager() {
  # ONLY the sentinel does this, and only for a verified-dead identity
  # (R2-F6). manifest_set_manager takes its own lock.
  [ -f "$MANIFEST_PATH" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would clear manifest manager entry: $MANIFEST_PATH"
    return 0
  fi
  manifest_set_manager "$MANIFEST_PATH" 'null'
  log_event "MANIFEST cleared manager entry ($1)"
}

# The swarm state is "paused" only after an explicit step-down (#218);
# registration (swarm-register.sh) sets it back to "running".
mark_manifest_paused() {
  [ -f "$MANIFEST_PATH" ] || return 0
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would mark manifest paused: $MANIFEST_PATH"
    return 0
  fi
  manifest_set_state "$MANIFEST_PATH" paused || return 0
  log_event "MANIFEST state=paused ($1)"
}

refresh_manifest_manager_identity() {
  local pid="$1" start="$2"
  [ "$DRY_RUN" = true ] && return 0
  [ "$pid" -gt 1 ] 2>/dev/null || return 1   # never record pid 0/1 (#577)
  [ -f "$MANIFEST_PATH" ] || return 0
  local json
  json=$(python3 -I - "$MANIFEST_PATH" "$pid" "$start" "$MANAGER_MARKER" "$(now_iso)" <<'PY'
import json, sys
path, pid, start, marker, now = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
m = data.get("manager") or {}
m.update({"pid": int(pid), "pid_start_time": start, "marker": marker,
          "agentLaunched": True})
m.setdefault("spawned_at", now)
print(json.dumps(m))
PY
) || return 1
  manifest_set_manager "$MANIFEST_PATH" "$json"
  log_event "MANIFEST refreshed manager identity pid=$pid"
}

# Is a verified live manager present? Sets MANAGER_PID/MANAGER_PID_START.
# Dead identities are cleared here — dead pid or start-time mismatch → clear
# under the manifest lock and return 1 (wake-spawning mode).
manager_alive() {
  MANAGER_PID=""
  MANAGER_PID_START=""
  [ -f "$MANIFEST_PATH" ] || return 1
  local pid start cur
  pid=$(manifest_manager_field "$MANIFEST_PATH" pid)
  start=$(manifest_manager_field "$MANIFEST_PATH" pid_start_time)
  # pid 0 or 1 is never a manager (#577): a register run whose parent chain was
  # hidden recorded PPID=1. Treat it as unknown and look for the manager below.
  case "$pid" in 0|1) pid="" ;; esac
  if [ -n "$pid" ]; then
    if cur=$(process_start_time "$pid") && { [ -z "$start" ] || [ "$cur" = "$start" ]; }; then
      if pid_has_marker "$pid"; then
        MANAGER_PID="$pid"
        MANAGER_PID_START="$cur"
        return 0
      fi
      # Alive pid, matching start time, but provably NOT carrying our marker:
      # a recycled pid that happens to match is astronomically unlikely, a
      # foreign process is not. Treat as dead identity, unless it is the agent
      # running in the manager's own pane (a restored manager, #577).
      adopt_manager_by_pane && return 0
      clear_manifest_manager "pid $pid alive but marker absent"
      return 1
    fi
    adopt_manager_by_pane && return 0
    clear_manifest_manager "pid $pid dead or start-time mismatch"
    return 1
  fi
  # Manifest has a manager entry with a null pid (async launch): probe by
  # marker and refresh — the launcher records null rather than guessing.
  local probed
  if probed=$(manager_pid_by_marker "$SESSION_NAME") && pid_cwd_in_root "$probed"; then
    if cur=$(process_start_time "$probed"); then
      refresh_manifest_manager_identity "$probed" "$cur"
      MANAGER_PID="$probed"
      MANAGER_PID_START="$cur"
      return 0
    fi
  fi
  adopt_manager_by_pane && return 0
  # A recorded pid 0/1 with no manager found: drop it, so the entry stops
  # claiming a manager that is not there.
  [ -n "$(manifest_manager_field "$MANIFEST_PATH" pid)" ] \
    && clear_manifest_manager "recorded pid is not a manager process"
  return 1
}

# The manager's pane from the manifest, as "<env var>=<pane id>": the variable a
# multiplexer exports into every process it runs in that pane. herdr sets
# HERDR_PANE_ID; tmux sets TMUX_PANE (only a %N pane id can be matched, not a
# session:window target). Prints nothing when no pane is recorded.
manager_pane_env() {
  local pane
  # A pane id is one token: anything else (a newline would make grep -F match
  # several lines, and forge log lines) is not matched at all.
  pane=$(manifest_manager_field "$MANIFEST_PATH" herdrPane)
  if [ -n "$pane" ]; then
    [[ "$pane" =~ ^[A-Za-z0-9_.:@%-]+$ ]] && printf 'HERDR_PANE_ID=%s\n' "$pane"
    return 0
  fi
  pane=$(manifest_manager_field "$MANIFEST_PATH" tmuxTarget)
  [[ "$pane" =~ ^%[0-9]+$ ]] && printf 'TMUX_PANE=%s\n' "$pane"
  return 0
}

# pid_is_pane_agent <pid>: an agent CLI by its command name. node counts only
# when it runs an agent CLI script (node .../codex.js), never on its own: a dev
# server or test runner left in the manager's pane is not the manager.
pid_is_pane_agent() {
  local comm arg
  comm=$(cat "/proc/$1/comm" 2>/dev/null)
  case "$comm" in
    claude|codex|gemini|droid|pi|grok|claude-*) return 0 ;;
    node) ;;
    *) return 1 ;;
  esac
  while IFS= read -r arg; do
    arg="${arg##*/}"; arg="${arg%.*}"
    case "$arg" in claude|codex|gemini|droid|pi|grok) return 0 ;; esac
  done < <(tr '\0' '\n' 2>/dev/null < "/proc/$1/cmdline" | sed -n '2,3p')
  return 1
}

# manager_pid_by_pane: the agent CLI running in the manager's recorded pane,
# whether or not it carries AUTOCODER_MANAGER (#577). A multiplexer that restores
# its panes after a restart (herdr does) restarts the agent without the marker
# the launcher exported. The one topmost agent in the pane: never a daemon (#534)
# or a sentinel, its cwd in this project, and two topmost agents in one pane are
# ambiguous, so neither is taken. Linux only (the pane variable is read from
# /proc environ); prints one pid or returns 1.
manager_pid_by_pane() {
  local pane_env dir pid candidates=""
  pane_env=$(manager_pane_env)
  [ -n "$pane_env" ] && [ -d /proc/self ] || return 1
  for dir in /proc/[0-9]*; do
    pid="${dir#/proc/}"
    [ "$pid" = "$$" ] && continue
    [ -r "$dir/environ" ] || continue
    tr '\0' '\n' 2>/dev/null < "$dir/environ" | grep -Fxq "$pane_env" || continue
    pid_is_pane_agent "$pid" || continue
    pid_is_agent_daemon "$pid" && continue
    pid_is_sentinel "$pid" && continue
    pid_cwd_in_root "$pid" || continue
    candidates="$candidates $pid"
  done
  [ -n "$candidates" ] || return 1
  local roots="" other under
  for pid in $candidates; do
    under=false
    for other in $candidates; do
      [ "$other" != "$pid" ] && pid_has_ancestor "$pid" "$other" && { under=true; break; }
    done
    [ "$under" = true ] || roots="$roots $pid"   # a child agent is not the manager
  done
  set -- $roots
  if [ "$#" -gt 1 ]; then
    log_event "ADOPT skipped: $# agents in the manager's pane ($*); none is taken for the manager"
    return 1
  fi
  [ "$#" -eq 1 ] || return 1
  printf '%s\n' "$1"
}

# Adopt the agent in the manager's pane as the manager (#577), so a restored
# manager is kept instead of erased and replaced. Records its real pid and start
# time; sets MANAGER_PID/MANAGER_PID_START. Returns 1 when the pane runs no agent.
adopt_manager_by_pane() {
  local probed cur
  probed=$(manager_pid_by_pane) || return 1
  cur=$(process_start_time "$probed") || return 1
  if [ "$probed" != "$(manifest_manager_field "$MANIFEST_PATH" pid)" ] \
     || [ "$cur" != "$(manifest_manager_field "$MANIFEST_PATH" pid_start_time)" ]; then
    log_event "ADOPT manager pid=$probed in its recorded pane ($(manager_pane_env)) without the $MANAGER_MARKER marker"
    refresh_manifest_manager_identity "$probed" "$cur"
    # The heartbeat is as old as the restart outage: start the adopted manager's
    # clock now, so the wedge check does not kill it on the tick that adopts it.
    [ "$DRY_RUN" = true ] || touch "$HEARTBEAT_FILE" 2>/dev/null || true
  fi
  MANAGER_PID="$probed"
  MANAGER_PID_START="$cur"
  return 0
}

# Orphan sweep (R2-F6): marker-bearing, cwd-verified processes that do not
# match the manifest identity are zombie managers from failed exits — kill.
#
# Kill only TREE ROOTS (#3): the manager pane exports the marker BEFORE the
# agent launches, so every subprocess the live manager spawns (merge gates,
# git, builds) inherits it in /proc environ. A genuine orphan manager is the
# TOPMOST marker holder; anything whose ancestor chain reaches the manifest
# MANAGER_PID — or any other marker-bearing pid — is a descendant, never an
# orphan, and killing it would shoot the live manager's work mid-operation.
orphan_sweep() {
  local pids=() pid other skip
  while IFS= read -r pid; do
    [ -n "$pid" ] && pids+=("$pid")
  done < <(marker_pids_all)
  [ "${#pids[@]}" -gt 0 ] || return 0
  for pid in "${pids[@]}"; do
    [ "$pid" = "$MANAGER_PID" ] && continue
    if [ -n "$MANAGER_PID" ] && pid_has_ancestor "$pid" "$MANAGER_PID"; then
      continue  # live manager's descendant — not an orphan
    fi
    skip=false
    for other in "${pids[@]}"; do
      [ "$other" = "$pid" ] && continue
      if pid_has_ancestor "$pid" "$other"; then
        skip=true  # descendant of another marker holder: only roots die
        break
      fi
    done
    [ "$skip" = true ] && continue
    pid_cwd_in_root "$pid" || continue
    if [ "$DRY_RUN" = true ]; then
      echo "DRY-RUN would kill orphan marker process: pid $pid"
      continue
    fi
    log_event "ORPHAN killing marker-bearing pid $pid (not the manifest manager)"
    kill_pid_verified "$pid" ""
  done
}

# ── in-flight process checks (wake predicate 4; also gates heartbeat kill) ──
# Self-match-proof BRACKETED patterns + /proc cwd verification inside this
# checkout (CDR #10). Unscoped -f patterns self-match through bash -c
# wrappers and match other tenants on a shared host.

INFLIGHT_PATTERNS=('merge-to-integratio[n].sh' 'upgrade-deplo[y]')

inflight_detected() {
  local pat pid
  for pat in "${INFLIGHT_PATTERNS[@]}"; do
    for pid in $(pgrep -f "$pat" 2>/dev/null); do
      [ "$pid" = "$$" ] && continue
      pid_cwd_in_root "$pid" && return 0
    done
  done
  return 1
}

# ── tick-level tool self-check (CDR #7) ─────────────────────────────────────

self_check_tools() {
  local missing="" t
  for t in python3 awk pgrep date; do
    command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
  done
  if [ "$ISSUE_SOURCE_KIND" = "github" ] && ! command -v gh >/dev/null 2>&1; then
    missing="$missing gh"
  fi
  if [ -n "$missing" ]; then
    TICK_ERROR_DETAIL="missing tools:$missing"
    return 1
  fi
  return 0
}

pin_gh_token() {
  # Shared-host defence: a co-tenant flipping the active gh account must not
  # blind the sentinel. Pin the token for this tick when configured.
  [ -n "${AUTOCODER_GH_USER:-}" ] || return 0
  command -v gh >/dev/null 2>&1 || { TICK_ERROR_DETAIL="AUTOCODER_GH_USER set but gh missing"; return 1; }
  local tok
  if tok=$(gh auth token --user "$AUTOCODER_GH_USER" 2>/dev/null) && [ -n "$tok" ]; then
    export GH_TOKEN="$tok"
    return 0
  fi
  TICK_ERROR_DETAIL="gh auth token --user $AUTOCODER_GH_USER failed"
  return 1
}

# ── wake predicate ──────────────────────────────────────────────────────────
# Sets: WAKE_REASON (empty = quiescent), WAKE_DETAIL, WAKE_ISSUES,
#       PROBE_ERRORS (count), PREDICATE_SUMMARY.

evaluate_predicate() {
  WAKE_REASON=""
  WAKE_DETAIL=""
  WAKE_ISSUES=""
  PROBE_ERRORS=0
  PREDICATE_SUMMARY=""

  validate_standing

  # 1. claimable work
  local claimable="" p1=ok
  if claimable=$(probe_claimable); then
    if [ -n "$claimable" ]; then
      WAKE_REASON="claimable"
      WAKE_DETAIL="claimable open issues: $claimable"
      WAKE_ISSUES="$claimable"
    fi
  else
    p1=err; PROBE_ERRORS=$((PROBE_ERRORS + 1))
  fi
  PREDICATE_SUMMARY="claimable=${claimable:-0}${p1/#ok/}"
  [ "$p1" = err ] && PREDICATE_SUMMARY="claimable=ERR"

  # 2. un-merged banked work (awaiting-integration minus standing conditions)
  local awaiting="" banked="" p2=ok
  if awaiting=$(probe_awaiting); then
    banked=$(subtract_standing "$awaiting")
    if [ -z "$WAKE_REASON" ] && [ -n "$banked" ]; then
      WAKE_REASON="banked"
      WAKE_DETAIL="awaiting-integration issues: $banked"
      WAKE_ISSUES="$banked"
    fi
  else
    p2=err; PROBE_ERRORS=$((PROBE_ERRORS + 1))
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY banked=$([ "$p2" = err ] && echo ERR || echo "${banked:-0}")"

  # 3. stale working claims (minus standing conditions)
  local working="" stale="" p3=ok n upd upd_epoch cutoff
  cutoff=$(( $(now_epoch) - STALL_THRESHOLD_S ))
  if working=$(probe_working); then
    for n in $(subtract_standing "$working"); do
      upd=$(issue_updated_at "$n")
      [ -n "$upd" ] || continue  # backend can't say → not provably stale
      upd_epoch=$(iso_to_epoch "$upd") || continue
      if [ "$upd_epoch" -lt "$cutoff" ] && ! recent_branch_activity "$n" "$cutoff"; then
        stale="$stale $n"
      fi
    done
    stale="${stale# }"
    if [ -z "$WAKE_REASON" ] && [ -n "$stale" ]; then
      WAKE_REASON="stale-claim"
      WAKE_DETAIL="stale working claims: $stale"
      WAKE_ISSUES="$stale"
    fi
  else
    p3=err; PROBE_ERRORS=$((PROBE_ERRORS + 1))
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY stale=$([ "$p3" = err ] && echo ERR || echo "${stale:-0}")"

  # 4. in-flight gate/deploy
  local inflight=no
  if inflight_detected; then
    inflight=yes
    if [ -z "$WAKE_REASON" ]; then
      WAKE_REASON="in-flight"
      WAKE_DETAIL="merge gate or deploy running in this checkout"
    fi
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY inflight=$inflight"

  # 5. project health hook (green-path checks are free; only red wakes)
  local health=n/a
  if declare -F sentinel_health_probe >/dev/null 2>&1; then
    if ( sentinel_health_probe ) >/dev/null 2>&1; then
      health=green
    else
      health=red
      if [ -z "$WAKE_REASON" ]; then
        WAKE_REASON="health"
        WAKE_DETAIL="sentinel_health_probe red"
      fi
    fi
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY health=$health"

  # 6. scheduled duty wake (CDR #3a)
  local duty=no last_duty last_duty_epoch
  last_duty=$(state_get last_duty_wake_at)
  if [ -z "$last_duty" ]; then
    # First tick ever: start the duty clock now instead of waking immediately.
    state_merge "{\"last_duty_wake_at\": \"$(now_iso)\"}"
  else
    last_duty_epoch=$(iso_to_epoch "$last_duty")
    if [ -n "$last_duty_epoch" ] && [ $(( $(now_epoch) - last_duty_epoch )) -ge "$DUTY_INTERVAL_S" ]; then
      duty=due
      if [ -z "$WAKE_REASON" ]; then
        WAKE_REASON="duty"
        WAKE_DETAIL="duty wake (review-blocked triage, housekeeping)"
      fi
    fi
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY duty=$duty"

  # 7. operator wake file
  local wakefile=no
  if [ -e "$WAKE_FILE" ]; then
    wakefile=yes
    if [ -z "$WAKE_REASON" ]; then
      WAKE_REASON="wake-file"
      WAKE_DETAIL=".autocoder/wake present"
    fi
  fi
  PREDICATE_SUMMARY="$PREDICATE_SUMMARY wakefile=$wakefile"

  # 8. project hook extra conditions
  if declare -F sentinel_extra_wake_conditions >/dev/null 2>&1; then
    if ( sentinel_extra_wake_conditions ) >/dev/null 2>&1; then
      if [ -z "$WAKE_REASON" ]; then
        WAKE_REASON="hook"
        WAKE_DETAIL="sentinel_extra_wake_conditions fired"
      fi
      PREDICATE_SUMMARY="$PREDICATE_SUMMARY hook=wake"
    fi
  fi

  PREDICATE_SUMMARY="$PREDICATE_SUMMARY errors=$PROBE_ERRORS"
}

# ── wake-reason dedup + backoff (CDR #3b) ───────────────────────────────────
# Returns 0 = go, 1 = suppressed. On suppression sets SUPPRESS_KIND.

# Constant-hash reasons are EXEMPT from dedup entirely (#2): their hash can
# never change (duty and error-escalation carry no issue set; wake-file and
# heartbeat-respawn are events, not states), so "N fires with no state change"
# is true by construction and dedup could only ever silence them permanently.
# The spec's safety-net wakes ("wake regardless") must keep firing.
dedup_exempt() {
  case "$1" in
    duty|error-escalation|wake-file|heartbeat-respawn|reboot) return 0 ;;
  esac
  return 1
}

dedup_gate() {
  local reason="$1" hash="$2"
  SUPPRESS_KIND=""
  dedup_exempt "$reason" && return 0
  local prev_hash prev_count b_until now
  prev_hash=$(state_get "dedup.$reason.hash")
  prev_count=$(state_get "dedup.$reason.count")
  prev_count="${prev_count:-0}"
  b_until=$(state_get "backoff.$reason.until_epoch")
  now=$(now_epoch)

  if [ "$hash" != "$prev_hash" ]; then
    # Observable state change: clear any backoff for this reason.
    state_merge "{\"dedup\": {\"$reason\": {\"hash\": \"$hash\", \"count\": 0}}, \"backoff\": {\"$reason\": {\"until_epoch\": 0, \"seconds\": 0}}}"
    return 0
  fi
  if [ -n "$b_until" ] && [ "$b_until" -gt "$now" ] 2>/dev/null; then
    SUPPRESS_KIND="backoff(until $(date -d "@$b_until" 2>/dev/null || echo "$b_until"))"
    return 1
  fi
  if [ -n "$b_until" ] && [ "$b_until" -gt 0 ] 2>/dev/null; then
    # Backoff EXPIRED (#2): permit exactly ONE probe wake at the degraded
    # cadence. `.seconds` is kept, so if this wake again produces no state
    # change the count>=N branch below re-enters a DOUBLED backoff on the
    # next same-hash tick. Wakes degrade; they never stop.
    state_merge "{\"backoff\": {\"$reason\": {\"until_epoch\": 0}}}"
    log_event "BACKOFF expired for reason=$reason — permitting one probe wake"
    return 0
  fi
  if [ "$prev_count" -ge "$DEDUP_N" ]; then
    local prev_s new_s
    prev_s=$(state_get "backoff.$reason.seconds")
    prev_s="${prev_s:-0}"
    if [ "$prev_s" -le 0 ] 2>/dev/null; then
      new_s="$BACKOFF_BASE_S"
    else
      new_s=$(( prev_s * 2 ))
      [ "$new_s" -gt "$BACKOFF_CAP_S" ] && new_s="$BACKOFF_CAP_S"
    fi
    state_merge "{\"backoff\": {\"$reason\": {\"until_epoch\": $(( now + new_s )), \"seconds\": $new_s}}}"
    notify "idle-sentinel: wake reason '$reason' fired $prev_count times with no state change — backing off ${new_s}s"
    SUPPRESS_KIND="backoff-entered(${new_s}s)"
    return 1
  fi
  return 0
}

record_wake() {
  local reason="$1" hash="$2" count
  count=$(state_get "dedup.$reason.count")
  count=$(( ${count:-0} + 1 ))
  state_merge "{\"dedup\": {\"$reason\": {\"hash\": \"$hash\", \"count\": $count}}, \"last_wake\": {\"reason\": \"$reason\", \"issues_hash\": \"$hash\", \"at\": \"$(now_iso)\"}}"
}

# ── failed-wake accounting (#28) ────────────────────────────────────────────
# record_wake only counts SUCCESSFUL wakes, so a persistently failing spawn
# (broken launch command, dead agent binary) would otherwise retry at full
# poll cadence forever. Failed wakes count under the reserved "wake-failed"
# reason: at DEDUP_N consecutive failures ALL wake attempts back off
# (doubling, capped), because the broken seam is the spawn path itself, not
# any one reason. A successful wake clears the debt.

wake_failure_backoff_active() {
  local b_until
  b_until=$(state_get "backoff.wake-failed.until_epoch")
  [ -n "$b_until" ] && [ "$b_until" -gt "$(now_epoch)" ] 2>/dev/null
}

record_wake_failure() {
  local reason="$1" count prev_s new_s now
  count=$(state_get "dedup.wake-failed.count")
  count=$(( ${count:-0} + 1 ))
  now=$(now_epoch)
  if [ "$count" -ge "$DEDUP_N" ]; then
    prev_s=$(state_get "backoff.wake-failed.seconds")
    prev_s="${prev_s:-0}"
    if [ "$prev_s" -le 0 ] 2>/dev/null; then
      new_s="$BACKOFF_BASE_S"
    else
      new_s=$(( prev_s * 2 ))
      [ "$new_s" -gt "$BACKOFF_CAP_S" ] && new_s="$BACKOFF_CAP_S"
    fi
    state_merge "{\"dedup\": {\"wake-failed\": {\"count\": $count}}, \"backoff\": {\"wake-failed\": {\"until_epoch\": $(( now + new_s )), \"seconds\": $new_s}}}"
    notify "idle-sentinel: $count consecutive failed wakes (last reason: $reason) — backing off all wake attempts ${new_s}s"
  else
    state_merge "{\"dedup\": {\"wake-failed\": {\"count\": $count}}}"
  fi
}

clear_wake_failures() {
  state_merge "{\"dedup\": {\"wake-failed\": {\"count\": 0}}, \"backoff\": {\"wake-failed\": {\"until_epoch\": 0, \"seconds\": 0}}}"
}

# ── mux plumbing ────────────────────────────────────────────────────────────

detect_mux() {
  if [ -n "${AUTOCODER_MUX:-}" ]; then
    echo "$AUTOCODER_MUX"
    return 0
  fi
  local mf_mux=""
  [ -f "$MANIFEST_PATH" ] && mf_mux=$(manifest_get "$MANIFEST_PATH" 'm.get("mux")' 2>/dev/null)
  if [ -n "$mf_mux" ] && [ "$mf_mux" != "None" ]; then
    echo "$mf_mux"
    return 0
  fi
  if cmux_is_running; then echo cmux; return 0; fi
  if herdr_is_running; then echo herdr; return 0; fi
  if command -v tmux >/dev/null 2>&1; then echo tmux; return 0; fi
  return 1
}

send_shell_line() {
  local mux="$1" target="$2" text="$3"
  case "$mux" in
    tmux)  send_tmux_command "$target" "$text" ;;
    cmux)  send_cmux_command "$target" "$text" ;;
    herdr) send_herdr_command "$target" "$text" ;;
  esac
}

manifest_target_for_mux() {
  local mux="$1"
  [ -f "$MANIFEST_PATH" ] || return 0
  case "$mux" in
    tmux)  manifest_manager_field "$MANIFEST_PATH" tmuxTarget ;;
    cmux)  manifest_manager_field "$MANIFEST_PATH" cmuxWorkspace ;;
    herdr) manifest_manager_field "$MANIFEST_PATH" herdrPane ;;
  esac
}

validate_target() {
  local mux="$1" target="$2"
  [ -n "$target" ] || return 1
  case "$mux" in
    tmux)  validate_tmux_target "$target" 2>/dev/null ;;
    cmux)  validate_cmux_target "$target" 2>/dev/null ;;
    herdr) validate_herdr_target "$target" 2>/dev/null ;;
  esac
}

# ── wake: spawn a real manager (§2) ─────────────────────────────────────────

# Text of claude's bypass-permissions consent dialog. Case-sensitive on purpose:
# an accepted --dangerously-skip-permissions claude shows "bypass permissions on"
# in its footer the whole time it runs, and a lowercase match would report a
# healthy manager as stuck on the dialog (#256).
CONSENT_DIALOG_PATTERN='No, exit|Bypass Permissions'

# The dialog is drawn at the bottom of the pane and stays the last thing on it
# until it is answered, while a running manager's last lines are its input box
# and footer. So only the last few non-blank lines are checked: dialog text a
# healthy manager prints or quotes higher up (a transcript, a doc) is not a
# dialog (#258). Eight lines hold the dialog's choices at any pane width.
CONSENT_DIALOG_TAIL_LINES=8

consent_dialog_on_screen() {  # consent_dialog_on_screen <captured pane text>
  printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -n "$CONSENT_DIALOG_TAIL_LINES" \
    | grep -Eq "$CONSENT_DIALOG_PATTERN"
}

# Command namespace for the wake prompt. Claude plugin commands are
# /autocoder:-prefixed; every other agent's command tree (gemini extension,
# .agent workflows) uses bare names (/manager-resume, /monitor-loop).
wake_cmd_prefix() {
  case "$AGENT_NAME" in
    claude) printf 'autocoder:' ;;
    *)      printf '' ;;
  esac
}

build_wake_prompt() {
  local reason="$1" detail="$2" p
  p=$(wake_cmd_prefix)
  # Single prompt sequencing both commands (R2-F2 / CDR #9): in argv mode a
  # fresh `claude [flags] <prompt>` — never --resume,
  # never post-spawn send-keys that the consent dialog would eat. Non-argv
  # interactive agents receive this SAME prompt typed after the TUI settles
  # (#27) — the resume-then-loop sequencing is required on every path.
  printf 'Run /%smanager-resume --non-interactive and let it complete. Then run /%smonitor-loop. You were woken by the idle sentinel (reason: %s%s).' \
    "$p" "$p" "$reason" "${detail:+ — $detail}"
}

# The agent a woken manager runs on. Start from the swarm's agent and keep it
# only if it can run: otherwise the first agent in the preference order that is
# installed, logged in and not out of quota on this host (quota_launch_agent).
# Quota failover's `current manager` is not the starting point (#578): it stays
# on the stand-in long after the swarm's agent has quota again. A manager that ran out of quota and then died, or was
# woken after a reboot, comes back on an agent with capacity, not straight into
# the same limit. Sets AGENT_NAME (and so the wake prompt's command prefix).
choose_manager_agent() {
  # shellcheck source=repo-id-fns.sh
  source "$SCRIPT_DIR/repo-id-fns.sh"
  # shellcheck source=quota-failover-lib.sh
  source "$SCRIPT_DIR/quota-failover-lib.sh"
  local chosen why
  why=$(mktemp "${TMPDIR:-/tmp}/sentinel-agent.XXXXXX") || why=/dev/null
  chosen=$(quota_manager_agent "$PROJECT_ROOT" "$AGENT_NAME" 2>"$why") || chosen=""
  if [ -s "$why" ]; then log_event "WAKE agent: $(tr '\n' ' ' < "$why")"; fi
  [ "$why" = /dev/null ] || rm -f "$why"
  [ -n "$chosen" ] || return 0
  if [ "$chosen" != "$AGENT_NAME" ]; then
    log_event "WAKE manager on $chosen (swarm agent $AGENT_NAME)"
    AGENT_NAME="$chosen"
  fi
  # Record it for quota failover (which reads the manager's agent from here
  # when the mux can't say), but only an agent failover knows.
  if [ "${DRY_RUN:-false}" != true ] && quota_known_agent "$chosen"; then
    QUOTA_REPO="$PROJECT_ROOT" quota_state_set current manager "$chosen" 2>/dev/null || true
  fi
}

# Resolve the manager launch command via the shared lib (single source of
# truth for per-agent commands). Sets MANAGER_LAUNCH_CMD / MANAGER_CMD /
# MANAGER_COMMAND_MODE.
resolve_manager_launch() {
  # shellcheck source=worker-launch-lib.sh
  source "$SCRIPT_DIR/worker-launch-lib.sh"
  choose_manager_agent
  resolve_worker_launch "$AGENT_NAME" "$AGENTS_REPO_ROOT" "$MUX" "$PROJECT_ROOT" >/dev/null || return 1
  # Sentinel wakes are UNATTENDED: for claude, force argv mode on every mux
  # (R2-F2). worker-launch-lib switches herdr to agent-input for UI reasons
  # (clickable agent list), but text sent after spawn can be eaten by the
  # bypass-permissions consent dialog (when that mode is opted into, #283) — the exact failure argv
  # mode exists to prevent, and here nobody is watching the pane.
  if [ "$AGENT_NAME" = "claude" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
    MANAGER_COMMAND_MODE="argv"
  fi
}

# Ensure a manifest exists so manifest_set_manager has something to update.
# Normal path: start-parallel-agents.sh --manager-only wrote it. Fallback
# (pre-existing session, no manifest): write a minimal one.
ensure_manifest_exists() {
  local tmux_target="$1" cmux_ws="$2" herdr_pane="$3"
  [ -f "$MANIFEST_PATH" ] && return 0
  local src branch
  src=$(issue_source_resolved)
  # With no commits git prints HEAD and still fails: replace that output, don't add to it (#731).
  branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || branch=main
  local mgr_json
  mgr_json=$(manifest_manager_json shell false shell "$SWARM_STATE_DIR/${SESSION_NAME}.ready.txt" \
    "$tmux_target" "$cmux_ws" "$herdr_pane" "" "" "$MANAGER_MARKER")
  write_swarm_manifest "$MANIFEST_PATH" "$SESSION_NAME" "$PROJECT_ROOT" "$PROJECT_NAME" "$AGENT_NAME" "$MUX" \
    "${src:-github}" "sentinel" "" "sentinel-$(date +%Y%m%d-%H%M%S)" \
    "$branch" "[]" "$mgr_json" paused
}

# Remaining whole-wake budget in seconds (never below 1). WAKE_DEADLINE is
# set at do_wake entry; outside a wake (dry-run direct calls) fall back to
# the configured ceiling.
wake_budget() {
  local left
  if [ -n "${WAKE_DEADLINE:-}" ]; then
    left=$(( WAKE_DEADLINE - SECONDS ))
  else
    left="$WAKE_TIMEOUT_S"
  fi
  [ "$left" -lt 1 ] && left=1
  printf '%s' "$left"
}

# Take the name start-parallel-agents.sh gives a new tmux session, when an earlier
# version recorded this swarm as claude-site.js (#752). Only right before a manager is
# created: until then the tick needs the old manifest's state, mux and manager pid.
# A session still running under the old name keeps it.
use_safe_session_name() {
  local safe old="$MANIFEST_PATH"
  safe=$(swarm_session_safe "$SESSION_NAME")
  [ "$safe" != "$SESSION_NAME" ] || return 0
  ! swarm_old_session_id "$SESSION_NAME" >/dev/null || return 0
  SESSION_NAME="$safe"
  MANIFEST_PATH="$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")"
  MANAGER_MARKER="AUTOCODER_MANAGER=$SESSION_NAME"
  [ "$DRY_RUN" = true ] || [ ! -f "$old" ] || [ -f "$MANIFEST_PATH" ] \
    || swarm_move_manifest "$old" "$MANIFEST_PATH" "$SESSION_NAME"
}

# Locate-or-create the manager pane/workspace. Sets WAKE_TARGET,
# WAKE_TARGET_KIND (tmux|cmux|herdr) and WAKE_TARGET_CREATED (true when THIS
# tick created the pane/window/workspace — the failure path must remove
# exactly that, #28). Every mux call is timeout-wrapped (#16/#17): a wedged
# mux server must surface as a failed wake, not hold the tick lock forever.
prepare_manager_target() {
  WAKE_TARGET=""
  WAKE_TARGET_CREATED=false
  local recorded
  recorded=$(manifest_target_for_mux "$MUX")
  if validate_target "$MUX" "$recorded"; then
    WAKE_TARGET="$recorded"
    return 0
  fi

  case "$MUX" in
    tmux)
      use_safe_session_name
      if run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
        # Session alive but manager pane gone: add a manager window ourselves
        # (going through --manager-only would no-op on an existing session).
        if [ "$DRY_RUN" = true ]; then
          echo "  tmux new-window -t '$SESSION_NAME' -n manager -P -F '#{window_id}'"
          WAKE_TARGET="<new-tmux-pane>"
          return 0
        fi
        local win
        win=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux new-window -t "$SESSION_NAME" -n manager -P -F '#{window_id}') || return 1
        WAKE_TARGET_CREATED=true
        WAKE_TARGET=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux display-message -p -t "$win" '#{pane_id}') || return 1
        send_tmux_command "$WAKE_TARGET" "cd $(pane_single_quote "$PROJECT_ROOT")"
        return 0
      fi
      # No session at all (host reboot): bootstrap via --manager-only (CDR #4)
      # — manifest with a manager entry only, zero workers, no auto-dispatch.
      if [ "$DRY_RUN" = true ]; then
        echo "  (cd $(sh_quote "$PROJECT_ROOT") && $(sh_quote "$SCRIPT_DIR/start-parallel-agents.sh") --manager-only --mux tmux --agent $(sh_quote "$AGENT_NAME"))"
        WAKE_TARGET="<bootstrap-tmux-pane>"
        return 0
      fi
      run_with_timeout "$(wake_budget)" bash -c 'cd "$1" && exec "$2" --manager-only --mux tmux --agent "$3"' \
        _ "$PROJECT_ROOT" "$SCRIPT_DIR/start-parallel-agents.sh" "$AGENT_NAME" || return 1
      WAKE_TARGET_CREATED=true
      WAKE_TARGET=$(manifest_target_for_mux tmux)
      validate_target tmux "$WAKE_TARGET"
      return $?
      ;;
    cmux|herdr)
      # Workspace muxes have no session concept. If a manifest exists, create
      # only the manager workspace (preserving worker entries); bootstrap via
      # --manager-only only when there is no manifest at all.
      if [ ! -f "$MANIFEST_PATH" ]; then
        if [ "$DRY_RUN" = true ]; then
          echo "  (cd $(sh_quote "$PROJECT_ROOT") && $(sh_quote "$SCRIPT_DIR/start-parallel-agents.sh") --manager-only --mux $MUX --agent $(sh_quote "$AGENT_NAME"))"
          WAKE_TARGET="<bootstrap-$MUX-workspace>"
          return 0
        fi
        run_with_timeout "$(wake_budget)" bash -c 'cd "$1" && exec "$2" --manager-only --mux "$3" --agent "$4"' \
          _ "$PROJECT_ROOT" "$SCRIPT_DIR/start-parallel-agents.sh" "$MUX" "$AGENT_NAME" || return 1
        WAKE_TARGET_CREATED=true
        WAKE_TARGET=$(manifest_target_for_mux "$MUX")
        validate_target "$MUX" "$WAKE_TARGET"
        return $?
      fi
      if [ "$DRY_RUN" = true ]; then
        if [ "$MUX" = cmux ]; then
          echo "  cmux new-workspace --cwd $(sh_quote "$PROJECT_ROOT")   # then rename manager-$PROJECT_NAME"
        else
          echo "  herdr workspace create --cwd $(sh_quote "$PROJECT_ROOT") --label $(sh_quote "manager-$PROJECT_NAME") --no-focus"
        fi
        WAKE_TARGET="<new-$MUX-workspace>"
        return 0
      fi
      if [ "$MUX" = cmux ]; then
        local out
        out=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" cmux new-workspace --cwd "$PROJECT_ROOT") || return 1
        WAKE_TARGET=$(echo "$out" | grep -o 'workspace:[0-9]*')
        [ -n "$WAKE_TARGET" ] || return 1
        WAKE_TARGET_CREATED=true
        run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" cmux rename-workspace --workspace "$WAKE_TARGET" "manager-${PROJECT_NAME}" >/dev/null 2>&1 || true
      else
        WAKE_TARGET=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" herdr workspace create --cwd "$PROJECT_ROOT" --label "manager-${PROJECT_NAME}" --no-focus |
          python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)
        [ -n "$WAKE_TARGET" ] || return 1
        WAKE_TARGET_CREATED=true
      fi
      return 0
      ;;
  esac
  return 1
}

# #28: remove the pane/window/workspace THIS tick created, on wake failure.
# The spec (CDR #1) says a failed wake must never leave a zombie pane — and
# a leaked one per tick is a window factory. Pre-existing targets (recorded
# in the manifest) are never touched.
cleanup_created_target() {
  [ "${WAKE_TARGET_CREATED:-false}" = true ] || return 0
  [ -n "$WAKE_TARGET" ] || return 0
  case "$MUX" in
    tmux)  run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux kill-window -t "$WAKE_TARGET" 2>/dev/null ;;
    cmux)  run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" cmux close-workspace --workspace "$WAKE_TARGET" >/dev/null 2>&1 ;;
    herdr) run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" herdr workspace close "${WAKE_TARGET%%:*}" >/dev/null 2>&1 ;;
  esac
  log_event "WAKE cleanup removed the $MUX pane/workspace created this tick ($WAKE_TARGET)"
  WAKE_TARGET_CREATED=false
}

# Verify the freshly-spawned manager actually started working (R2-F2):
# marker pid within the activity window, then a consent-dialog check.
# Returns: 0 started, 1 no activity, 2 consent dialog visible.
# The activity window is capped by the remaining whole-wake budget (#16):
# ACTIVITY_TIMEOUT_S polling plus the consent watch must never push the wake
# past WAKE_TIMEOUT_S.
verify_manager_started() {
  local target="$1" pid cap window
  window="$ACTIVITY_TIMEOUT_S"
  local budget
  budget=$(wake_budget)
  [ "$budget" -lt "$window" ] && window="$budget"
  if ! pid=$(wait_for_manager_pid "$SESSION_NAME" "$window"); then
    # No marker process: either nothing launched or it died instantly. A
    # visible consent dialog is still worth distinguishing.
    cap=$(capture_target "$MUX" "$target")
    if consent_dialog_on_screen "$cap"; then
      return 2
    fi
    return 1
  fi
  SPAWNED_PID="$pid"
  SPAWNED_PID_START=$(process_start_time "$pid") || SPAWNED_PID_START=""
  # The dialog can draw well after the pid appears (a slow start), so one
  # look a few seconds in can miss it (#261). Watch the pane once a second for
  # CONSENT_WATCH_S, within what is left of the wake budget.
  local watch
  watch="$CONSENT_WATCH_S"
  budget=$(wake_budget)
  [ "$budget" -lt "$watch" ] && watch="$budget"
  while :; do
    sleep 1
    cap=$(capture_target "$MUX" "$target")
    if consent_dialog_on_screen "$cap"; then
      return 2
    fi
    watch=$(( watch - 1 ))
    [ "$watch" -gt 0 ] || return 0
  done
}

record_spawn_in_manifest() {
  local pid="$1" start="$2"
  local tmux_t="" cmux_w="" herdr_p=""
  case "$MUX" in
    tmux)  tmux_t="$WAKE_TARGET" ;;
    cmux)  cmux_w="$WAKE_TARGET" ;;
    herdr) herdr_p="$WAKE_TARGET" ;;
  esac
  local json
  # Record the REAL launch mode (#29): the heartbeat wedge detector only
  # applies to interactive managers, so a shell-loop manager recorded as
  # "interactive" would be wedge-killed on a cycle.
  json=$(manifest_manager_json "${MANAGER_LAUNCH_MODE:-interactive}" true shell "$SWARM_STATE_DIR/${SESSION_NAME}.ready.txt" \
    "$tmux_t" "$cmux_w" "$herdr_p" "$pid" "$start" "$MANAGER_MARKER")
  manifest_set_manager "$MANIFEST_PATH" "$json"
}

# The dispatch itself: env exports then the argv-mode launch. Factored out so
# the wake path can retry it once (§2.4) and --dry-run can print it.
dispatch_manager() {
  local prompt="$1"
  local launch_line
  if [ "$MANAGER_COMMAND_MODE" = "argv" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
    launch_line="$MANAGER_LAUNCH_CMD $(printf '%q' "$prompt")"
  elif [ -n "$MANAGER_LAUNCH_CMD" ]; then
    # Non-argv interactive agents (gemini/codex): launch, settle, then type
    # the prompt. Claude never takes this path (argv is the dialog-safe one).
    launch_line="$MANAGER_LAUNCH_CMD"
  else
    # Shell-mode managers (pi/droid): the manager command IS a shell command.
    launch_line="$MANAGER_CMD"
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "  # sent to the manager pane/workspace ($MUX -> $WAKE_TARGET):"
    echo "  $(pane_export AUTOCODER_MANAGER "$SESSION_NAME") AUTOCODER_UNATTENDED=1"
    echo "  $launch_line"
    if [ "$MANAGER_COMMAND_MODE" != "argv" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
      echo "  # then, after the TUI settles:"
      echo "  <send prompt> $prompt"
    fi
    return 0
  fi

  # Spawn env (R2-F5): identity marker + unattended policy, exported in the
  # pane shell BEFORE the agent launches so /proc environ carries both.
  send_shell_line "$MUX" "$WAKE_TARGET" "$(pane_export AUTOCODER_MANAGER "$SESSION_NAME") AUTOCODER_UNATTENDED=1" || return 1
  send_shell_line "$MUX" "$WAKE_TARGET" "$launch_line" || return 1
  if [ "$MANAGER_COMMAND_MODE" != "argv" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
    sleep 5
    # #27: send the BUILT WAKE PROMPT — resume --non-interactive, then the
    # monitor loop, plus the wake reason — never bare $MANAGER_CMD, which
    # would start the loop cold with no MANAGER-STATE.md context and no
    # reason. This is exactly what the dry-run branch above prints.
    case "$MUX" in
      tmux)  send_tmux_text_enter "$WAKE_TARGET" "$prompt" ;;
      cmux)  send_cmux_command "$WAKE_TARGET" "$prompt" ;;
      herdr) prompt_herdr_agent "$WAKE_TARGET" "$prompt" || send_herdr_command "$WAKE_TARGET" "$prompt" ;;
    esac
  fi
  return 0
}

do_wake() {
  local reason="$1" detail="$2"
  # Whole-wake deadline (#16/#17): WAKE_TIMEOUT_S bounds the ENTIRE wake —
  # target preparation, dispatch, and verification — not just the gap
  # between the two dispatch attempts.
  WAKE_DEADLINE=$(( SECONDS + WAKE_TIMEOUT_S ))
  SPAWNED_PID=""
  SPAWNED_PID_START=""
  WAKE_TARGET_CREATED=false

  # #28: persistent spawn failures back off instead of retrying (and
  # notifying, and leaking a pane) every tick.
  if [ "$DRY_RUN" != true ] && wake_failure_backoff_active; then
    log_event "WAKE suppressed (wake-failure backoff active) reason=$reason"
    TICK_RESULT="backoff:wake-failed"
    return 1
  fi

  MUX=$(detect_mux) || {
    notify "idle-sentinel: wake ($reason) failed — no multiplexer available"
    TICK_RESULT="wake-failed:$reason"
    record_wake_failure "$reason"
    return 1
  }
  resolve_manager_launch || {
    notify "idle-sentinel: wake ($reason) failed — cannot resolve $AGENT_NAME launch command"
    TICK_RESULT="wake-failed:$reason"
    record_wake_failure "$reason"
    return 1
  }
  local prompt
  prompt=$(build_wake_prompt "$reason" "$detail")

  if [ "$DRY_RUN" = true ]; then
    echo ""
    echo "DRY-RUN wake plan (mux=$MUX, session=$SESSION_NAME, reason=$reason):"
    prepare_manager_target || { echo "  (no way to create a manager pane)"; return 1; }
    dispatch_manager "$prompt"
    echo "  # then: record pid+start-time+marker in $MANIFEST_PATH (manifest_set_manager),"
    echo "  # verify activity within ${ACTIVITY_TIMEOUT_S}s (consent dialog = bootstrap failure),"
    echo "  # whole wake capped at ${WAKE_TIMEOUT_S}s."
    TICK_RESULT="wake:$reason(dry-run)"
    return 0
  fi

  prepare_manager_target || {
    notify "idle-sentinel: wake ($reason) failed — could not create/locate manager pane on $MUX"
    cleanup_created_target
    TICK_RESULT="wake-failed:$reason"
    record_wake_failure "$reason"
    return 1
  }
  ensure_manifest_exists \
    "$([ "$MUX" = tmux ] && echo "$WAKE_TARGET")" \
    "$([ "$MUX" = cmux ] && echo "$WAKE_TARGET")" \
    "$([ "$MUX" = herdr ] && echo "$WAKE_TARGET")"

  # R2-F8: a surviving counter would let the woken manager step down after a
  # single iteration.
  : > "$QUIESCENT_FILE"

  log_event "WAKE dispatching manager (reason=$reason mux=$MUX target=$WAKE_TARGET)"
  local attempt rc=1
  for attempt in 1 2; do
    if [ "$SECONDS" -ge "$WAKE_DEADLINE" ]; then
      log_event "WAKE ceiling (${WAKE_TIMEOUT_S}s) reached before attempt $attempt"
      break
    fi
    dispatch_manager "$prompt" || { log_event "WAKE dispatch attempt $attempt failed to send"; continue; }
    if [ "$SECONDS" -ge "$WAKE_DEADLINE" ]; then
      log_event "WAKE ceiling (${WAKE_TIMEOUT_S}s) reached after dispatch attempt $attempt"
      break
    fi
    verify_manager_started "$WAKE_TARGET"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      record_spawn_in_manifest "$SPAWNED_PID" "$SPAWNED_PID_START"
      record_wake "$reason" "$WAKE_HASH"
      clear_wake_failures
      log_event "WAKE manager started (pid=$SPAWNED_PID reason=$reason attempt=$attempt)"
      # Consume the operator wake file only once the wake actually succeeded.
      [ "$reason" = "wake-file" ] && rm -f "$WAKE_FILE"
      if [ "$reason" = "duty" ]; then
        state_merge "{\"last_duty_wake_at\": \"$(now_iso)\"}"
        # All standing conditions expire at each duty wake (R2-F9); the next
        # handoff must re-declare the ones that still hold.
        remove_standing_lines all
      fi
      TICK_RESULT="wake:$reason"
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      # Consent dialog visible: bootstrap-configuration failure. Do NOT
      # retry (retrying re-answers the dialog) and do NOT kill — a human can
      # still accept it. Back off this reason so we don't flap (R2-F2).
      state_merge "{\"consent_dialog_at\": \"$(now_iso)\", \"backoff\": {\"$reason\": {\"until_epoch\": $(( $(now_epoch) + BACKOFF_CAP_S )), \"seconds\": $BACKOFF_CAP_S}}}"
      notify "idle-sentinel: consent dialog detected on manager spawn — bootstrap configuration failure; accept the dialog manually or fix the launch config"
      TICK_RESULT="wake-failed:consent-dialog"
      return 1
    fi
    log_event "WAKE attempt $attempt: no manager activity within ${ACTIVITY_TIMEOUT_S}s"
  done

  # Failed for good: kill only what WE spawned (marker+pid verified), remove
  # the pane/window/workspace WE created this tick (#28), clear the manifest
  # entry, notify, keep polling (CDR #1). A failed wake must never leave a
  # zombie pane that blocks all future wakes — or a leaked one per tick.
  local pid
  if pid=$(manager_pid_by_marker "$SESSION_NAME") && pid_cwd_in_root "$pid"; then
    kill_pid_verified "$pid" "$(process_start_time "$pid" 2>/dev/null)"
    log_event "WAKE killed own failed spawn pid=$pid"
  fi
  cleanup_created_target
  clear_manifest_manager "failed wake cleanup"
  notify "idle-sentinel: wake ($reason) FAILED after retry — killed own spawn, resuming polling"
  TICK_RESULT="wake-failed:$reason"
  record_wake_failure "$reason"
  return 1
}

# ── observe mode (CDR #11; R2-F3) ───────────────────────────────────────────
# A verified manager is alive: never wake-spawn. Health red → alert file +
# notify. Wedged manager (stale heartbeat AND no in-flight gate/deploy AND
# static pane) → kill, sweep git locks, respawn.

observe_health() {
  declare -F sentinel_health_probe >/dev/null 2>&1 || return 0
  local out
  if out=$( (sentinel_health_probe) 2>&1 ); then
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would write health-alert (probe red)"
    return 0
  fi
  local fresh=false
  [ -f "$HEALTH_ALERT_FILE" ] || fresh=true
  {
    echo "at: $(now_iso)"
    echo "probe: sentinel_health_probe (red)"
    echo "output:"
    printf '%s\n' "$out"
  } > "$HEALTH_ALERT_FILE"
  # health-alert's READER is monitor-workers (R2-F10): it reads, acts, and
  # deletes. Notify only when the alert is new, not every tick it persists.
  [ "$fresh" = true ] && notify "idle-sentinel: health probe RED while manager alive — wrote .autocoder/health-alert"
  return 0
}

manager_pane_static() {
  # Two captures across a settle window; identical output = static. Returning
  # 0 here is KILL EVIDENCE, so when no pane target is available we return 1
  # and log the limitation (#20): a CPU-time delta is NOT a safe proxy — an
  # I/O-blocked manager (slow git fetch, network timeout) burns zero CPU while
  # legitimately working, and killing it starts a kill/respawn loop.
  local target
  target=$(manifest_target_for_mux "$MUX_OBS" 2>/dev/null)
  if validate_target "$MUX_OBS" "$target" 2>/dev/null; then
    local c1 c2
    c1=$(capture_target "$MUX_OBS" "$target")
    sleep 8
    c2=$(capture_target "$MUX_OBS" "$target")
    [ "$c1" = "$c2" ]
    return $?
  fi
  log_event "HEARTBEAT stale but no readable pane target (mux=${MUX_OBS:-none}) — cannot verify the manager is wedged; skipping the kill"
  return 1
}

sweep_git_locks() {
  # A kill mid-git-operation leaves locks the respawned manager trips over.
  # Age-verified: only locks older than GIT_LOCK_AGE_S go.
  local git_dir="$PROJECT_ROOT/.git"
  [ -d "$git_dir" ] || return 0
  local mins=$(( GIT_LOCK_AGE_S / 60 ))
  [ "$mins" -lt 1 ] && mins=1
  if [ "$DRY_RUN" = true ]; then
    find "$git_dir" -maxdepth 1 -name '*.lock' -mmin "+$mins" 2>/dev/null |
      sed 's/^/DRY-RUN would remove stale git lock: /'
    return 0
  fi
  local f
  while IFS= read -r f; do
    rm -f "$f" && log_event "SWEPT stale git lock $f"
  done < <(find "$git_dir" -maxdepth 1 -name '*.lock' -mmin "+$mins" 2>/dev/null)
}

observe_tick() {
  TICK_RESULT="observe"
  observe_health

  # #29: the heartbeat contract belongs to INTERACTIVE managers only —
  # monitor-workers (the LLM loop) writes .autocoder/manager-heartbeat each
  # iteration. Shell-loop managers (pi/droid/codex fallback: launchMode
  # "shell") never write heartbeats, so the spawned_at fallback below would
  # trip ~3x INTERVAL after launch and wedge-kill a healthy loop on a cycle.
  local launch_mode
  launch_mode=$(manifest_manager_field "$MANIFEST_PATH" launchMode)
  if [ -n "$launch_mode" ] && [ "$launch_mode" != "interactive" ]; then
    return 0
  fi

  # Heartbeat monitor. Baseline: heartbeat file mtime, else the manifest's
  # spawned_at (a just-woken manager has not written one yet).
  local hb_epoch="" spawned
  if [ -f "$HEARTBEAT_FILE" ]; then
    hb_epoch=$(file_mtime "$HEARTBEAT_FILE")
  else
    spawned=$(manifest_manager_field "$MANIFEST_PATH" spawned_at)
    [ -n "$spawned" ] && hb_epoch=$(iso_to_epoch "$spawned")
  fi
  [ -n "$hb_epoch" ] || return 0

  local age=$(( $(now_epoch) - hb_epoch ))
  local threshold=$(( 3 * INTERVAL_S ))
  [ "$age" -gt "$threshold" ] || return 0

  # Stale heartbeat alone is POSSIBLY wedged. Kill only when ALL hold: no
  # gate/deploy from this checkout (one iteration legitimately blocks >45min
  # inside a merge gate) AND the pane/process is static across two captures.
  if inflight_detected; then
    log_event "HEARTBEAT stale (${age}s) but gate/deploy in flight — not touching the manager"
    return 0
  fi
  MUX_OBS=$(detect_mux) || MUX_OBS=""
  if ! manager_pane_static; then
    log_event "HEARTBEAT stale (${age}s) but manager shows activity — leaving it alone"
    return 0
  fi

  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would kill wedged manager pid=$MANAGER_PID (next tick's predicate decides any respawn)"
    return 0
  fi
  notify "idle-sentinel: manager heartbeat ${age}s stale, no in-flight work, pane static — killing pid $MANAGER_PID; next tick's predicate decides any respawn"
  kill_pid_verified "$MANAGER_PID" "$MANAGER_PID_START"
  clear_manifest_manager "wedged manager killed"
  sweep_git_locks
  MANAGER_PID=""
  MANAGER_PID_START=""
  # #21: do NOT respawn unconditionally. A manager that wedged (or lingered)
  # during total quiescence has nothing to do; an unconditional respawn is a
  # full LLM cold start producing zero decisions, repeating on every wedge.
  # The next tick runs in wake-spawning mode and its predicate decides — at
  # most one interval of latency, and a spawn only when there is work.
  TICK_RESULT="wedge-killed"
}

# Quota failover is a shell watchdog (quota-failover.sh). A manager blocked on
# its own usage limit never reaches the monitor loop, so the sentinel tick runs
# the switch. A hold file means this tick already replaced the manager; waking
# another one would leave two managers for the repo.
quota_failover_tick() {
  [ -f "$SCRIPT_DIR/quota-failover.sh" ] || return 0
  if [ "${DRY_RUN:-false}" = true ]; then
    "$SCRIPT_DIR/quota-failover.sh" --dry-run --quiet --repo "$PROJECT_ROOT" || true
  else
    "$SCRIPT_DIR/quota-failover.sh" --once --quiet --repo "$PROJECT_ROOT" \
      || log_event "QUOTA failover tick failed"
  fi
}

quota_manager_hold_fresh() {
  local f="$PROJECT_ROOT/.autocoder/quota-manager-hold" ts now
  [ -f "$f" ] || return 1
  ts=$(tr -cd '0-9' < "$f" 2>/dev/null || true)
  [ -n "$ts" ] || return 1
  now=$(date +%s)
  [ $(( now - ts )) -lt 180 ]
}

# ── the tick ────────────────────────────────────────────────────────────────

TICK_RESULT=""
TICK_ERROR_DETAIL=""

run_tick() {
  TICK_RESULT=""
  TICK_ERROR_DETAIL=""
  PREDICATE_SUMMARY=""
  truncate_log_if_large

  ISSUE_SOURCE_KIND=$(issue_source_resolved)

  # Contended-lock SKIPs since the last completed tick count toward the error
  # tolerance (a permanently held lock must not read as green).
  local skips=0 consec
  if [ -f "$SKIP_FILE" ] && [ "$DRY_RUN" != true ]; then
    skips=$(wc -l < "$SKIP_FILE" 2>/dev/null || echo 0)
    rm -f "$SKIP_FILE" "$SKIP_NOTIFIED_FILE"
  fi
  consec=$(state_get consecutive_errors)
  consec=$(( ${consec:-0} + skips ))

  local tick_errors=0
  self_check_tools || tick_errors=$((tick_errors + 1))
  pin_gh_token || tick_errors=$((tick_errors + 1))

  # Shell path: still runs when the manager model is blocked on a usage limit.
  quota_failover_tick || true

  if manager_alive; then
    rm -f "$PROJECT_ROOT/.autocoder/quota-manager-hold"
    if [ -f "$STEPDOWN_FILE" ]; then
      # #15: the manager announced step-down but its TUI process lingers
      # (an argv-spawned agent has no reliable self-exit). Treat the marker
      # as retirement: kill the recorded identity, clear the manifest, and
      # fall through to predicate mode THIS tick — no 45-minute wedge wait,
      # no unconditional respawn.
      if [ "$DRY_RUN" = true ]; then
        echo "DRY-RUN would retire stepped-down manager pid=$MANAGER_PID"
      else
        log_event "STEPDOWN marker present — retiring lingering manager pid=$MANAGER_PID"
        kill_pid_verified "$MANAGER_PID" "$MANAGER_PID_START"
        clear_manifest_manager "stepped-down manager retired"
        mark_manifest_paused "manager stepped down"
        rm -f "$STEPDOWN_FILE"
      fi
      MANAGER_PID=""
      MANAGER_PID_START=""
    else
      orphan_sweep
      observe_tick
      # A verified live manager means the system is not blind: error streak ends.
      state_merge "{\"consecutive_errors\": 0, \"last_tick_at\": \"$(now_iso)\", \"last_tick_result\": \"$TICK_RESULT\"}"
      log_event "TICK result=$TICK_RESULT mode=observe manager_pid=${MANAGER_PID:-?}"
      return 0
    fi
  elif [ -f "$STEPDOWN_FILE" ]; then
    # Manager already gone (manifest cleared by manager_alive): the marker
    # is spent — consume it so a LATER manager generation is never retired
    # by a stale file. The manager exited after stepping down: that is the
    # one event that pauses the swarm (#218).
    mark_manifest_paused "manager stepped down and exited"
    [ "$DRY_RUN" = true ] || rm -f "$STEPDOWN_FILE"
  fi
  orphan_sweep

  # A swarm stopped on purpose (autocoder-ctl stop-swarm, #457) stays stopped:
  # no wake for work, a wake file or errors. `autocoder-ctl resume` marks it
  # `resuming` before it asks this script for a manager.
  if [ -f "$MANIFEST_PATH" ] && [ "$(manifest_get "$MANIFEST_PATH" 'm.get("state")' 2>/dev/null)" = stopped ]; then
    TICK_RESULT="stopped"
    state_merge "{\"consecutive_errors\": 0, \"last_tick_at\": \"$(now_iso)\", \"last_tick_result\": \"$TICK_RESULT\"}"
    log_event "TICK result=stopped — the swarm was stopped; autocoder-ctl resume starts it again"
    return 0
  fi

  if [ "$tick_errors" -eq 0 ]; then
    evaluate_predicate
    tick_errors=$((tick_errors + PROBE_ERRORS))
  else
    PREDICATE_SUMMARY="skipped ($TICK_ERROR_DETAIL)"
    WAKE_REASON=""
    WAKE_ISSUES=""
  fi

  if quota_manager_hold_fresh; then
    # The quota watchdog just replaced the manager. Spawning here as well
    # would leave two managers. The next tick sees the new one and observes.
    TICK_RESULT="quota-manager-switch"
    state_merge "{\"consecutive_errors\": 0, \"last_tick_at\": \"$(now_iso)\", \"last_tick_result\": \"$TICK_RESULT\"}"
    log_event "TICK result=$TICK_RESULT — manager was switched off a usage limit; not spawning a second one"
    return 0
  fi

  if [ -n "$WAKE_REASON" ]; then
    WAKE_HASH=$(sha256_of "$WAKE_REASON:$(echo $WAKE_ISSUES | tr ' ' ',')")
    if dedup_gate "$WAKE_REASON" "$WAKE_HASH"; then
      do_wake "$WAKE_REASON" "$WAKE_DETAIL"
    else
      TICK_RESULT="backoff:$WAKE_REASON"
      log_event "BACKOFF suppressed wake reason=$WAKE_REASON $SUPPRESS_KIND"
      # #9: the operator escape hatch must survive a backed-off higher
      # reason. Predicates are first-wins, so while e.g. "claimable" is in
      # backoff it claims — and previously consumed — the tick, leaving
      # `touch .autocoder/wake` inert exactly when a human reaches for it.
      if [ -e "$WAKE_FILE" ] && [ "$WAKE_REASON" != "wake-file" ]; then
        log_event "WAKE-FILE fall-through past suppressed reason=$WAKE_REASON"
        WAKE_HASH=$(sha256_of "wake-file:")
        do_wake "wake-file" ".autocoder/wake present (higher reason $WAKE_REASON in backoff)"
      fi
    fi
    # Work (or an attempt at it) was found: the error streak is over.
    consec=0
  elif [ "$tick_errors" -gt 0 ]; then
    consec=$((consec + 1))
    TICK_RESULT="error"
    log_event "TICK probe errors=$tick_errors detail='${TICK_ERROR_DETAIL:-backend}' consecutive=$consec"
    if [ "$consec" -ge "$ERROR_TOLERANCE" ]; then
      # Probe errors are NEVER quiescence (CDR #7): wake the manager — it can
      # diagnose — and fire the notify hook.
      notify "idle-sentinel: $consec consecutive errored ticks — escalation wake"
      WAKE_HASH=$(sha256_of "error-escalation:")
      if dedup_gate "error-escalation" "$WAKE_HASH"; then
        do_wake "error-escalation" "$consec consecutive errored sentinel ticks (${TICK_ERROR_DETAIL:-probe failures})"
        [ "$TICK_RESULT" = "wake:error-escalation" ] && consec=0
      else
        TICK_RESULT="backoff:error-escalation"
      fi
    fi
  else
    TICK_RESULT="quiescent"
    # #30: report accumulated skip/error debt BEFORE zeroing it — a sentinel
    # resuming after a lock-held freeze must surface the freeze, not just
    # flip back to green as if nothing happened.
    if [ "$consec" -ge "$ERROR_TOLERANCE" ] && [ "$consec" -gt 0 ]; then
      notify "idle-sentinel: recovered after $consec skipped/errored ticks (tick lock held or probes failing) — now quiescent"
    fi
    consec=0
  fi

  state_merge "{\"consecutive_errors\": $consec, \"last_tick_at\": \"$(now_iso)\", \"last_tick_result\": \"$TICK_RESULT\"}"
  log_event "TICK result=$TICK_RESULT predicate=[$PREDICATE_SUMMARY]"
}

# ── boot wake (#275) ────────────────────────────────────────────────────────
REBOOT_RECOVER_SCRIPT="${AUTOCODER_REBOOT_RECOVER_SCRIPT:-$SCRIPT_DIR/reboot-recover.sh}"

# reboot_wake: run reboot recovery once per boot. Runs before the tick lock is
# taken: recovery may run `idle-sentinel.sh --once` for this same root to
# spawn its manager, and that tick needs the lock.
reboot_wake() {
  # The tick reboot-recover.sh itself started: its caller owns this boot.
  [ -n "${AUTOCODER_REBOOT_RECOVER:-}" ] && return 0
  local cur stamp
  if ! cur=$(boot_id_current); then
    if [ "$DRY_RUN" != true ] && [ -z "$(state_get boot_id_unavailable)" ]; then
      log_event "REBOOT check off: no boot id on this host ($(boot_id_file) unreadable, no kern.boottime)"
      state_merge '{"boot_id_unavailable": true}'
    fi
    return 0
  fi
  stamp=$(boot_stamp_get)
  if [ -z "$stamp" ]; then
    # First run: start from this boot. Never a wake.
    [ "$DRY_RUN" = true ] || boot_stamp_set "$cur"
    return 0
  fi
  [ "$cur" = "$stamp" ] && return 0
  # The stamp is still old: if the host boot trigger should have run by now and
  # did not, say so once per boot. Otherwise only this backstop recovers, and a
  # broken trigger goes unnoticed (#280).
  local missed
  if missed=$(boot_trigger_missed) && [ "$(state_get boot_trigger_missed_reported)" != "$cur" ]; then
    # A dry run reports nothing to anyone and records nothing.
    [ "$DRY_RUN" = true ] && echo "DRY-RUN would notify: the boot trigger did not recover boot $cur: $missed"
  fi
  if [ "$DRY_RUN" != true ] && [ -n "${missed:-}" ] && [ "$(state_get boot_trigger_missed_reported)" != "$cur" ]; then
    notify "idle-sentinel: the boot trigger did not recover boot $cur: $missed. The sentinel's boot wake recovers instead."
    state_merge "{\"boot_trigger_missed_reported\": \"$cur\"}"
  fi
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN boot id changed ($stamp -> $cur): would run reboot wake: $REBOOT_RECOVER_SCRIPT --boot --project $PROJECT_ROOT"
    return 0
  fi
  mkdir -p "$AC_DIR"
  log_event "WAKE reason=reboot (boot $stamp -> $cur; duty wake, dedup skipped): $REBOOT_RECOVER_SCRIPT --boot --project $PROJECT_ROOT"
  local rc=0
  bash "$REBOOT_RECOVER_SCRIPT" --boot --project "$PROJECT_ROOT" >> "$LOG_FILE" 2>&1 || rc=$?
  state_merge "{\"last_wake\": {\"reason\": \"reboot\", \"issues_hash\": \"\", \"at\": \"$(now_iso)\"}, \"last_reboot_wake\": {\"boot_id\": \"$cur\", \"rc\": $rc, \"at\": \"$(now_iso)\"}}"
  # The script writes the stamp after it has run; a failed run leaves it, so
  # the next tick retries.
  [ "$rc" -eq 0 ] || notify "idle-sentinel: reboot recovery exited $rc; the next tick retries"
  return 0
}

# Whole tick body under a NON-BLOCKING lock (R2-F7): a contended tick SKIPs —
# logged and counted — rather than queueing behind a hung wake forever while
# cron reports green.
run_locked_tick() {
  if [ "$DRY_RUN" = true ]; then
    # Read-only evaluation: no lock, no writes.
    run_tick
    return $?
  fi
  mkdir -p "$AC_DIR"
  local locked=false
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if flock -n 9; then
      locked=true
    fi
  else
    # darwin has no flock(1): mkdir is the portable atomic fallback. Steal
    # only when the holder is provably dead and the lock is old.
    local lock_dir="$LOCK_FILE.d"
    if mkdir "$lock_dir" 2>/dev/null; then
      echo "$$" > "$lock_dir/pid"
      trap 'rm -rf "$LOCK_FILE.d"' EXIT
      locked=true
    else
      local holder age
      holder=$(cat "$lock_dir/pid" 2>/dev/null)
      age=$(( $(now_epoch) - $(file_mtime "$lock_dir" 2>/dev/null || now_epoch) ))
      if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null && [ "$age" -gt $(( 2 * WAKE_TIMEOUT_S )) ]; then
        rm -rf "$lock_dir"
        if mkdir "$lock_dir" 2>/dev/null; then
          echo "$$" > "$lock_dir/pid"
          trap 'rm -rf "$LOCK_FILE.d"' EXIT
          locked=true
        fi
      fi
    fi
  fi
  if [ "$locked" != true ]; then
    printf '%s TICK result=skip (tick lock contended)\n' "$(now_iso)" >> "$LOG_FILE"
    echo 1 >> "$SKIP_FILE"
    # #17/#30: the skip path must self-escalate — while a hung wake holds the
    # lock no tick COMPLETES, so the in-tick escalation can never run and the
    # state file would keep reporting its last (green) result indefinitely.
    # A small state write from here is safe: the holder is by definition not
    # writing. One-shot marker so a long freeze pages once, not every tick.
    local skips
    skips=$(wc -l < "$SKIP_FILE" 2>/dev/null || echo 0)
    if [ "${skips:-0}" -ge "$ERROR_TOLERANCE" ] && [ ! -f "$SKIP_NOTIFIED_FILE" ]; then
      : > "$SKIP_NOTIFIED_FILE"
      state_merge "{\"last_tick_result\": \"stalled:lock-held\"}"
      notify "idle-sentinel: $skips consecutive ticks skipped — tick lock held (hung wake?); sentinel is NOT green"
    fi
    return 0
  fi
  run_tick
}

# ── --ensure: idempotent scheduler install/check (CDR #2) ───────────────────

CRON_MARK="# autocoder-idle-sentinel:$PROJECT_ROOT"

detect_scheduler() {
  # Prints cron|systemd|loop|none. Never installs anything.
  # Every check is anchored to THIS exact project (#18): on a shared host,
  # sibling checkouts with a common prefix (…/agents vs …/agents-extra) are the
  # norm, and a substring false-positive here means --ensure reports
  # "already scheduled", the manager exits trusting it, and nobody watches.
  if command -v crontab >/dev/null 2>&1 &&
     crontab -l 2>/dev/null | CRON_MARK_LINE="$(cron_escape "$CRON_MARK")" awk '
       BEGIN { mark = ENVIRON["CRON_MARK_LINE"] }   # ENVIRON: no awk escape processing of \%
       length($0) >= length(mark) &&
       substr($0, length($0) - length(mark) + 1) == mark { found = 1 }
       END { exit found ? 0 : 1 }'; then
    # The mark TERMINATES its cron line (cmd_ensure appends it last), so an
    # end-of-line match cannot hit another project's longer path.
    echo cron
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    # Project-scoped unit names only. Convention (documented here, checked
    # here): an operator-installed timer must be named
    #   autocoder-idle-sentinel-<project-basename>.timer   or
    #   autocoder-idle-sentinel-<root-hash>.timer  (first 12 hex of
    #   sha256 of the absolute project root — this script prints it as
    #   part of --ensure output when relevant).
    # The .timer suffix anchors the name so …-agents.timer never matches
    # …-agents-extra.timer.
    local unit_tag esc_name
    unit_tag=$(sentinel_unit_tag)
    esc_name=$(printf '%s' "$PROJECT_NAME" | sed 's/[][\\.*^$()+?{}|]/\\&/g')
    if systemctl --user list-timers --all 2>/dev/null |
       grep -Eq "autocoder-(idle-)?sentinel-($esc_name|$unit_tag)\.timer"; then
      echo systemd
      return 0
    fi
  fi
  if command -v launchctl >/dev/null 2>&1 &&
     launchctl list 2>/dev/null | awk -v l="$(launchd_label)" '$NF == l { f = 1 } END { exit f ? 0 : 1 }'; then
    echo launchd
    return 0
  fi
  if [ -n "$(find_project_loop)" ]; then
    echo loop
    return 0
  fi
  echo none
}

# find_project_loop: prints "<pid> <script path>" for the first running --loop
# that belongs to THIS project, or nothing. The script path is the argv word
# ending in idle-sentinel.sh (or idle-sentinel-shim.sh), read NUL-split from
# /proc so a path with spaces survives; elsewhere it is a best-effort parse
# of `ps -o command=`.
find_project_loop() {
  local pid cmdline script a
  local -a argv
  for pid in $(pgrep -f 'idle-sentine[l]' 2>/dev/null); do
    [ "$pid" = "$$" ] && continue
    script=""
    if [ -d /proc/self ]; then
      argv=()
      mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline" || continue
      cmdline=" ${argv[*]} "
      for a in "${argv[@]}"; do
        case "$a" in */idle-sentinel.sh|idle-sentinel.sh|*/idle-sentinel-shim.sh) script="$a"; break ;; esac
      done
    else
      cmdline=" $(ps -o command= -p "$pid" 2>/dev/null) "
      script=$(printf '%s' "$cmdline" | grep -oE '[^ ]*idle-sentinel(-shim)?\.sh' | head -1)
    fi
    case "$cmdline" in
      *" --loop "*)
        # cwd inside THIS root (slash-anchored), or an EXACT --project token
        # match — never a raw substring, which the sibling-prefix checkout
        # would satisfy.
        if pid_cwd_in_root "$pid" || [[ "$cmdline" == *" --project $PROJECT_ROOT "* ]]; then
          printf '%s %s\n' "$pid" "$script"
          return 0
        fi
        ;;
    esac
  done
}

# plugin_version_of <path>: the <version> segment of a plugin-cache path
# (…/autocoder/<version>/scripts/…), or nothing for a checkout path.
plugin_version_of() {
  printf '%s\n' "$1" | sed -nE 's#.*/autocoder/([0-9]+(\.[0-9]+)*[^/]*)/scripts/[^/]*$#\1#p'
}

# loop_script_is_stale <path>: true when a running --loop executes a script
# other than this one that is gone, or that belongs to an OLDER plugin
# version than this one (#273). Two unversioned paths (checkouts) are never
# compared: there is no order to compare them by.
loop_script_is_stale() {
  local theirs="$1" vt vm
  [ -n "$theirs" ] || return 1
  [ "$theirs" = "$SELF_PATH" ] && return 1
  # A relative argv word (`bash idle-sentinel.sh --loop` from another cwd)
  # cannot be checked from here: never kill on it.
  [[ "$theirs" == /* ]] || return 1
  [ -f "$theirs" ] || return 0
  vt=$(plugin_version_of "$theirs")
  vm=$(plugin_version_of "$SELF_PATH")
  [ -n "$vt" ] && [ -n "$vm" ] && [ "$vt" != "$vm" ] || return 1
  [ "$(printf '%s\n%s\n' "$vt" "$vm" | sort -V | head -1)" = "$vt" ]
}

# replace_stale_loop: stop this project's --loop when its script is stale.
# Returns 0 when one was stopped (or would be, under --dry-run).
replace_stale_loop() {
  local found pid script
  found=$(find_project_loop)
  [ -n "$found" ] || return 1
  pid=${found%% *}
  script=${found#* }
  loop_script_is_stale "$script" || return 1
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would stop the --loop (pid $pid) running an older sentinel: $script"
    return 0
  fi
  pkill -P "$pid" 2>/dev/null
  kill "$pid" 2>/dev/null
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  log_event "ENSURE stopped stale --loop pid $pid ($script)"
  echo "🔁 Stopped the --loop (pid $pid) running an older sentinel: $script"
  return 0
}

# ── host detection (#271, #273) ─────────────────────────────────────────────
# Nothing about the host is assumed: Arch (systemd user, no crontab),
# Ubuntu/Debian/Fedora (cron and systemd user), WSL or a container (cron, often
# no user manager), macOS (launchd; cron needs Full Disk Access). --ensure
# probes each scheduler, prints what it found, and picks the first that works.

# sentinel_unit_tag: first 12 hex of sha256(project root). Names the systemd
# units and the launchd label, collision-free across sibling checkouts.
sentinel_unit_tag() {
  [ -n "${_SENTINEL_TAG:-}" ] || _SENTINEL_TAG=$(sha256_of "$PROJECT_ROOT" | cut -c1-12)
  printf '%s' "$_SENTINEL_TAG"
}
launchd_label() { printf 'com.autocoder.idle-sentinel.%s' "$(sentinel_unit_tag)"; }

print_host_detection() { scheduler_print_host; }

# ── systemd user timer (#273) ───────────────────────────────────────────────
# Used when crontab is missing (Arch ships without it; Fedora may too) and the user
# manager answers. The detached --loop it replaces dies on reboot, and it
# pins the plugin version that started it. The unit runs the shim, which
# resolves the newest sentinel at run time.

SENTINEL_UNIT=""   # set by cmd_ensure: hashing the root costs a python run per tick
SENTINEL_SHIM_SRC="$SCRIPT_DIR/idle-sentinel-shim.sh"
SENTINEL_SHIM="${AUTOCODER_SENTINEL_SHIM:-$HOME/.local/bin/autocoder-idle-sentinel}"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

render_sentinel_service() {
  local desc=${PROJECT_ROOT//%/%%}
  cat <<UNIT
# Installed by idle-sentinel.sh --ensure (#273). Runs one sentinel tick.
# PATH is the one --ensure ran with: the user manager's own PATH is minimal,
# and a wake must find the agent CLI, gh and the multiplexer the shell found.
[Unit]
Description=autocoder idle sentinel tick for ${desc}

[Service]
Type=oneshot
Environment=$(systemd_word "AUTOCODER_SENTINEL_FALLBACK=$SELF_PATH")
Environment=$(systemd_word "PATH=$PATH")
ExecStart=$(systemd_word "$SENTINEL_SHIM") --once --project $(systemd_word "$PROJECT_ROOT" arg)
UNIT
}

render_sentinel_timer() {
  local desc=${PROJECT_ROOT//%/%%}
  cat <<UNIT
# Installed by idle-sentinel.sh --ensure (#273).
[Unit]
Description=autocoder idle sentinel timer for ${desc}

[Timer]
OnBootSec=2min
OnUnitInactiveSec=${INTERVAL_S}s
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
}

# install_sentinel_shim: copy the shim into place when missing or changed.
install_sentinel_shim() {
  if [ -f "$SENTINEL_SHIM" ] && cmp -s "$SENTINEL_SHIM_SRC" "$SENTINEL_SHIM"; then
    return 0
  fi
  mkdir -p "$(dirname "$SENTINEL_SHIM")" || return 1
  cp "$SENTINEL_SHIM_SRC" "$SENTINEL_SHIM.tmp.$$" \
    && chmod 755 "$SENTINEL_SHIM.tmp.$$" \
    && mv -f "$SENTINEL_SHIM.tmp.$$" "$SENTINEL_SHIM" \
    || { rm -f "$SENTINEL_SHIM.tmp.$$"; return 1; }
}

warn_if_no_linger() { scheduler_warn_linger; }

# install_systemd_scheduler: write + enable the timer. 0 = scheduled.
install_systemd_scheduler() {
  local _p
  for _p in "$PROJECT_ROOT" "$SELF_PATH" "$SENTINEL_SHIM" "$SYSTEMD_USER_DIR" "$PATH"; do
    case "$_p" in *$'\n'*|*$'\r'*)
      echo "❌ Refusing to write a systemd unit: a path (or PATH) contains a newline ($(printf '%q' "$_p"))." >&2
      return 1 ;;
    esac
  done
  # systemd refuses to run an executable whose path holds ' " or \ (#273).
  case "$SENTINEL_SHIM" in *\'*|*\"*|*\\*)
    echo "❌ Refusing to write a systemd unit: systemd will not run $SENTINEL_SHIM (it contains ' \" or \\). Set AUTOCODER_SENTINEL_SHIM to a plainer path." >&2
    return 1 ;;
  esac
  [ -f "$SENTINEL_SHIM_SRC" ] || { echo "❌ $SENTINEL_SHIM_SRC is missing" >&2; return 1; }
  local svc="$SYSTEMD_USER_DIR/$SENTINEL_UNIT.service"
  local tmr="$SYSTEMD_USER_DIR/$SENTINEL_UNIT.timer"
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would install the version-independent entry point: $SENTINEL_SHIM (from $SENTINEL_SHIM_SRC)"
    echo "DRY-RUN would write $svc:"
    render_sentinel_service | sed 's/^/  /'
    echo "DRY-RUN would write $tmr:"
    render_sentinel_timer | sed 's/^/  /'
    echo "DRY-RUN would run: systemctl --user daemon-reload && systemctl --user enable --now $SENTINEL_UNIT.timer"
    warn_if_no_linger
    return 0
  fi
  install_sentinel_shim || { echo "❌ could not install $SENTINEL_SHIM" >&2; return 1; }
  mkdir -p "$SYSTEMD_USER_DIR" || return 1
  render_sentinel_service > "$svc" && render_sentinel_timer > "$tmr" || {
    echo "❌ could not write the systemd units in $SYSTEMD_USER_DIR" >&2
    return 1
  }
  if ! systemctl --user daemon-reload || ! systemctl --user enable --now "$SENTINEL_UNIT.timer"; then
    echo "❌ systemctl --user could not enable $SENTINEL_UNIT.timer" >&2
    return 1
  fi
  state_merge "{\"scheduler_mode\": \"systemd\"}"
  log_event "ENSURE installed systemd user timer $SENTINEL_UNIT.timer (every ${INTERVAL_S}s)"
  echo "✅ Sentinel scheduled via systemd: $SENTINEL_UNIT.timer (every ${INTERVAL_S}s, runs $SENTINEL_SHIM)"
  warn_if_no_linger
  return 0
}

# ── launchd agent (macOS, #271/#273) ─────────────────────────────────────────
# RunAtLoad runs a tick at login/boot, StartInterval repeats it. Like the
# systemd unit it runs the shim, with the PATH --ensure ran with (launchd's
# own PATH is /usr/bin:/bin:/usr/sbin:/sbin, without Homebrew or mise).

LAUNCHD_DIR="$HOME/Library/LaunchAgents"

# The XML comment below must never contain "--" (invalid XML; launchd rejects it).
render_launchd_plist() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- Installed by the idle sentinel ensure step (#273): one tick at load and every ${INTERVAL_S}s. -->
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(launchd_label)</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "$SENTINEL_SHIM")</string>
    <string>--once</string>
    <string>--project</string>
    <string>$(xml_escape "$PROJECT_ROOT")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$(xml_escape "$PATH")</string>
    <key>AUTOCODER_SENTINEL_FALLBACK</key>
    <string>$(xml_escape "$SELF_PATH")</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>${INTERVAL_S}</integer>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$AC_DIR/sentinel.cron.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$AC_DIR/sentinel.cron.log")</string>
</dict>
</plist>
PLIST
}

# install_launchd_scheduler: write + load the agent. 0 = scheduled.
install_launchd_scheduler() {
  local _p
  for _p in "$PROJECT_ROOT" "$SELF_PATH" "$SENTINEL_SHIM" "$PATH"; do
    case "$_p" in *$'\n'*|*$'\r'*)
      echo "❌ Refusing to write a launchd agent: a path (or PATH) contains a newline ($(printf '%q' "$_p"))." >&2
      return 1 ;;
    esac
  done
  [ -f "$SENTINEL_SHIM_SRC" ] || { echo "❌ $SENTINEL_SHIM_SRC is missing" >&2; return 1; }
  local plist="$LAUNCHD_DIR/$(launchd_label).plist"
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN would install the version-independent entry point: $SENTINEL_SHIM (from $SENTINEL_SHIM_SRC)"
    echo "DRY-RUN would write $plist:"
    render_launchd_plist | sed 's/^/  /'
    echo "DRY-RUN would run: launchctl bootstrap gui/$(id -u) $plist"
    return 0
  fi
  install_sentinel_shim || { echo "❌ could not install $SENTINEL_SHIM" >&2; return 1; }
  mkdir -p "$LAUNCHD_DIR" || return 1
  render_launchd_plist > "$plist" || { echo "❌ could not write $plist" >&2; return 1; }
  # bootstrap is the current interface; load -w is what older macOS knows.
  local berr
  if ! berr=$(launchctl bootstrap "gui/$(id -u)" "$plist" 2>&1) && ! launchctl load -w "$plist"; then
    echo "❌ launchctl could not load $plist (bootstrap said: ${berr:-nothing})" >&2
    return 1
  fi
  state_merge "{\"scheduler_mode\": \"launchd\"}"
  log_event "ENSURE installed launchd agent $(launchd_label) (every ${INTERVAL_S}s)"
  echo "✅ Sentinel scheduled via launchd: $(launchd_label) (at load and every ${INTERVAL_S}s, runs $SENTINEL_SHIM)"
  return 0
}

# cmd_ensure: schedule the sentinel, then (#275) register this swarm root and
# install the host's boot trigger. The boot trigger is attempted only once the
# sentinel is scheduled, and its failure never fails --ensure: the sentinel's
# boot wake still covers this project.
cmd_ensure() {
  ensure_scheduler || return $?
  [ "$DRY_RUN" = true ] || swarm_roots_register "$PROJECT_ROOT"
  if [ "${AUTOCODER_BOOT_TRIGGER:-on}" = off ]; then
    echo "ℹ️  AUTOCODER_BOOT_TRIGGER=off: no host boot trigger installed (the sentinel's boot wake still runs)"
  elif [ -f "$SCRIPT_DIR/reboot-recover.sh" ]; then
    bash "$SCRIPT_DIR/reboot-recover.sh" --install $([ "$DRY_RUN" = true ] && echo --dry-run) \
      || echo "⚠️  could not install the reboot boot trigger; the sentinel's boot wake still covers this project" >&2
  fi
  return 0
}

ensure_scheduler() {
  mkdir -p "$AC_DIR"
  # Set here, not inside sentinel_unit_tag: its callers run it in $(…)
  # subshells, where a cached value would not outlive the call.
  _SENTINEL_TAG=$(sha256_of "$PROJECT_ROOT" | cut -c1-12)
  SENTINEL_UNIT="autocoder-idle-sentinel-$(sentinel_unit_tag)"
  print_host_detection
  local existing
  existing=$(detect_scheduler)
  if [ "$existing" = loop ] && replace_stale_loop; then
    existing=$(detect_scheduler)
    # Under --dry-run the old loop is still running; plan as if it were gone.
    [ "$DRY_RUN" = true ] && [ "$existing" = loop ] && existing=none
  fi
  if [ "$existing" != none ]; then
    # Keep the shim behind our own timer current: it is the one file the timer
    # does not re-resolve on its own.
    if [ "$DRY_RUN" != true ] && [ -f "$SENTINEL_SHIM_SRC" ] &&
       { { [ "$existing" = systemd ] && [ -f "$SYSTEMD_USER_DIR/$SENTINEL_UNIT.timer" ]; } ||
         { [ "$existing" = launchd ] && [ -f "$LAUNCHD_DIR/$(launchd_label).plist" ]; }; }; then
      install_sentinel_shim || echo "⚠️  could not refresh $SENTINEL_SHIM" >&2
    fi
    echo "✅ Sentinel already scheduled via $existing — nothing to install"
    state_merge "{\"scheduler_mode\": \"$existing\"}"
    return 0
  fi

  # macOS: launchd is the native scheduler (cron there needs Full Disk Access).
  if launchd_available; then
    install_launchd_scheduler && return 0
    echo "⚠️  launchd agent install failed — trying the next scheduler" >&2
  fi

  # cron, unless its daemon is not running and a systemd user manager is (a
  # crontab with no daemon never fires).
  if cron_available && { cron_daemon_running || ! systemd_user_available; }; then
    # A newline cannot be escaped in a crontab line: it would start a second line,
    # i.e. a cron job of the path's choosing. Refuse rather than install (#235).
    local _p
    for _p in "$PROJECT_ROOT" "$SELF_PATH" "$AC_DIR"; do
      case "$_p" in *$'\n'*|*$'\r'*)
        echo "❌ Refusing to install a cron entry: a path contains a newline ($(printf '%q' "$_p"))." >&2
        return 1 ;;
      esac
    done
    local mins=$(( INTERVAL_S / 60 ))
    [ "$mins" -lt 1 ] && mins=1
    local sched
    if [ "$mins" -ge 60 ]; then
      sched="0 */$(( mins / 60 )) * * *"
    else
      sched="*/$mins * * * *"
    fi
    # Every path is quoted for /bin/sh and %-escaped for cron (#235): a ' or % in the
    # project path used to break the line, or run part of it as shell.
    local line="$sched $(cron_escape "cd $(sh_quote "$PROJECT_ROOT") && $(sh_quote "$SELF_PATH") --once >> $(sh_quote "$AC_DIR/sentinel.cron.log") 2>&1 $CRON_MARK")"
    cron_daemon_running || {
      echo "⚠️  crontab is installed but no cron daemon is running: the entry will not fire until one starts"
      echo "    (e.g. sudo service cron start, or enable systemd in WSL)."
    }
    if [ "$DRY_RUN" = true ]; then
      echo "DRY-RUN would install crontab entry:"
      echo "  $line"
      return 0
    fi
    ( crontab -l 2>/dev/null; echo "$line" ) | crontab - || {
      echo "❌ crontab install failed" >&2
      return 1
    }
    state_merge "{\"scheduler_mode\": \"cron\"}"
    log_event "ENSURE installed cron entry ($sched)"
    echo "✅ Installed cron entry: $line"
    return 0
  fi

  # A systemd user timer survives a reboot and follows plugin upgrades (#273),
  # so it comes before the loop.
  if systemd_user_available; then
    install_systemd_scheduler && return 0
    echo "⚠️  systemd user timer install failed — falling back to a detached --loop" >&2
  fi

  # Last resort, no scheduler works: a detached loop (recorded, so a later
  # --ensure will find it and not double-install). Say so: it dies at reboot.
  if [ "$DRY_RUN" = true ]; then
    echo "DRY-RUN found no scheduler (cron, systemd user, launchd); would fall back to a detached --loop"
    echo "DRY-RUN would start: nohup $(sh_quote "$SELF_PATH") --loop --project $(sh_quote "$PROJECT_ROOT") &"
    return 0
  fi
  nohup "$SELF_PATH" --loop --project "$PROJECT_ROOT" >> "$AC_DIR/sentinel.cron.log" 2>&1 &
  disown
  state_merge "{\"scheduler_mode\": \"loop\"}"
  log_event "ENSURE started detached --loop (pid $!)"
  echo "⚠️  No scheduler found (no crontab, systemd user manager or launchd) — started a detached --loop (pid $!)."
  echo "    It does not survive a reboot or logout: re-run idle-sentinel.sh --ensure after one."
}

# ── main ────────────────────────────────────────────────────────────────────

case "$MODE" in
  ensure)
    cmd_ensure
    ;;
  once)
    [ "$DRY_RUN" != true ] && state_merge "{\"version\": 1}"
    reboot_wake
    run_locked_tick
    ;;
  loop)
    existing=$(detect_scheduler)
    if [ "$existing" = cron ] || [ "$existing" = systemd ] || [ "$existing" = launchd ]; then
      echo "❌ Refusing --loop: sentinel already scheduled via $existing (never both)" >&2
      exit 1
    fi
    state_merge "{\"scheduler_mode\": \"loop\"}"
    log_event "LOOP started (interval ${INTERVAL_S}s, pid $$)"
    while :; do
      reboot_wake
      run_locked_tick
      sleep "$INTERVAL_S"
    done
    ;;
esac
