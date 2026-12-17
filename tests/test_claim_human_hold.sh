#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_claim_human_hold.sh — the gate's pick, a manager's dispatch and
# claim-issue.sh skip an issue a person holds under the `assignment` policy
# (#615, sub-task of #613; the detection itself is human-hold.sh, #614).
# Hermetic: file backend in a private temp repo with its own .autocoder.json and
# a local bare origin; AUTOCODER_BOT_LOGIN is set, so gh is never asked.
set -uo pipefail
PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_has() { if printf '%s' "$3" | grep -Fq -- "$2"; then ok "$1"; else bad "$1 — '$2' not in: $3"; fi; }
assert_lacks() { if printf '%s' "$3" | grep -Fq -- "$2"; then bad "$1 — '$2' unexpectedly in: $3"; else ok "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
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

unset AUTOCODER_CONFIG ISSUE_DIR_PATH
export ISSUE_SOURCE=file
export AUTOCODER_BOT_LOGIN="swarm-self"
export AUTOCODER_RESUME_OWN_CLAIM=0
WORK_JSON="$TMP/work.json"

POLICY='"assignment": {"humanHolds": ["assignee", "working-label-without-claim-comment"], "botLogins": ["my-swarm-bot"], "handoffLabel": "swarm-take"}'
config() {  # config [policy-json-fragment]
  if [ -n "${1:-}" ]; then
    printf '{"issueSource": "file", "issueDir": "%s", %s}\n' "$ISSUES" "$1" > "$MAIN/.autocoder.json"
  else
    printf '{"issueSource": "file", "issueDir": "%s"}\n' "$ISSUES" > "$MAIN/.autocoder.json"
  fi
}

reset() {
  git -C "$MAIN" checkout -q master 2>/dev/null
  git -C "$MAIN" for-each-ref --format='%(refname:short)' refs/heads/feature/ | xargs -r git -C "$MAIN" branch -q -D
  rm -rf "$ISSUES" "$WORK_JSON"
  rm -f "$(git -C "$MAIN" rev-parse --absolute-git-dir)/autocoder-worker-state"
  mkdir -p "$ISSUES"/{open,working,blocked,closed}
}

# issue NUM PRIORITY "labels" [assignee]
issue() {
  {
    printf -- '---\nnumber: %s\ntitle: Issue %s\npriority: %s\nlabels: [%s]\nstatus: open\n' "$1" "$1" "$2" "$3"
    [ -n "${4:-}" ] && printf 'assignee: %s\n' "$4"
    printf -- '---\nBody %s.\n' "$1"
  } > "$ISSUES/open/$(printf '%03d' "$1").md"
}

# run_gate → sets GATE_RC, GATE_ERR, PLAN_ISSUE
run_gate() {
  rm -f "$WORK_JSON"
  GATE_ERR=$(AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>&1 >/dev/null)
  GATE_RC=$?
  PLAN_ISSUE=$(jq -r '.issue // empty' "$WORK_JSON" 2>/dev/null)
}

# run_claim [args] → sets RC, OUTPUT, ISSUE_NUM
run_claim() {
  local env="$TMP/claim.env"
  rm -f "$env"
  OUTPUT=$(INTEGRATION_BRANCH=master bash "$SCRIPT_DIR/claim-issue.sh" --out "$env" "$@" 2>&1)
  RC=$?
  CLAIM_STATUS="" ISSUE_NUM=""
  [ -f "$env" ] && source "$env"
}

# ── Gate: a person is assigned to the top issue → report it, claim the next ──
reset; config "$POLICY"
issue 1 P1 "bug, P1" alice
issue 2 P2 "bug, P2"
run_gate
assert_eq "gate: claims work" 0 "$GATE_RC"
assert_eq "gate: skips the held #1 and claims #2" 2 "$PLAN_ISSUE"
assert_has "gate: reports the hold" "human-held #1: alice (assignee)" "$GATE_ERR"
assert_eq "gate: the held issue is left open, unclaimed" yes "$([ -f "$ISSUES/open/001.md" ] && echo yes || echo no)"

# ── The person adds the hand-off label → the next tick claims it ──────────
reset; config "$POLICY"
issue 1 P1 "bug, P1, swarm-take" alice
issue 2 P2 "bug, P2"
run_gate
assert_eq "gate: hand-off label → claims the person's #1" 1 "$PLAN_ISSUE"
assert_lacks "gate: hand-off label → no hold reported" "human-held" "$GATE_ERR"

# ── The person unassigns → claimed ────────────────────────────────────────
reset; config "$POLICY"
issue 1 P1 "bug, P1"
run_gate
assert_eq "gate: unassigned → claims #1" 1 "$PLAN_ISSUE"

# ── A worker's own login, or a listed bot, never reads as a person ────────
reset; config "$POLICY"
issue 1 P1 "bug, P1" swarm-self
run_gate
assert_eq "gate: the swarm's own assignment is not a hold" 1 "$PLAN_ISSUE"
reset; config "$POLICY"
issue 1 P1 "bug, P1" my-swarm-bot
run_gate
assert_eq "gate: a botLogins assignment is not a hold" 1 "$PLAN_ISSUE"

# ── Only held issues → idle, each reported ────────────────────────────────
reset; config "$POLICY"
issue 1 P1 "bug, P1" alice
issue 2 P2 "bug, P2" bob
run_gate
assert_eq "gate: every issue held → idle" 1 "$GATE_RC"
assert_has "gate: idle tick reports #1" "human-held #1: alice (assignee)" "$GATE_ERR"
assert_has "gate: idle tick reports #2" "human-held #2: bob (assignee)" "$GATE_ERR"

# ── No assignment block → unchanged: an assigned issue is claimed ─────────
reset; config ""
issue 1 P1 "bug, P1" alice
run_gate
assert_eq "gate, no policy: the assigned #1 is claimed as before" 1 "$PLAN_ISSUE"
assert_lacks "gate, no policy: nothing reported" "human-held" "$GATE_ERR"

# ── A manager's dispatch of a held issue is dropped, not claimed ──────────
if [ -f "$SCRIPT_DIR/dispatch-issue.sh" ]; then
  reset; config "$POLICY"
  issue 1 P1 "bug, P1" alice
  issue 2 P2 "bug, P2"
  if bash "$SCRIPT_DIR/dispatch-issue.sh" 1 --worktree "$MAIN" --note "test dispatch" >/dev/null 2>&1; then
    run_gate
    assert_has "dispatch: a held issue is dropped" "dispatched #1 dropped: a person holds it" "$GATE_ERR"
    assert_eq "dispatch: the gate claims #2 instead" 2 "$PLAN_ISSUE"
  else
    bad "dispatch: dispatch-issue.sh accepted the dispatch"
  fi
fi

# ── claim-issue.sh, targeted: /fix N on a held issue exits 1 ──────────────
reset; config "$POLICY"
issue 1 P1 "bug, P1" alice
issue 2 P2 "bug, P2"
run_claim 1
assert_eq "claim 1: held → exit 1" 1 "$RC"
assert_has "claim 1: says who holds it" "human-held #1: alice (assignee)" "$OUTPUT"
assert_eq "claim 1: still open, not working" yes "$([ -f "$ISSUES/open/001.md" ] && echo yes || echo no)"
assert_eq "claim 1: no branch made" "" "$(git -C "$MAIN" branch --list 'feature/issue-1')"

# ── claim-issue.sh, priority pick: skips the held issue ───────────────────
run_claim
assert_eq "claim pick: exit 0" 0 "$RC"
assert_eq "claim pick: skips the held #1 and claims #2" 2 "$ISSUE_NUM"
assert_has "claim pick: reports the hold" "human-held #1: alice (assignee)" "$OUTPUT"

# ── claim-issue.sh, targeted, after the hand-off label ────────────────────
reset; config "$POLICY"
issue 1 P1 "bug, P1, swarm-take" alice
run_claim 1
assert_eq "claim 1, hand-off label: exit 0" 0 "$RC"
assert_eq "claim 1, hand-off label: claimed" 1 "$ISSUE_NUM"

# ── claim-issue.sh, targeted, on a `working` hand-off: the lock checks judge it ──
# The file backend returns no comments, so a `working` issue would read as a
# hand-added label; a targeted /fix on it stays the pre-claimed hand-off.
reset; config "$POLICY"
issue 1 P1 "bug, P1, working"
mv "$ISSUES/open/001.md" "$ISSUES/working/001.md"
run_claim 1
assert_eq "claim 1, working hand-off with a policy: exit 0" 0 "$RC"
assert_eq "claim 1, working hand-off with a policy: claimed" 1 "$ISSUE_NUM"
assert_lacks "claim 1, working hand-off with a policy: not reported as held" "human-held" "$OUTPUT"

# ── …but a person's assignment on a `working` issue still holds it ────────
reset; config "$POLICY"
issue 1 P1 "bug, P1, working" alice
mv "$ISSUES/open/001.md" "$ISSUES/working/001.md"
run_claim 1
assert_eq "claim 1, working and assigned to a person: exit 1" 1 "$RC"
assert_has "claim 1, working and assigned to a person: says who" "human-held #1: alice (assignee)" "$OUTPUT"

# ── claim-issue.sh without a policy: unchanged ────────────────────────────
reset; config ""
issue 1 P1 "bug, P1" alice
run_claim 1
assert_eq "claim 1, no policy: claimed as before" 1 "$ISSUE_NUM"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
