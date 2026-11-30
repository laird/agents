#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_landed_ready.sh — #456: a manager's hotfix lane lands a worker's READY branch
# without --own-issue, and the red-master issue stays open (ready-for-review + hotfix, no
# lock label) until CI is green. Neither picker may claim it:
#   - landed-ready.py: a READY whose branch is on the integration branch, or whose branch
#     is gone from origin on a hotfix/ready-labelled issue, is a landed READY (exit 0);
#     an unlanded branch, or no READY, is not (exit 1);
#   - fix-loop-gate.sh skips such a candidate, says why, and claims the next one;
#   - claim-issue.sh (no issue named) does the same;
#   - an issue without a ready or lane label is never read (no change for ordinary work).

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"
ISSUES_PY="$SCRIPT_DIR/issues-file.py"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export ISSUE_SOURCE=file
export ISSUE_DIR_PATH="$TMP/repo/.issues"
export AUTOCODER_RESUME_OWN_CLAIM=0
export AUTOCODER_SPOT_CHECK_RATE=0
WORK_JSON="$TMP/work.json"

setup() {
  rm -rf "$TMP/origin.git" "$TMP/repo" "$WORK_JSON"
  git init --bare -q "$TMP/origin.git"
  git init -q "$TMP/repo"
  cd "$TMP/repo" || exit 1
  git config user.email t@example.com; git config user.name T
  git remote add origin "$TMP/origin.git"
  echo base > README.md; git add -A; git commit -q -m init; git branch -M master
  git push -q origin master
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master 2>/dev/null || true
  # The fix branch (owned by #7 through its `7-` segment, so it is not a branch claim).
  git checkout -q -b fix/7-red master
  echo fix > fix.txt; git add -A; git commit -q -m "#7: fix red"
  git push -q origin fix/7-red
  FIX_SHA=$(git rev-parse --short HEAD)
  git checkout -q master
  printf '{"claims": {"avoid_overlap": "off"}}\n' > .autocoder.json
  mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
  add_issue 7 "bug, P0, hotfix, ready-for-review"
  add_issue 8 "bug, P2"
  python3 "$ISSUES_PY" comment 7 --body "READY \`fix/7-red\` @ ${FIX_SHA}" >/dev/null
}

add_issue() {
  printf -- '---\nnumber: %s\ntitle: Issue %s\nlabels: [%s]\nstatus: open\n---\nBody.\n' "$1" "$1" "$2" \
    > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md"
}
land_fix()    { git -C "$TMP/repo" push -q origin fix/7-red:master; }
check()       { python3 "$ISSUES_PY" get "$1" | python3 "$SCRIPT_DIR/landed-ready.py" --repo "$TMP/repo" --integration master; }
run_gate()    { (cd "$TMP/repo" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>"$TMP/gate.err" >/dev/null); echo $?; }
planned()     { jq -r '.issue // empty' "$WORK_JSON" 2>/dev/null; }
run_claim()   { (cd "$TMP/repo" && bash "$SCRIPT_DIR/claim-issue.sh" --out "$TMP/claim.env" 2>&1); }

# ── 1. landed-ready.py ──────────────────────────────────────────────────────
setup
OUT=$(check 7); RC=$?
[ "$RC" -eq 1 ] && ok "an unlanded READY branch is not a landed READY" || bad "unlanded: rc=$RC out=$OUT"
land_fix
OUT=$(check 7); RC=$?
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q 'landed READY, awaiting green CI: `fix/7-red`' && ok "a READY branch on master is a landed READY, and says so" || bad "landed: rc=$RC out=$OUT"
git -C "$TMP/repo" push -q origin --delete fix/7-red
OUT=$(check 7); RC=$?
[ "$RC" -eq 0 ] && echo "$OUT" | grep -q "gone from origin" && ok "a deleted READY branch on a hotfix issue is a landed READY" || bad "deleted: rc=$RC out=$OUT"
OUT=$(check 8); RC=$?
[ "$RC" -eq 1 ] && ok "an issue with no READY is not a landed READY" || bad "no READY: rc=$RC out=$OUT"

# ── 2. the gate skips the landed READY and claims the next candidate ────────
setup
land_fix
RC=$(run_gate)
[ "$RC" -eq 0 ] && [ "$(planned)" = 8 ] && ok "gate claims #8, not the landed P0 #7" || bad "gate rc=$RC plan=$(cat "$WORK_JSON" 2>/dev/null) err=$(cat "$TMP/gate.err")"
grep -q "#7 skipped: landed READY" "$TMP/gate.err" && ok "gate says why it skipped #7" || bad "no skip line: $(cat "$TMP/gate.err")"
[ -f "$ISSUE_DIR_PATH/open/007.md" ] && ok "#7 stays open and unclaimed" || bad "#7 moved: $(ls "$ISSUE_DIR_PATH"/*/)"

# ── 3. an unlanded READY on the same labels is still claimed ────────────────
setup
RC=$(run_gate)
[ "$RC" -eq 0 ] && [ "$(planned)" = 7 ] && ok "gate claims the P0 whose READY has not landed" || bad "gate rc=$RC plan=$(cat "$WORK_JSON" 2>/dev/null) err=$(cat "$TMP/gate.err")"

# ── 4. claim-issue.sh with no issue named skips it too ──────────────────────
setup
land_fix
OUT=$(run_claim)
echo "$OUT" | grep -q "Skipping issue #7: landed READY" && ok "claim-issue.sh says why it skipped #7" || bad "no claim skip line: $OUT"
grep -q '^ISSUE_NUM=8$' "$TMP/claim.env" && ok "claim-issue.sh claims #8 instead" || bad "claim env: $(cat "$TMP/claim.env")"

echo ""
echo "landed-ready: $PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
