#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_foreign_host_labels.sh — `claims.foreignHostLabels` (#611).
#
# A consumer running swarms on two hosts labels an issue for the host that must do
# it. This host lists the other hosts' labels in the main worktree's .autocoder.json;
# an issue carrying one is never a candidate for fix-loop-gate.sh's or
# claim-issue.sh's pick, and a dispatch to it is refused by name (dispatch-issue.sh,
# and the gate's dispatch_take for a file written with --force). Default empty:
# nothing changes. Runs in a private temp repo with its own .autocoder.json (file
# backend) and a local bare origin, so it never touches the real tracker.

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
HELPER="$SCRIPT_DIR/foreign-host-labels.sh"
export AUTOCODER_MERGE_EVENTS=/nonexistent/autocoder-test/merge-events.jsonl

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — '$2' not in: $3"; fi; }

TMP=$(mktemp -d)
trap 'git -C "$TMP/repo" worktree prune 2>/dev/null; rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"

# ── Unit: foreign-host-labels.sh ────────────────────────────────────────────
helper() { printf '%s\n' "$1" > "$TMP/h.json"; bash "$HELPER" "$TMP/h.json" 2>"$TMP/h.err"; }
assert_eq "helper: no claims key is []"            '[]' "$(helper '{}')"
assert_eq "helper: a list, deduplicated and sorted" '["host:b","host:mac"]' \
  "$(helper '{"claims":{"foreignHostLabels":["host:mac","host:b","host:mac",""]}}')"
assert_eq "helper: a string is not a list: []"     '[]' "$(helper '{"claims":{"foreignHostLabels":"host:mac"}}')"
assert_has "helper: ...and says so"                'not a list of label names' "$(cat "$TMP/h.err")"
assert_eq "helper: claims not an object: []"       '[]' "$(helper '{"claims":[]}')"
assert_eq "helper: unparseable file: []"           '[]' "$(helper 'not json')"
assert_eq "helper: missing file: []"               '[]' "$(bash "$HELPER" "$TMP/none.json")"

# ── Shared fixture ──────────────────────────────────────────────────────────
git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/repo" 2>/dev/null
R="$TMP/repo"
cd "$R" || exit 1
git config user.email test@example.com; git config user.name Test
git checkout -q -b master
echo base > README.md; git add README.md; git commit -qm base; git push -q origin master
git remote set-head origin master >/dev/null 2>&1 || true
printf '.autocoder.json\n.autocoder/\n' > .git/info/exclude

export ISSUE_SOURCE=file
export ISSUE_DIR_PATH="$TMP/issues"
export AUTOCODER_RESUME_OWN_CLAIM=0
export AUTOCODER_MANAGER=mgr
unset CLAUDE_CODE_SESSION_ID AUTOCODER_NEXT_FIX_FILE
WORK_JSON="$TMP/work.json"

