#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# tests/test_candidate_land.sh -- candidate mode: a gated tree is pushed to a candidate ref, an external
# judge rules on that exact commit, and only a PASS fast-forwards the integration branch to it. Covers the
# helper (candidate-fns.sh) and the publisher's use of it; every case runs against a fixture bare origin
# with a fake judge, nothing is pushed anywhere else.

PASS=0; FAIL=0
SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
PUB="$SCRIPTS/publisher.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 -- want '$2', got '$3'"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export AUTOCODER_PUBLISH_STATE="$TMP/state" AUTOCODER_LANDING_TIMINGS="$TMP/timings.jsonl"
export AUTOCODER_LANDING_WAIT_SECONDS=20 AUTOCODER_FASTLANE_CHECK_CMD=true
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com
unset AUTOCODER_REF_LEASE AUTOCODER_PUBLISH_MODE AUTOCODER_PUBLISH_CANDIDATE_PREFIX AUTOCODER_PUBLISH_JUDGE_CMD AUTOCODER_LANDING_BATCH
export AUTOCODER_JUDGE_POLL_SECONDS=1

ORIGIN="$TMP/origin.git"; W="$TMP/w"
git init -q --bare "$ORIGIN"; git init -q "$W"; git -C "$W" remote add origin "$ORIGIN"
echo base > "$W/README.md"; git -C "$W" add -A; git -C "$W" commit -q -m init; git -C "$W" branch -M master; git -C "$W" push -q origin master
tip() { git --git-dir "$ORIGIN" rev-parse master; }
cands() { git --git-dir "$ORIGIN" for-each-ref --format='%(refname)' refs/heads/landing; }
mk() {  # <branch> <file> <content>: a pushed branch with one commit off origin/master; prints the sha
  git -C "$W" fetch -q origin master; git -C "$W" checkout -q -B "$1" origin/master
  printf '%s\n' "$3" > "$W/$2"; git -C "$W" add -A; git -C "$W" commit -q -m "change $1"; git -C "$W" push -q -f origin "$1"
  git -C "$W" rev-parse HEAD
}
# judges: a script that records what it was given and prints a scripted verdict
JD="$TMP/judge.sh"
cat > "$JD" <<'J'
#!/bin/bash
echo "$AUTOCODER_CANDIDATE_SHA $AUTOCODER_CANDIDATE_REF $AUTOCODER_CANDIDATE_BRANCH $AUTOCODER_CANDIDATE_ID" >> "$JUDGE_LOG"
n=$(wc -l < "$JUDGE_LOG")
# the candidate ref must exist on the remote while the judge is asked
git --git-dir "$JUDGE_ORIGIN" rev-parse --verify -q "$AUTOCODER_CANDIDATE_REF" >> "$JUDGE_LOG.seen" || echo MISSING >> "$JUDGE_LOG.seen"
case "$JUDGE_SCRIPT" in
  pass)    echo "::autocoder::judge=PASS::" ;;
  fail)    echo "::autocoder::judge=FAIL::"; echo "::autocoder::judge-failed=Backend Tests (vitest)::"; echo "::autocoder::judge-failed=Test Typecheck::" ;;
  pending-then-pass) if [ "$n" -ge 3 ]; then echo "::autocoder::judge=PASS::"; else echo "::autocoder::judge=PENDING::"; fi ;;
  silent)  echo "no verdict here"; exit 2 ;;
  pending) echo "::autocoder::judge=PENDING::" ;;
esac
J
export JUDGE_LOG="$TMP/judge.log" JUDGE_ORIGIN="$ORIGIN"
export AUTOCODER_PUBLISH_CANDIDATE_PREFIX=landing AUTOCODER_PUBLISH_JUDGE_CMD="bash $JD"
pub() { bash "$PUB" "$@" --repo "$W" --branch master 2>"$TMP/err"; }
reset() { : > "$JUDGE_LOG"; : > "$JUDGE_LOG.seen"; }

# green: the candidate ref carries the sha while it is judged, master then fast-forwards to the SAME sha, the ref is deleted
reset; S1=$(mk g1 src1.txt one); JUDGE_SCRIPT=pass pub publish --sha "$S1" --issues 11 --batch train-a >"$TMP/out"; RC=$?
eq "pass: rc 0" 0 "$RC"
eq "pass: master is the judged commit (nothing rebuilt)" "$S1" "$(tip)"
eq "pass: the candidate ref is gone" "" "$(cands)"
eq "pass: the judge saw the candidate ref holding the sha" "$S1" "$(head -1 "$JUDGE_LOG.seen")"
grep -q "^$S1 refs/heads/landing/train-a master train-a\$" "$JUDGE_LOG" && ok "pass: judge env names sha, ref, branch and id" || bad "pass: judge env: $(cat "$JUDGE_LOG")"
grep -q '^publish-result landed=1 .* judged=pass$' "$TMP/out" && ok "pass: result line says judged=pass" || bad "pass: result: $(cat "$TMP/out")"

