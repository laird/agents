#!/bin/bash
# worker-loop-adapters/claude.sh — the Claude Code adapter for worker-loop.sh (#653).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session runs HEADLESS (`claude -p`). That is load-bearing: without it,
# `claude <prompt>` opens an interactive REPL that never exits, so the loop blocks
# forever on one pass. (Three workers once wedged that way for four hours while
# looking, from the outside, exactly like workers that were busy.)
#
# Headless alone would leave a silent pane, so the stream is rendered
# event-by-event through stream-render.sh and tee'd raw to the pass's JSONL log.
# A watching human sees each tool call as it happens; a post-mortem gets the full
# transcript, and post-issue-metrics.sh attributes the session's cost to the issue.
#
# Environment:
#   AUTOCODER_WORKER_MODEL / WORKER_MODEL
#                         Claude model for this worker (default: none, so the
#                         user's own Claude Code default applies; #283)
#   AUTOCODER_CLAUDE_PERMISSION_MODE
#                         --permission-mode for each session (unset: bypassPermissions,
#                         so a headless worker does not stop on a tool prompt; empty:
#                         pass none and let the user's settings decide)
#   AUTOCODER_STREAM      0 to disable streaming output entirely (plain -p text)
#   AUTOCODER_METRICS     0 to skip posting per-fix cost/time metrics to the issue
#   ISSUE_SOURCE, ISSUE_DIR_PATH  passed through to Claude

_CLAUDE_ADAPTER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../worker-launch-lib.sh
source "$_CLAUDE_ADAPTER_DIR/worker-launch-lib.sh"
claude_launch_argv worker
CLAUDE_ARGS=(${CLAUDE_LAUNCH_ARGV[@]+"${CLAUDE_LAUNCH_ARGV[@]}"})
CLAUDE_RENDER="$_CLAUDE_ADAPTER_DIR/stream-render.sh"
CLAUDE_POST_METRICS="$_CLAUDE_ADAPTER_DIR/post-issue-metrics.sh"
CLAUDE_STREAM="${AUTOCODER_STREAM:-1}"
[ -x "$CLAUDE_RENDER" ] || CLAUDE_STREAM=0

adapter_check() {
  if ! command -v claude >/dev/null 2>&1; then
    echo "claude adapter: the 'claude' CLI is not on PATH" >&2
    return 1
  fi
}

adapter_describe() {
  local model="${AUTOCODER_WORKER_MODEL:-${WORKER_MODEL:-}}"
  printf 'claude -p, model %s, flags: %s' "${model:-(Claude Code default)}" \
    "${CLAUDE_ARGS[*]:-(none: your Claude Code settings decide; headless sessions cannot answer permission prompts)}"
}

# _claude_session <log> <prompt>: one headless session. With streaming on, the raw
# stream goes to <log>; CLAUDE_TRANSCRIPT names it afterwards (empty without one).
# stderr bypasses the renderer so a crash message reaches the pane raw.
# `< /dev/null`: the prompt is an argument, so claude has no use for stdin; without
# it, claude stalls 3 s per session waiting for piped input. Ctrl-C still reaches it.
_claude_session() {
  local log="$1" prompt="$2" rc=0
  CLAUDE_TRANSCRIPT=""
  if [ "$CLAUDE_STREAM" = "1" ]; then
    CLAUDE_TRANSCRIPT="$log"
    echo "   ⤷ transcript: $log"
    claude -p --output-format stream-json --verbose \
      ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"} "$prompt" < /dev/null \
      | tee "$log" | "$CLAUDE_RENDER" || rc=$?
  else
    claude -p ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"} "$prompt" < /dev/null || rc=$?
  fi
  return "$rc"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0
  case "$phase" in
    fix|enhance)
      _claude_session "$log" "/autocoder:fix $issue" || rc=$?
      # Attribute the session's cost to the issue while the transcript is still on
      # disk. Never fatal: a metrics failure must not count as a failed pass.
      if [ "${AUTOCODER_METRICS:-1}" != 0 ] && [ -n "$CLAUDE_TRANSCRIPT" ] && [ -x "$CLAUDE_POST_METRICS" ]; then
        "$CLAUDE_POST_METRICS" "$issue" --session "$CLAUDE_TRANSCRIPT" || true
      fi
      ;;
    triage)
      # /autocoder:gate carries the triage matrix. It re-runs the gate, and should
      # that claim an issue instead, it writes the number to AUTOCODER_NEXT_FIX_FILE
      # and the loop runs it on the next tick.
      _claude_session "$log" "/autocoder:gate" || rc=$?
      ;;
    regression)
      _claude_session "$log" "/autocoder:full-regression-test" || rc=$?
      ;;
    *)
      echo "claude adapter: unknown phase '$phase'" >&2
      return 2
      ;;
  esac
  return "$rc"
}
