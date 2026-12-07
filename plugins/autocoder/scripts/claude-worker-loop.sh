#!/bin/bash
# claude-worker-loop.sh — runs gate + fix in separate Claude processes so each issue
# starts with a clean context window (new process = no accumulated conversation history).
#
# The gate writes the claimed issue number to AUTOCODER_NEXT_FIX_FILE; this loop reads
# it and starts a fresh 'claude' process for the fix. Workers are visible as the tmux
# pane that runs this script, so the user can inspect, interrupt, or unstick them.
#
# Both Claude invocations run HEADLESS (`-p`). That is load-bearing: without it,
# `claude <prompt>` opens an interactive REPL that never exits, so the loop blocks
# forever on the gate and never reaches the handoff check below. The gate keeps
# ticking inside that live session, claiming and re-claiming issues that no fix
# process ever picks up — three workers wedged this way for four hours while
# looking, from the outside, exactly like workers that were busy.
#
# Headless alone would trade that failure for a silent pane, so the stream is
# rendered event-by-event through stream-render.sh and tee'd raw to a per-session
# JSONL log. A watching human sees each tool call as it happens; a post-mortem
# gets the full transcript.
#
# Usage:
#   bash claude-worker-loop.sh [--sleep MINUTES] [--model MODEL]
#
# Environment:
#   AUTOCODER_WORKER_MODEL / WORKER_MODEL
#                         Claude model for this worker (default: none, so the
#                         user's own Claude Code default applies; #283)
#   AUTOCODER_CLAUDE_PERMISSION_MODE
#                         --permission-mode for each session (default: none, so
#                         the user's settings decide; never bypass unless asked)
#   IDLE_SLEEP_MINUTES    Minutes to sleep when no work is found (default: 4)
#   ISSUE_SOURCE          Issue backend (file|github|jira|ado), passed through to Claude
#   ISSUE_DIR_PATH        Path to .issues/ directory, passed through to Claude
#   AUTOCODER_LOG_DIR     Where raw stream-json transcripts land (default: /tmp/autocoder-logs)
#   AUTOCODER_STREAM      0 to disable streaming output entirely (plain -p text)
#   AUTOCODER_METRICS     0 to skip posting per-fix cost/time metrics to the issue
#   AUTOCODER_OWNER_PID   exported as this loop's pid: the owner named in claims

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKER_MODEL="${AUTOCODER_WORKER_MODEL:-${WORKER_MODEL:-}}"
IDLE_SLEEP_MINUTES="${IDLE_SLEEP_MINUTES:-4}"
# Unique handoff file per worker process to avoid collisions in parallel swarms
HANDOFF_FILE="/tmp/autocoder-next-fix-$$.txt"
# This loop outlives every Claude session it starts, so it owns the claims those
# sessions make. Without it the gate's `claude -p` would be named, and that
# exits as soon as the gate hands the issue off (#202, claim-owner.sh).
# Unconditional: a value inherited from an enclosing session or loop would make
# sibling loops claim under one shared id.
export AUTOCODER_OWNER_PID=$$
# The gate's work plan, private to this worktree (#574). Resolved once here and
# handed to every session this loop starts, so gate and fix read the same file.
AUTOCODER_WORK_JSON="$(bash "$SCRIPT_DIR/work-plan.sh" path)"
export AUTOCODER_WORK_JSON
LOG_DIR="${AUTOCODER_LOG_DIR:-/tmp/autocoder-logs}"
STREAM="${AUTOCODER_STREAM:-1}"

while [[ $# -gt 0 ]]; do
  case $1 in
    --sleep)   IDLE_SLEEP_MINUTES="$2"; shift 2 ;;
    --model)   WORKER_MODEL="$2"; AUTOCODER_WORKER_MODEL="$2"; shift 2 ;;
    *)         shift ;;
  esac
done

# Flags from the shared lib. Unset AUTOCODER_CLAUDE_PERMISSION_MODE defaults to
# bypassPermissions so a headless worker does not stop on a tool prompt.
# shellcheck source=worker-launch-lib.sh
source "$SCRIPT_DIR/worker-launch-lib.sh"
AUTOCODER_WORKER_MODEL="$WORKER_MODEL"
claude_launch_argv worker
CLAUDE_ARGS=(${CLAUDE_LAUNCH_ARGV[@]+"${CLAUDE_LAUNCH_ARGV[@]}"})

