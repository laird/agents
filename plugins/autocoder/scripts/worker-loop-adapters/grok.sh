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
#   AUTOCODER_STREAM             0 for plain text output (the transcript is then plain too)
#   AUTOCODER_CTX_WINDOW         context window for the pane's `ctx NN%` (default 256000,
#                                what Grok lists for its 4.x models)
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

# _grok_has_command <log> <name>: false when the session did not know /<name>, as
# when the autocoder plugin is not installed or not enabled. Grok answers "Unknown
# command" and exits 0 with no model call, which the loop would take for a finished
# pass and repeat at once, for ever. The stream's init line lists the commands.
_grok_has_command() {
  local log="$1" name="$2" known
  if [ "$GROK_STREAM" = "1" ] && command -v jq >/dev/null 2>&1; then
    known="$(jq -nRr --arg name "$name" 'first(inputs | fromjson? | select(.type == "system" and .subtype == "init"))
      | (.slash_commands // [$name]) | index($name) != null' "$log" 2>/dev/null)" || return 0
    [ "$known" != "false" ]
  else
    ! head -n 1 "$log" | grep -q '^Unknown command: /'
  fi
}

# _grok_session <log> <prompt>: one headless session; its output is kept in <log>.
# The prompt comes right after -p: a word after another flag can be read as a grok
# subcommand. `< /dev/null`: the prompt is an argument, so stdin has no use.
_grok_session() {
  local log="$1" prompt="$2" name rc=0
  echo "   ⤷ transcript: $log"
  if [ "$GROK_STREAM" = "1" ]; then
    grok -p "$prompt" "${GROK_ARGS[@]}" --output-format streaming-messages-json < /dev/null \
      | tee "$log" | AUTOCODER_CTX_WINDOW="${AUTOCODER_CTX_WINDOW:-256000}" "$GROK_RENDER" || rc=$?
  else
    grok -p "$prompt" "${GROK_ARGS[@]}" < /dev/null | tee "$log" || rc=$?
  fi
  name="${prompt%% *}"; name="${name#/}"
  if ! _grok_has_command "$log" "$name"; then
    echo "grok adapter: this Grok session has no /$name command, so nothing ran. Install and enable the autocoder plugin (docs/GROK.md); 'grok inspect' lists the commands." >&2
    GROK_NO_COMMAND=1
    return 1
  fi
  return "$rc"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0 GROK_NO_COMMAND=0
  case "$phase" in
    fix|enhance)
      _grok_session "$log" "/fix $issue" || rc=$?
      # Never fatal: a metrics failure must not count as a failed pass.
      if [ "${AUTOCODER_METRICS:-1}" != 0 ] && [ "$GROK_STREAM" = 1 ] && [ "$GROK_NO_COMMAND" = 0 ] \
         && [ -x "$GROK_POST_METRICS" ]; then
        "$GROK_POST_METRICS" "$issue" --session "$log" || true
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
