#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_extra_blocking_labels.sh — `claims.extraBlockingLabels` (#706).
#
# A consumer names its own blocking labels (e.g. one for "waits on a named person")
# in the main worktree's .autocoder.json. An issue carrying one is never a candidate
# for fix-loop-gate.sh's or claim-issue.sh's pick, the GitHub backend leaves it out
# of the claimable queue, and a dispatch to it is refused by name (dispatch-issue.sh,
# and the gate's dispatch_take for a file written with --force), exactly like
# `needs-approval`. Default empty: nothing changes. Runs in a private temp repo with
# its own .autocoder.json (file backend, and a stubbed `gh`) and a local bare origin,
# so it never touches the real tracker.

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
HELPER="$SCRIPT_DIR/extra-blocking-labels.sh"
export AUTOCODER_MERGE_EVENTS=/nonexistent/autocoder-test/merge-events.jsonl

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — '$2' not in: $3"; fi; }

TMP=$(mktemp -d)
trap 'git -C "$TMP/repo" worktree prune 2>/dev/null; rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"

# ── Unit: extra-blocking-labels.sh ──────────────────────────────────────────
helper() { printf '%s\n' "$1" > "$TMP/h.json"; bash "$HELPER" "$TMP/h.json" 2>"$TMP/h.err"; }
assert_eq "helper: no claims key is []"             '[]' "$(helper '{}')"
assert_eq "helper: a list, deduplicated and sorted" '["needs-ops","waits-on-operator"]' \
  "$(helper '{"claims":{"extraBlockingLabels":["waits-on-operator","needs-ops","waits-on-operator",""]}}')"
assert_eq "helper: a string is not a list: []"      '[]' "$(helper '{"claims":{"extraBlockingLabels":"needs-ops"}}')"
assert_has "helper: ...and says so"                 'not a list of label names' "$(cat "$TMP/h.err")"
assert_eq "helper: claims not an object: []"        '[]' "$(helper '{"claims":[]}')"
assert_eq "helper: unparseable file: []"            '[]' "$(helper 'not json')"
assert_eq "helper: missing file: []"                '[]' "$(bash "$HELPER" "$TMP/none.json")"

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
  add_issue 1 "bug, P0, waits-on-operator"
  add_issue 2 "bug, P1, needs-ops"
  add_issue 3 "bug, P2"
  add_issue 4 "bug, P3"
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

# ── 2. Two extra labels: both pickers skip those issues only ────────────────
EXTRA='"claims":{"extraBlockingLabels":["waits-on-operator","needs-ops"]}'
cfg "$EXTRA"; fixture
assert_eq "extra: the gate skips the held issues" "3 4" "$(gate_order)"
assert_eq "extra: ...which stay open and unclaimed" "yes yes" "$(still_open 1) $(still_open 2)"
cfg "$EXTRA"; fixture
assert_eq "extra: claim-issue skips the held issues" "3 4" "$(claim_order)"
assert_eq "extra: ...which stay open and unclaimed" "yes yes" "$(still_open 1) $(still_open 2)"
grep -q 'waits-on-operator' "$ISSUE_DIR_PATH/open/001.md" && ok "extra: the label is left on the issue" \
  || bad "extra: the label is left on the issue"

# ── 3. Only held issues left: both pickers idle ────────────────────────────
cfg "$EXTRA"; fixture; close_issue 3; close_issue 4
rm -f "$WORK_JSON"
(cd "$R" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>&1); RC=$?
assert_eq "only held: the gate idles (exit 1)" 1 "$RC"
assert_eq "only held: claim-issue claims nothing" "" "$(claim_order)"

# ── 4. Dispatch: refused like needs-approval; with --force the gate drops it ─
git -C "$R" worktree add -q "$R-wt-1" -b master-wt-1
cfg "$EXTRA"; fixture
add_issue 5 "bug, P2, needs-approval"
BUILTIN=$(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 5 --worktree "$R-wt-1" 2>&1); BRC=$?
OUT=$(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 1 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch of a held issue exits like a built-in blocking label" "$BRC" "$RC"
assert_eq "...which is 1" 1 "$RC"
assert_has "...and names the label, in the built-in's message" "dispatch-issue: refused: #1 carries waits-on-operator: blocked from autonomous work" "$OUT"
assert_has "the built-in's message has the same shape" "dispatch-issue: refused: #5 carries needs-approval: blocked from autonomous work" "$BUILTIN"
[ -f "$R/.autocoder/dispatch/repo-wt-1" ] && bad "a refused dispatch wrote a file" || ok "a refused dispatch writes no file"
OUT=$(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 3 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch of an unheld issue still works" 0 "$RC"
rm -rf "$R/.autocoder/dispatch"
(cd "$R" && bash "$SCRIPT_DIR/dispatch-issue.sh" 2 --worktree "$R-wt-1" --force >/dev/null 2>&1)
rm -f "$WORK_JSON"
(cd "$R-wt-1" && AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>"$TMP/disp.err"); RC=$?
assert_has "a forced held dispatch is dropped by the gate, by name" "dispatched #2 dropped: carries needs-ops" "$(cat "$TMP/disp.err")"
assert_eq "...which then takes its own pick" 0 "$RC"
assert_eq "...an unheld issue" 3 "$(jq -r .issue "$WORK_JSON" 2>/dev/null)"
assert_eq "...and leaves the held one open" yes "$(still_open 2)"

# ── 5. GitHub backend: the claimable queue leaves the held issue out ───────
mkdir -p "$TMP/bin"
cat > "$TMP/gh-issues.json" <<'JSON'
[
  {"number": 1, "title": "held",    "body": "", "labels": [{"name":"P0"},{"name":"waits-on-operator"}], "state": "OPEN"},
  {"number": 2, "title": "builtin", "body": "", "labels": [{"name":"P1"},{"name":"needs-approval"}], "state": "OPEN"},
  {"number": 3, "title": "free",    "body": "", "labels": [{"name":"P2"}], "state": "OPEN"}
]
JSON
cat > "$TMP/bin/gh" <<STUB
#!/bin/bash
if [ "\$1" = "issue" ] && [ "\$2" = "list" ]; then cat "\${GH_FIXTURE:-$TMP/gh-issues.json}"; exit 0; fi
echo "MOCK: unhandled gh call: \$*" >&2; exit 1
STUB
chmod +x "$TMP/bin/gh"
gh_backend() { (cd "$R" && BASH_ENV="" PATH="$TMP/bin:$PATH" "$SCRIPT_DIR/issues-gh.sh" "$@"); }
cfg ""
assert_eq "gh, unset: the held issue is claimable" "[1,3]" "$(gh_backend list --state open | jq -c '[.[].number] | sort')"
cfg "$EXTRA"
assert_eq "gh, extra: the held issue is left out like needs-approval" "[3]" "$(gh_backend list --state open | jq -c '[.[].number] | sort')"
assert_eq "gh, extra: /review-blocked's list is unchanged" "[2]" "$(gh_backend list --state blocked | jq -c '[.[].number] | sort')"
jq '[.[0]]' "$TMP/gh-issues.json" > "$TMP/gh-held-only.json"
(cd "$R" && GH_FIXTURE="$TMP/gh-held-only.json" BASH_ENV="" PATH="$TMP/bin:$PATH" "$SCRIPT_DIR/issues-gh.sh" any-claimable >/dev/null 2>&1); RC=$?
assert_eq "gh, extra: any-claimable is false when only a held issue remains" 1 "$RC"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