# red: master untouched, rc 12, the failing names reach the output, the ref is gone, the cause is a defect
reset; S2=$(mk r1 src2.txt two); BEFORE=$(tip); JUDGE_SCRIPT=fail pub publish --sha "$S2" --issues 12 --batch train-b >"$TMP/out"; RC=$?
eq "fail: rc 12" 12 "$RC"
eq "fail: master is unchanged" "$BEFORE" "$(tip)"
eq "fail: the candidate ref is gone" "" "$(cands)"
grep -q 'Backend Tests (vitest),Test Typecheck' "$TMP/err" && ok "fail: the failing names are reported" || bad "fail: stderr: $(cat "$TMP/err")"
grep -q '^publish-result landed=0 .* cause=defect judged=fail$' "$TMP/out" && ok "fail: result line says judged=fail, cause defect" || bad "fail: result: $(cat "$TMP/out")"

# pending, then pass: the wait is a wait, not a failure
reset; S3=$(mk p1 src3.txt three); JUDGE_SCRIPT=pending-then-pass pub publish --sha "$S3" --issues 13 >"$TMP/out"; RC=$?
eq "pending then pass: rc 0" 0 "$RC"; eq "pending then pass: master is the commit" "$S3" "$(tip)"
eq "pending then pass: the judge was asked three times" 3 "$(wc -l < "$JUDGE_LOG" | tr -d ' ')"

# a judge that never rules: rc 13 after the error cap, master untouched, the ref gone
reset; S4=$(mk s1 src4.txt four); BEFORE=$(tip)
JUDGE_SCRIPT=silent AUTOCODER_JUDGE_MAX_ERRORS=3 pub publish --sha "$S4" --issues 14 >"$TMP/out"; RC=$?
eq "silent judge: rc 13" 13 "$RC"; eq "silent judge: master unchanged" "$BEFORE" "$(tip)"; eq "silent judge: ref gone" "" "$(cands)"
grep -q 'judge-unavailable' "$TMP/err" && ok "silent judge: said so" || bad "silent judge: $(cat "$TMP/err")"
grep -q 'judged=error$' "$TMP/out" && ok "silent judge: result line says judged=error" || bad "silent judge: $(cat "$TMP/out")"

# a judge that stays pending past the ceiling: rc 13, not a pass
reset; BEFORE=$(tip); JUDGE_SCRIPT=pending AUTOCODER_JUDGE_TIMEOUT_SECONDS=2 pub publish --sha "$S4" --issues 15 >"$TMP/out"; RC=$?
eq "ceiling: rc 13" 13 "$RC"; eq "ceiling: master unchanged" "$BEFORE" "$(tip)"

# the branch moved while the judge ruled: a PASS is not a licence to overwrite it (never a force push)
reset; S5=$(mk m1 src5.txt five)
cat > "$TMP/judge-moves.sh" <<J
#!/bin/bash
git -C "$W" fetch -q origin master; git -C "$W" checkout -q -B mover origin/master; echo x > "$W/mover.txt"; git -C "$W" add -A; git -C "$W" commit -q -m mover; git -C "$W" push -q origin mover:master
echo "::autocoder::judge=PASS::"
J
MOVED=$(AUTOCODER_PUBLISH_JUDGE_CMD="bash $TMP/judge-moves.sh" pub publish --sha "$S5" --issues 16 --mode ff; echo "rc=$?")
echo "$MOVED" | grep -q 'rc=[34]$' && ok "moved: not landed (stale or refused), rc 3 or 4" || bad "moved: $MOVED"
eq "moved: master keeps the other push (not overwritten)" "mover.txt" "$(git --git-dir "$ORIGIN" ls-tree --name-only master | grep '^mover.txt$')"
eq "moved: the candidate ref is gone" "" "$(cands)"

# off by default: neither variable set is today's behaviour, a plain push, no candidate ref ever
reset; S6=$(mk o1 src6.txt six); git -C "$W" fetch -q origin master
S6=$(git -C "$W" rev-parse "$S6"); git -C "$W" checkout -q -B o2 origin/master; echo six > "$W/src6b.txt"; git -C "$W" add -A; git -C "$W" commit -q -m six; S6=$(git -C "$W" rev-parse HEAD); git -C "$W" push -q -f origin o2
( unset AUTOCODER_PUBLISH_CANDIDATE_PREFIX AUTOCODER_PUBLISH_JUDGE_CMD; pub publish --sha "$S6" --issues 17 >"$TMP/out"; echo "rc=$?" >"$TMP/rc" )
eq "off: a plain publish lands" "$S6" "$(tip)"; eq "off: the judge is never asked" 0 "$(wc -l < "$JUDGE_LOG" | tr -d ' ')"
grep -q 'judged=none$' "$TMP/out" && ok "off: result line says judged=none" || bad "off: $(cat "$TMP/out")"
# only one of the two variables: also off
S7=$(mk o3 src7.txt seven); ( unset AUTOCODER_PUBLISH_JUDGE_CMD; pub publish --sha "$S7" --issues 18 >/dev/null )
eq "half set (prefix only): a plain publish, no candidate" "$S7" "$(tip)"

echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
