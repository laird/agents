#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_branch_policy_claims.sh: the claim-lock readers and the fix-loop gate
# recover an issue from a branch through the branch policy (#622, sub-task of #612).
#
# Under a custom `branch` block a pushed branch such as dev/12/login must still
# count as a claim on #12, or two workers take the same issue. The readers:
# claimed-issue-numbers.sh, sweep-abandoned-claims.sh, claim-takeover-fns.sh,
# release-gate-claim.sh, and the gate's own startup check and held-branch check.
#
# The custom pattern here, dev/{issue}/{slug}, is deliberately one that neither
# the old `issue-<N>` rule nor the default accept regexes match, so a pass proves
# the policy is read. Runs in a private temp repo with its own .autocoder.json
# (file backend) and a bare origin; never touches the real tracker.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
g() { git -c user.email=t@example.com -c user.name=T "$@"; }

unset AUTOCODER_CONFIG
git init -q --bare -b master "$TMP/origin.git"
g clone -q "$TMP/origin.git" "$TMP/repo" 2>/dev/null
cd "$TMP/repo" || exit 1
echo base > f; g add f; g commit -qm base; g push -q origin HEAD:master
echo '.autocoder.json' > .git/info/exclude

export ISSUE_SOURCE=file
export ISSUE_DIR_PATH="$TMP/issues"
WORK_JSON="$TMP/work.json"

CUSTOM='{"branch":{"pattern":"dev/{issue}/{slug}","accept":["^dev/(?<issue>[0-9]+)/"]}}'
config() { printf '%s\n' "$1" > .autocoder.json; }

reset_issues() {
  rm -rf "$ISSUE_DIR_PATH" "$WORK_JSON"
  rm -f "$(git rev-parse --absolute-git-dir)/autocoder-worker-state"
  mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
}
add_issue() {  # add_issue <num> <labels>
  cat > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md" <<EOF
---
number: $1
title: Issue $1
labels: [$2]
status: open
---
Body.
EOF
}
run_gate() { AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>"$TMP/gate.err"; echo $?; }
plan() { jq -r '.issue // empty' "$WORK_JSON" 2>/dev/null; }
push_branch() { g push -q origin "HEAD:refs/heads/$1"; }
drop_branch() { g push -q origin ":refs/heads/$1"; }
claimed() { bash "$SCRIPT_DIR/claimed-issue-numbers.sh" origin 2>/dev/null; }

# ── 1. claimed-issue-numbers.sh reads the custom name ───────────────────────
config '{}'
push_branch dev/12/login
assert_eq "no branch block: dev/12/login is not a claim" "[]" "$(claimed)"
push_branch release/2024-q1; push_branch user/1-oneoff
assert_eq "no branch block: <word>/<digits>- branches are not claims (default accept is not a lock)" "[]" "$(claimed)"
drop_branch release/2024-q1; drop_branch user/1-oneoff
config "$CUSTOM"
assert_eq "custom block: dev/12/login claims #12" "[12]" "$(claimed)"
push_branch feature/issue-30
assert_eq "custom block: an old feature/issue-N branch is still a claim" "[12, 30]" "$(claimed)"
drop_branch feature/issue-30

# ── 2. issue-120 never counts as a claim on 12 ──────────────────────────────
drop_branch dev/12/login
push_branch feature/issue-120
push_branch dev/120/other
assert_eq "issue-120 and dev/120/... claim #120 only" "[120]" "$(claimed)"
drop_branch feature/issue-120; drop_branch dev/120/other

# ── 3. The gate does not pick an issue whose custom branch is on origin ─────
push_branch dev/12/login
reset_issues
add_issue 12 "bug, P0"; add_issue 13 "bug, P1"
assert_eq "gate finds work" 0 "$(run_gate)"
assert_eq "gate skips the custom-branch-locked #12 for #13" 13 "$(plan)"
[ -f "$ISSUE_DIR_PATH/open/012.md" ] && ok "#12 left unclaimed" || bad "#12 was claimed"

reset_issues
add_issue 12 "bug, P0"
assert_eq "gate idles when its only candidate is custom-branch-locked" 1 "$(run_gate)"
drop_branch dev/12/login

# ── 4. claim-takeover-fns.sh: the custom branch is evidence of work ─────────
takeover_branch() { ( source "$SCRIPT_DIR/claim-owner.sh"; source "$SCRIPT_DIR/claim-takeover-fns.sh"; _ct_branch_exists "$1" ) && echo yes || echo no; }
assert_eq "takeover: no branch for #12, no evidence" no "$(takeover_branch 12)"
push_branch dev/12/login
assert_eq "takeover: dev/12/login on origin is evidence for #12" yes "$(takeover_branch 12)"
assert_eq "takeover: ...and not for #1" no "$(takeover_branch 1)"
drop_branch dev/12/login
g branch -q dev/14/local-only
assert_eq "takeover: a local custom branch is evidence" yes "$(takeover_branch 14)"
g branch -q -D dev/14/local-only
push_branch dev/120/other
assert_eq "takeover: dev/120/... is not evidence for #12" no "$(takeover_branch 12)"
drop_branch dev/120/other

# ── 5. release-gate-claim.sh recognises the custom branch as the issue's ────
reset_issues
add_issue 21 "bug, P0"
assert_eq "release: gate claims #21" 21 "$( run_gate >/dev/null; plan )"
g branch -q dev/21/started
rc=0; out=$(bash "$SCRIPT_DIR/release-gate-claim.sh" 21 "test release" 2>&1) || rc=$?
assert_eq "release: refused once dev/21/... exists here" 1 "$rc"
case "$out" in *"dev/21/started exists in this checkout"*) ok "release: names the resolved branch" ;;
  *) bad "release: message was: $out" ;; esac
