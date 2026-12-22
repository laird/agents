#!/bin/bash
# worker-loop.sh — the headless fix loop shared by every agent platform (#650, #653).
#
# Each tick runs fix-loop-gate.sh IN SHELL. The gate is pure shell, so an idle tick
# (no claimable work) makes no model call at all: the loop sleeps and ticks again.
# Only when the gate has claimed work does the loop start an agent session, through
# the platform's adapter, once per pass. Every pass is a new process, so each issue
# starts with a clean context window.
#
# Usage:
#   bash worker-loop.sh --agent <name> [--sleep MINUTES] [--max-iterations N]
#                       [--issue N] [--model MODEL]
#
#   --agent           the adapter to load: worker-loop-adapters/<name>.sh
#   --sleep           minutes to sleep after an idle tick (default: $IDLE_SLEEP_MINUTES or 4).
#                     Also the cap on the failure backoff.
#   --max-iterations  stop after N ticks (0 = run forever). Every tick counts: idle,
#                     paused, failed or worked. Used by tests to make the loop finite.
#   --issue           run this issue first, as a dispatch (see .dispatch below)
#   --model           exported as AUTOCODER_WORKER_MODEL for the adapter
#
# Gate exit codes (fix-loop-gate.sh):
#   1     idle: sleep --sleep minutes, no adapter call
#   2     configuration error: print the message and stop the loop (exit 2)
#   0     work claimed: read the plan from `work-plan.sh path`, call adapter_run once
#   other the gate itself failed: counts as a failed pass (backoff), never ends the loop
#
# Plan phases: `fix` and `enhance` run the issue the plan names. `triage` and
# `regression` are passed through with an empty issue. A plan's `resume`,
# `in_flight` and `dispatched` flags change nothing here: a headless loop is never
# mid-issue when it ticks, so `in_flight` is treated like `resume`, and the
# adapter's fix run recognises a resumed claim itself.
#
# ── Adapter contract ────────────────────────────────────────────────────────
# File: worker-loop-adapters/<agent>.sh next to this script, sourced once at start.
# It runs inside this shell (so `$$` is the loop's pid) and must define:
#
#   adapter_check
#       Return 0 when the agent's CLI is installed and usable. Otherwise print why
#       and return non-zero: the loop stops before its first tick (exit 1).
#   adapter_run <phase> <issue|''> <log_file>
#       Run ONE headless session for that plan and return its exit code.
#       <phase> is fix, enhance, triage or regression; <issue> is empty for triage
#       and regression. <log_file> is where the adapter may write a transcript
#       (worker-<loop pid>-<label>-<HHMMSS>.jsonl under $AUTOCODER_LOG_DIR; the label
#       is fix-<N> for fix and enhance, else the phase). Non-zero counts as a
#       failed pass and triggers backoff; it never ends the loop.
#
# and may define:
#
#   adapter_describe
#       Print one line (model, flags) for the startup banner.
#   adapter_classify_error <exit> <log_file>
#       Class a failed pass (#686). Print "<class>" or "<class><TAB><matched line>", the class one of
#       auth_error, quota_exhausted or other. Without it, or when it prints no known class, the loop uses
#       the shared classifier (worker-error-class.sh: the auth watchdog's and quota failover's patterns).
#       The class goes in the worker's heartbeat; it never changes the backoff.
#
# Adapters read their own settings from the environment (for example
# AUTOCODER_WORKER_MODEL). They must not sleep, loop, or call the gate themselves.
#
# ── Loop state ──────────────────────────────────────────────────────────────
# Directory <worktree>/.autocoder/loops/ (override: AUTOCODER_LOOP_DIR), one set of
# files per agent, named <agent>-fix-loop.<kind>. The loop writes a .gitignore of
# "*" there, so a session's `git add -A` never commits them:
#
#   .stop      end the loop after the current pass. Checked before every tick and
#              while sleeping. Removed when the loop starts and when it stops on it,
#              so a stale file does not stop the next loop.
#   .pause     while present, ticks are skipped: no gate call, no adapter call. A
#              queued .dispatch waits until the pause is lifted.
#   .status    written by the loop: "<YYYY-mm-dd HH:MM:SS>\t<state>".
#   .dispatch  an issue number to run next. It bypasses the gate's pick: the loop
#              removes the file and calls adapter_run fix <N>, whose own claim step
#              takes the lock. A file that is not a number is removed and ignored.
#
# Backoff: after a failed pass the loop sleeps 60 s (AUTOCODER_BACKOFF_BASE_S),
# doubling after each further failure, capped at --sleep minutes. A successful pass
# resets it. After a successful pass the loop ticks again at once.
#
# Compaction: every pass is a new agent process, so context is always fresh and
# there is no compact signal. AUTOCODER_NEXT_FIX_FILE is exported so the gate knows
# this (it skips its wait for a requested /compact) and so an agent session that
# runs the gate itself can hand an issue back to the loop.
#
# Environment:
#   IDLE_SLEEP_MINUTES        default for --sleep (4)
#   AUTOCODER_BACKOFF_BASE_S  first backoff in seconds (60)
#   AUTOCODER_LOOP_DIR        loop-state directory (<worktree>/.autocoder/loops)
#   AUTOCODER_LOG_DIR         transcript directory (/tmp/autocoder-logs)
#   AUTOCODER_LOOP_POLL_S     how often a sleep checks for stop/dispatch (5)
# Exported for the gate and every session this loop starts:
#   AUTOCODER_OWNER_PID       this loop's pid: the owner named in claims (#202)
#   AUTOCODER_WORK_JSON       the gate's work plan for this worktree (#574)
#   AUTOCODER_NEXT_FIX_FILE   the handoff file (see Compaction above)
#
# Heartbeat (#686, worker-heartbeat-lib.sh): before each pass the loop records `working` (`testing` for a
# regression pass) with the issue, the agent and turn_started_at; after it, last_exit_code and `idle`, or
# for a failed pass its class: state auth_error or quota_exhausted, or `idle` with last_error_class other.
# Written under AUTOCODER_OWNER_PID, so the heartbeat's mode is headless.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "Usage: $0 --agent <name> [--sleep MINUTES] [--max-iterations N] [--issue N] [--model MODEL]"
}

