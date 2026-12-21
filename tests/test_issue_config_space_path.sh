#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# A project whose path contains a space still finds its .autocoder.json (#649).
# issue-config.sh and issue-approval-lib.sh read the main worktree from
# `git worktree list --porcelain`; splitting that line on spaces cut the path
# short, so a linked worktree of such a project reported "No issue source
# configured" and no worker there could claim.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "PASS  $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL  $1" >&2; FAIL=$((FAIL+1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
unset ISSUE_SOURCE ISSUE_DIR_PATH ISSUE_BACKEND AUTOCODER_CONFIG

MAIN="$TMP/main project"
git init -q -b master "$MAIN"
git -C "$MAIN" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$TMP/issues dir"
printf '{"issueSource": "file", "issueDir": "%s", "requiredLabel": "swarm"}\n' "$TMP/issues dir" > "$MAIN/.autocoder.json"
git -C "$MAIN" worktree add -q "$TMP/main project-wt-1" -b wt1

OUT=$(cd "$TMP/main project-wt-1" && bash -c 'source "$1/issue-config.sh" </dev/null >/dev/null; printf "%s|%s" "$ISSUE_SOURCE" "$ISSUE_DIR_PATH"' _ "$SCRIPT_DIR" 2>&1)
[ "$OUT" = "file|$TMP/issues dir" ] \
  && ok "issue-config.sh reads the config of a main worktree whose path has a space" \
  || bad "issue-config.sh in a spaced path: got '$OUT'"

OUT=$(cd "$TMP/main project-wt-1" && bash -c 'source "$1/issue-approval-lib.sh"; required_issue_label' _ "$SCRIPT_DIR" 2>&1)
[ "$OUT" = "swarm" ] \
  && ok "issue-approval-lib.sh reads requiredLabel from a main worktree whose path has a space" \
  || bad "issue-approval-lib.sh in a spaced path: got '$OUT'"

echo "Tests: $FAIL failed, $PASS passed, $((PASS+FAIL)) total"
[ "$FAIL" -eq 0 ]