g branch -q -D dev/21/started

# A custom branch on origin committed after the claim: a live worker holds it.
# The file backend records no claim time, so give the record one (as the GitHub
# backend does) for the tip-versus-claim comparison.
printf "21 %s x\n" "$(( $(date +%s) * 1000 ))" > "$(git rev-parse --absolute-git-dir)/autocoder-worker-state"
g checkout -q -b tmp-later
echo later > f; GIT_COMMITTER_DATE="@$(( $(date +%s) + 120 )) +0000" g commit -qam later
g push -q origin "HEAD:refs/heads/dev/21/other-worker"
g checkout -q master; g branch -q -D tmp-later
rc=0; out=$(bash "$SCRIPT_DIR/release-gate-claim.sh" 21 "test release" 2>&1) || rc=$?
assert_eq "release: a newer dev/21/... on origin clears the record only" 0 "$rc"
case "$out" in *"dev/21/other-worker on origin was pushed after"*) ok "release: names the origin branch" ;;
  *) bad "release: message was: $out" ;; esac
[ -f "$ISSUE_DIR_PATH/working/021.md" ] && ok "release: #21 stays working (the live worker's)" \
  || bad "release: #21 lost its working state"
drop_branch dev/21/other-worker

# ── 6. sweep-abandoned-claims.sh treats the custom branch as work in flight ─
# The sweep releases only claims whose owner is dead and that no branch names.
reset_issues
cat > "$ISSUE_DIR_PATH/working/031.md" <<EOF
---
number: 31
title: Issue 31
labels: [bug, P1, working]
status: working
---
Body.

<!-- comment: x -->
🔒 claim $(hostname)-999999 1000 start=1
EOF
push_branch dev/31/in-flight
AUTOCODER_SWEEP_HOST="$(hostname)" AUTOCODER_SWEEP_MIN_AGE_S=0 \
  bash "$SCRIPT_DIR/sweep-abandoned-claims.sh" >/dev/null 2>"$TMP/sweep.err"
[ -f "$ISSUE_DIR_PATH/working/031.md" ] && ok "sweep: a dead owner's claim with dev/31/... on origin is kept" \
  || bad "sweep: released #31 despite its branch: $(cat "$TMP/sweep.err")"
drop_branch dev/31/in-flight

# ── 7. The gate refuses an invalid block with exit 2, naming the key ────────
reset_issues
add_issue 40 "bug, P0"
config '{"branch":{"accept":["^dev/(?<num>[0-9]+)/"]}}'
assert_eq "invalid block: gate exits 2 (GATE_CONFIG_ERROR)" 2 "$(run_gate)"
grep -q 'branch.accept\[0\]' "$TMP/gate.err" && ok "invalid block: the key is named" \
  || bad "invalid block: stderr was: $(cat "$TMP/gate.err")"
[ -f "$ISSUE_DIR_PATH/open/040.md" ] && ok "invalid block: nothing claimed" || bad "invalid block: #40 was claimed"
rc=0; bash "$SCRIPT_DIR/claimed-issue-numbers.sh" origin >/dev/null 2>&1 || rc=$?
assert_eq "invalid block: claimed-issue-numbers.sh exits 2" 2 "$rc"
config '{"branch":{"pattern":"dev/{slug}"}}'
assert_eq "pattern without {issue}: gate exits 2" 2 "$(run_gate)"
grep -q 'branch.pattern' "$TMP/gate.err" && ok "pattern without {issue}: branch.pattern named" \
  || bad "pattern without {issue}: stderr was: $(cat "$TMP/gate.err")"

# Every other reader fails closed on an invalid block too (still the bad pattern).
assert_eq "invalid block: takeover treats the branch check as evidence" yes "$(takeover_branch 99)"
reset_issues
add_issue 41 "bug, P0"
printf '41 %s x\n' "$(( $(date +%s) * 1000 ))" > "$(git rev-parse --absolute-git-dir)/autocoder-worker-state"
mv "$ISSUE_DIR_PATH/open/041.md" "$ISSUE_DIR_PATH/working/041.md"
rc=0; out=$(bash "$SCRIPT_DIR/release-gate-claim.sh" 41 "test" 2>&1) || rc=$?
assert_eq "invalid block: release-gate-claim.sh refuses" 1 "$rc"
case "$out" in *"branch policy in .autocoder.json is invalid"*) ok "invalid block: release says why" ;;
  *) bad "invalid block: release message was: $out" ;; esac
[ -f "$ISSUE_DIR_PATH/working/041.md" ] && ok "invalid block: #41 left working" || bad "invalid block: #41 released"
rc=0; AUTOCODER_SWEEP_HOST="$(hostname)" AUTOCODER_SWEEP_MIN_AGE_S=0 \
  bash "$SCRIPT_DIR/sweep-abandoned-claims.sh" >/dev/null 2>"$TMP/sweep.err" || rc=$?
assert_eq "invalid block: the sweep exits 1" 1 "$rc"
grep -q 'releasing nothing' "$TMP/sweep.err" && ok "invalid block: the sweep releases nothing" \
  || bad "invalid block: sweep stderr was: $(cat "$TMP/sweep.err")"

# ── 8. An unreachable origin still fails open ───────────────────────────────
config "$CUSTOM"
g remote set-url origin "$TMP/nowhere.git"
assert_eq "unreachable origin: claimed-issue-numbers.sh prints []" "[]" "$(claimed)"
g remote set-url origin "$TMP/origin.git"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
