#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_branch_policy.sh — the branch-naming resolver (#620, sub-task of #612).
#
# branch_policy.py + branch-policy-fns.sh turn an issue into the branch a worker
# cuts and a branch back into its issue, from the `branch` block of
# .autocoder.json. Defaults are today's names; the writer's own patterns are
# always accepted; an invalid block exits 2 and names the key. Runs in a private
# temp repo, each case with its own config (AUTOCODER_CONFIG or the repo's own
# .autocoder.json), never in the checkout.

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
PY="$SCRIPT_DIR/branch_policy.py"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — '$2' not in: $3"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
unset AUTOCODER_CONFIG

git init -q "$TMP/repo"
cd "$TMP/repo" || exit 1
# shellcheck source=/dev/null
source "$SCRIPT_DIR/branch-policy-fns.sh"

# Run a wrapper and capture stdout, exit code and stderr.
run() { OUT=$("$@" 2>"$TMP/err"); RC=$?; ERR=$(cat "$TMP/err"); }
cfg() { printf '%s\n' "$1" > "$TMP/cfg.json"; export AUTOCODER_CONFIG="$TMP/cfg.json"; }

# ── Defaults (no config file anywhere) ──────────────────────────────────────
run issue_branch_name 12;          assert_eq "default fix name" "feature/issue-12" "$OUT"
run issue_branch_name 12 enhance;  assert_eq "default enhancement name" "enhancement/issue-12-auto" "$OUT"
for b in feature/issue-12 enhancement/issue-12-auto fix/issue-12 fix/12-login \
         refs/heads/feature/issue-12 origin/feature/issue-12; do
  run issue_from_branch "$b"; assert_eq "default recovers 12 from $b" "12/0" "$OUT/$RC"
done
run issue_from_branch feature/issue-120; assert_eq "feature/issue-120 is 120, not 12" "120" "$OUT"
run issue_from_branch master;            assert_eq "master names no issue (exit 1)" "/1" "$OUT/$RC"
run issue_branch_glob;                   assert_eq "default fix glob" "feature/issue-*" "$OUT"
run issue_branch_glob enhance;           assert_eq "default enhancement glob" "enhancement/issue-*-auto" "$OUT"
run branch_policy_check;                 assert_eq "no config is valid" "0" "$RC"

# A config with no branch block is the defaults too.
cfg '{"issueSource":"file"}'
run issue_branch_name 7; assert_eq "no branch block = defaults" "feature/issue-7" "$OUT"

# ── The repo's own .autocoder.json is read when AUTOCODER_CONFIG is unset ────
unset AUTOCODER_CONFIG
printf '{"branch":{"pattern":"team/{issue}-work"}}\n' > "$TMP/repo/.autocoder.json"
run issue_branch_name 5; assert_eq "checkout's own config is used" "team/5-work" "$OUT"
rm -f "$TMP/repo/.autocoder.json"

# ── Slugged pattern round trip ──────────────────────────────────────────────
cfg '{"branch":{"pattern":"{kind}/{issue}-{slug}","enhancementPattern":"{kind}/{issue}-{slug}"}}'
run issue_branch_name 42 fix "Login fails: on Safari!!"
assert_eq "slugged fix name" "bug/42-login-fails-on-safari" "$OUT"
run issue_from_branch "$OUT"; assert_eq "slugged fix round trip" "42" "$OUT"
run issue_branch_name 43 enhance "Add a dark mode"
assert_eq "slugged enhancement name" "enhancement/43-add-a-dark-mode" "$OUT"
run issue_from_branch "$OUT"; assert_eq "slugged enhancement round trip" "43" "$OUT"
run issue_branch_name 44 fix "$(printf 'x%.0s' {1..60}) tail"
assert_eq "slug cut to 40 characters" "bug/44-$(printf 'x%.0s' {1..40})" "$OUT"
run issue_branch_name 42;     assert_eq "{slug} without a title exits 2" "2" "$RC"
assert_has "missing title names the key" "branch.pattern" "$ERR"
run issue_branch_name 42 fix '!!!'; assert_eq "title with no slug characters exits 2" "2" "$RC"
run issue_branch_glob; assert_eq "slugged glob" "*/*-*" "$OUT"

# ── Ticket-key pattern round trip ───────────────────────────────────────────
cfg '{"branch":{"pattern":"TEAM-{issue}/work"}}'
run issue_branch_name 9; assert_eq "ticket-key name" "TEAM-9/work" "$OUT"
run issue_from_branch "TEAM-9/work"; assert_eq "ticket-key round trip" "9" "$OUT"
run issue_from_branch "feature/issue-9"; assert_eq "defaults still accepted with no accept key" "9" "$OUT"

# Python API: the same round trips through import.
run python3 - "$SCRIPT_DIR" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import branch_policy as bp
p = bp.load()
n = p.name(9)
assert p.issue_of(n) == "9", n
assert p.glob("fix") == "TEAM-*/work"
try:
    bp.Policy({"pattern": "x/{nope}"})
except bp.PolicyError as e:
    assert e.key == "branch.pattern", e.key
