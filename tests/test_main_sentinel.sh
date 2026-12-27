#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
source "$(dirname "${BASH_SOURCE[0]}")/lib/file-time.sh"  # #694: touch_at / touch_ago, portable file times
# tests/test_main_sentinel.sh — main-sentinel.sh gates the integration tip after merges,
# reuses worker verdicts, bisects over the tip refs the pipeline recorded, reverts exactly
# the culprit push, files the P0 against its issue, survives a crash between push and
# bookkeeping, closes parked issues on green, and reconciles hand-offs whose merge job died.
# Hermetic: bare origin + clone, file issue backend, a fake gate that fails iff a file named
# BROKEN exists in the tree, and a post-receive hook that counts every push origin receives.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SENTINEL="$ROOT/plugins/autocoder/scripts/main-sentinel.sh"
# shellcheck source=../plugins/autocoder/scripts/gate-cache-fns.sh
source "$ROOT/plugins/autocoder/scripts/gate-cache-fns.sh"
# shellcheck source=../plugins/autocoder/scripts/repo-id-fns.sh
source "$ROOT/plugins/autocoder/scripts/repo-id-fns.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
unset ISSUE_BACKEND

# fixture <name> [integration-branch]: fresh origin, clone on the branch, empty file issue
# backend, isolated cache/state/tmp dirs, push counter.
fixture() {
  local d="$TMP/$1"
  BR="${2:-main}"
  mkdir -p "$d/tmp" "$d/.issues/open" "$d/.issues/working" "$d/.issues/blocked" "$d/.issues/closed"
  echo 100 > "$d/.issues/.seq"
  git init -q --bare "$d/origin.git"
  git clone -q "$d/origin.git" "$d/repo" 2>/dev/null
  REPO="$d/repo"; ORIGIN="$d/origin.git"; ISSUES="$d/.issues"; RUNS="$d/runs"; PUSHES="$d/pushes"
  : > "$RUNS"; : > "$PUSHES"
  cat > "$ORIGIN/hooks/post-receive" <<EOF
#!/bin/sh
while read old new ref; do echo "\$ref \$new" >> "$PUSHES"; done
EOF
  chmod +x "$ORIGIN/hooks/post-receive"
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name T
  git -C "$REPO" checkout -q -b "$BR"
  echo base > "$REPO/README.md"
  git -C "$REPO" add -A && git -C "$REPO" commit -qm "base" && git -C "$REPO" push -q -u origin "$BR" 2>/dev/null
  TEST_CMD="echo run >> $RUNS; test ! -e BROKEN"
  export ISSUE_SOURCE=file ISSUE_DIR_PATH="$ISSUES" CLAUDE_CODE_SHIP_BRANCH="$BR"
  export AUTOCODER_GATE_CACHE_DIR="$d/gate-cache" AUTOCODER_SENTINEL_STATE_DIR="$d/state" AUTOCODER_TMP="$d/tmp"
  REPO_ID=$(autocoder_repo_id "$REPO")
}
# Scenarios that exercise the repair path opt in to --auto-revert; the default is report-only
# and scenario 11r calls the script without it.
sentinel() { bash "$SENTINEL" --repo "$REPO" --integration "$BR" --test-cmd "$TEST_CMD" --auto-revert "$@"; }
sentinel_default() { bash "$SENTINEL" --repo "$REPO" --integration "$BR" --test-cmd "$TEST_CMD" "$@"; }
runs() { wc -l < "$RUNS"; }
pushes_to() { grep -c "^refs/heads/$1 " "$PUSHES"; }
origin_sha() { git -C "$ORIGIN" rev-parse -q --verify "$1" 2>/dev/null; }
tip_ref() { git -C "$ORIGIN" for-each-ref --format='%(refname)' "refs/autocoder/tips/$BR/$1-*" | head -1; }
state_file() { echo "$AUTOCODER_SENTINEL_STATE_DIR/${REPO_ID}-${BR}"; }
state_of() { sed -n "s/^$1=//p" "$(state_file)"; }
has_file() { git -C "$ORIGIN" cat-file -e "$1:$2" 2>/dev/null; }
issue_file() { ls "$ISSUES"/{open,working,blocked,closed}/"$(printf '%03d' "$1")".md 2>/dev/null | head -1; }
make_issue() {
  local n="$1" labels="${2:-P2}"
  cat > "$ISSUES/open/$(printf '%03d' "$n").md" <<EOF
---
number: $n
title: Issue $n
labels: [$labels]
status: open
---
Body $n.
EOF
}
# land <issue> <file> [<branch-from>]: what a worker's merge job does. Branch from a base
# (default: the current integration tip), commit, merge the integration tip in, push the
# feature tip as the new integration tip, then record it as a tip ref. Prints the landed sha.
land() {
  local issue="$1" file="$2" from="${3:-}" sha
  git -C "$REPO" fetch -q origin
  [ -n "$from" ] || from=$(git -C "$REPO" rev-parse "origin/$BR")
  git -C "$REPO" checkout -q --detach "$from"
  echo "$file" > "$REPO/$file"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "$file (#$issue)"
  if [ "$from" != "$(git -C "$REPO" rev-parse "origin/$BR")" ]; then
    git -C "$REPO" merge -q --no-ff "origin/$BR" -m "Merge origin/$BR into feature/issue-$issue (pre-integration sync)" || return 1
  fi
  sha=$(git -C "$REPO" rev-parse HEAD)
  git -C "$REPO" push -q origin "HEAD:refs/heads/$BR" 2>/dev/null || return 1
  git -C "$REPO" push -q origin "$sha:refs/autocoder/tips/$BR/$sha-$issue" 2>/dev/null
  git -C "$REPO" checkout -q "$BR" 2>/dev/null; git -C "$REPO" reset -q --hard "origin/$BR"
  echo "$sha"
}
human_push() {  # a push nobody recorded
  git -C "$REPO" fetch -q origin; git -C "$REPO" checkout -q "$BR"; git -C "$REPO" reset -q --hard "origin/$BR"
  echo "$1" > "$REPO/$1"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "$2"
  git -C "$REPO" push -q origin "$BR" 2>/dev/null
  git -C "$REPO" rev-parse HEAD
}

