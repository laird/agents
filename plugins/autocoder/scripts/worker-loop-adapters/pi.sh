#!/bin/bash
# worker-loop-adapters/pi.sh — the Pi adapter for worker-loop.sh (#656).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session is one headless `pi -p -a`, as in scripts/pi-autocoder.sh. `-a` is
# load-bearing: without it Pi silently ignores the project's .pi/prompts, and "/fix 42"
# reaches the model as those literal characters. Pi has no permission prompts.
#
# The same happens with no /fix template at all: no error, just a model asked nothing
# useful, again on every tick. So adapter_check looks for one, loads the copy shipped
# with these scripts when the project and the user have none, and refuses without it.
#
# Environment:
#   PI_BIN                  the CLI to run (default: pi)
#   PI_ARGS                 extra flags, split on whitespace (--provider, --thinking, ...)
#   PI_CODING_AGENT_DIR     Pi's own config directory (default: ~/.pi/agent)
#   AUTOCODER_WORKER_MODEL  Pi model for this worker (worker-loop.sh --model). Unset:
#                           Pi's own default. WORKER_MODEL is not read: it usually names
#                           a Claude tier.

_PI_ADAPTER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PI_BIN="${PI_BIN:-pi}"
read -r -a PI_FLAGS <<< "${PI_ARGS:-}"
[ -z "${AUTOCODER_WORKER_MODEL:-}" ] || PI_FLAGS+=(--model "$AUTOCODER_WORKER_MODEL")

adapter_check() {
  local root f
  if ! command -v "$PI_BIN" >/dev/null 2>&1; then
    echo "pi adapter: the '$PI_BIN' CLI is not on PATH" >&2
    return 1
  fi
  case " ${PI_FLAGS[*]:-} " in *" --prompt-template "*) return 0 ;; esac
  root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  for f in "$root/.pi/prompts/fix.md" "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/prompts/fix.md"; do
    [ ! -f "$f" ] || return 0
  done
  # Shipped copies: the Pi package (.pi/scripts/worker-loop-adapters), then a checkout.
  for f in "$_PI_ADAPTER_DIR/../../prompts/fix.md" "$_PI_ADAPTER_DIR/../../../../.pi/prompts/fix.md"; do
    if [ -f "$f" ]; then PI_FLAGS+=(--prompt-template "$f"); return 0; fi
  done
  echo "pi adapter: no /fix prompt template: copy this repo's .pi/prompts into the project, or name one with PI_ARGS='--prompt-template <file>'" >&2
  return 1
}

adapter_describe() {
  printf '%s -p -a, flags: %s' "$PI_BIN" "${PI_FLAGS[*]:-(none)}"
}

# _pi_session <log> <prompt>: one headless session, shown in the pane and kept in
# <log>. `< /dev/null`: pi adds piped stdin to the prompt.
_pi_session() {
  local log="$1" prompt="$2"
  echo "   ⤷ transcript: $log"
  "$PI_BIN" -p -a ${PI_FLAGS[@]+"${PI_FLAGS[@]}"} "$prompt" < /dev/null | tee "$log"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0
  case "$phase" in
    fix|enhance)
      _pi_session "$log" "/fix $issue" || rc=$?
      # The issue is still ours, so the next tick would resume it at once. Count "no
      # work" as a failed pass, so the loop backs off before it calls the model again.
      if [ "$rc" -eq 0 ] && [ "$(grep -v '^[[:space:]]*$' "$log" | tail -n 1 | tr -d '[:space:]')" = "IDLE_NO_WORK_AVAILABLE" ]; then
        echo "pi adapter: pi reported no work on #$issue" >&2
        rc=1
      fi
      ;;
    # Pi ships no /gate or /full-regression-test template, so these say what to do.
    triage)
      _pi_session "$log" "Triage only: do not fix or claim any issue, and do not edit code. The issues to triage are the numbers in .issues of the JSON file '${AUTOCODER_WORK_JSON:-}'. In bash, source '$SCRIPT_DIR/issue-fns.sh', then for each number N read it with: issue_get N, and give it exactly one priority with: issue_update N --add-label <P0|P1|P2|P3>, and: issue_comment N --body 'Triage: <priority>, <one-line rationale>'. P0: down, data loss, an exploit or no workaround. P1: major, blocking or a vulnerability. P2: partial impact with a workaround. P3: minor or cosmetic. Stop when all are triaged." || rc=$?
      ;;
    regression)
      _pi_session "$log" "Regression run only: do not fix any issue. Run: bash '$SCRIPT_DIR/regression-test.sh', and read its report. File one issue for each distinct failure that has none yet: in bash, source '$SCRIPT_DIR/issue-fns.sh', then use issue_create with a priority label (P0 to P3)." || rc=$?
      ;;
    *)
      echo "pi adapter: unknown phase '$phase'" >&2
      return 2
      ;;
  esac
  return "$rc"
}
