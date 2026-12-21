#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_issue_config.sh — smoke tests for issue-config.sh
set -e
PASS=0; FAIL=0
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/issue-config.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "PASS: $label"; PASS=$((PASS + 1))
  else
    echo "FAIL: $label — expected '$expected', got '$actual'"; FAIL=$((FAIL + 1))
  fi
}

# Test: script is sourceable without errors (ISSUE_SOURCE pre-set triggers early return)
assert_eq "script is sourceable" "0" "$(ISSUE_SOURCE=github bash -c "source $SCRIPT; echo 0" 2>/dev/null || echo 1)"

# A JSON null is an unset key, not the text "None" (#680).
REPO="$TMP/repo"
git init -q "$REPO"
REPO=$(cd "$REPO" && pwd -P)
load() {  # load <.autocoder.json text> [VAR=value...]: rc|source|dir|backend after sourcing the script
  printf '%s' "$1" > "$REPO/.autocoder.json"; shift
  ( cd "$REPO" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH -u ISSUE_BACKEND "$@" bash -c '
      trap '\''echo "$?|${ISSUE_SOURCE-unset}|${ISSUE_DIR_PATH-unset}|${ISSUE_BACKEND-unset}"'\'' EXIT
      source "$1"' _ "$SCRIPT" 2>"$TMP/err" </dev/null )
}
assert_eq "null issueSource: no source configured" "1|unset|unset|unset" "$(load '{"issueSource": null}' || true)"
assert_eq "null issueSource: says so" "1" "$(grep -c 'No issue source configured' "$TMP/err")"
assert_eq "null issueSource: the environment's source stands" "0|github|unset|unset" "$(load '{"issueSource": null}' ISSUE_SOURCE=github)"
assert_eq "null issueDir: the default directory" "0|file|$REPO/.issues|unset" "$(load '{"issueSource": "file", "issueDir": null}')"
assert_eq "null issueBackend: not exported" "0|github|unset|unset" "$(load '{"issueSource": "github", "issueBackend": null}')"
assert_eq "set values are still read" "0|file|/x y/i|b" "$(load '{"issueSource": "file", "issueDir": "/x y/i", "issueBackend": "b"}')"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
