#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_gate_python_isolated.sh — the gate, claim and dispatch scripts run
# their inline Python with `python3 -I` (#673, sub-task of #670).
#
# `python3 -c` and `python3 -` put the working directory first on the import path,
# so a json.py in the repository being worked on would run in place of the standard
# library one. Each script here runs from a repository holding such stand-ins; a
# stand-in that is imported leaves a line in $LOADED and fails the import.
#
# The whole-gate case plants only modules the gate's own programs import, because
# the scripts it sources are converted by the sibling sub-tasks of #670.

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
export AUTOCODER_MERGE_EVENTS=/nonexistent/autocoder-test/merge-events.jsonl
LOADED="$TMP/loaded"

assert_eq() {
  if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS + 1))
  else echo "FAIL: $1 — want '$2', got '$3'"; FAIL=$((FAIL + 1)); fi
}
plant() {  # plant <dir> <module>...: stand-ins that record being imported, then fail
  local d="$1" m; shift
  : > "$LOADED"
  for m in "$@"; do
    printf 'open("%s", "a").write("%s\\n")\nraise ImportError("stand-in %s.py was imported")\n' \
      "$LOADED" "$m" "$m" > "$d/$m.py"
  done
}
loaded() { sort -u "$LOADED" | tr '\n' ' '; }

# ── Scripts and functions, one by one ───────────────────────────────────────
git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/repo" 2>/dev/null
cd "$TMP/repo" || exit 1
git config user.email test@example.com; git config user.name Test
git checkout -q -b master
echo base > README.md; git add README.md; git commit -qm base
git push -q origin master master:feature/issue-42
git remote set-head origin master >/dev/null 2>&1 || true
export ISSUE_SOURCE=file ISSUE_DIR_PATH="$TMP/issues" AUTOCODER_RESUME_OWN_CLAIM=0
printf '{"issueSource":"file","issueDir":"%s"}\n' "$ISSUE_DIR_PATH" > .autocoder.json

plant . json datetime fnmatch functools

# The stand-ins do shadow the standard library without -I; otherwise nothing below means anything.
python3 -c 'import json' 2>/dev/null
assert_eq "control: plain python3 -c imports the stand-in" "1" "$(grep -cx json "$LOADED")"
: > "$LOADED"

plan="$TMP/plan.json"
printf '{"issue":7}' | AUTOCODER_WORK_JSON="$plan" bash "$SCRIPT_DIR/work-plan.sh" write 2>/dev/null
assert_eq "work-plan.sh write" "7" "$(jq -r .issue "$plan" 2>/dev/null)"
AUTOCODER_WORK_JSON="$plan" bash "$SCRIPT_DIR/work-plan.sh" check 2>/dev/null
assert_eq "work-plan.sh check" "0" "$?"

assert_eq "claimed-issue-numbers.sh" "[42]" "$(bash "$SCRIPT_DIR/claimed-issue-numbers.sh" 2>/dev/null)"

assert_eq "dispatch_write, then dispatch_read" "9 tester" "$(
  source "$SCRIPT_DIR/dispatch-fns.sh"
  dispatch_write "$TMP/dispatch" wt 9 tester note 2>/dev/null
  dispatch_read "$TMP/dispatch/wt" 2>/dev/null | awk -F'\t' '{print $1, $3}')"

assert_eq "touches_of" "src/a.sh" "$(
  source "$SCRIPT_DIR/touches-fns.sh"
  touches_of '{"body":"Touches: src/a.sh"}' 2>/dev/null)"

assert_eq "human-hold: a working label with no claim record" "0" "$(
  source "$SCRIPT_DIR/human-hold.sh"
  issue_working_without_claim '{"number":1,"state":"open","labels":[{"name":"working"}],"comments":[]}' >/dev/null 2>&1
  echo $?)"

assert_eq "no stand-in was imported" "" "$(loaded)"

# ── The whole gate: isolated, and still loading claim_tiers from its own directory ──
rm -f ./*.py; rm -rf __pycache__
plant . random claim_tiers
mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
add_issue() {  # add_issue <num> <labels>
  printf -- '---\nnumber: %s\ntitle: Issue %s\nlabels: [%s]\nstatus: open\n---\nBody %s.\n' \
    "$1" "$1" "$2" "$1" > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md"
}
add_issue 1 "bug, P1"
add_issue 2 "bug, hotfix, P2"   # first only when the tiers load: plain priority order takes #1
AUTOCODER_WORK_JSON="$TMP/work.json" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>"$TMP/gate.err"
assert_eq "gate exits 0" "0" "$?"
assert_eq "gate picks by tier" "2" "$(jq -r .issue "$TMP/work.json" 2>/dev/null)"
assert_eq "gate did not fall back to plain priority order" "0" "$(grep -c 'tier order unavailable' "$TMP/gate.err")"
assert_eq "gate imported no stand-in" "" "$(loaded)"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