cfg() {  # cfg <extra json fields>: the main worktree's .autocoder.json
  printf '{"issueSource":"file","issueDir":"%s"%s}\n' "$ISSUE_DIR_PATH" "${1:+,$1}" > "$R/.autocoder.json"
}
add_issue() {  # add_issue <num> <labels>
  printf -- '---\nnumber: %s\ntitle: Issue %s\nlabels: [%s]\nstatus: open\n---\nBody %s.\n' \
    "$1" "$1" "$2" "$1" > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md"
}
fixture() {
  rm -rf "$ISSUE_DIR_PATH" "$WORK_JSON" "$R/.autocoder/dispatch"
  mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
  add_issue 1 "bug, P0, host:mac"
  add_issue 2 "bug, P1, host:b"
  add_issue 3 "bug, P2"
  add_issue 4 "bug, P3, host:linux"
}
close_issue() {  # close_issue <num>: out of every bucket, into closed
  local f; f=$(printf '%03d.md' "$1")
  for b in open working blocked; do
    [ -f "$ISSUE_DIR_PATH/$b/$f" ] && sed 's/^status: .*/status: closed/' "$ISSUE_DIR_PATH/$b/$f" \
      > "$ISSUE_DIR_PATH/closed/$f" && rm -f "$ISSUE_DIR_PATH/$b/$f"
  done
}
gate_order() {  # the issues the gate claims, in order, until it idles
  local out="" n i
  for i in 1 2 3 4 5 6; do
    rm -f "$WORK_JSON"
    (cd "$R" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>>"$TMP/gate.err") || break
    n=$(jq -r .issue "$WORK_JSON"); out="$out $n"; close_issue "$n"
  done
  echo "${out# }"
}
claim_order() {  # the issues claim-issue.sh claims, in order, until it idles
  local out="" i env="$TMP/claim.env"
  for i in 1 2 3 4 5 6; do
    rm -f "$env"
    (cd "$R" && INTEGRATION_BRANCH=master bash "$SCRIPT_DIR/claim-issue.sh" --out "$env" >"$TMP/claim.out" 2>>"$TMP/claim.err") || break
    CLAIM_STATUS="" ISSUE_NUM=""
    # shellcheck disable=SC1090
    source "$env"
    [ "$CLAIM_STATUS" = claimed ] || break
    out="$out $ISSUE_NUM"; close_issue "$ISSUE_NUM"
    git -C "$R" checkout -q master 2>/dev/null
  done
  echo "${out# }"
}
still_open() { [ -f "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md" ] && echo yes || echo no; }

# ── 1. Unset: every issue is a candidate, in priority order ─────────────────
cfg ""; fixture
assert_eq "unset: the gate takes every issue" "1 2 3 4" "$(gate_order)"
cfg ""; fixture
assert_eq "unset: claim-issue takes every issue" "1 2 3 4" "$(claim_order)"

# ── 2. Two foreign labels: both pickers skip those issues only ──────────────
FOREIGN='"claims":{"foreignHostLabels":["host:mac","host:b"]}'
cfg "$FOREIGN"; fixture
assert_eq "foreign: the gate skips the other hosts' issues" "3 4" "$(gate_order)"
assert_eq "foreign: ...which stay open and unclaimed" "yes yes" "$(still_open 1) $(still_open 2)"
cfg "$FOREIGN"; fixture
assert_eq "foreign: claim-issue skips the other hosts' issues" "3 4" "$(claim_order)"
assert_eq "foreign: ...which stay open and unclaimed" "yes yes" "$(still_open 1) $(still_open 2)"

# ── 3. Only foreign issues left: both pickers idle ─────────────────────────
cfg "$FOREIGN"; fixture; close_issue 3; close_issue 4
rm -f "$WORK_JSON"
(cd "$R" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>&1); RC=$?
assert_eq "only foreign: the gate idles (exit 1)" 1 "$RC"
assert_eq "only foreign: claim-issue claims nothing" "" "$(claim_order)"

# ── 4. Dispatch: refused by name; with --force the gate drops it ───────────
git -C "$R" worktree add -q "$R-wt-1" -b master-wt-1
cfg "$FOREIGN"; fixture
OUT=$(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 1 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch of a foreign issue exits 1" 1 "$RC"
assert_has "...and names the label" "#1 carries host:mac: a label for another host" "$OUT"
[ -f "$R/.autocoder/dispatch/repo-wt-1" ] && bad "a refused dispatch wrote a file" || ok "a refused dispatch writes no file"
OUT=$(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 3 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch of this host's issue still works" 0 "$RC"
rm -rf "$R/.autocoder/dispatch"
(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 2 --worktree "$R-wt-1" --force >/dev/null 2>&1)
rm -f "$WORK_JSON"
(cd "$R-wt-1" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>"$TMP/disp.err"); RC=$?
assert_has "a forced foreign dispatch is dropped by the gate, by name" "dispatched #2 dropped: carries host:b (a label for another host" "$(cat "$TMP/disp.err")"
assert_eq "...which then takes its own pick" 0 "$RC"
assert_eq "...an issue of this host's" 3 "$(jq -r .issue "$WORK_JSON" 2>/dev/null)"
assert_eq "...and leaves the foreign one open" yes "$(still_open 2)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
