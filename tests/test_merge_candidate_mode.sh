#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # never write the real event logs
# tests/test_merge_candidate_mode.sh -- merge-to-integration.sh in candidate mode (AUTOCODER_PUBLISH_CANDIDATE_PREFIX +
# AUTOCODER_PUBLISH_JUDGE_CMD): the gated tree is pushed to a candidate ref and an external judge rules on that exact
# commit before the integration branch moves.
#   - PASS: the integration branch fast-forwards to the SAME commit and the candidate ref is gone;
#   - FAIL: exit 1, the `::error::merge-to-integration: JUDGED RED` marker names the judge's failing names, the
#     integration branch is untouched and nothing is closed;
#   - a judge that cannot rule: exit 3 with the INFRASTRUCTURE marker, the integration branch untouched;
#   - off (either variable unset): today's plain push, the judge never asked.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"
MTI="$SCRIPT_DIR/merge-to-integration.sh"
ISSUES_PY="$SCRIPT_DIR/issues-file.py"
ISSUE=19411
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export ISSUE_SOURCE=file AUTOCODER_TMP="$TMP/tmp" ISSUE_DIR_PATH="$TMP/issues" AUTOCODER_GATE_CACHE_DIR="$TMP/gate-cache" CLAUDE_CODE_SHIP_BRANCH=master
mkdir -p "$AUTOCODER_TMP"
unset AUTOCODER_MERGE_ON_RED_BASE AUTOCODER_SCOPED_REGATE AUTOCODER_GREEN_REF AUTOCODER_PUBLISH_CANDIDATE_PREFIX AUTOCODER_PUBLISH_JUDGE_CMD
export AUTOCODER_JUDGE_POLL_SECONDS=1 JUDGE_LOG="$TMP/judge.log" JUDGE_ORIGIN="$TMP/origin.git"

setup() {
  rm -rf "$TMP/origin.git" "$TMP/worker" "$TMP/gate-cache" "$TMP/issues"; : > "$JUDGE_LOG"
  mkdir -p "$TMP/issues/open" "$TMP/issues/working" "$TMP/issues/blocked" "$TMP/issues/closed"
  printf -- '---\nnumber: %s\ntitle: Candidate mode\npriority: P2\nlabels: [bug]\nstatus: open\n---\nBody.\n' "$ISSUE" > "$TMP/issues/open/${ISSUE}.md"
  python3 "$ISSUES_PY" claim "$ISSUE" >/dev/null
  git init --bare -q "$TMP/origin.git"; git init -q "$TMP/worker"; cd "$TMP/worker" || exit 1
  git config user.email t@example.com; git config user.name T; git remote add origin "$TMP/origin.git"
  echo base > README.md; git add -A; git commit -q -m init; git branch -M master; git push -q origin master master:master-green; git fetch -q origin
  git checkout -q -b feature/code master; mkdir -p src; echo change > src/app.sh; git add -A; git commit -q -m fix
  printf 'Replaced the broken thing.\n' > "$TMP/summary.md"
}
origin_master() { git --git-dir="$TMP/origin.git" rev-parse master; }
cands() { git --git-dir="$TMP/origin.git" for-each-ref --format='%(refname)' refs/heads/landing; }
run() { bash "$MTI" --feature feature/code --issue $ISSUE --integration master --test-cmd "true" --own-issue --summary-file "$TMP/summary.md" 2>&1; }
cat > "$TMP/judge.sh" <<'J'
#!/bin/bash
echo "$AUTOCODER_CANDIDATE_SHA" >> "$JUDGE_LOG"
git --git-dir "$JUDGE_ORIGIN" rev-parse --verify -q "$AUTOCODER_CANDIDATE_REF" >> "$JUDGE_LOG.seen"
case "$JUDGE_SCRIPT" in
  pass) echo "::autocoder::judge=PASS::" ;;
  fail) echo "::autocoder::judge=FAIL::"; echo "::autocoder::judge-failed=Backend Tests (vitest)::" ;;
  silent) exit 2 ;;
esac
J
export AUTOCODER_PUBLISH_CANDIDATE_PREFIX=landing AUTOCODER_PUBLISH_JUDGE_CMD="bash $TMP/judge.sh"

setup; : > "$JUDGE_LOG.seen"; HEADSHA=""
OUT=$(JUDGE_SCRIPT=pass run); RC=$?
[ "$RC" -eq 0 ] && ok "pass: the merge lands (exit 0)" || bad "pass: rc=$RC: $OUT"
SEEN=$(head -1 "$JUDGE_LOG.seen"); [ -n "$SEEN" ] && [ "$(origin_master)" = "$SEEN" ] && ok "pass: master is exactly the commit the judge saw" || bad "pass: judge saw '$SEEN', master is $(origin_master)"
[ -z "$(cands)" ] && ok "pass: the candidate ref is gone" || bad "pass: refs left: $(cands)"
[ "$(wc -l < "$JUDGE_LOG" | tr -d ' ')" -ge 1 ] && ok "pass: the judge was asked" || bad "pass: judge never asked"

setup; : > "$JUDGE_LOG.seen"; BEFORE=$(origin_master)
OUT=$(JUDGE_SCRIPT=fail run); RC=$?
[ "$RC" -eq 1 ] && ok "fail: exit 1" || bad "fail: rc=$RC: $OUT"
[ "$(origin_master)" = "$BEFORE" ] && ok "fail: master untouched" || bad "fail: master moved"
echo "$OUT" | grep -q '^::error::merge-to-integration: JUDGED RED -- .*: Backend Tests (vitest)$' && ok "fail: the marker names the judge's failing names" || bad "fail: $OUT"
[ -z "$(cands)" ] && ok "fail: the candidate ref is gone" || bad "fail: refs left: $(cands)"
ls "$TMP"/issues/closed/${ISSUE}.md >/dev/null 2>&1 && bad "fail: the issue was closed" || ok "fail: the issue was not closed"

setup; : > "$JUDGE_LOG.seen"; BEFORE=$(origin_master)
OUT=$(JUDGE_SCRIPT=silent AUTOCODER_JUDGE_MAX_ERRORS=2 run); RC=$?
[ "$RC" -eq 3 ] && ok "silent judge: exit 3 (infrastructure)" || bad "silent judge: rc=$RC: $OUT"
echo "$OUT" | grep -q '^::error::merge-to-integration: INFRASTRUCTURE -- the candidate judge could not rule' && ok "silent judge: the INFRASTRUCTURE marker" || bad "silent judge: $OUT"
[ "$(origin_master)" = "$BEFORE" ] && ok "silent judge: master untouched" || bad "silent judge: master moved"

setup; : > "$JUDGE_LOG.seen"
OUT=$(unset AUTOCODER_PUBLISH_JUDGE_CMD; JUDGE_SCRIPT=fail run); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$(git --git-dir="$TMP/origin.git" rev-parse master-green)" ] && ok "off: a plain push lands even with a failing judge configured elsewhere" || bad "off: rc=$RC: $OUT"
[ "$(wc -l < "$JUDGE_LOG" | tr -d ' ')" -eq 0 ] && ok "off: the judge is never asked" || bad "off: judge asked"

echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
