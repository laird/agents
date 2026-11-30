#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_issue_list_open_labelled.sh — open issues by label, whoever holds them (#473).
#
# `issue_list --state open` is the claimable queue. The GitHub backend drops every
# issue under `working`, `merging` or `awaiting-integration` there, so a lookup by
# one of those labels always came back empty: main-sentinel.sh never closed a
# parked issue, never re-queued a dead merge job's issue, and pruned tip refs a
# parked issue still needed. The file backend lists only its open/ bucket, so an
# issue it keeps in working/ is missed the same way. `issue_list_open_labelled`
# lists every state and keeps the open rows.
#
# Both backends run for real here: the GitHub one against a stubbed `gh` that
# honours --state and --label, the file one in a throwaway repo.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../plugins/autocoder/scripts" && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
numbers() { jq -c '[.[].number] | sort'; }

unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR ISSUE_DIR_PATH AUTOCODER_REQUIRED_LABEL
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ── GitHub backend ───────────────────────────────────────────────────────────
GHREPO="$TMP/gh-repo"; mkdir -p "$GHREPO" "$TMP/bin"
git -C "$GHREPO" init -q
echo '{ "issueSource": "github" }' > "$GHREPO/.autocoder.json"
cat > "$TMP/gh-issues.json" <<'EOF'
[
  {"number": 4,  "title": "parked",              "body": "", "labels": [{"name":"awaiting-integration"}], "state": "OPEN"},
  {"number": 5,  "title": "claimable P2",        "body": "", "labels": [{"name":"P2"}], "state": "OPEN"},
  {"number": 6,  "title": "merge job running",   "body": "", "labels": [{"name":"merging"}], "state": "OPEN"},
  {"number": 20, "title": "parked, then closed", "body": "", "labels": [{"name":"awaiting-integration"}], "state": "CLOSED"},
  {"number": 21, "title": "Main red: held",      "body": "", "labels": [{"name":"test-failure"},{"name":"working"}], "state": "OPEN"},
  {"number": 22, "title": "Main red: old",       "body": "", "labels": [{"name":"test-failure"}], "state": "CLOSED"}
]
EOF
# `gh issue list` honouring --state and --label, as the real one does; GH_FAIL fails it.
cat > "$TMP/bin/gh" <<STUB
#!/bin/bash
[ "\$1 \$2" = "issue list" ] || { echo "unhandled gh call: \$*" >&2; exit 1; }
[ -z "\${GH_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
state=open label=""
while [ \$# -gt 0 ]; do
  case "\$1" in --state) state="\$2"; shift ;; --label) label="\$2"; shift ;; esac; shift
done
jq --arg s "\$state" --arg l "\$label" '[.[] | select(\$s == "all" or (.state | ascii_downcase) == \$s)
  | select(\$l == "" or (.labels | map(.name) | index(\$l)))]' "$TMP/gh-issues.json"
STUB
chmod +x "$TMP/bin/gh"
gh_run() { (cd "$GHREPO" && BASH_ENV="" PATH="$TMP/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; $1"); }

check "github: the claimable queue by label drops a parked issue (why the lookup cannot use it)" \
  "$(gh_run 'issue_list --state open --label awaiting-integration' 2>/dev/null | numbers)" "[]"
check "github: open awaiting-integration issues, the closed one left out" \
  "$(gh_run 'issue_list_open_labelled awaiting-integration' 2>/dev/null | numbers)" "[4]"
check "github: open merging issues" \
  "$(gh_run 'issue_list_open_labelled merging' 2>/dev/null | numbers)" "[6]"
check "github: a test-failure issue a worker holds still counts as open" \
  "$(gh_run 'issue_list_open_labelled test-failure' 2>/dev/null | numbers)" "[21]"
GH_FAIL=1 gh_run 'issue_list_open_labelled merging' >/dev/null 2>&1
check "github: a failed listing fails the call instead of reading as none" "$([ $? -ne 0 ] && echo failed)" "failed"

# ── file backend ─────────────────────────────────────────────────────────────
FREPO="$TMP/file-repo"; ISSUES="$FREPO/.issues"
mkdir -p "$ISSUES"/{open,working,blocked,closed}
git -C "$FREPO" init -q
echo "{ \"issueSource\": \"file\", \"issueDir\": \"$ISSUES\" }" > "$FREPO/.autocoder.json"
cat > "$TMP/bin-poison-gh" <<'EOF'
#!/bin/bash
echo "real gh invoked from the file-backend test" >&2; exit 97
EOF
mkdir -p "$TMP/poison"; mv "$TMP/bin-poison-gh" "$TMP/poison/gh"; chmod +x "$TMP/poison/gh"
seed() {  # number bucket labels
  printf -- '---\nnumber: %s\ntitle: Issue %s\nlabels: [%s]\nstatus: %s\n---\nBody.\n' "$1" "$1" "$3" "$2" \
    > "$ISSUES/$2/$(printf '%03d' "$1").md"
}
file_run() { (cd "$FREPO" && PATH="$TMP/poison:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; $1"); }
seed 30 open merging
seed 31 closed merging
seed 32 working "awaiting-integration"
check "file: the claimable queue by label misses an issue held in working/" \
  "$(file_run 'issue_list --state open --label awaiting-integration' 2>/dev/null | numbers)" "[]"
check "file: open merging issues, wherever the backend keeps them" \
  "$(file_run 'issue_list_open_labelled merging' 2>/dev/null | numbers)" "[30]"
check "file: open awaiting-integration issues" \
  "$(file_run 'issue_list_open_labelled awaiting-integration' 2>/dev/null | numbers)" "[32]"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
