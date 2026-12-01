#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_retro_label_scope.sh — `/retro --label <name>` limits every data source to
# the issues carrying the label (#492, #483): history entries, reverts, human corrections,
# repeated attempts, blocked counts, and issue and merge events. Without --label, retro.md
# never calls retro-scope.sh.
#
# Runs retro-scope.sh, revert-rate.sh --issues, and retro.md's own step-1 blocks in a
# private temp repo on the file backend with a stubbed gh, so nothing reaches a tracker.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()    { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()   { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
has()   { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 — '$3' not in: $2"; fi; }
hasnt() { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 — '$3' found in: $2"; else ok "$1"; fi; }

unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REPO="$TMP/repo"
mkdir -p "$REPO" "$TMP/bin"
git -C "$REPO" init -q
git -C "$REPO" config user.email t@example.com; git -C "$REPO" config user.name T
ISSUES_DIR="$TMP/.issues"
mkdir -p "$ISSUES_DIR"/{open,working,blocked,closed}
printf '{ "issueSource": "file", "issueDir": "%s" }\n' "$ISSUES_DIR" > "$REPO/.autocoder.json"
printf '#!/bin/bash\necho "gh stub: $*" >> "%s/gh-calls"\nexit 1\n' "$TMP" > "$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

issue() {  # issue <bucket> <n> <labels> <status>
  printf -- '---\nnumber: %s\ntitle: issue %s\nlabels: [%s]\nstatus: %s\n---\nbody\n' \
    "$2" "$2" "$3" "$4" > "$ISSUES_DIR/$1/$(printf '%03d' "$2").md"
}
# 1, 2, 4 carry `modernize` (open, closed, blocked); 3 and 5 do not.
issue open    1 "modernize, P1"            open
issue closed  2 "modernize, P2"            closed
issue open    3 "P2"                       open
issue blocked 4 "modernize, needs-design"  open
issue blocked 5 "needs-design, P3"         open

# ── retro-scope.sh issues / open ────────────────────────────────────────────
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" issues --label modernize)
check "issues: every labelled issue, open or closed" "$(echo $OUT)" "1 2 4"
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" open --label modernize | jq -c '[.[].number] | sort')
check "open: the open labelled issues, blocked ones included" "$OUT" "[1,4]"
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" issues --label nothing-has-this)
check "issues: a label nobody carries gives an empty set" "$OUT" ""
(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" issues) >/dev/null 2>&1; check "issues without --label is a usage error" "$?" "2"
(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" bogus --label x) >/dev/null 2>&1; check "an unknown command is a usage error" "$?" "2"

# ── retro-scope.sh history ──────────────────────────────────────────────────
cat > "$REPO/HISTORY.md" <<'EOF'
# Project History

This file tracks all significant changes.

---

## 2026-11-01 10:00:00 - Fix #1: first labelled fix

**What Changed**: one

---

## 2026-11-02 10:00:00 - Fix #3: unlabelled fix

**What Changed**: oops, mentions #1 in the body only

---

## 2026-11-03 10:00:00 - Blocked #4: labelled and blocked

**What Changed**: four

---

## 2026-11-04 10:00:00 - PR #2: labelled PR

**What Changed**: two

---

## 2026-11-05 10:00:00 - Regression Test Run

**What Changed**: suite

---

## 2026-11-06 10:00:00 - Fix #12: not issue 1

**What Changed**: twelve
EOF
HIST=$(bash "$SCRIPTS/retro-scope.sh" history --issues "1 2 4" "$REPO/HISTORY.md")
check "history: only the labelled issues' entries" "$(grep -c '^## ' <<<"$HIST")" "3"
has   "history keeps Fix #1"     "$HIST" "Fix #1: first labelled fix"
has   "history keeps Blocked #4" "$HIST" "Blocked #4"
has   "history keeps PR #2"      "$HIST" "PR #2"
hasnt "history drops Fix #3, though its body mentions #1" "$HIST" "Fix #3"
hasnt "history drops #12 (no prefix match on #1)" "$HIST" "Fix #12"
hasnt "history drops the regression run" "$HIST" "Regression Test Run"
hasnt "history drops the file header" "$HIST" "Project History"
HIST=$(printf -- '---\n## t - Fix #2: from a comment\nx\n---\n## t - Fix #9: other\ny\n' \
  | bash "$SCRIPTS/retro-scope.sh" history --issues "#1,#2")
check "history from stdin (the GitHub history-log comments), '#'-prefixed list" "$(grep '^## ' <<<"$HIST")" "## t - Fix #2: from a comment"
check "history with an empty issue list keeps nothing" \
  "$(bash "$SCRIPTS/retro-scope.sh" history --issues "" "$REPO/HISTORY.md")" ""

# ── retro-scope.sh events ───────────────────────────────────────────────────
RID=$(cd "$REPO" && source "$SCRIPTS/repo-id-fns.sh" && autocoder_repo_id "$REPO")
EV="$TMP/issue-events.jsonl"; ME="$TMP/merge-events.jsonl"
{
  printf '{"v":1,"repo":"%s","issue":1,"event":"claim"}\n' "$RID"
  printf '{"v":1,"repo":"%s","issue":3,"event":"claim"}\n' "$RID"
  printf '{"v":1,"repo":"other-12345678","issue":1,"event":"claim"}\n'
  printf '{"v":1,"repo":"%s","issue":null,"event":"tick"}\n' "$RID"
  printf '{"v":1,"repo":"%s","issue":true,"event":"weird"}\n' "$RID"
  printf 'not json\n'
} > "$EV"
{
  printf '{"repo":"%s","issue":2,"event":"attempt","outcome":"landed"}\n' "$RID"
  printf '{"repo":"%s","issue":3,"event":"attempt","outcome":"conflict"}\n' "$RID"
} > "$ME"
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" events --issues "1 2 4" "$EV")
check "events: only this repo's lines for the labelled issues" "$OUT" "$(printf '{"v":1,"repo":"%s","issue":1,"event":"claim"}' "$RID")"
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" events --issues "1 2 4" --any-repo "$EV" | wc -l | tr -d ' ')
check "events --any-repo keeps another repo's line for the same issue" "$OUT" "2"
OUT=$(cd "$REPO" && bash "$SCRIPTS/retro-scope.sh" events --issues "1 2 4" < "$ME" | jq -r .issue)
check "events from stdin (merge-events)" "$OUT" "2"
OUT=$(printf '{"repo":"%s","issue":[1],"event":"x"}\n{"repo":"%s","issue":{},"event":"y"}\n{"repo":"%s","issue":"1","event":"z"}\n{"repo":"%s","issue":1,"event":"ok"}\n' "$RID" "$RID" "$RID" "$RID" \
  | bash "$SCRIPTS/retro-scope.sh" events --issues 1 --repo "$RID" 2>&1 | jq -r .event 2>&1)
check "events: a list, object or string issue is skipped, not a crash" "$OUT" "ok"

# ── revert-rate.sh --issues ─────────────────────────────────────────────────
c() { (cd "$REPO" && echo "$RANDOM$RANDOM" >> f && git add f && git commit -q "$@"); }
c -m "#1: labelled work"
c -m "#3: unlabelled work"; S3=$(git -C "$REPO" rev-parse HEAD)
c -m "#2: labelled work"; S2=$(git -C "$REPO" rev-parse HEAD)
c -m "Revert autocoder push (issue #3)" -m "Autocoder-Reverts: $S3
Autocoder-Reverts-Issue: 3"
c -m "Revert autocoder push (issue #2)" -m "Autocoder-Reverts: $S2
Autocoder-Reverts-Issue: 2"
c -m "#12: other work"
c -m "#1: oops, correct the typo"
c -m "#3: oops, undo that"
git -C "$REPO" branch feature/issue-1 HEAD~1; git -C "$REPO" update-ref refs/remotes/origin/feature/issue-1 HEAD~2
git -C "$REPO" branch feature/issue-3 HEAD~3; git -C "$REPO" update-ref refs/remotes/origin/feature/issue-3 HEAD~4
OUT=$(cd "$REPO" && bash "$SCRIPTS/revert-rate.sh" --ref HEAD --issues "1 2 4" --json)
check "revert-rate --issues: landed and reverts of the labelled issues only" \
  "$(jq -c '[.landed, .reverts, .reverted_issues]' <<<"$OUT")" "[2,1,[2]]"
OUT=$(cd "$REPO" && bash "$SCRIPTS/revert-rate.sh" --ref HEAD --json)
check "revert-rate without --issues is unchanged" \
  "$(jq -c '[.landed, .reverts, .reverted_issues]' <<<"$OUT")" "[4,2,[2,3]]"
OUT=$(cd "$REPO" && bash "$SCRIPTS/revert-rate.sh" --ref HEAD --issues "" --json)
check "revert-rate with an empty --issues counts nothing" "$(jq -c '[.landed, .reverts]' <<<"$OUT")" "[0,0]"

# ── retro.md's step-1 blocks, as the command runs them ──────────────────────
steps() {  # every bash block from "## Instructions" up to "### Phase 2"
  awk '/^## Instructions/{f=1} /^### Phase 2/{f=0} f&&/^```bash/{g=1;next} g&&/^```/{g=0;next} f&&g' "$1"
}
steps "$ROOT/plugins/autocoder/commands/retro.md" > "$TMP/claude.sh"
steps "$ROOT/.agent/workflows/retro.md" > "$TMP/agent.sh"
check "retro.md: Claude and Antigravity step 1 differ only in SCRIPT_DIR resolution" \
  "$(diff <(grep -v 'issue-fns.sh\|plugins/cache' "$TMP/claude.sh") <(grep -v 'issue-fns.sh\|plugins/cache' "$TMP/agent.sh") | wc -l | tr -d ' ')" "0"
# The command resolves SCRIPT_DIR from $(pwd)/plugins/autocoder/scripts.
mkdir -p "$REPO/plugins/autocoder"
ln -s "$SCRIPTS" "$REPO/plugins/autocoder/scripts"
export AUTOCODER_ISSUE_EVENTS="$EV" AUTOCODER_MERGE_EVENTS="$ME"

SCOPED=$(cd "$REPO" && bash "$TMP/claude.sh" --label modernize 2>&1)
has   "retro --label: reports the scope" "$SCOPED" "Scoped to label 'modernize': 3 issue(s)"
has   "retro --label: history count" "$SCOPED" "Found 3 history entries for label 'modernize'"
hasnt "retro --label: no unlabelled history" "$SCOPED" "Fix #3: unlabelled fix"
has   "retro --label: scoped revert rate" "$SCOPED" "1 sentinel revert(s) / 2 landed issue(s) = 50.0%; reverted: #2"
CORR=$(sed -n '/Human corrections/,/multiple fix attempts/p' <<<"$SCOPED")
has   "retro --label: a labelled issue's correction is listed" "$CORR" "#1: oops"
hasnt "retro --label: an unlabelled issue's correction is not" "$CORR" "#3: oops"
ATT=$(sed -n '/multiple fix attempts/,/Issue tracker analysis/p' <<<"$SCOPED")
has   "retro --label: repeated attempts of a labelled issue" "$ATT" "feature/issue-1"
hasnt "retro --label: no repeated attempts of an unlabelled issue" "$ATT" "feature/issue-3"
has   "retro --label: blocked counts only the labelled blocked issue" "$SCOPED" "needs-design: 1"
has   "retro --label: history stats from the scoped history" "$SCOPED" "History stats: fixes=1, PRs=1, blocked=1, regression-runs=0"
has   "retro --label: issue events of the labelled issues" "$SCOPED" "1 claim"
has   "retro --label: merge events of the labelled issues" "$SCOPED" "1 attempt landed"
hasnt "retro --label: no unlabelled merge events" "$SCOPED" "attempt conflict"

# A tracker that cannot list the label stops the scoped retro; it must not report 0 issues.
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$ISSUES_DIR/open/003.md"
  FAILED=$(cd "$REPO" && bash "$TMP/claude.sh" --label modernize 2>&1); RC=$?
  chmod 644 "$ISSUES_DIR/open/003.md"
  check "retro --label with an unreadable tracker exits 1" "$RC" "1"
  has   "retro --label with an unreadable tracker says it could not list" "$FAILED" "Could not list the issues labelled 'modernize'"
  hasnt "retro --label with an unreadable tracker does not carry on with 0 issues" "$FAILED" "Scoped to label"
else
  echo "SKIP: unreadable-tracker case needs a non-root user"
fi

# Without --label the command must not call retro-scope.sh at all: give it a scripts
# directory whose retro-scope.sh is a tripwire.
TRIP="$TMP/trip-scripts"
mkdir -p "$TRIP"
for f in "$SCRIPTS"/*; do ln -s "$f" "$TRIP/$(basename "$f")"; done
rm "$TRIP/retro-scope.sh"
printf '#!/bin/bash\necho TRIPWIRE >> "%s/tripwire"\nexit 1\n' "$TMP" > "$TRIP/retro-scope.sh"
rm "$REPO/plugins/autocoder/scripts"; ln -s "$TRIP" "$REPO/plugins/autocoder/scripts"
PLAIN=$(cd "$REPO" && bash "$TMP/claude.sh" 2>&1)
check "retro without --label never calls retro-scope.sh" "$(cat "$TMP/tripwire" 2>/dev/null)" ""
has   "retro without --label reads the whole history" "$PLAIN" "Found 6 history entries in HISTORY.md"
has   "retro without --label: whole-history revert rate" "$PLAIN" "2 sentinel revert(s) / 4 landed issue(s) = 50.0%; reverted: #2, #3"
hasnt "retro without --label prints no scope line" "$PLAIN" "Scoped to label"
hasnt "retro without --label has no event section" "$PLAIN" "Issue and merge events"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
