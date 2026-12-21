#!/bin/bash
# worker-loop-adapters/droid.sh — the Factory Droid adapter for worker-loop.sh (#656).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session is one headless `droid exec`, with the flags of
# scripts/droid-autocoder.sh. droid exec is read-only by default and cannot ask for
# permission, so a fix pass needs an autonomy level to edit, commit and push:
# --auto high (docs/DROID.md). Nothing here passes --skip-permissions-unsafe.
#
# Environment:
#   AUTOCODER_DROID_FLAGS   replaces the default flags (split on whitespace, no
#                           globbing); empty passes none, for droid's own default (#286)
#   AUTOCODER_WORKER_MODEL  Droid model for this worker (worker-loop.sh --model).
#                           Unset: Droid's own default. WORKER_MODEL is not read: it
#                           usually names a Claude tier.

read -r -a DROID_FLAGS <<< "${AUTOCODER_DROID_FLAGS---auto high}"
[ -z "${AUTOCODER_WORKER_MODEL:-}" ] || DROID_FLAGS+=(--model "$AUTOCODER_WORKER_MODEL")

adapter_check() {
  if ! command -v droid >/dev/null 2>&1; then
    echo "droid adapter: the 'droid' CLI is not on PATH" >&2
    return 1
  fi
}

adapter_describe() {
  printf 'droid exec, flags: %s' "${DROID_FLAGS[*]:-(none: droid decides)}"
}

# _droid_session <log> <prompt>: one headless session, shown in the pane and kept in
# <log>. `< /dev/null`: the prompt is an argument, so stdin has no use.
_droid_session() {
  local log="$1" prompt="$2"
  echo "   ⤷ transcript: $log"
  droid exec ${DROID_FLAGS[@]+"${DROID_FLAGS[@]}"} "$prompt" < /dev/null | tee "$log"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3" rc=0
  case "$phase" in
    fix|enhance)
      _droid_session "$log" "/fix $issue" || rc=$?
      # The issue is still ours, so the next tick would resume it at once. Count "no
      # work" as a failed pass, so the loop backs off before it calls the model again.
      if [ "$rc" -eq 0 ] && [ "$(grep -v '^[[:space:]]*$' "$log" | tail -n 1 | tr -d '[:space:]')" = "IDLE_NO_WORK_AVAILABLE" ]; then
        echo "droid adapter: droid reported no work on #$issue" >&2
        rc=1
      fi
      ;;
    triage)
      # The Droid plugin has no /gate command, so the triage rules go in the prompt.
      _droid_session "$log" "Triage only: do not fix or claim any issue, and do not edit code. The issues to triage are the numbers in .issues of the JSON file '${AUTOCODER_WORK_JSON:-}'. In bash, source '$SCRIPT_DIR/issue-fns.sh', then for each number N read it with: issue_get N, and give it exactly one priority with: issue_update N --add-label <P0|P1|P2|P3>, and: issue_comment N --body 'Triage: <priority>, <one-line rationale>'. P0: down, data loss, an exploit or no workaround. P1: major, blocking or a vulnerability. P2: partial impact with a workaround. P3: minor or cosmetic. Stop when all are triaged." || rc=$?
      ;;
    regression)
      _droid_session "$log" "/full-regression-test" || rc=$?
      ;;
    *)
      echo "droid adapter: unknown phase '$phase'" >&2
      return 2
      ;;
  esac
  return "$rc"
}
