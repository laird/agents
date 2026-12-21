#!/bin/bash
# worker-loop-adapters/grok.sh — the Grok CLI adapter for worker-loop.sh (#657).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session is one headless `grok -p`. Grok installs this repo's Claude plugin
# (docs/GROK.md), so the prompts are the same commands under their bare names: /fix,
# not /autocoder:fix.
#
# Flags, checked against grok 1.0.116 (`grok --help` and its headless-mode guide):
#   -p <prompt>            one prompt, then exit
#   --trust                trust this folder, so its hooks, instructions and MCP servers
#                          load. Accepted, though --help does not list it.
#   --always-approve       run tools without asking; a headless run cannot answer, and
#                          without it a call that needs approval is refused (exit 0)
#   --output-format streaming-messages-json
#                          the event format stream-render.sh and post-issue-metrics.sh
#                          read; one JSON object per line
#   --background-wait-timeout <s>
#                          how long grok waits after its last turn for background work.
#                          Its default of 600 s stops a longer test suite and fails the run.
#   -m <model>             only when AUTOCODER_WORKER_MODEL is set
# --trust and --always-approve are what worker-launch-lib.sh passes to an interactive
# Grok. No --sandbox is passed there or here: the user's Grok configuration decides.
#
# Environment:
#   AUTOCODER_WORKER_MODEL       Grok model for this worker (worker-loop.sh --model).
#                                Unset: Grok's own default. WORKER_MODEL is not read:
#                                it usually names a Claude tier.
#   AUTOCODER_GROK_BACKGROUND_S  seconds for --background-wait-timeout (default 7200)
#   AUTOCODER_STREAM             0 for plain text output and no transcript
#   AUTOCODER_METRICS            0 to skip posting per-fix cost/time metrics to the issue

_GROK_ADAPTER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GROK_RENDER="$_GROK_ADAPTER_DIR/stream-render.sh"
GROK_POST_METRICS="$_GROK_ADAPTER_DIR/post-issue-metrics.sh"
GROK_STREAM="${AUTOCODER_STREAM:-1}"
[ -x "$GROK_RENDER" ] || GROK_STREAM=0
GROK_ARGS=(--trust --always-approve --background-wait-timeout "${AUTOCODER_GROK_BACKGROUND_S:-7200}")
[ -z "${AUTOCODER_WORKER_MODEL:-}" ] || GROK_ARGS+=(-m "$AUTOCODER_WORKER_MODEL")

adapter_check() {
  if ! command -v grok >/dev/null 2>&1; then
    echo "grok adapter: the 'grok' CLI is not on PATH" >&2
    return 1
  fi
}

adapter_describe() {
  printf 'grok -p, model %s, flags: %s' "${AUTOCODER_WORKER_MODEL:-(Grok default)}" "${GROK_ARGS[*]}"
}

# _grok_session <log> <prompt>: one headless session. With streaming on, the raw
# stream goes to <log>; GROK_TRANSCRIPT names it afterwards (empty without one).
# The prompt comes right after -p: a word after another flag can be read as a grok
# subcommand. `< /dev/null`: the prompt is an argument, so stdin has no use.
_grok_session() {
  local log="$1" prompt="$2" rc=0
  GROK_TRANSCRIPT=""
  if [ "$GROK_STREAM" = "1" ]; then
    GROK_TRANSCRIPT="$log"
    echo "   ⤷ transcript: $log"
    grok -p "$prompt" "${GROK_ARGS[@]}" --output-format streaming-messages-json < /dev/null \
      | tee "$log" | "$GROK_RENDER" || rc=$?
  else
    grok -p "$prompt" "${GROK_ARGS[@]}" < /dev/null || rc=$?
  fi
  return "$rc"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0
  case "$phase" in
    fix|enhance)
      _grok_session "$log" "/fix $issue" || rc=$?
      # Never fatal: a metrics failure must not count as a failed pass.
      if [ "${AUTOCODER_METRICS:-1}" != 0 ] && [ -n "$GROK_TRANSCRIPT" ] && [ -x "$GROK_POST_METRICS" ]; then
        "$GROK_POST_METRICS" "$issue" --session "$GROK_TRANSCRIPT" || true
      fi
      ;;
    # /gate carries the triage matrix; an issue it claims instead comes back through
    # AUTOCODER_NEXT_FIX_FILE, and the loop runs it on the next tick.
    triage)     _grok_session "$log" "/gate" || rc=$? ;;
    regression) _grok_session "$log" "/full-regression-test" || rc=$? ;;
    *)
      echo "grok adapter: unknown phase '$phase'" >&2
      return 2
      ;;
  esac
  return "$rc"
}