AGENT=""
IDLE_SLEEP_MINUTES="${IDLE_SLEEP_MINUTES:-4}"
MAX_ITERATIONS=0
TARGET_ISSUE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)          AGENT="${2:-}"; shift 2 ;;
    --sleep)          IDLE_SLEEP_MINUTES="${2:-}"; shift 2 ;;
    --max-iterations) MAX_ITERATIONS="${2:-}"; shift 2 ;;
    --issue)          TARGET_ISSUE="${2:-}"; shift 2 ;;
    --model)          export AUTOCODER_WORKER_MODEL="${2:-}"; shift 2 ;;
    -h|--help)        usage; exit 0 ;;
    *)                echo "worker-loop: ignoring unknown argument '$1'" >&2; shift ;;
  esac
done

is_count() { [[ "$1" =~ ^[0-9]+$ ]]; }
if [[ ! "$AGENT" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo "❌ worker-loop: --agent <name> is required (got '${AGENT}')" >&2; usage >&2; exit 1
fi
is_count "$IDLE_SLEEP_MINUTES" || { echo "❌ worker-loop: --sleep takes whole minutes (got '$IDLE_SLEEP_MINUTES')" >&2; exit 1; }
is_count "$MAX_ITERATIONS"     || { echo "❌ worker-loop: --max-iterations takes a count (got '$MAX_ITERATIONS')" >&2; exit 1; }
if [ -n "$TARGET_ISSUE" ] && ! is_count "$TARGET_ISSUE"; then
  echo "❌ worker-loop: --issue takes an issue number (got '$TARGET_ISSUE')" >&2; exit 1
fi
# Base 10: $(( )) would read "08" as a bad octal number and abort under set -e.
IDLE_SLEEP_MINUTES=$(( 10#$IDLE_SLEEP_MINUTES )); MAX_ITERATIONS=$(( 10#$MAX_ITERATIONS ))
[ -z "$TARGET_ISSUE" ] || TARGET_ISSUE=$(( 10#$TARGET_ISSUE ))

ADAPTER="$SCRIPT_DIR/worker-loop-adapters/$AGENT.sh"
if [ ! -f "$ADAPTER" ]; then
  echo "❌ worker-loop: no adapter for '$AGENT' ($ADAPTER)" >&2; exit 1
fi
# shellcheck source=/dev/null
source "$ADAPTER"
for fn in adapter_check adapter_run; do
  if ! declare -F "$fn" >/dev/null; then
    echo "❌ worker-loop: $ADAPTER does not define $fn" >&2; exit 1
  fi
done

# This loop outlives every session it starts, so it owns the claims they make
# (#202, claim-owner.sh). Unconditional: a value inherited from an enclosing loop
# would make sibling loops claim under one shared id.
export AUTOCODER_OWNER_PID=$$
# The gate's work plan, private to this worktree (#574), resolved once and handed
# to the gate and every session, so they read the same file.
AUTOCODER_WORK_JSON="$(bash "$SCRIPT_DIR/work-plan.sh" path)"
export AUTOCODER_WORK_JSON
HANDOFF_FILE="${TMPDIR:-/tmp}/autocoder-next-fix-$$.txt"
export AUTOCODER_NEXT_FIX_FILE="$HANDOFF_FILE"

WORKTREE="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
LOOP_DIR="${AUTOCODER_LOOP_DIR:-$WORKTREE/.autocoder/loops}"
STOP_FILE="$LOOP_DIR/$AGENT-fix-loop.stop"
PAUSE_FILE="$LOOP_DIR/$AGENT-fix-loop.pause"
STATUS_FILE="$LOOP_DIR/$AGENT-fix-loop.status"
DISPATCH_FILE="$LOOP_DIR/$AGENT-fix-loop.dispatch"
LOG_DIR="${AUTOCODER_LOG_DIR:-/tmp/autocoder-logs}"
export AUTOCODER_LOG_DIR="$LOG_DIR"
POLL_S="${AUTOCODER_LOOP_POLL_S:-5}"
is_count "$POLL_S" && [ $(( 10#$POLL_S )) -gt 0 ] && POLL_S=$(( 10#$POLL_S )) || POLL_S=5
BACKOFF_BASE_S="${AUTOCODER_BACKOFF_BASE_S:-60}"
is_count "$BACKOFF_BASE_S" && BACKOFF_BASE_S=$(( 10#$BACKOFF_BASE_S )) || BACKOFF_BASE_S=60
mkdir -p "$LOOP_DIR" "$LOG_DIR"
# The state is per checkout and rewritten every tick: never let `git add -A` in a
# session commit it. A .gitignore of "*" inside the directory ignores the directory
# (itself included) in any repo, with no edit to the project's own ignore files.
[ -f "$LOOP_DIR/.gitignore" ] || printf '*\n' > "$LOOP_DIR/.gitignore" 2>/dev/null || true
rm -f "$STOP_FILE"

set_status() {
  printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" > "$STATUS_FILE" 2>/dev/null || true
}

# sleep_for <seconds> [stop-only]: sleep in POLL_S steps, returning early when a
# stop or a dispatch arrives, so neither waits out a long idle sleep. With
# stop-only, a dispatch does not end the sleep: a paused loop leaves a dispatch
# queued, and waking for it would spin without ever taking it.
sleep_for() {
  local remaining="$1" stop_only="${2:-}" step
  while [ "$remaining" -gt 0 ]; do
    if [ -f "$STOP_FILE" ]; then return 0; fi
    if [ -z "$stop_only" ] && [ -s "$DISPATCH_FILE" ]; then return 0; fi
    step=$(( remaining < POLL_S ? remaining : POLL_S ))
    sleep "$step"
    remaining=$(( remaining - step ))
  done
}

# take_dispatch: print the dispatched issue number and remove the file. A file that
# is not a number is removed with a warning, so it cannot wedge every tick.
take_dispatch() {
  [ -s "$DISPATCH_FILE" ] || return 1
  local n
  n="$(tr -d '[:space:]' < "$DISPATCH_FILE")"
  rm -f "$DISPATCH_FILE"
  if ! is_count "$n"; then
    echo "⚠️  worker-loop: ignoring $DISPATCH_FILE: '$n' is not an issue number" >&2
    return 1
  fi
  printf '%s\n' "$(( 10#$n ))"
}

# read_plan: set PLAN_PHASE and PLAN_ISSUE from this worktree's work plan.
read_plan() {
  PLAN_PHASE=""; PLAN_ISSUE=""
  if ! bash "$SCRIPT_DIR/work-plan.sh" check "$AUTOCODER_WORK_JSON"; then
    echo "⚠️  worker-loop: the work plan $AUTOCODER_WORK_JSON is unreadable or not this worktree's" >&2
    return 1
  fi
  local parsed
  parsed="$(python3 -I - "$AUTOCODER_WORK_JSON" <<'PY'
import json, sys
plan = json.load(open(sys.argv[1]))
phase = str(plan.get("phase") or "")
issue = plan.get("issue")
issue = str(issue) if isinstance(issue, int) and not isinstance(issue, bool) else ""
print(phase, issue)
PY
)" || { echo "⚠️  worker-loop: cannot parse $AUTOCODER_WORK_JSON" >&2; return 1; }
  read -r PLAN_PHASE PLAN_ISSUE <<< "$parsed"
  case "$PLAN_PHASE" in
    fix|enhance) [ -n "$PLAN_ISSUE" ] || { echo "⚠️  worker-loop: a $PLAN_PHASE plan names no issue" >&2; return 1; } ;;
    triage|regression) PLAN_ISSUE="" ;;
    *) echo "⚠️  worker-loop: unknown plan phase '$PLAN_PHASE'" >&2; return 1 ;;
  esac
}

# The heartbeat (#686). Both are no-ops on a partial script tree; neither ever fails the loop.
loop_heartbeat() { :; }
worker_error_class() { printf 'other\t\n'; }
if [ -f "$SCRIPT_DIR/worker-heartbeat-lib.sh" ]; then
  # shellcheck source=worker-heartbeat-lib.sh
  source "$SCRIPT_DIR/worker-heartbeat-lib.sh"
  loop_heartbeat() { heartbeat_write "$@" || true; }
fi
# shellcheck source=worker-error-class.sh
[ ! -f "$SCRIPT_DIR/worker-error-class.sh" ] || source "$SCRIPT_DIR/worker-error-class.sh"

# pass_error_class <exit> <log>: "<class><TAB><line>" for a failed pass, the adapter's word first.
pass_error_class() {
  local out=""
  if declare -F adapter_classify_error >/dev/null; then
    out="$(adapter_classify_error "$1" "$2" 2>/dev/null | head -n 1)" || out=""
    case "${out%%$'\t'*}" in
      auth_error|quota_exhausted|other) case "$out" in *$'\t'*) ;; *) out="$out"$'\t' ;; esac
                                        printf '%s\n' "$out"; return 0 ;;
    esac
  fi
  worker_error_class "$AGENT" "$2" || printf 'other\t\n'
}

# run_pass <phase> <issue|''>: one adapter session. Returns its exit code.
run_pass() {
  local phase="$1" issue="$2" label log rc=0 class text hb_state=working
  case "$phase" in
    fix|enhance) label="fix-$issue" ;;
    *)           label="$phase" ;;
  esac
  log="$LOG_DIR/worker-$$-${label}-$(date +%H%M%S).jsonl"
  set_status "running $phase${issue:+ #$issue}"
  echo "🔨 $(date +%H:%M:%S) $phase${issue:+ #$issue}: starting a fresh $AGENT session"
  [ "$phase" != regression ] || hb_state=testing
  loop_heartbeat "$hb_state" "issue=$issue" "agent=$AGENT" "turn_started_at=$(date +%s)"
  adapter_run "$phase" "$issue" "$log" || rc=$?
  echo "   $(date +%H:%M:%S) $phase${issue:+ #$issue}: session ended (exit $rc)"
  if [ "$rc" -eq 0 ]; then
    loop_heartbeat idle last_exit_code=0 last_error_class= last_error_text=
  else
    IFS=$'\t' read -r class text <<< "$(pass_error_class "$rc" "$log")" || true
    case "$class" in auth_error|quota_exhausted) hb_state="$class" ;; *) class=other; hb_state=idle ;; esac
    loop_heartbeat "$hb_state" "last_exit_code=$rc" "last_error_class=$class" "last_error_text=$text"
  fi
  return "$rc"
}

