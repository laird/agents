#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# The scripts that CUT an issue branch follow `.autocoder.json` `branch` (#621, sub-task
# of #612): claim-issue.sh, start-issue-work.sh and worker-state-fns.sh name the branch
# through branch-policy-fns.sh, and an invalid block is refused at startup (fix-config.sh,
# claim-issue.sh, start-issue-work.sh) naming the key, never replaced by the defaults.
# File backend, private temp repo with its own .autocoder.json and a local bare origin:
# nothing here can reach the real tracker.

set -uo pipefail

PASS=0
FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_grep() { if grep -Fq -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 — '$3' not in $2"; fi; }
assert_has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 — '$3' not in: $2" ;; esac; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
unset AUTOCODER_CONFIG CLAUDE_CODE_SESSION_ID AUTOCODER_NEXT_FIX_FILE   # a new session resumes (case 6), not this one

git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/main" 2>/dev/null
MAIN="$TMP/main"
cd "$MAIN" || exit 1
git config user.email test@example.com
git config user.name Test
git checkout -q -b master
echo test > README.md
git add README.md && git commit -q -m initial && git push -q origin master
git remote set-head origin master >/dev/null 2>&1 || true

ISSUES="$TMP/issues"   # outside the checkout, so branch switches never move it
mkdir -p "$ISSUES/open" "$ISSUES/working" "$ISSUES/blocked" "$ISSUES/closed"

config() { # config '<branch block JSON or empty>'
  if [ -n "$1" ]; then
    printf '{"issueSource": "file", "issueDir": "%s", "branch": %s}\n' "$ISSUES" "$1" > "$MAIN/.autocoder.json"
  else
    printf '{"issueSource": "file", "issueDir": "%s"}\n' "$ISSUES" > "$MAIN/.autocoder.json"
  fi
}
issue() { # issue NUM PRIORITY "labels" "title"
  printf -- '---\nnumber: %s\ntitle: %s\npriority: %s\nlabels: [%s]\nstatus: open\n---\nBody %s.\n' \
    "$1" "$4" "$3" "$2" "$1" > "$ISSUES/open/$(printf '%03d' "$1").md"
}
run_claim() { # run_claim [args...]; sets RC, OUTPUT and sources the hand-back
  local env="$TMP/claim.env"
  rm -f "$env"
  OUTPUT=$(INTEGRATION_BRANCH=master bash "$SCRIPT_DIR/claim-issue.sh" --out "$env" "$@" 2>&1)
  RC=$?
  CLAIM_STATUS="" ISSUE_NUM="" FIX_BRANCH=""
  [ -f "$env" ] && source "$env"
}
fresh() { # back to master with no worker record, so each case claims afresh
  git checkout -q master
  rm -f "$(git rev-parse --absolute-git-dir)/autocoder-worker-state"
}

CUSTOM='{"pattern": "team/{issue}-{slug}", "enhancementPattern": "feat/{kind}-{issue}"}'

# ── 1. claim-issue.sh cuts the configured name, and its comment names it
config "$CUSTOM"
issue 23 "bug, P1" P1 "Login page: crash on submit"
run_claim 23
assert_eq "claim: exit 0" 0 "$RC"
assert_eq "claim: status claimed" claimed "$CLAIM_STATUS"
assert_eq "claim: on the configured branch" "team/23-login-page-crash-on-submit" "$(git branch --show-current)"
assert_eq "claim: FIX_BRANCH handed back" "team/23-login-page-crash-on-submit" "$FIX_BRANCH"
assert_grep "claim: work-started comment names the configured branch" "$ISSUES/working/023.md" "team/23-login-page-crash-on-submit"
if grep -Fq "feature/issue-23" "$ISSUES/working/023.md"; then bad "claim: no default name left in the comment"; else ok "claim: no default name left in the comment"; fi

# ── 2. the remote-branch lock looks for the configured name
fresh
issue 20 "bug, P2" P2 "Some other bug"
git push -q origin "master:refs/heads/team/20-claimed-elsewhere"
run_claim 20
assert_eq "remote lock: a named claim on #20 is refused" 1 "$RC"
assert_has "remote lock: the message names the rival branch" "$OUTPUT" "team/20-claimed-elsewhere"
assert_eq "remote lock: #20 stays open (nothing written)" yes "$([ -f "$ISSUES/open/020.md" ] && echo yes || echo no)"
run_claim
# Selection skips #20 either way: claimed-issue-numbers.sh reads the configured name as a
# claim and drops it up front (#622), or the per-issue remote check skips it (#621).
case "$OUTPUT" in
  *"Remote branch team/20-claimed-elsewhere already exists — skipping issue #20"*|*"live remote branch (excluded from claiming): [20]"*)
    ok "remote lock: selection skips #20" ;;
  *) bad "remote lock: selection skips #20 — neither skip message in: $OUTPUT" ;;
esac
assert_eq "remote lock: selection claims nothing else" "" "$ISSUE_NUM"

