#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_claim_tier_order.sh — the 3-tier claim order (#484, sub-task of #482).
#
# Both pickers, fix-loop-gate.sh and claim-issue.sh, rank candidates by tier
# before priority: tier 1 is `hotfix` or P0 (a hotfix label before a bare P0),
# tier 2 is `security` or `dependencies`, tier 3 is the rest, enhancements
# included. `.autocoder.json` `tiers` overrides the label sets.
#
# Each picker is driven over the same fixture until it runs dry: claim, record,
# close, repeat. Runs in a private temp repo with its own .autocoder.json (file
# backend) and a local bare origin, so it never touches the real tracker.

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
export AUTOCODER_MERGE_EVENTS=/nonexistent/autocoder-test/merge-events.jsonl

assert_eq() {
  if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS + 1))
  else echo "FAIL: $1 — want '$2', got '$3'"; FAIL=$((FAIL + 1)); fi
}

# ── Unit: claim_tiers.py ────────────────────────────────────────────────────
key() {  # key <labels comma-separated> [tiers-json]
  python3 - "$SCRIPT_DIR" "$1" "${2:-}" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
from claim_tiers import tier_key, DEFAULT_TIERS
tiers = json.loads(sys.argv[3]) if sys.argv[3] else DEFAULT_TIERS
print(*tier_key([l for l in sys.argv[2].split(",") if l], tiers))
PY
}
assert_eq "hotfix: tier 1, by label"            "0 0" "$(key hotfix,P2)"
assert_eq "P0 alone: tier 1, after labels"      "0 1" "$(key bug,P0)"
assert_eq "security P0: tier 1 by P0"           "0 1" "$(key security,P0)"
assert_eq "security P3: tier 2"                 "1 0" "$(key security,P3)"
assert_eq "dependencies enhancement: tier 2"    "1 0" "$(key dependencies,enhancement,P3)"
assert_eq "plain P1 bug: tier 3"                "2 0" "$(key bug,P1)"
assert_eq "tiering off: one tier"               "0 0" "$(key hotfix,P0 '[]')"
assert_eq "custom tiers"                        "0 0" "$(key urgent,P3 '[["urgent"]]')"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"

cfg() {  # cfg <path> <extra json fields>
  printf '{"issueSource":"file","issueDir":"%s"%s}\n' "$ISSUE_DIR_PATH" "${2:+,$2}" > "$1"
}
assert_eq "invalid tiers: defaults, with a note" "0 0|ignoring invalid" "$(
  printf '{"tiers":"hotfix"}' > "$TMP/bad.json"
  python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from claim_tiers import load_tiers, tier_key
print(*tier_key(["hotfix"], load_tiers(sys.argv[2])), end="")' "$SCRIPT_DIR" "$TMP/bad.json" 2>"$TMP/bad.err"
  printf '|'; grep -o 'ignoring invalid' "$TMP/bad.err")"

# ── Shared fixture ──────────────────────────────────────────────────────────
git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/repo" 2>/dev/null
cd "$TMP/repo" || exit 1
git config user.email test@example.com; git config user.name Test
git checkout -q -b master
echo base > README.md; git add README.md; git commit -qm base; git push -q origin master
git remote set-head origin master >/dev/null 2>&1 || true
echo ".autocoder.json" > .git/info/exclude

export ISSUE_SOURCE=file
export ISSUE_DIR_PATH="$TMP/issues"
export AUTOCODER_RESUME_OWN_CLAIM=0
WORK_JSON="$TMP/work.json"

add_issue() {  # add_issue <num> <labels>
  printf -- '---\nnumber: %s\ntitle: Issue %s\nlabels: [%s]\nstatus: open\n---\nBody %s.\n' \
    "$1" "$1" "$2" "$1" > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md"
}
fixture() {
  rm -rf "$ISSUE_DIR_PATH" "$WORK_JSON"
  mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
  add_issue 1 "bug, P1"
  add_issue 2 "enhancement, P0"
  add_issue 3 "bug, security, P3"
  add_issue 4 "bug, hotfix, P2"
  add_issue 5 "bug, security, P0"
  add_issue 6 "enhancement, dependencies, P3"
  add_issue 7 "bug, P0"
  add_issue 8 "enhancement, P1"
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
  for i in 1 2 3 4 5 6 7 8 9 10; do
    rm -f "$WORK_JSON"
    AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>>"$TMP/gate.err" || break
    n=$(jq -r .issue "$WORK_JSON"); out="$out $n"; close_issue "$n"
  done
  echo "${out# }"
}
claim_order() {  # the issues claim-issue.sh claims, in order, until it idles
  local out="" i env="$TMP/claim.env"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    rm -f "$env"
    INTEGRATION_BRANCH=master bash "$SCRIPT_DIR/claim-issue.sh" --out "$env" >/dev/null 2>>"$TMP/claim.err" || break
    CLAIM_STATUS="" ISSUE_NUM=""
    # shellcheck disable=SC1090
    source "$env"
    [ "$CLAIM_STATUS" = claimed ] || break
    out="$out $ISSUE_NUM"; close_issue "$ISSUE_NUM"
    git checkout -q master 2>/dev/null
  done
  echo "${out# }"
}

# hotfix P2 > security P0 and P0 bug > P0 enhancement > security P3 > deps
# enhancement > P1 bug > P1 enhancement.
WANT="4 5 7 2 3 6 1 8"

cfg .autocoder.json ""; fixture
GATE=$(gate_order)
assert_eq "gate: default tier order" "$WANT" "$GATE"
cfg .autocoder.json ""; fixture
CLAIM=$(claim_order)
assert_eq "claim-issue: default tier order" "$WANT" "$CLAIM"
assert_eq "both pickers agree" "$GATE" "$CLAIM"

# tiers: [] turns tiering off: priority order, bugs before enhancements.
OFF="5 7 1 4 3 2 8 6"
cfg .autocoder.json '"tiers":[]'; fixture
assert_eq "gate: tiers [] is plain priority order" "$OFF" "$(gate_order)"
cfg .autocoder.json '"tiers":[]'; fixture
assert_eq "claim-issue: tiers [] is plain priority order" "$OFF" "$(claim_order)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