echo "── 1. green tick ──"
fixture green
OUT=$(sentinel); RC=$?
check "exit 0" '[ "$RC" -eq 0 ]'
check "gate ran once" '[ "$(runs)" -eq 1 ]'
check "origin/main-green == origin/main" '[ "$(origin_sha main-green)" = "$(origin_sha main)" ]'
check "state records last_green=tip" '[ "$(state_of last_green)" = "$(origin_sha main)" ]'
check "prints green" 'grep -q "✅ main green" <<< "$OUT"'
check "no sentinel worktree left behind" '[ "$(git -C "$REPO" worktree list | wc -l)" -eq 1 ] && [ -z "$(ls -A "$AUTOCODER_TMP/autocoder-sentinel-${REPO_ID}-main" 2>/dev/null)" ]'

echo "── 2. idle ──"
OUT=$(sentinel); RC=$?
check "exit 0" '[ "$RC" -eq 0 ]'
check "zero gate runs" '[ "$(runs)" -eq 1 ]'
check "prints idle" 'grep -q "idle" <<< "$OUT"'

echo "── 3. tip a worker already gated ──"
land 5 f2 >/dev/null
gate_cache_put "$(git -C "$REPO" rev-parse 'origin/main^{tree}')" "$TEST_CMD" pass
sentinel >/dev/null; RC=$?
check "exit 0" '[ "$RC" -eq 0 ]'
check "zero gate runs (worker verdict reused)" '[ "$(runs)" -eq 1 ]'
check "origin/main-green moved to the new tip" '[ "$(origin_sha main-green)" = "$(origin_sha main)" ]'