# ── 3. an invalid block is refused before any write, naming the key
fresh
issue 24 "bug, P1" P1 "Another"
config '{"pattern": "team/no-number"}'
run_claim 24
assert_eq "invalid: claim-issue exits 1" 1 "$RC"
assert_has "invalid: claim-issue names branch.pattern" "$OUTPUT" "branch.pattern"
assert_eq "invalid: #24 not claimed" yes "$([ -f "$ISSUES/open/024.md" ] && echo yes || echo no)"
assert_eq "invalid: still on master" master "$(git branch --show-current)"

FC_OUT=$(bash "$SCRIPT_DIR/fix-config.sh" --out "$TMP/fc.env" 2>&1); FC_RC=$?
assert_eq "invalid: fix-config exits non-zero" 1 "$FC_RC"
assert_has "invalid: fix-config names branch.pattern" "$FC_OUT" "branch.pattern"

SW_OUT=$(bash "$SCRIPT_DIR/start-issue-work.sh" 24 2>&1); SW_RC=$?
assert_eq "invalid: start-issue-work exits 2" 2 "$SW_RC"
assert_has "invalid: start-issue-work names branch.pattern" "$SW_OUT" "branch.pattern"
assert_eq "invalid: start-issue-work claimed nothing" yes "$([ -f "$ISSUES/open/024.md" ] && echo yes || echo no)"

config '{"accept": ["^team/(?P<number>[0-9]+)"]}'
run_claim 24
assert_eq "invalid accept: claim-issue exits 1" 1 "$RC"
assert_has "invalid accept: names branch.accept[0]" "$OUTPUT" "branch.accept[0]"

# ── 4. start-issue-work.sh cuts the configured fix and enhancement names
fresh
config "$CUSTOM"
issue 11 "bug, P1" P1 "Real work"
issue 12 "enhancement, P2" P2 "A feature"
SW_OUT=$(bash "$SCRIPT_DIR/start-issue-work.sh" 11 2>&1); SW_RC=$?
assert_eq "start: fix exit 0" 0 "$SW_RC"
assert_eq "start: on the configured fix branch" "team/11-real-work" "$(git branch --show-current)"
assert_grep "start: comment names the configured branch" "$ISSUES/working/011.md" "team/11-real-work"
SW_OUT=$(bash "$SCRIPT_DIR/start-issue-work.sh" 11 2>&1); SW_RC=$?
assert_eq "start: re-run resumes on the same branch" "0 team/11-real-work" "$SW_RC $(git branch --show-current)"
git checkout -q master
SW_OUT=$(bash "$SCRIPT_DIR/start-issue-work.sh" 12 --phase enhance 2>&1); SW_RC=$?
assert_eq "start: enhance exit 0" 0 "$SW_RC"
assert_eq "start: on the configured enhancement branch ({kind} = enhancement)" "feat/enhancement-12" "$(git branch --show-current)"

# ── 5. an existing branch wins over a re-slugged title (no second branch after a title edit)
fresh
(
  source "$SCRIPT_DIR/branch-policy-fns.sh"
  git branch -q "team/40-old-title" master
  assert_eq "existing: the existing branch is chosen over the new title's slug" \
    "team/40-old-title" "$(issue_branch_for 40 fix "A brand new title")"
  assert_eq "existing: an issue with no branch gets the cut name" \
    "team/41-a-brand-new-title" "$(issue_branch_for 41 fix "A brand new title")"
  git push -q origin "master:refs/heads/team/42-pushed"
  git fetch -q origin
  assert_eq "existing: a fetched origin branch counts too" "team/42-pushed" "$(issue_branch_for 42 fix "Other")"
  assert_eq "remote: lists the issue's branches on origin" "team/42-pushed" "$(issue_remote_branches 42)"
  assert_eq "remote: nothing for an issue with none" "" "$(issue_remote_branches 43)"
  assert_eq "remote: 4 is not 42" "" "$(issue_remote_branches 4)"
  echo "$PASS $FAIL" > "$TMP/sub.counts"
)
read -r PASS FAIL < "$TMP/sub.counts"

# ── 6. worker-state-fns.sh resumes onto the policy's branch, not the default name
fresh
source "$SCRIPT_DIR/issue-fns.sh"
source "$SCRIPT_DIR/worker-state-fns.sh"
issue 50 "bug, P2" P2 "Resume me"
run_claim 50
assert_eq "resume: claimed onto the configured branch" "team/50-resume-me" "$(git branch --show-current)"
git checkout -q master
PLAN=$(worker_resume_plan 2>&1); PRC=$?
assert_eq "resume: plan offered" 0 "$PRC"
assert_eq "resume: switched back to the configured branch" "team/50-resume-me" "$(git branch --show-current)"

# ── 7. no block: today's names, unchanged
fresh
config ""
issue 60 "bug, P2" P2 "Default naming"
run_claim 60
assert_eq "default: claim cuts feature/issue-60" "feature/issue-60" "$(git branch --show-current)"
git checkout -q master
issue 61 "enhancement, P2" P2 "Default enhancement"
bash "$SCRIPT_DIR/start-issue-work.sh" 61 --phase enhance >/dev/null 2>&1
assert_eq "default: enhance cuts enhancement/issue-61-auto" "enhancement/issue-61-auto" "$(git branch --show-current)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
