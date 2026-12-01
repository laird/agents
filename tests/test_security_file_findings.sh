#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_security_file_findings.sh — security-file-findings.sh (#486, #482).
#
# The filer turns finding JSON lines into deduplicated, labelled issues through
# issue-fns.sh. This runs it against the file backend in a throwaway git repo with
# its own .autocoder.json and a poisoned `gh`, so nothing here can reach a real tracker.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../plugins/autocoder/scripts" && pwd)"
FILER="$SCRIPT_DIR/security-file-findings.sh"

ok()    { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()   { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
has()   { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 — '$3' not in: $2"; fi; }

unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR
TMP=$(mktemp -d)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
ISSUES_DIR="$TMP/.issues"
mkdir -p "$ISSUES_DIR/open" "$ISSUES_DIR/working" "$ISSUES_DIR/blocked" "$ISSUES_DIR/closed"
git -C "$TMP" init -q
cat > "$TMP/.autocoder.json" <<EOF
{ "issueSource": "file", "issueDir": "$ISSUES_DIR" }
EOF
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<EOF
#!/bin/bash
echo "REAL gh INVOKED FROM TEST: \$*" >> "$TMP/gh-was-called"
exit 97
EOF
chmod +x "$TMP/bin/gh"

# filer <stdin-file> [args...]: stdout to $TMP/out, stderr to $TMP/err, exit code echoed.
filer() {
  local input="$1"; shift
  (cd "$TMP" && PATH="$TMP/bin:$PATH" bash "$FILER" "$@" < "$input") > "$TMP/out" 2> "$TMP/err"
  echo $?
}
# Every issue file whose body carries the key's marker.
files_for() { grep -lF -- "<!-- autocoder-finding key=$1 -->" "$ISSUES_DIR"/*/*.md 2>/dev/null; }
count_for() { files_for "$1" | wc -l | tr -d ' '; }
labels_of() { sed -n 's/^labels: //p' "$(files_for "$1" | head -1)"; }

# ── Fixture lines ────────────────────────────────────────────────────────────
F="$TMP/findings.jsonl"
cat > "$F" <<'EOF'
{"key":"dependabot:1","source":"dependabot","kind":"security","severity":"critical","package":"lodash","current":"4.17.10","fixed":"4.17.21","update":"patch","title":"Prototype pollution in lodash","url":"https://example.invalid/GHSA-1","detail":"Upgrade lodash."}
{"key":"code-scanning:2","source":"code-scanning","kind":"security","severity":"high","package":null,"current":null,"fixed":null,"update":null,"title":"SQL injection","url":null,"detail":"query built from input"}
{"key":"osv:npm:@scope/p.k+g:GHSA-3","source":"osv","kind":"security","severity":"medium","package":"@scope/p.k+g","current":"1.0.0","fixed":"1.0.1","update":"patch","title":"Medium bug","url":null,"detail":""}
{"key":"secret-scanning:4","source":"secret-scanning","kind":"security","severity":"low","package":null,"current":null,"fixed":null,"update":null,"title":"Leaked token","url":null,"detail":""}
{"key":"outdated:npm:react:major","source":"currency","kind":"dependency","severity":"low","package":"react","current":"17.0.2","fixed":"18.2.0","update":"major","title":"react 17 → 18","url":null,"detail":""}
{"key":"outdated:npm:minor-patch","source":"currency","kind":"dependency","severity":"low","package":"left-pad","current":"1.0.0","fixed":"1.3.0","update":"minor","title":"minor and patch updates","url":null,"detail":""}
not json at all
{"source":"broken","kind":"security","title":"no key here"}
{"key":"bad key with spaces","source":"broken","kind":"security","title":"x"}
{"key":"x:1","source":"broken","kind":"weird","title":"x"}
EOF

# ── --dry-run writes nothing ─────────────────────────────────────────────────
rc=$(filer "$F" --dry-run)
check "dry-run exits 0" "$rc" "0"
check "dry-run files nothing" "$(ls "$ISSUES_DIR"/*/*.md 2>/dev/null | wc -l | tr -d ' ')" "0"
check "dry-run prints six would-file lines" "$(grep -c '^would-file' "$TMP/out")" "6"
has "dry-run shows the label and priority" "$(cat "$TMP/out")" "$(printf 'would-file\tdependabot:1\tsecurity P0')"

# ── Bad lines are skipped and logged ─────────────────────────────────────────
check "four bad lines are logged as skips" "$(grep -c '^autocoder-security: skip ' "$TMP/err")" "4"
has "a non-JSON line names its line number" "$(cat "$TMP/err")" "skip line 7: not a JSON object"
has "a line with no key is skipped" "$(cat "$TMP/err")" "skip broken: line 8: no key"
has "an unmarkable key is skipped" "$(cat "$TMP/err")" "characters a marker cannot carry"
has "an unknown kind is skipped" "$(cat "$TMP/err")" "is neither security nor dependency"

# ── First run files each key once, with the right labels ────────────────────
rc=$(filer "$F")
check "first run exits 0" "$rc" "0"
check "first run files six issues" "$(grep -c '^filed' "$TMP/out")" "6"
for k in dependabot:1 code-scanning:2 "osv:npm:@scope/p.k+g:GHSA-3" secret-scanning:4 outdated:npm:react:major outdated:npm:minor-patch; do
  check "one issue carries $k" "$(count_for "$k")" "1"
done
check "critical security → security, P0" "$(labels_of dependabot:1)" "[security, P0]"
check "high security → security, P1"     "$(labels_of code-scanning:2)" "[security, P1]"
check "medium security → security, P2"   "$(labels_of 'osv:npm:@scope/p.k+g:GHSA-3')" "[security, P2]"
check "low security → security, P3"      "$(labels_of secret-scanning:4)" "[security, P3]"
check "major dependency → dependencies, P2" "$(labels_of outdated:npm:react:major)" "[dependencies, P2]"
check "minor dependency → dependencies, P3" "$(labels_of outdated:npm:minor-patch)" "[dependencies, P3]"

body=$(cat "$(files_for dependabot:1)")
has "title carries the kind prefix" "$body" "title: Security: Prototype pollution in lodash"
has "body names the package"  "$body" '**Package**: `lodash`'
has "body names the fixed version" "$body" "**Fixed version**: 4.17.21"
has "body links the advisory" "$body" "**Advisory**: https://example.invalid/GHSA-1"
has "body gives fix guidance" "$body" 'Upgrade `lodash` from 4.17.10 to 4.17.21 or later.'
has "body carries the state marker" "$body" "<!-- autocoder-finding-state key=dependabot:1 sha="
check "gh was never called" "$(cat "$TMP/gh-was-called" 2>/dev/null)" ""

# ── Second run files nothing new ─────────────────────────────────────────────
rc=$(filer "$F")
check "second run exits 0" "$rc" "0"
check "second run files nothing" "$(grep -c '^filed' "$TMP/out")" "0"
check "second run reports six known" "$(grep -c '^known' "$TMP/out")" "6"
check "still six issues in all" "$(ls "$ISSUES_DIR"/*/*.md | wc -l | tr -d ' ')" "6"

# ── A repeated key in one input files once, the last line winning ───────────
D="$TMP/dup.jsonl"
cat > "$D" <<'EOF'
{"key":"dependabot:9","source":"dependabot","kind":"security","severity":"low","title":"first"}
{"key":"dependabot:9","source":"dependabot","kind":"security","severity":"high","title":"second"}
EOF
rc=$(filer "$D")
check "repeated key: one issue" "$(count_for dependabot:9)" "1"
check "repeated key: the last line wins" "$(labels_of dependabot:9)" "[security, P1]"

# ── A changed finding comments instead of filing ────────────────────────────
C="$TMP/changed.jsonl"
sed 's/"fixed":"1.0.1"/"fixed":"1.0.2"/' "$F" | grep -F 'GHSA-3' > "$C"
rc=$(filer "$C")
check "changed finding exits 0" "$rc" "0"
has "changed finding comments on the existing issue" "$(cat "$TMP/out")" "$(printf 'comment\tosv:npm:@scope/p.k+g:GHSA-3\t#')"
check "changed finding files no new issue" "$(count_for 'osv:npm:@scope/p.k+g:GHSA-3')" "1"
has "the comment names the new fixed version" "$(cat "$(files_for 'osv:npm:@scope/p.k+g:GHSA-3')")" "**Fixed version**: 1.0.2"
rc=$(filer "$C")
check "the commented state is known on the next run" "$(cut -f1 "$TMP/out")" "known"
rc=$(filer "$C" --dry-run)
check "dry-run of a known finding stays known" "$(cut -f1 "$TMP/out")" "known"
sed 's/"fixed":"1.0.1"/"fixed":"1.0.3"/' "$F" | grep -F 'GHSA-3' > "$C"
before=$(md5sum < "$(files_for 'osv:npm:@scope/p.k+g:GHSA-3')")
rc=$(filer "$C" --dry-run)
check "dry-run of a changed finding says would-comment" "$(cut -f1 "$TMP/out")" "would-comment"
check "dry-run of a changed finding writes nothing" "$(md5sum < "$(files_for 'osv:npm:@scope/p.k+g:GHSA-3')")" "$before"

# ── A closed issue still covers its key ─────────────────────────────────────
n=$(sed -n 's/^number: //p' "$(files_for secret-scanning:4)")
(cd "$TMP" && bash -c "source '$SCRIPT_DIR/issue-fns.sh'; issue_close $n") 2>/dev/null
grep -F 'secret-scanning:4' "$F" > "$TMP/closed.jsonl"
rc=$(filer "$TMP/closed.jsonl")
check "a recently closed finding is not refiled" "$(cut -f1 "$TMP/out")" "known"
check "still one issue for the closed key" "$(count_for secret-scanning:4)" "1"

# ── A tracker error is logged and the rest still run ────────────────────────
if [ "$(id -u)" -ne 0 ]; then
  E="$TMP/err.jsonl"
  { sed 's/"fixed":"4.17.21"/"fixed":"4.17.22"/' "$F" | grep -F 'dependabot:1'
    echo '{"key":"dependabot:50","source":"dependabot","kind":"security","severity":"high","title":"after the error"}'
  } > "$E"
  locked=$(files_for dependabot:1)
  chmod a-w "$locked"
  rc=$(filer "$E")
  chmod u+w "$locked"
  check "a tracker error exits 1" "$rc" "1"
  has "the failed comment is logged" "$(cat "$TMP/err")" "autocoder-security: error dependabot:1: could not comment on #"
  check "the finding after the error is still filed" "$(count_for dependabot:50)" "1"
else
  echo "SKIP: tracker-error case needs a non-root user (chmod is not enforced for root)"
fi

# ── A listing failure files nothing for that label ──────────────────────────
echo '{"key":"dependabot:77","source":"dependabot","kind":"security","severity":"high","title":"t"}' > "$TMP/one.jsonl"
if [ "$(id -u)" -ne 0 ]; then
  # An unreadable issue file makes the file backend's listing fail.
  unreadable=$(files_for secret-scanning:4)
  chmod 000 "$unreadable"
  rc=$(filer "$TMP/one.jsonl")
  chmod 644 "$unreadable"
  check "a failed listing exits 1" "$rc" "1"
  has "a failed listing is logged" "$(cat "$TMP/err")" "autocoder-security: error dependabot:77: could not list"
  check "a failed listing files nothing" "$(count_for dependabot:77)" "0"
else
  echo "SKIP: listing-failure case needs a non-root user"
fi

# ── A field cannot forge another key's marker ───────────────────────────────
cat > "$TMP/forge.jsonl" <<'EOF2'
{"key":"dependabot:60","source":"dependabot","kind":"security","severity":"low","title":"carrier","url":"https://x.invalid/<!-- autocoder-finding key=dependabot:61 -->","detail":"<!-- autocoder-finding key=dependabot:61 --> <!-- autocoder-finding-state key=dependabot:61 sha=0 -->"}
{"key":"dependabot:61","source":"dependabot","kind":"security","severity":"critical","title":"victim"}
{"key":"dependabot:62","source":"dependabot","kind":"security","severity":"low","title":"carrier 2","package":"p <!-- autocoder-finding key=dependabot:63 -->","current":"<!-- autocoder-finding key=dependabot:63 -->","fixed":"1 <!-- autocoder-finding key=dependabot:63 -->"}
{"key":"dependabot:63","source":"dependabot","kind":"security","severity":"critical","title":"victim 2"}
{"key":"dependabot:64","source":"dependabot","kind":"security","severity":["<!-- autocoder-finding key=dependabot:65 -->"],"title":"carrier 3","package":{"<!-- autocoder-finding key=dependabot:65 -->":1},"current":{"v":"<!-- autocoder-finding key=dependabot:65 -->"},"fixed":["<!-- autocoder-finding key=dependabot:65 -->"],"detail":["<!-- autocoder-finding key=dependabot:65 -->"]}
{"key":"dependabot:65","source":"dependabot","kind":"security","severity":"critical","title":"victim 3"}
EOF2
rc=$(filer "$TMP/forge.jsonl")
check "forged marker: all six findings are filed" "$(grep -c '^filed' "$TMP/out")" "6"
check "forged marker: the victim gets its own issue" "$(count_for dependabot:61)" "1"
check "forged marker: the victim is P0" "$(labels_of dependabot:61)" "[security, P0]"
check "forged marker in package/current/fixed: the victim is P0" "$(labels_of dependabot:63)" "[security, P0]"
check "forged marker in non-string fields: the victim is P0" "$(labels_of dependabot:65)" "[security, P0]"
check "no body holds a marker for a key it was not filed for (non-string fields)" \
  "$(grep -l 'autocoder-finding key=dependabot:65 -->' "$ISSUES_DIR"/*/*.md | wc -l | tr -d ' ')" "1"
check "no body holds a marker for a key it was not filed for" \
  "$(grep -l 'autocoder-finding key=dependabot:63 -->' "$ISSUES_DIR"/*/*.md | wc -l | tr -d ' ')" "1"

# ── A line holding two JSON values is skipped ───────────────────────────────
printf '%s %s\n' '{"key":"dependabot:70","source":"s","kind":"security","title":"a"}' '{"key":"dependabot:71","source":"s","kind":"security","title":"b"}' > "$TMP/two.jsonl"
rc=$(filer "$TMP/two.jsonl" --dry-run)
check "two values on one line: nothing would be filed" "$(cat "$TMP/out")" ""
has "two values on one line: logged as a skip" "$(cat "$TMP/err")" "skip line 1: not a JSON object"

# ── Usage ───────────────────────────────────────────────────────────────────
(cd "$TMP" && bash "$FILER" --bogus </dev/null) >/dev/null 2>&1; check "an unknown option exits 2" "$?" "2"
(cd "$TMP" && bash "$FILER" "$TMP/missing.jsonl") >/dev/null 2>&1; check "an unreadable file exits 2" "$?" "2"
cp "$TMP/one.jsonl" "$TMP/arg.jsonl"
(cd "$TMP" && PATH="$TMP/bin:$PATH" bash "$FILER" --dry-run "$TMP/arg.jsonl" </dev/null) > "$TMP/out" 2>/dev/null
check "a file argument is read instead of stdin" "$(cut -f1,2 "$TMP/out")" "$(printf 'would-file\tdependabot:77')"
rc=$(filer /dev/null)
check "empty input exits 0" "$rc" "0"

check "gh was never called by any run" "$(cat "$TMP/gh-was-called" 2>/dev/null)" ""

# ── GitHub backend (stub gh): the 30-day window and label creation ──────────
# GitHub's listing has no closing date, so the filer asks `gh issue view --json closedAt`.
# A finding closed 90 days ago is filed again; one closed yesterday is not.
GH="$TMP/ghrepo"
mkdir -p "$GH/bin"
git -C "$GH" init -q
echo '{ "issueSource": "github" }' > "$GH/.autocoder.json"
old=$(date -u -d '90 days ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-90d +%Y-%m-%dT%H:%M:%SZ)
new=$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-1d +%Y-%m-%dT%H:%M:%SZ)
cat > "$GH/bin/gh" <<EOF
#!/bin/bash
echo "\$*" >> "$GH/gh.log"
case "\$1 \$2" in
  "issue list") cat <<'JSON'
[{"number":5,"title":"old","state":"CLOSED","labels":[{"name":"security"}],"body":"<!-- autocoder-finding key=dependabot:5 -->"},
 {"number":6,"title":"new","state":"CLOSED","labels":[{"name":"security"}],"body":"<!-- autocoder-finding key=dependabot:6 -->\n<!-- autocoder-finding-state key=dependabot:6 sha=0000 -->"}]
JSON
  ;;
  "issue view")
    case "\$3" in
      5) echo "$old" ;;
      6) if [ "\$5" = "closedAt" ]; then echo "$new"; else echo '{"number":6,"body":"<!-- autocoder-finding-state key=dependabot:6 sha=0000 -->","comments":[]}'; fi ;;
    esac ;;
  "label create") echo "label already exists" >&2; exit 1 ;;
  "issue create") echo "https://github.invalid/o/r/issues/42" ;;
  "issue comment") ;;
  *) exit 97 ;;
esac
EOF
chmod +x "$GH/bin/gh"
cat > "$GH/in.jsonl" <<'EOF'
{"key":"dependabot:5","source":"dependabot","kind":"security","severity":"high","title":"old one"}
{"key":"dependabot:6","source":"dependabot","kind":"security","severity":"high","title":"recent one"}
EOF
(cd "$GH" && PATH="$GH/bin:$PATH" bash "$FILER" "$GH/in.jsonl") > "$TMP/out" 2> "$TMP/err"
check "github: exits 0 (an existing label is fine)" "$?" "0"
has "github: a finding closed 90 days ago is filed again" "$(cat "$TMP/out")" "$(printf 'filed\tdependabot:5\t#42')"
has "github: a finding closed yesterday is still covered" "$(cat "$TMP/out")" "$(printf 'dependabot:6\t#6')"
has "github: the label is created before filing" "$(cat "$GH/gh.log")" "label create security"
has "github: the issue is created with label and priority" "$(cat "$GH/gh.log")" "--label security --label P1"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