echo "── 4. culprit is an OLDER push than the newest: tips A < B < C, B broken, C innocent ──"
fixture older
sentinel >/dev/null
G0=$(origin_sha main)
make_issue 41; make_issue 42 awaiting-integration; make_issue 43
A=$(land 41 fa)
B=$(land 42 BROKEN "$G0")
C=$(land 43 fc "$A")
check "setup: C is the tip, B and A its ancestors, B's issue is parked" '[ "$(origin_sha main)" = "$C" ] && git -C "$REPO" merge-base --is-ancestor "$B" "$C" && grep -q awaiting-integration "$(issue_file 42)"'
MAIN_PUSHES=$(pushes_to main)
OUT=$(sentinel); RC=$?
check "exit 0 (repaired)" '[ "$RC" -eq 0 ]'
R=$(origin_sha main)
check "one push landed a revert on top of C" '[ "$(pushes_to main)" -eq $((MAIN_PUSHES + 1)) ] && [ "$(git -C "$ORIGIN" rev-parse "$R^")" = "$C" ]'
check "BROKEN is gone" '! has_file "$R" BROKEN'
check "A's and C's files survive" 'has_file "$R" fa && has_file "$R" fc'
check "culprit named is B, attributed to issue 42" 'grep -q "Culprit push ${B:0:7} (issue #42)" <<< "$OUT"'
check "revert message carries the trailers" 'git -C "$ORIGIN" log -1 --format=%B "$R" | grep -q "^Autocoder-Reverts: $B$" && git -C "$ORIGIN" log -1 --format=%B "$R" | grep -q "^Autocoder-Reverts-Issue: 42$"'
check "revert subject names the push and the issue" '[ "$(git -C "$ORIGIN" log -1 --format=%s "$R")" = "Revert autocoder push ${B:0:7} (issue #42)" ]'
P0=$(grep -l "Culprit push: \`$B\`" "$ISSUES"/open/*.md | head -1)
P0_NUM=$(sed -n 's/^number: //p' "$P0")
check "a P0 test-failure issue names B, issue 42 and the range" '[ -n "$P0" ] && grep -q "^labels: \[P0, test-failure\]" "$P0" && grep -q "(issue #42), range \`$A..$B\`" "$P0"'
check "P0 title is the revert shape" 'grep -q "^title: Reverted ${B:0:7} on main (issue #42)" "$P0"'
check "P0 body has the tip bisect log and the gate output" 'grep -q "first bad push: $B" "$P0" && grep -q "Gate output" "$P0"'
check "P0 comment names the revert sha and the re-land steps" 'grep -q "as \`$R\`" "$P0" && grep -q "git revert $R" "$P0"'
check "revert published as a tip ref under the P0 number" '[ "$(tip_ref "$R")" = "refs/autocoder/tips/main/$R-$P0_NUM" ]'
check "origin/main-green moved to the revert" '[ "$(origin_sha main-green)" = "$R" ]'
check "issue 42 told how to re-land and put back in the queue" 'grep -q "reverted as \`$R\`" "$(issue_file 42)" && ! grep -q "^labels:.*awaiting-integration" "$(issue_file 42)" && [ -f "$ISSUES/open/042.md" ]'
check "issues 41 and 43 untouched" '! grep -q "$R" "$(issue_file 41)" && ! grep -q "$R" "$(issue_file 43)"'
check "state: last_tested is the revert, no pending fields, red_issue clear" '[ "$(state_of last_tested)" = "$R" ] && [ -z "$(state_of pending_revert)" ] && [ -z "$(state_of red_issue)" ]'
check "prints the reverted line" 'grep -q "🔁 reverted push ${B:0:7} as ${R:0:7}; filed #${P0_NUM}" <<< "$OUT"'
check "the per-repair bisect cache is gone" '[ -z "$(ls -d "$(state_file)".bisect-cache.* 2>/dev/null)" ]'
OUT=$(sentinel); RC=$?
check "next tick is idle" '[ "$RC" -eq 0 ] && grep -q idle <<< "$OUT"'

echo "── 5. crash between the pending save and the bookkeeping ──"
# Rewind every bookkeeping artifact to what a tick that died right after its push leaves:
# the revert is on origin/main, the tip ref and green move are missing, the state still
# names the pending revert.
git -C "$ORIGIN" update-ref -d "refs/autocoder/tips/main/$R-$P0_NUM"
git -C "$REPO" update-ref -d "refs/autocoder/tips/main/$R-$P0_NUM"
git -C "$ORIGIN" update-ref refs/heads/main-green "$G0"
printf 'last_tested=%s\nlast_green=%s\nred_issue=%s\npending_revert=%s\npending_culprit=%s\npending_issue=42\npending_p0=%s\n' "$G0" "$G0" "$P0_NUM" "$R" "$B" "$P0_NUM" > "$(state_file)"
MAIN_PUSHES=$(pushes_to main); P0_COUNT=$(grep -l test-failure "$ISSUES"/open/*.md | wc -l); RUNS_BEFORE=$(runs)
OUT=$(sentinel); RC=$?
check "exit 0" '[ "$RC" -eq 0 ]'
check "prints that it is finishing an earlier tick's revert" 'grep -q "Finishing bookkeeping for revert ${R:0:7}" <<< "$OUT"'
check "no second push to main, no second P0, no gate run" '[ "$(pushes_to main)" -eq "$MAIN_PUSHES" ] && [ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq "$P0_COUNT" ] && [ "$(runs)" -eq "$RUNS_BEFORE" ]'
check "tip ref re-published" '[ "$(tip_ref "$R")" = "refs/autocoder/tips/main/$R-$P0_NUM" ]'
check "green ref moved to the revert" '[ "$(origin_sha main-green)" = "$R" ]'
check "state cleared: pending empty, red_issue empty, last_tested = revert" '[ -z "$(state_of pending_revert)" ] && [ -z "$(state_of red_issue)" ] && [ "$(state_of last_tested)" = "$R" ]'
check "issue 42 not commented twice" '[ "$(grep -c "reverted as \`$R\`" "$(issue_file 42)")" -eq 1 ]'
printf 'last_tested=%s\nlast_green=%s\nred_issue=\npending_revert=%s\npending_culprit=%s\npending_issue=42\npending_p0=%s\n' "$R" "$R" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "$B" "$P0_NUM" > "$(state_file)"
OUT=$(sentinel); RC=$?
check "a pending revert that never reached origin is dropped" '[ "$RC" -eq 0 ] && grep -q "Dropping unpushed pending revert" <<< "$OUT" && [ -z "$(state_of pending_revert)" ]'

echo "── 6. a human push (no tip ref) is the culprit ──"
fixture human
sentinel >/dev/null
G=$(origin_sha main)
H=$(human_push BROKEN "human breaks main")
OUT=$(sentinel); RC=$?
R=$(origin_sha main)
check "exit 0 (repaired)" '[ "$RC" -eq 0 ]'
check "synthetic tip: culprit is the human push, issue unknown" 'grep -q "Culprit push ${H:0:7} (issue an unrecorded push)" <<< "$OUT"'
check "BROKEN reverted on top of the human push" '[ "$(git -C "$ORIGIN" rev-parse "$R^")" = "$H" ] && ! has_file "$R" BROKEN'
P0=$(grep -l "Culprit push: \`$H\`" "$ISSUES"/open/*.md | head -1); P0_NUM=$(sed -n 's/^number: //p' "$P0")
check "P0 filed with the unknown issue, revert tip ref under the P0 number" '[ -n "$P0" ] && [ "$(tip_ref "$R")" = "refs/autocoder/tips/main/$R-$P0_NUM" ]'
check "origin/main-green moved to the revert" '[ "$(origin_sha main-green)" = "$R" ]'

echo "── 7. red with no green baseline; red P0 closed on the next green ──"
fixture nobase
echo broken > "$REPO/BROKEN"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "broken from the start"
git -C "$REPO" push -q origin main 2>/dev/null
TIP=$(origin_sha main)
OUT=$(sentinel); RC=$?
check "exit 3" '[ "$RC" -eq 3 ]'
check "origin/main untouched, no green ref" '[ "$(origin_sha main)" = "$TIP" ] && [ -z "$(origin_sha main-green)" ]'
check "one P0 filed, body names the tip" '[ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq 1 ] && grep -q "$TIP" "$ISSUES"/open/*.md'
RED=$(state_of red_issue)
check "state records red_issue" '[[ "$RED" =~ ^[0-9]+$ ]]'
OUT=$(sentinel); RC=$?
check "second tick on the same tip: exit 0, idle, nothing new filed" '[ "$RC" -eq 0 ] && [ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq 1 ] && [ "$(runs)" -eq 1 ]'
human_push f5 "still broken" >/dev/null
sentinel >/dev/null; RC=$?
check "a new red tip comments on the open red issue instead of filing again" '[ "$RC" -eq 3 ] && [ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq 1 ] && grep -q "Still red" "$(issue_file "$RED")"'
sed -i 's/^red_issue=.*/red_issue=/' "$(state_file)"
human_push f6 "still broken, state lost" >/dev/null
sentinel >/dev/null; RC=$?
check "with red_issue lost from state, the open P0 is found by title instead of duplicated" '[ "$RC" -eq 3 ] && [ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq 1 ] && [ "$(state_of red_issue)" = "$RED" ]'
git -C "$REPO" rm -q BROKEN; git -C "$REPO" commit -qm "human fixes main"; git -C "$REPO" push -q origin main 2>/dev/null
FIXED=$(origin_sha main)
OUT=$(sentinel); RC=$?
check "green again: exit 0, green ref set" '[ "$RC" -eq 0 ] && [ "$(origin_sha main-green)" = "$FIXED" ]'
check "the red P0 is closed with the green sha" '[ -f "$ISSUES/closed/$(printf %03d "$RED").md" ] && grep -q "green again at \`$FIXED\`" "$ISSUES/closed/$(printf %03d "$RED").md"'
check "state: red_issue cleared" '[ -z "$(state_of red_issue)" ]'

echo "── 8. parked issues close on green ──"
fixture parked
sentinel >/dev/null
make_issue 50 awaiting-integration; make_issue 51 awaiting-integration; make_issue 52 awaiting-integration
S50=$(land 50 f50)
S51=$(land 51 BROKEN)
sentinel >/dev/null; RC=$?
R=$(origin_sha main)
check "setup: tick repaired by reverting 51's push" '[ "$RC" -eq 0 ] && ! has_file "$R" BROKEN'
check "#50 (push on the green tip, shipped): closed with the landed and green shas" '[ -f "$ISSUES/closed/050.md" ] && grep -q "Landed as \`$S50\`; \`main\` green at \`$R\`" "$ISSUES/closed/050.md"'
check "#51 (its push was reverted): not closed, re-queued with the re-land note" '[ -f "$ISSUES/open/051.md" ] && grep -q "git revert $R" "$ISSUES/open/051.md" && ! grep -q "awaiting-integration" "$ISSUES/open/051.md"'
check "#52 (no tip ref, pr-mode style): untouched" '[ -f "$ISSUES/open/052.md" ] && grep -q "^labels: \[awaiting-integration\]" "$ISSUES/open/052.md" && ! grep -q "Landed" "$ISSUES/open/052.md"'
make_issue 53 awaiting-integration
S53=$(land 53 f53)
CLAUDE_CODE_SHIP_BRANCH=release sentinel >/dev/null
check "#53 landed and green but not on the ship branch: stays parked" '[ -f "$ISSUES/open/053.md" ] && grep -q "^labels: \[awaiting-integration\]" "$ISSUES/open/053.md"'
git -C "$REPO" push -q origin "origin/main:refs/heads/release" 2>/dev/null
human_push f54 "unrelated" >/dev/null
CLAUDE_CODE_SHIP_BRANCH=release sentinel >/dev/null
check "#53 closes on the next green tick once the ship branch has it" '[ -f "$ISSUES/closed/053.md" ] && grep -q "Landed as \`$S53\`" "$ISSUES/closed/053.md"'

echo "── 8k. a kept-open landing (keepOpenOnLandLabels, #532) is parked, never closed ──"
fixture keep
printf '{"issueSource":"file","issueDir":"%s","keepOpenOnLandLabels":["needs-azure"]}\n' "$ISSUES" > "$REPO/.autocoder.json"
echo .autocoder.json >> "$REPO/.git/info/exclude"
sentinel >/dev/null
make_issue 60 "awaiting-integration, needs-azure"; make_issue 61 "merging, needs-azure"; make_issue 62 awaiting-integration
S60=$(land 60 f60); S61=$(land 61 f61); S62=$(land 62 f62)
OUT=$(sentinel 2>&1); RC=$?
check "setup: the tick is green" '[ "$RC" -eq 0 ] && [ "$(origin_sha main-green)" = "$(origin_sha main)" ]'
check "#60 (parked, needs-azure): stays open and parked, no resolution comment" '[ -f "$ISSUES/open/060.md" ] && grep -q "awaiting-integration" "$ISSUES/open/060.md" && ! grep -q "^> \*\*[^*]*\*\* ✅ \*\*Issue Resolved\*\*" "$ISSUES/open/060.md"'
check "#61 (merging with no job, needs-azure): parked with the kept-open note, not closed" '[ -f "$ISSUES/open/061.md" ] && grep -q "awaiting-integration" "$ISSUES/open/061.md" && ! grep -q "^labels:.*merging" "$ISSUES/open/061.md" && grep -q "Kept open: \`needs-azure\`" "$ISSUES/open/061.md"'
check "#62 (no keep-open label): closed as before" '[ -f "$ISSUES/closed/062.md" ] && grep -q "Landed as \`$S62\`" "$ISSUES/closed/062.md" && grep -q "^> \*\*[^*]*\*\* ✅ \*\*Issue Resolved\*\*" "$ISSUES/closed/062.md"'
sentinel >/dev/null
check "a second green tick leaves #60 and #61 open with one kept-open note each" '[ -f "$ISSUES/open/060.md" ] && [ -f "$ISSUES/open/061.md" ] && [ "$(grep -c "Kept open:" "$ISSUES/open/061.md")" -eq 1 ]'

echo "── 8m. a landed hand-off whose comments cannot be read (#736) ──"
fixture unread
sentinel >/dev/null
make_issue 70 merging
S70=$(land 70 f70)
printf '\n> **2026-11-29 10:00** Landed without --own-issue.\n> <!-- autocoder-unowned-landing sha=%s -->\n' "$S70" >> "$ISSUES/open/070.md"
cp "$ISSUES/open/070.md" "$TMP/070.before"
# Azure DevOps with a failing comments endpoint: the state and labels can be read, the thread cannot.
cp -r "$(dirname "$SENTINEL")" "$TMP/unread-scripts"
printf '\nissue_get_state() { "$_ifns_BACKEND_BIN" get "$1"; }\nissue_get() { return 3; }\n' >> "$TMP/unread-scripts/issue-fns.sh"
REAL_SENTINEL="$SENTINEL"; SENTINEL="$TMP/unread-scripts/main-sentinel.sh"
sentinel >/dev/null; RC=$?
SENTINEL="$REAL_SENTINEL"
check "setup: the tick is green" '[ "$RC" -eq 0 ]'
check "#70: left exactly as it was for the next tick, not closed or parked" 'cmp -s "$TMP/070.before" "$ISSUES/open/070.md"'

echo "── 9. hand-offs whose merge job died ──"
fixture handoff
sentinel >/dev/null
sh -c 'exit 0' & DEAD=$!; wait "$DEAD" 2>/dev/null
J() { echo "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-$1"; }
make_issue 7 merging; make_issue 8 merging; make_issue 9 merging; make_issue 10 merging
make_issue 11 awaiting-integration; make_issue 13 merging; make_issue 14 P2
make_issue 15 merging; make_issue 16 merging
S7=$(land 7 f7)
S15=$(land 15 f15)
S16=$(land 16 f16)
# #16 carries a marker from an EARLIER unowned landing (another sha): no shield for this one.
printf '\n> **2026-11-28 10:00** Landed without --own-issue.\n> <!-- autocoder-unowned-landing sha=%s -->\n' "0000000000000000000000000000000000000000" >> "$ISSUES/open/016.md"
# #456: an unowned landing (no --own-issue) parked #15 under `merging` with no job.
printf '\n> **2026-11-29 10:00** Landed without --own-issue.\n> <!-- autocoder-unowned-landing sha=%s -->\n' "$S15" >> "$ISSUES/open/015.md"
echo "$DEAD" > "$(J 7).pid"
echo "$DEAD" > "$(J 8).pid"; printf '#!/bin/bash\necho reran > %q\n' "$AUTOCODER_TMP/reran-8" > "$(J 8).run.sh"
echo "$DEAD" > "$(J 9).pid"
echo "$$"   > "$(J 10).pid"
echo "$DEAD" > "$AUTOCODER_TMP/autocoder-merge-11.pid"
echo "$DEAD" > "$(J 12).pid"; echo 0 > "$(J 12).exit"; : > "$(J 12).run.sh"; : > "$(J 12).log"; touch_ago 172800 "$(J 12).exit"
echo "$DEAD" > "$(J 13).pid"; printf '#!/bin/bash\n' > "$(J 13).run.sh"; : > "$(J 13).rerun"
echo "$DEAD" > "$(J 14).pid"
cp "$ISSUES/open/014.md" "$TMP/014.before"
OUT=$(sentinel); RC=$?
check "tick green" '[ "$RC" -eq 0 ]'
check "#7 (dead job, push recorded): closed once the tip went green" '[ -f "$ISSUES/closed/007.md" ] && grep -q "Landed as \`$S7\`" "$ISSUES/closed/007.md"'
sleep 1
check "#8 (dead job, run.sh present): re-run once, issue told, still merging" '[ -f "$AUTOCODER_TMP/reran-8" ] && [ -f "$(J 8).rerun" ] && grep -q "re-ran it once" "$ISSUES/open/008.md" && grep -q "^labels: \[merging\]" "$ISSUES/open/008.md"'
check "#9 (dead job, nothing to re-run): re-queued" '! grep -q "^labels:.*merging" "$ISSUES/open/009.md" && grep -q "re-queued" "$ISSUES/open/009.md" && [ ! -f "$(J 9).pid" ]'
check "#10 (live job): untouched" 'grep -q "^labels: \[merging\]" "$ISSUES/open/010.md" && [ -f "$(J 10).pid" ] && ! grep -q "merge job" "$ISSUES/open/010.md"'
check "#11 (old pidfile name, awaiting-integration): re-queued" '! grep -q "^labels:.*awaiting-integration" "$ISSUES/open/011.md" && grep -q "re-queued" "$ISSUES/open/011.md" && [ ! -f "$AUTOCODER_TMP/autocoder-merge-11.pid" ]'
check "#12 (finished two days ago): pid, exit, run.sh, log reaped" '[ ! -e "$(J 12).pid" ] && [ ! -e "$(J 12).exit" ] && [ ! -e "$(J 12).run.sh" ] && [ ! -e "$(J 12).log" ]'
check "#13 (died again after a re-run): re-queued, not re-run twice" '! grep -q "^labels:.*merging" "$ISSUES/open/013.md" && grep -q "re-queued" "$ISSUES/open/013.md"'
check "#14 (dead pidfile, not in flight): untouched" 'cmp -s "$ISSUES/open/014.md" "$TMP/014.before"'
check "#15 (unowned landing, #456): left open under merging for its own closer" '[ -f "$ISSUES/open/015.md" ] && grep -q "^labels: \[merging\]" "$ISSUES/open/015.md" && ! grep -q "Issue Resolved\|re-queued" "$ISSUES/open/015.md"'
check "#16 (stale marker for another sha): closed as before" '[ -f "$ISSUES/closed/016.md" ] && grep -q "Landed as \`$S16\`" "$ISSUES/closed/016.md"'

echo "── 10. two concurrent ticks ──"
fixture lock
sentinel >/dev/null
RUNS_BEFORE=$(runs)
human_push f1 "new tip" >/dev/null
flock -n "$(state_file).lock" sleep 3 &
HOLDER=$!
sleep 0.3
OUT=$(sentinel); RC=$?
check "second tick exits 0 with the lock message and runs nothing" '[ "$RC" -eq 0 ] && grep -q "another tick is running" <<< "$OUT" && [ "$(runs)" -eq "$RUNS_BEFORE" ]'
wait "$HOLDER" 2>/dev/null
OUT=$(sentinel); RC=$?
check "after the lock is released the tick gates the new tip" '[ "$RC" -eq 0 ] && [ "$(runs)" -eq $((RUNS_BEFORE + 1)) ]'

echo "── 11. green ref default follows the integration branch ──"
fixture master master
sentinel >/dev/null; RC=$?
check "integration master: origin/master-green set, no main-green" '[ "$RC" -eq 0 ] && [ "$(origin_sha master-green)" = "$(origin_sha master)" ] && [ -z "$(origin_sha main-green)" ]'
human_push f1 "next" >/dev/null
AUTOCODER_GREEN_REF=proof sentinel >/dev/null
check "AUTOCODER_GREEN_REF overrides the default" '[ "$(origin_sha proof)" = "$(origin_sha master)" ]'
human_push f2 "next again" >/dev/null
AUTOCODER_GREEN_REF=proof sentinel --green-ref flag-wins >/dev/null
check "--green-ref overrides both" '[ "$(origin_sha flag-wins)" = "$(origin_sha master)" ] && [ "$(origin_sha proof)" != "$(origin_sha master)" ]'

echo "── 11r. same red, --report-only: culprit named, P0 filed, nothing pushed ──"
fixture reportonly
sentinel >/dev/null
G0=$(origin_sha main)
make_issue 41; make_issue 42 awaiting-integration; make_issue 43
A=$(land 41 fa)
B=$(land 42 BROKEN "$G0")
C=$(land 43 fc "$A")
MAIN_PUSHES=$(pushes_to main)
OUT=$(sentinel_default); RC=$?
check "exit 3 (red, not repaired)" '[ "$RC" -eq 3 ]'
check "no push to main; tip is still C" '[ "$(pushes_to main)" -eq "$MAIN_PUSHES" ] && [ "$(origin_sha main)" = "$C" ]'
check "culprit still named: B, issue 42" 'grep -q "Culprit push ${B:0:7} (issue #42)" <<< "$OUT" && grep -q "Report-only: not reverting" <<< "$OUT"'
P0=$(grep -l "names \`$B\`" "$ISSUES"/open/*.md | head -1)
check "P0 filed in the unrepaired shape, naming B and report-only" '[ -n "$P0" ] && grep -q "^title: Regression gate red on main at ${C:0:7}" "$P0" && grep -q "Report-only mode" "$P0" && grep -q "(issue #42)" "$P0"'
check "green ref unchanged; issue 42 still parked" '[ "$(origin_sha main-green)" = "$G0" ] && grep -q "^labels:.*awaiting-integration" "$(issue_file 42)"'
check "state: red_issue set, no pending fields" '[ -n "$(state_of red_issue)" ] && [ -z "$(state_of pending_revert)" ]'
OUT=$(sentinel_default --report-only); RC=$?
check "explicit --report-only: same tip is idle, nothing filed twice" '[ "$RC" -eq 0 ] && grep -q idle <<< "$OUT" && [ "$(grep -l "test-failure" "$ISSUES"/open/*.md | wc -l)" -eq 1 ]'
check "the default never pushed to main" '[ "$(pushes_to main)" -eq "$MAIN_PUSHES" ]'

echo "── 11p. prune keeps a parked issue's tip ref (#466) ──"
fixture prunes
sentinel >/dev/null
make_issue 61
make_issue 60 awaiting-integration
sed -i 's/^Body 60\.$/Depends on: #61/' "$ISSUES/open/060.md"   # hidden from the claim queue
make_issue 62
S60=$(land 60 f60); S62=$(land 62 f62)
R60=$(tip_ref "$S60"); R62=$(tip_ref "$S62")
git -C "$REPO" fetch -q origin; git -C "$REPO" checkout -q "$BR"; git -C "$REPO" reset -q --hard "origin/$BR"
for i in $(seq 1 201); do git -C "$REPO" commit -q --allow-empty -m "filler $i"; done
git -C "$REPO" push -q origin "$BR" 2>/dev/null
# A tracker whose every call fails: the parked listing cannot be read.
mkdir -p "$TMP/failgh"; printf '#!/bin/sh\nexit 1\n' > "$TMP/failgh/gh"; chmod +x "$TMP/failgh/gh"
OUT=$(PATH="$TMP/failgh:$PATH" ISSUE_SOURCE=github CLAUDE_CODE_SHIP_BRANCH=release sentinel); RC=$?
check "setup: both tip refs exist, 201 commits behind the new green tip" '[ -n "$R60" ] && [ -n "$R62" ] && [ "$(origin_sha main-green)" = "$(origin_sha main)" ]'
check "parked listing fails: says so, prunes nothing" '[ "$RC" -eq 0 ] && grep -q "could not list parked issues" <<< "$OUT" && [ -n "$(origin_sha "$R60")" ] && [ -n "$(origin_sha "$R62")" ]'
OUT=$(CLAUDE_CODE_SHIP_BRANCH=release sentinel); RC=$?
check "the parked issue with an open dependency keeps its tip ref" '[ "$RC" -eq 0 ] && [ -n "$(origin_sha "$R60")" ]'
check "an unparked issue's old tip ref is pruned" 'grep -q "pruned 1 old tip ref" <<< "$OUT" && [ -z "$(origin_sha "$R62")" ]'
check "the parked issue is still parked" 'grep -q "^labels: \[awaiting-integration\]" "$ISSUES/open/060.md"'

echo "── 11f. a failed test-failure listing files nothing and retries (#468) ──"
mkdir -p "$TMP/bin"; GHLOG="$TMP/gh.log"; : > "$GHLOG"
printf '#!/bin/bash\necho "$*" >> "%s"\nexit 1\n' "$GHLOG" > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
fixture listfail
echo broken > "$REPO/BROKEN"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "broken"
git -C "$REPO" push -q origin main 2>/dev/null
TIP=$(origin_sha main)
OUT=$(PATH="$TMP/bin:$PATH" ISSUE_SOURCE=github sentinel 2>&1); RC=$?
check "red tip, listing fails: exit 3, listed, nothing created" '[ "$RC" -eq 3 ] && grep -q "^issue list" "$GHLOG" && ! grep -q "^issue create" "$GHLOG"'
check "the tip is not recorded as tested" '[ ! -f "$(state_file)" ] || [ "$(state_of last_tested)" != "$TIP" ]'
sentinel >/dev/null; RC=$?
check "next tick with a working tracker files the one P0" '[ "$RC" -eq 3 ] && [ "$(grep -l test-failure "$ISSUES"/open/*.md | wc -l)" -eq 1 ] && [ "$(state_of last_tested)" = "$TIP" ]'

fixture listfail-repair
sentinel >/dev/null
G0=$(origin_sha main)
make_issue 42
B=$(land 42 BROKEN "$G0")
MAIN_PUSHES=$(pushes_to main); : > "$GHLOG"
OUT=$(PATH="$TMP/bin:$PATH" ISSUE_SOURCE=github sentinel 2>&1); RC=$?
check "repair path, listing fails: no revert pushed, nothing created" '[ "$RC" -eq 3 ] && [ "$(pushes_to main)" -eq "$MAIN_PUSHES" ] && grep -q "^issue list" "$GHLOG" && ! grep -q "^issue create" "$GHLOG" && [ "$(ls "$ISSUES"/open/)" = 042.md ]'

echo "── 12. config errors ──"
sentinel --loop 2>&1 >/dev/null; RC=$?
check "a flag without a value exits 1" '[ "$RC" -eq 1 ]'
bash "$SENTINEL" --repo "$REPO" >/dev/null 2>&1; RC=$?
check "no resolvable test command exits 1" '[ "$RC" -eq 1 ]'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
