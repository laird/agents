#!/usr/bin/env bash
# extra-blocking-labels.sh — a consumer's own blocking labels (#706).
#
# The fix loop's built-in blocking labels (`needs-approval`, `needs-design`, ...)
# keep an issue out of every claim. A consumer that marks issues with its own
# label for "waits on a named person" (a merge in a repository the swarm may not
# write, a credential, a decision) names it in `.autocoder.json`:
#
#   { "claims": { "extraBlockingLabels": ["waits-on-operator"] } }
#
# An issue carrying one is treated exactly like one carrying `needs-approval`:
# never a candidate for fix-loop-gate.sh's or claim-issue.sh's pick, left out of
# the GitHub backend's claimable queue (issues-gh.sh), and a dispatch to it is
# refused by name (dispatch-issue.sh, and the gate's dispatch_take). Autocoder
# never removes such a label; whoever set it clears it. Default empty: nothing
# changes.
#
# Usage: extra-blocking-labels.sh [CONFIG]
#   Prints the list as a compact JSON array of strings (`[]` when unset).
#   CONFIG defaults to the main worktree's .autocoder.json, the file the gate
#   reads its `claims`, `train` and `tiers` settings from. A missing or
#   unreadable file is `[]`; a value that is not a list of strings is `[]` with
#   a warning on stderr. Always exits 0, so a caller can use the output as is.
set -uo pipefail

CONFIG="${1:-}"
if [ -z "$CONFIG" ]; then
  main_wt="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" || main_wt=""
  CONFIG="${main_wt:-.}/.autocoder.json"
fi

if [ ! -r "$CONFIG" ]; then
  echo '[]'
  exit 0
fi

out="$(jq -c '
  ((.claims // {}) | if type == "object" then .extraBlockingLabels else null end) as $v
  | if $v == null then []
    elif ($v | type) == "array" and all($v[]; type == "string") then [$v[] | select(length > 0)] | unique
    else "invalid" end
' "$CONFIG" 2>/dev/null)" || out=""

case "$out" in
  '"invalid"')
    echo "extra-blocking-labels: claims.extraBlockingLabels in $CONFIG is not a list of label names; ignoring it" >&2
    echo '[]' ;;
  '['*) echo "$out" ;;
  *) echo '[]' ;;
esac
exit 0