RENDER="$SCRIPT_DIR/stream-render.sh"
POST_METRICS="$SCRIPT_DIR/post-issue-metrics.sh"
[ -x "$RENDER" ] || STREAM=0
mkdir -p "$LOG_DIR"

# Set by run_claude to the transcript it just wrote, so the caller can attribute
# that session's cost to the issue. A local would be invisible to the caller and
# a recomputed path would race the `date +%H%M%S` in the filename.
LAST_TRANSCRIPT=""

# Run one headless Claude session. $1 labels the log file; the rest is the prompt.
# stderr deliberately bypasses the renderer so a crash message reaches the pane raw.
run_claude() {
  local label="$1"; shift
  local log="$LOG_DIR/worker-$$-${label}-$(date +%H%M%S).jsonl"
  # Only the streaming branch writes a transcript. Claiming one in the plain-text
  # branch would point the metrics step at a file that does not exist.
  LAST_TRANSCRIPT=""
  # `< /dev/null` on both: the prompt is an argument, so claude has no use for
  # stdin, and without it it stalls 3s per session waiting for piped input and
  # competes with the loop for the pane's keyboard. Ctrl-C still reaches it.
  if [ "$STREAM" = "1" ]; then
    LAST_TRANSCRIPT="$log"
    echo "   ⤷ transcript: $log"
    claude -p --output-format stream-json --verbose \
      ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"} "$@" < /dev/null \
      | tee "$log" | "$RENDER" || true
  else
    claude -p ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"} "$@" < /dev/null || true
  fi
}

echo "🔄 Worker loop starting"
echo "   Model:      ${WORKER_MODEL:-(Claude Code default)}"
echo "   Flags:      ${CLAUDE_ARGS[*]:-(none: your Claude Code settings decide)}"
if [ "${#CLAUDE_ARGS[@]}" -eq 0 ]; then
  echo "   ⚠️  Headless sessions cannot answer permission prompts: a tool your settings do not"
  echo "      allow is refused. Allow what workers need (Bash, Edit, ...) in settings, or set"
  echo "      AUTOCODER_CLAUDE_PERMISSION_MODE (e.g. acceptEdits, auto, bypassPermissions)."
fi
echo "   Idle sleep: ${IDLE_SLEEP_MINUTES}m"
echo "   PID:        $$"
echo "   Handoff:    $HANDOFF_FILE"
echo "   Logs:       $LOG_DIR (streaming: $STREAM)"
echo ""

cleanup() {
  rm -f "$HANDOFF_FILE"
}
trap cleanup EXIT

while true; do
  rm -f "$HANDOFF_FILE"

  # Gate: fresh Claude process per tick. If work is found, gate writes issue# to
  # AUTOCODER_NEXT_FIX_FILE and exits 0. If idle, exits 0 without writing the file.
  echo "🚪 $(date +%H:%M:%S) gate tick"
  AUTOCODER_NEXT_FIX_FILE="$HANDOFF_FILE" \
    run_claude gate /autocoder:gate

  if [ -f "$HANDOFF_FILE" ]; then
    ISSUE_NUM=$(cat "$HANDOFF_FILE")
    rm -f "$HANDOFF_FILE"

    if [ -n "$ISSUE_NUM" ]; then
      echo ""
      echo "🔨 $(date +%H:%M:%S) Issue #$ISSUE_NUM — starting fix in fresh Claude session..."
      echo ""
      # Fix: completely separate Claude process = clean context window
      run_claude "fix-$ISSUE_NUM" "/autocoder:fix $ISSUE_NUM"
      echo ""
      echo "✅ $(date +%H:%M:%S) Fix session for issue #$ISSUE_NUM completed"

      # Attribute what that session cost to the issue, while the transcript is
      # still on disk — LOG_DIR defaults to /tmp, so this is the only moment the
      # number is reliably available. Never fatal: `|| true` keeps a metrics
      # failure (offline backend, missing python3, a fix that died before its
      # first result event) from ending a worker's loop, and `set -e` is on.
      if [ -n "$LAST_TRANSCRIPT" ] && [ -x "$POST_METRICS" ]; then
        "$POST_METRICS" "$ISSUE_NUM" --session "$LAST_TRANSCRIPT" || true
      fi
      echo ""
    fi
    # Loop immediately back to gate — no idle sleep after completing work
  else
    # No work found — sleep before next gate tick
    echo "💤 $(date +%H:%M:%S) No work — sleeping ${IDLE_SLEEP_MINUTES}m before next check..."
    sleep $((IDLE_SLEEP_MINUTES * 60))
  fi
done
