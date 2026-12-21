#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_install_runtime_links.sh — install-codex.sh and install-droid.sh link only
# scripts that exist (#683). `ln -s` accepts a missing target, so a wrong name in an
# installer's list leaves a dangling link in the user's repo and no error.
#
# Each installer runs with a scratch HOME, into a scratch repo.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

for agent in codex droid; do
  repo="$TMP/$agent/repo"; home="$TMP/$agent/home"
  mkdir -p "$repo" "$home"
  if out=$(env -u CODEX_HOME HOME="$home" SHELL=/bin/bash bash "$ROOT/scripts/install-$agent.sh" "$repo" 2>&1); then
    ok "install-$agent.sh: runs"
  else
    bad "install-$agent.sh: runs" "$out"
  fi
  if [ -e "$repo/scripts/$agent-fix-loop.sh" ]; then
    ok "install-$agent.sh: links the fix loop"
  else
    bad "install-$agent.sh: links the fix loop"
  fi
  dangling=$(find "$TMP/$agent" -type l ! -exec test -e {} \; -print)
  if [ -z "$dangling" ]; then
    ok "install-$agent.sh: leaves no dangling link"
  else
    bad "install-$agent.sh: leaves no dangling link" "$(printf '%s' "$dangling" | tr '\n' ' ')"
  fi
done

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
