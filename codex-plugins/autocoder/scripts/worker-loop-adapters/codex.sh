#!/bin/bash
# worker-loop-adapters/codex.sh — the Codex CLI adapter for worker-loop.sh (#654).
# Sourced by worker-loop.sh; see the adapter contract in that file's header.
#
# Every session is one `codex exec` with the flags of scripts/codex-autocoder.sh
# (agent_codex_exec_flags in agent-git-dir-fns.sh): approval policy never, the
# workspace-write sandbox, and --add-dir for the git dirs a linked worktree keeps
# outside it.
#
# The claim runs here, in shell, before Codex starts. It is claim-issue.sh, not the
# start-issue-work.sh of codex-autocoder.sh: by now the gate has already claimed the
# issue, and start-issue-work.sh refuses an issue that is already `working`.
# claim-issue.sh takes over the gate's claim, resumes this worktree's own, and still
# refuses a rival's. A refusal is a failed pass, and Codex is not started.
#
# The issue's body and comments are fetched here too, into <log>.issue.md, and the
# prompt names that file: the default sandbox has no network, so Codex may be unable
# to ask the tracker itself.
#
# Environment:
#   AUTOCODER_CODEX_FLAGS  replaces the default `codex exec` flags; empty passes none,
#                          so ~/.codex/config.toml decides (docs/CODEX.md)
#   AUTOCODER_WORKER_MODEL Codex model for this worker (worker-loop.sh --model).
#                          Unset: Codex's own default. WORKER_MODEL is not read: it
#                          usually names a Claude tier.

_CODEX_ADAPTER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../agent-git-dir-fns.sh
source "$_CODEX_ADAPTER_DIR/agent-git-dir-fns.sh"

# _codex_flags: fill CODEX_GLOBAL_FLAGS and CODEX_FLAGS for this worktree.
_codex_flags() {
  CODEX_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  agent_codex_exec_flags "$CODEX_ROOT"
  [ -z "${AUTOCODER_WORKER_MODEL:-}" ] || CODEX_FLAGS+=(--model "$AUTOCODER_WORKER_MODEL")
}

adapter_check() {
  if ! command -v codex >/dev/null 2>&1; then
    echo "codex adapter: the 'codex' CLI is not on PATH" >&2
    return 1
  fi
  if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
    echo "codex adapter: must be run inside a git repository" >&2
    return 1
  fi
}

adapter_describe() {
  _codex_flags || return 0
  printf 'codex %s' "${CODEX_GLOBAL_FLAGS[*]:+${CODEX_GLOBAL_FLAGS[*]} }exec ${CODEX_FLAGS[*]:-(no flags: ~/.codex/config.toml decides)}"
}

# _codex_session <log> <prompt>: one headless session. The pane and <log> get
# everything; CODEX_LAST gets stdout alone, which is Codex's final message. (Its
# progress, prompt included, goes to stderr, so searching the whole log for the idle
# sentinel would find the prompt's own copy.)
# `< /dev/null`: codex exec appends piped stdin to the prompt.
_codex_session() {
  local log="$1" prompt="$2" out rc=0
  CODEX_LAST=""
  _codex_flags || return 1
  out="$(mktemp "${TMPDIR:-/tmp}/codex-last.XXXXXX")" || return 1
  echo "   ⤷ transcript: $log"
  { codex ${CODEX_GLOBAL_FLAGS[@]+"${CODEX_GLOBAL_FLAGS[@]}"} exec ${CODEX_FLAGS[@]+"${CODEX_FLAGS[@]}"} \
      -C "$CODEX_ROOT" "$prompt" < /dev/null 2>&3 | tee "$out"; } 3>&1 | tee "$log" || rc=$?
  CODEX_LAST="$(cat "$out")"
  rm -f "$out"
  return "$rc"
}

# _codex_prompt <scope line...>: the scope between the shared opening and rules.
_codex_prompt() {
  printf '%s\n' \
    "Use the repository's Codex autocoder workflow for exactly one pass." \
    "" \
    "Start by reading:" \
    "- AGENTS.md" \
    "- skills/autocoder/SKILL.md" \
    "- skills/autocoder/references/workflow-map.md" \
    "- skills/autocoder/references/command-mapping.md" \
    "" \
    "Use Claude plugin docs only as legacy reference material. Do not rely on Claude-only runtime features like slash commands, hooks, or /loop." \
    "" \
    "$@" \
    "- Log significant work with scripts/append-to-history.sh." \
    "- Stop after this one unit of work and summarize the outcome."
}