if ! adapter_check; then
  echo "❌ worker-loop: the $AGENT adapter cannot run here (see above)" >&2
  set_status "stopped: $AGENT unavailable"
  exit 1
fi

echo "🔄 Worker loop starting ($AGENT)"
if declare -F adapter_describe >/dev/null; then
  echo "   Agent:      $(adapter_describe)"
fi
echo "   Idle sleep: ${IDLE_SLEEP_MINUTES}m"
[ "$MAX_ITERATIONS" -gt 0 ] && echo "   Max ticks:  $MAX_ITERATIONS"
[ -n "$TARGET_ISSUE" ] && echo "   First:      #$TARGET_ISSUE"
echo "   PID:        $$"
echo "   State:      $LOOP_DIR/$AGENT-fix-loop.{stop,pause,status,dispatch}"
echo "   Logs:       $LOG_DIR"
echo ""

cleanup() { rm -f "$HANDOFF_FILE"; }
trap cleanup EXIT

set_status "starting"
ITERATION=0
BACKOFF_S=0
CAP_S=$(( IDLE_SLEEP_MINUTES * 60 ))

while true; do
  if [ -f "$STOP_FILE" ]; then
    echo "🛑 $(date +%H:%M:%S) stop file found ($STOP_FILE); ending the loop"
    rm -f "$STOP_FILE"
    break
  fi
  if [ "$MAX_ITERATIONS" -gt 0 ] && [ "$ITERATION" -ge "$MAX_ITERATIONS" ]; then
    echo "⏹  $(date +%H:%M:%S) reached --max-iterations $MAX_ITERATIONS; ending the loop"
    break
  fi
  ITERATION=$(( ITERATION + 1 ))
  rm -f "$HANDOFF_FILE"

  if [ -f "$PAUSE_FILE" ]; then
    set_status "paused"
    echo "⏸  $(date +%H:%M:%S) paused ($PAUSE_FILE); not calling the gate"
    sleep_for "$POLL_S" stop-only
    continue
  fi

  PASS_RAN=false
  PASS_RC=0
  if [ -n "$TARGET_ISSUE" ]; then
    ISSUE="$TARGET_ISSUE"; TARGET_ISSUE=""
    echo "🎯 $(date +%H:%M:%S) --issue #$ISSUE"
    PASS_RAN=true; run_pass fix "$ISSUE" || PASS_RC=$?
  elif ISSUE="$(take_dispatch)"; then
    echo "🎯 $(date +%H:%M:%S) dispatched issue #$ISSUE"
    PASS_RAN=true; run_pass fix "$ISSUE" || PASS_RC=$?
  else
    set_status "gate"
    echo "🚪 $(date +%H:%M:%S) gate tick"
    GATE_RC=0
    bash "$SCRIPT_DIR/fix-loop-gate.sh" || GATE_RC=$?
    case "$GATE_RC" in
      0)
        PASS_RAN=true
        if read_plan; then
          run_pass "$PLAN_PHASE" "$PLAN_ISSUE" || PASS_RC=$?
        else
          PASS_RC=1
        fi
        ;;
      1)
        set_status "idle"
        # The sentinel line is what worker-idle.sh reads to class a pane as idle.
        echo "IDLE_NO_WORK_AVAILABLE"
        echo "💤 $(date +%H:%M:%S) no work; sleeping ${IDLE_SLEEP_MINUTES}m"
        sleep_for "$CAP_S"
        continue
        ;;
      2)
        set_status "stopped: gate configuration error"
        echo "❌ $(date +%H:%M:%S) the gate reports a configuration error (exit 2, see above); stopping the loop" >&2
        exit 2
        ;;
      *)
        echo "⚠️  $(date +%H:%M:%S) the gate failed (exit $GATE_RC)" >&2
        PASS_RAN=true; PASS_RC="$GATE_RC"
        ;;
    esac
  fi

  # A session that ran the gate itself (the claude adapter's triage pass) may hand
  # an issue back through the handoff file: queue it as a dispatch for the next tick.
  if [ -s "$HANDOFF_FILE" ]; then
    HANDED="$(tr -d '[:space:]' < "$HANDOFF_FILE")"
    rm -f "$HANDOFF_FILE"
    if is_count "$HANDED" && [ ! -s "$DISPATCH_FILE" ]; then
      printf '%s\n' "$HANDED" > "$DISPATCH_FILE"
    fi
  fi

  if [ "$PASS_RAN" = true ] && [ "$PASS_RC" -ne 0 ]; then
    if [ "$BACKOFF_S" -eq 0 ]; then BACKOFF_S="$BACKOFF_BASE_S"; else BACKOFF_S=$(( BACKOFF_S * 2 )); fi
    [ "$BACKOFF_S" -gt "$CAP_S" ] && BACKOFF_S="$CAP_S"
    set_status "backoff ${BACKOFF_S}s after a failed pass (exit $PASS_RC)"
    echo "⏳ $(date +%H:%M:%S) the pass failed (exit $PASS_RC); backing off ${BACKOFF_S}s"
    sleep_for "$BACKOFF_S"
  else
    BACKOFF_S=0
    set_status "completed pass"
  fi
done

set_status "stopped"
echo "✅ Worker loop stopped ($AGENT)"
