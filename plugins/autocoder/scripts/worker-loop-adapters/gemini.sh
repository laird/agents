#!/bin/bash
# worker-loop-adapters/gemini.sh — the Gemini CLI adapter for worker-loop.sh (#655).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session is one headless `gemini -p`, with the flags of
# scripts/gemini-autocoder.sh: `-y` approves every tool call, because a headless
# session cannot answer a confirmation, and `--sandbox=false` lets a fix edit files,
# commit and push.
#
# Environment:
#   AUTOCODER_WORKER_MODEL  Gemini model for this worker (worker-loop.sh --model).
#                           Unset: Gemini's own default. WORKER_MODEL is not read: it
#                           usually names a Claude tier.

GEMINI_FLAGS=(--sandbox=false -y)
[ -z "${AUTOCODER_WORKER_MODEL:-}" ] || GEMINI_FLAGS+=(--model "$AUTOCODER_WORKER_MODEL")

adapter_check() {
  if ! command -v gemini >/dev/null 2>&1; then
    echo "gemini adapter: the 'gemini' CLI is not on PATH" >&2
    return 1
  fi
}

adapter_describe() {
  printf 'gemini -p, flags: %s' "${GEMINI_FLAGS[*]}"
}

# _gemini_session <log> <prompt>: one headless session, shown in the pane and kept in
# <log>. `< /dev/null`: gemini adds piped stdin to the prompt.
_gemini_session() {
  local log="$1" prompt="$2"
  echo "   ⤷ transcript: $log"
  gemini -p "$prompt" "${GEMINI_FLAGS[@]}" < /dev/null | tee "$log"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0
  case "$phase" in
    fix|enhance)
      _gemini_session "$log" "/fix $issue" || rc=$?
      # The issue is still ours, so the next tick would resume it at once. Count "no
      # work" as a failed pass, so the loop backs off before it calls the model again.
      if [ "$rc" -eq 0 ] && [ "$(grep -v '^[[:space:]]*$' "$log" | tail -n 1 | tr -d '[:space:]')" = "IDLE_NO_WORK_AVAILABLE" ]; then
        echo "gemini adapter: gemini reported no work on #$issue" >&2
        rc=1
      fi
      ;;
    triage)
      # Gemini has no /gate command, so the triage rules go in the prompt.
      _gemini_session "$log" "Triage only: do not fix or claim any issue, and do not edit code. The issues to triage are the numbers in .issues of the JSON file '${AUTOCODER_WORK_JSON:-}'. In bash, source '$SCRIPT_DIR/issue-fns.sh', then for each number N read it with: issue_get N, and give it exactly one priority with: issue_update N --add-label <P0|P1|P2|P3>, and: issue_comment N --body 'Triage: <priority>, <one-line rationale>'. P0: down, data loss, an exploit or no workaround. P1: major, blocking or a vulnerability. P2: partial impact with a workaround. P3: minor or cosmetic. Stop when all are triaged." || rc=$?
      ;;
    regression)
      _gemini_session "$log" "/full-regression-test" || rc=$?
      ;;
    *)
      echo "gemini adapter: unknown phase '$phase'" >&2
      return 2
      ;;
  esac
  return "$rc"
}
