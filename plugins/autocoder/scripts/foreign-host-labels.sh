#!/usr/bin/env bash
# foreign-host-labels.sh — the labels that mark an issue as another host's (#611).
#
# A consumer running swarms on two hosts labels an issue for the host that must
# do it (e.g. `host:mac`, for work that needs that host's credentials or
# hardware). This host lists the OTHER hosts' labels in `.autocoder.json`:
#
#   { "claims": { "foreignHostLabels": ["host:mac"] } }
#
# An issue carrying any of them is never a candidate for this host's pick
# (fix-loop-gate.sh, claim-issue.sh) and a dispatch to it is refused by name
# (dispatch-issue.sh, and the gate's dispatch_take). The train's `anyLabels`
# (the host labels whose READYs this host's queue admits) is its inverse, so
# both are configured from the same host names. Default empty: a single-host
# consumer changes nothing.
#
# Usage: foreign-host-labels.sh [CONFIG]
#   Prints the list as a compact JSON array of strings (`[]` when unset).
#   CONFIG defaults to the main worktree's .autocoder.json, the file the gate
#   reads its `train` and `tiers` settings from. A missing or unreadable file
#   is `[]`; a value that is not a list of strings is `[]` with a warning on
#   stderr. Always exits 0, so a caller can use the output as is.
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
  ((.claims // {}) | if type == "object" then .foreignHostLabels else null end) as $v
  | if $v == null then []
    elif ($v | type) == "array" and all($v[]; type == "string") then [$v[] | select(length > 0)] | unique
    else "invalid" end
' "$CONFIG" 2>/dev/null)" || out=""

case "$out" in
  '"invalid"')
    echo "foreign-host-labels: claims.foreignHostLabels in $CONFIG is not a list of label names; ignoring it" >&2
    echo '[]' ;;
  '['*) echo "$out" ;;
  *) echo '[]' ;;
esac
exit 0