else:
    raise SystemExit("unknown placeholder not refused")
print("ok")
PY
assert_eq "Python API round trip and PolicyError.key" "ok/0" "$OUT/$RC"

# ── The writer's pattern is accepted even when accept would not match it ────
cfg '{"branch":{"pattern":"wip/{issue}","accept":["^never-(?<issue>[0-9]+)$"]}}'
run issue_from_branch "wip/31"; assert_eq "writer pattern always accepted" "31" "$OUT"
run issue_from_branch "never-32"; assert_eq "configured accept still applies" "32" "$OUT"
run issue_from_branch "fix/12-login"; assert_eq "accept replaces the default list" "/1" "$OUT/$RC"

# ── Both named-group spellings ──────────────────────────────────────────────
cfg '{"branch":{"accept":["^pcre/(?<issue>[0-9]+)$","^py/(?P<issue>[0-9]+)$"]}}'
run issue_from_branch "pcre/3"; assert_eq "(?<issue>...) spelling" "3" "$OUT"
run issue_from_branch "py/4";   assert_eq "(?P<issue>...) spelling" "4" "$OUT"

# ── Refusals: exit 2, key named ─────────────────────────────────────────────
refuse() {  # label config want-key
  cfg "$2"
  run branch_policy_check
  assert_eq "$1 exits 2" "2" "$RC"
  assert_has "$1 names $3" "$3" "$ERR"
  run issue_branch_name 1
  assert_eq "$1: name refuses too (no fallback)" "2/" "$RC/$OUT"
}
refuse "pattern without {issue}"    '{"branch":{"pattern":"feature/work"}}'          "branch.pattern"
refuse "enhancementPattern without {issue}" '{"branch":{"enhancementPattern":"enh/x"}}' "branch.enhancementPattern"
refuse "accept without issue group" '{"branch":{"accept":["^feature/([0-9]+)$"]}}'   "branch.accept[0]"
refuse "second accept bad"          '{"branch":{"accept":["^a/(?<issue>[0-9]+)$","^b/[0-9]+$"]}}' "branch.accept[1]"
refuse "unknown placeholder"        '{"branch":{"pattern":"feature/{issue}-{ticket}"}}' "branch.pattern"
refuse "accept that does not compile" '{"branch":{"accept":["^feature/(?<issue>[0-9]+"]}}' "branch.accept[0]"
refuse "accept not a list"          '{"branch":{"accept":"^x/(?<issue>[0-9]+)$"}}'   "branch.accept"
refuse "unknown key"                '{"branch":{"patern":"x/{issue}"}}'              "branch.patern"
refuse "branch not an object"       '{"branch":"feature/issue-{issue}"}'             "branch"
cfg '{"branch":{"accept":["^x/(?<issue>[0-9]+)$"]}}'
run issue_from_branch "x/1"; assert_eq "valid config after refusals reads fine" "1" "$OUT"

# ── An explicit config path that does not exist is refused ─────────────────
export AUTOCODER_CONFIG="$TMP/no-such.json"
run issue_branch_name 1; assert_eq "missing AUTOCODER_CONFIG file exits 2" "2/" "$RC/$OUT"
run python3 "$PY" --config "$TMP/no-such.json" check; assert_eq "missing --config file exits 2" "2" "$RC"
unset AUTOCODER_CONFIG
run issue_branch_name 012; assert_eq "zero-padded issue is normalised" "feature/issue-12" "$OUT"

# ── scan: a listing on stdin, one python process (#622) ──────────────────────
cfg '{"branch":{"pattern":"dev/{issue}/{slug}"}}'
LIST=$'dev/12/login\nfeature/issue-30\nhotfix/7177\nwip/issue-120x\nmaster\n'
assert_eq "scan: the policy's names only (writer pattern, default accept)" \
  $'12 dev/12/login\n30 feature/issue-30' "$(printf '%s' "$LIST" | python3 "$PY" scan)"
assert_eq "scan --claims: policy plus the older claim rules" \
  $'12 dev/12/login\n30 feature/issue-30\n7177 hotfix/7177\n120 wip/issue-120x' \
  "$(printf '%s' "$LIST" | python3 "$PY" scan --claims)"
assert_eq "issues_in_branches wraps scan" "12 dev/12/login" \
  "$(source "$SCRIPT_DIR/branch-policy-fns.sh"; printf 'dev/12/login\n' | issues_in_branches)"
cfg '{"branch":{"accept":["("]}}'
run sh -c "printf 'x\n' | python3 '$PY' scan --claims"; assert_eq "scan: invalid block exits 2" "2" "$RC"
run python3 "$PY" scan --bogus;   assert_eq "scan: unknown flag exits 64" "64" "$RC"
unset AUTOCODER_CONFIG

# ── Usage ───────────────────────────────────────────────────────────────────
run issue_branch_name 12 sideways; assert_eq "unknown kind exits 2" "2" "$RC"
run python3 "$PY" bogus;           assert_eq "unknown command exits 64" "64" "$RC"

echo
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