_codex_fix_prompt() {  # <issue> <branch> <integration branch> <spec file> <scope note>
  local issue="$1" branch="$2" integration="$3" spec="$4" note="$5"
  _codex_prompt \
    "Work issue #$issue specifically. Its title, body and comments are in the file '$spec'. Read all of it first; a later comment overrides the body.${note:+ $note}" \
    "" \
    "Execution requirements:" \
    "- The issue is already claimed for you and you are on its branch, $branch. Verify the branch before editing. Do not claim it again and do not switch to another issue." \
    "- Use existing repo scripts where appropriate, especially plugins/autocoder/scripts/regression-test.sh and scripts/append-to-history.sh." \
    "- If you make code changes, run the most relevant tests you can without weakening repo standards." \
    "- If you make code changes, create a git commit with a concise message after tests pass." \
    "- To land the work, run: bash '$_CODEX_ADAPTER_DIR/merge-to-integration.sh' --feature '$branch' --issue $issue --integration '$integration' --test-cmd '<the repo regression test command>'. Do not open a pull request." \
    "- That helper is worktree-safe: it merges origin/$integration into your feature branch, re-runs tests on the combined tree, and pushes to origin/$integration with retry. Do NOT merge into or push the per-worktree branch (main-wt-N): that strands work off $integration." \
    "- If a human has to decide something before the issue can be worked, run: bash '$_CODEX_ADAPTER_DIR/add-blocking-label.sh' $issue <needs-clarification|needs-design|needs-approval|too-complex> '<reason>'. It also releases the claim." \
    "- If you cannot make progress on the issue for any other reason, the final line of your response must be exactly: IDLE_NO_WORK_AVAILABLE"
}

_codex_fix() {  # <issue> <log>
  local issue="$1" log="$2" env_file spec rc=0 note=""
  local CLAIM_STATUS="" ISSUE_NUM="" ISSUE_TITLE="" ISSUE_BODY="" ISSUE_PRIORITY=""
  local RESUMING="" FIX_BRANCH="" PARENT_BRANCH="" INTEGRATION_BRANCH="${INTEGRATION_BRANCH:-}"
  env_file="$(mktemp "${TMPDIR:-/tmp}/codex-claim.XXXXXX")" || return 1
  INTEGRATION_BRANCH="$INTEGRATION_BRANCH" bash "$_CODEX_ADAPTER_DIR/claim-issue.sh" --out "$env_file" "$issue" || rc=$?
  # shellcheck source=/dev/null
  source "$env_file"   # NAME=value lines quoted with printf %q by claim-issue.sh
  rm -f "$env_file"
  case "$CLAIM_STATUS" in
    claimed)
      [ "$RESUMING" != true ] || note="This claim may be resumed work: read git log origin/$INTEGRATION_BRANCH..HEAD and do not redo what is finished." ;;
    conflict)
      note="The worktree is in the middle of a rebase of $FIX_BRANCH onto origin/$INTEGRATION_BRANCH that has conflicts. Resolve them first, keeping both sides' behaviour, run git rebase --continue, and re-run the tests. Then finish what is left of the issue." ;;
    closed)
      return 0 ;;   # claim-issue.sh said so; there is nothing to run
    *)
      echo "codex adapter: issue #$issue was not claimed (see above); not starting codex" >&2
      [ "$rc" -ne 0 ] || rc=1
      return "$rc" ;;
  esac
  spec="$log.issue.md"
  if ! { printf 'Issue #%s: %s\n\n' "$issue" "$ISSUE_TITLE" && bash "$_CODEX_ADAPTER_DIR/issue-spec.sh" "$issue"; } > "$spec"; then
    echo "codex adapter: could not read issue #$issue and its comments; not starting codex" >&2
    return 1
  fi
  rc=0
  _codex_session "$log" "$(_codex_fix_prompt "$issue" "$FIX_BRANCH" "$INTEGRATION_BRANCH" "$spec" "$note")" || rc=$?
  # The issue is still ours, so the next tick resumes it at once. Count "I could not
  # progress" as a failed pass, so the loop backs off instead of calling the model
  # again and again. Only the last non-blank line counts, as the prompt asks; white
  # space around it (a trailing space, a CR) does not matter.
  if [ "$rc" -eq 0 ] && printf '%s\n' "$CODEX_LAST" | tr -d '\r' | awk 'NF { l = $0 } END { print l }' \
       | grep -qE '^[[:space:]]*IDLE_NO_WORK_AVAILABLE[[:space:]]*$'; then
    echo "codex adapter: codex made no progress on #$issue" >&2
    rc=1
  fi
  return "$rc"
}

adapter_run() {
  local phase="$1" issue="$2" log="$3"
  case "$phase" in
    fix|enhance)
      _codex_fix "$issue" "$log" ;;
    triage)
      _codex_session "$log" "$(_codex_prompt \
        "Triage only. The issues to triage are the numbers in .issues of the JSON file '${AUTOCODER_WORK_JSON:-}'. Do not fix or claim any issue, and do not edit code." \
        "" \
        "Execution requirements:" \
        "- Use the issue functions: source '$_CODEX_ADAPTER_DIR/issue-fns.sh', then issue_get N, issue_update N --add-label <P0|P1|P2|P3> and issue_comment N --body 'Triage: <priority>, <one-line rationale>'." \
        "- Give every listed issue exactly one priority: P0 down, data loss, exploit or no workaround; P1 major, blocking or a vulnerability; P2 partial impact with a workaround; P3 minor or cosmetic.")" ;;
    regression)
      _codex_session "$log" "$(_codex_prompt \
        "Regression run only. Do not fix any issue in this pass." \
        "" \
        "Execution requirements:" \
        "- Run: bash '$_CODEX_ADAPTER_DIR/regression-test.sh', and read its report." \
        "- File one issue per distinct failure that has none yet: source '$_CODEX_ADAPTER_DIR/issue-fns.sh', then issue_create with a priority label.")" ;;
    *)
      echo "codex adapter: unknown phase '$phase'" >&2
      return 2 ;;
  esac
}
