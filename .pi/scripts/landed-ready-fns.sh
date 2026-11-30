#!/usr/bin/env bash
# landed-ready-fns.sh — keep the pickers off an issue whose READY already landed (#456).
#
# A manager-run hotfix lane lands a worker's branch without `--own-issue`, and the issue
# stays open until CI is green at the fix tip, carrying `ready-for-review` + `hotfix` and no
# lock label. fix-loop-gate.sh and claim-issue.sh call landed_ready_reason before claiming a
# candidate; landed-ready.py decides.
#
# Only a candidate carrying a ready label (`train.readyLabels`, default `ready-for-review`)
# or a lane label (`train.laneLabels`, default `hotfix`) is checked, so an ordinary issue
# costs no tracker read. The labels come from the main worktree's .autocoder.json whether
# or not it has a `train` section.
#
#   landed_ready_reason <issue> <issue-list-json-file>
#     exit 0, reason on stdout: skip it (a landed READY);
#     exit 1: claim as usual (not a landed READY, or the check could not run: fails open).
#
# Needs issue_get (issue-fns.sh). INTEGRATION_BRANCH, when set, names the integration branch.

_LANDED_READY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

landed_ready_reason() {
  local n="$1" list="$2" cfg main triggers rc=0 reason
  [ -f "$list" ] || return 1
  main="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
  cfg="${main:-.}/.autocoder.json"
  triggers="$(jq -c '(.train // {}) as $t | if ($t | type) != "object" then {} else $t end
    | ([.readyLabels[]? | strings] | if length > 0 then . else ["ready-for-review"] end)
    + ([.laneLabels[]? | strings] | if length > 0 then . else ["hotfix"] end)' "$cfg" 2>/dev/null)"
  [ -n "$triggers" ] || triggers='["ready-for-review","hotfix"]'
  jq -e --argjson n "$n" --argjson t "$triggers" \
    '[.[] | select(.number == $n) | .labels[]? | (.name? // .)] | any(. as $l | $t | index($l) != null)' \
    "$list" >/dev/null 2>&1 || return 1
  reason="$(issue_get "$n" 2>/dev/null | python3 "${_LANDED_READY_DIR}/landed-ready.py" \
    ${INTEGRATION_BRANCH:+--integration "$INTEGRATION_BRANCH"})" || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$reason" ] || return 1
  printf '%s\n' "$reason"
}
