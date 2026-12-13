#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_issue_deps.sh — issue dependencies (issue-deps.sh).
#
# Workers must work issues in an order their dependencies allow: the claimable
# queue (`issue_list --state open`) leaves out issues whose "Depends on" /
# "Blocked by" issues are still open, `issue_any_claimable` agrees, and
# `issue_unmet_dependencies` names what an explicitly dispatched issue waits on.
#
# Like test_issue_fns.sh, this runs the file backend inside a throwaway git
# repo with a poisoned `gh`, so nothing here can reach a real tracker.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../plugins/autocoder/scripts" && pwd)"

ok()   { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }

# The tracker comes from the throwaway repo's .autocoder.json alone. An inherited
# ISSUE_SOURCE (a worker or merge job exports github) would make issue-config.sh
# warn on stderr, and the stderr checks below compare it exactly.
unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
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

run() { (cd "$TMP" && PATH="$TMP/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; $1") 2>/dev/null; }
run_err() { (cd "$TMP" && PATH="$TMP/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; $1" 2>&1 >/dev/null); }

issue() {  # issue <bucket> <number> <title> <body>
  printf -- '---\nnumber: %s\ntitle: %s\nlabels: [P1, subtask]\nstatus: %s\n---\n%b\n' \
    "$2" "$3" "$1" "$4" > "$ISSUES_DIR/$1/$(printf '%03d' "$2").md"
}

# A feature split like autocoder's decomposition template writes it:
#   10 (closed)  ← 11 depends on 10 → free
#   12 (open)    ← 13 depends on 11 and 12 → waits on both
#   14 "Blocked by #12" → waits; 15 names only its parent and a parallel sibling → free
#   16 depends on a number that doesn't exist → fails open, free
#   17 depends on 18, which is being worked → waits
issue closed  10 "Schema"        "Done already."
issue open    11 "Model"         "## Dependencies\n- Sub-task of #9\n- Depends on: #10 — needs the schema"
issue open    12 "Fetch"         "## Dependencies\n- Sub-task of #9\n- Can run in parallel with: #11"
issue open    13 "Wire up"       "## Dependencies\n- Sub-task of #9\n- **Depends on: #11 and #12** (consumes both)"
issue open    14 "Docs"          "Blocked by #12."
issue open    15 "Renderer"      "## Dependencies\n- Sub-task of #9\n- Can run in parallel with: #12, #13\n- [Depends on: #<sibling-subtask-number> — template placeholder]"
issue open    16 "Typo dep"      "Depends on #999"
issue working 18 "In flight"     "Being worked."
issue open    17 "After flight"  "Depends on: #18"

OPEN=$(run "issue_list --state open | jq -c '[.[].number] | sort'")
check "open queue leaves out issues with open dependencies" "$OPEN" "[11,12,15,16]"

DEFAULT=$(run "issue_list | jq -c '[.[].number] | sort'")
check "list with no --state is the claimable queue too" "$DEFAULT" "[11,12,15,16]"

ALL=$(run "issue_list --state all | jq 'length'")
check "--state all is not filtered" "$ALL" "9"

WAITS=$(run_err "issue_list --state open")
case "$WAITS" in *"#13 waits on #11, #12"*) ok "waiting issues are reported on stderr" ;; *) bad "stderr names #13's dependencies — got: $WAITS" ;; esac

OUT=$(run "issue_unmet_dependencies 13; echo rc=\$?")
check "unmet dependencies of #13" "$OUT" "#11, #12
rc=1"
OUT=$(run "issue_unmet_dependencies 11; echo rc=\$?")
check "#11's only dependency is closed" "$OUT" "rc=0"
OUT=$(run "issue_unmet_dependencies 17; echo rc=\$?")
check "a dependency being worked is still unmet" "$OUT" "#18
rc=1"

IGN=$(run "AUTOCODER_IGNORE_DEPENDENCIES=1 issue_list --state open | jq 'length'")
check "AUTOCODER_IGNORE_DEPENDENCIES=1 turns the filter off" "$IGN" "7"

# Closing the dependencies frees the dependent.
mv "$ISSUES_DIR/open/011.md" "$ISSUES_DIR/closed/011.md"; sed -i 's/^status: open/status: closed/' "$ISSUES_DIR/closed/011.md"
mv "$ISSUES_DIR/open/012.md" "$ISSUES_DIR/closed/012.md"; sed -i 's/^status: open/status: closed/' "$ISSUES_DIR/closed/012.md"
OPEN=$(run "issue_list --state open | jq -c '[.[].number] | sort'")
check "closing #11 and #12 frees #13 and #14" "$OPEN" "[13,14,15,16]"

# any-claimable is false when every open issue is waiting.
rm -f "$ISSUES_DIR"/open/*.md
issue open 20 "Blocked one" "Depends on: #18"
run "issue_any_claimable"; RC=$?
check "any-claimable is false when every open issue waits" "$RC" "1"
issue open 21 "Free one" "No dependencies."
run "issue_any_claimable"; RC=$?
check "any-claimable is true once one is free" "$RC" "0"

# #181: only a line that STARTS with the declaration counts. Prose that uses the
# words mid-sentence declares nothing; an issue never waits on itself, its
# parent or its own sub-tasks; issues that wait on each other are reported.
rm -f "$ISSUES_DIR"/open/*.md
issue open    30 "Prose"         "Whether this depends on #31 is unclear.\nIt was blocked by #32 last week, per the thread."
issue open    31 "Forms"         "Depends on: #40\n- **Blocked by #41**\n  1. depends on #42\n> - [Depends on: #43 — needs it]\n- [ ] Blocked by #44"
issue open    32 "Self"          "Depends on: #32"
issue open    33 "Parent"        "## Sub-task of #34\n- Sub-task of #34\n- Depends on: #34"
issue open    34 "Parent issue"  "Sub-tasks, in order:\nDepends on: #33, #35"
issue working 35 "Child at work" "## Sub-task of #34\nBeing worked."
issue open    36 "Cycle A"       "Depends on: #37"
issue open    37 "Cycle B"       "Blocked by #36"
issue open    38 "Ring A"        "Depends on: #39"
issue open    39 "Ring B"        "Depends on: #45"
issue open    45 "Ring C"        "Depends on: #38"
issue open    46 "Mention"       "Depends on: #47\nUnlike the earlier sub-task of #47, this one is small."
issue open    47 "Prereq"        "Nothing."
issue open    48 "Heading"       "### Blocked by: #47"
for n in 40 41 42 43 44; do issue open "$n" "Dep $n" "Nothing."; done

OUT=$(run "issue_list --state open | jq -c '[.[].number] | sort'")
check "prose, self, parent and children don't gate; declared lines do" "$OUT" "[30,32,33,34,40,41,42,43,44,47]"
DEPS=$(run "issue_list --state all | _ideps_body_deps | jq -c '{\"30\": .[\"30\"], \"31\": .[\"31\"], \"32\": .[\"32\"], \"33\": .[\"33\"]}'")
check "declared forms parsed; prose, self and parent dropped" "$DEPS" '{"30":[],"31":[40,41,42,43,44],"32":[],"33":[]}'
WAITS=$(run_err "issue_list --state open")
case "$WAITS" in *"#31 waits on #40, #41, #42, #43, #44"*) ok "#31 waits on every declared line" ;; *) bad "#31's waits — got: $WAITS" ;; esac
case "$WAITS" in *"⚠ cycle: #36 ↔ #37"*) ok "a two-issue cycle is reported" ;; *) bad "two-issue cycle not reported — got: $WAITS" ;; esac
case "$WAITS" in *"⚠ cycle: #38 → #39 → #45 → #38"*) ok "a longer cycle is reported once" ;; *) bad "ring not reported — got: $WAITS" ;; esac
N=$(printf '%s\n' "$WAITS" | grep -c '⚠ cycle')
check "each cycle reported exactly once" "$N" "2"
case "$WAITS" in *"#34 waits"*|*"#33 waits"*) bad "parent/child gated — got: $WAITS" ;; *) ok "parent and child don't gate each other" ;; esac

OUT=$(run "issue_unmet_dependencies 34; echo rc=\$?")
check "a parent doesn't wait on its own sub-tasks (open or being worked)" "$OUT" "rc=0"
OUT=$(run "issue_unmet_dependencies 30; echo rc=\$?")
check "prose mentions are not dependencies" "$OUT" "rc=0"
OUT=$(run "issue_unmet_dependencies 46; echo rc=\$?")
check "a 'sub-task of' mention mid-sentence is not a parent" "$OUT" "#47
rc=1"
OUT=$(run "issue_unmet_dependencies 48; echo rc=\$?")
check "a heading can declare a dependency" "$OUT" "#47
rc=1"
ERR=$(run_err "issue_unmet_dependencies 36")
check "explicit dispatch reports a cycle" "$ERR" "⚠ cycle: #36 ↔ #37"

# Native GitHub blocked-by: the GraphQL answer becomes open blockers per issue.
NATIVE=$(bash -c "
  gh() { case \"\$1\" in
    repo) echo 'acme/shop' ;;
    api) echo '{\"data\":{\"repository\":{\"issues\":{\"nodes\":[{\"number\":5,\"blockedBy\":{\"nodes\":[{\"number\":3,\"state\":\"OPEN\"},{\"number\":2,\"state\":\"CLOSED\"}]}},{\"number\":6,\"blockedBy\":{\"nodes\":[]}}]}}}}' ;;
  esac; }
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers")
check "GitHub blocked-by keeps only open blockers" "$NATIVE" '{"5":[3],"6":[]}'
# #462: a scan that was made and failed is not "no blockers": it prints nothing and exits 1.
NATIVE=$(bash -c "gh() { case \"\$1\" in repo) echo 'acme/shop' ;; *) echo '{\"errors\":[{\"message\":\"API rate limit exceeded\"}]}'; return 1 ;; esac; }
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_repo() { echo acme/shop; }; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "a failed GitHub blocked-by scan fails closed (#462)" "$NATIVE" "rc=1"
cat > "$TMP/no-deps-gh.sh" <<'NODEPS'
gh() { echo '{"errors":[{"message":"Field '"'"'blockedBy'"'"' doesn'"'"'t exist on type '"'"'Issue'"'"'"}]}'; return 1; }
NODEPS
NATIVE=$(bash -c "source '$TMP/no-deps-gh.sh'; source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_repo() { echo acme/shop; }; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "a server without issue dependencies has no blockers" "$NATIVE" "{}
rc=0"
mkdir -p "$TMP/noorigin" && git -C "$TMP/noorigin" init -q
NATIVE=$(cd "$TMP/noorigin" && bash -c "gh() { return 1; }; source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers")
check "no origin: nothing to ask, no blockers" "$NATIVE" "{}"
# An origin gh does not know as GitHub (a local bare repo) has nothing to ask either: gh says so plainly.
# Under pipefail, as fix-loop-gate.sh runs it: gh exits 1 while saying so.
NATIVE=$(cd "$TMP/noorigin" && git remote add origin /nowhere.git 2>/dev/null; bash -c "set -o pipefail; gh() { echo 'none of the git remotes configured for this repository point to a known GitHub host.' >&2; return 1; }
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers; echo rc=\$?")
check "an origin that is not a GitHub repository: no blockers" "$NATIVE" "{}
rc=0"
# #479: with no gh login, gh fails its auth check before it reads the remote. A local-path
# origin still has nothing to ask: the failure there is not a failed scan.
GH_NOAUTH="gh() { echo gh-called >> '$TMP/gh-noauth-calls'; echo 'To get started with GitHub CLI, please run:  gh auth login' >&2; return 4; }"
rm -f "$TMP/gh-noauth-calls"
NATIVE=$(cd "$TMP/noorigin" && bash -c "set -o pipefail; $GH_NOAUTH
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "no gh login, local-path origin: no blockers" "$NATIVE" "{}
rc=0"
check "no gh login, local-path origin: gh was asked first" "$([ -e "$TMP/gh-noauth-calls" ] && echo asked || echo not-asked)" "asked"
mkdir -p "$TMP/fileorigin" && git -C "$TMP/fileorigin" init -q && git -C "$TMP/fileorigin" remote add origin "file:///nowhere.git"
NATIVE=$(cd "$TMP/fileorigin" && bash -c "set -o pipefail; $GH_NOAUTH
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "no gh login, file:// origin: no blockers" "$NATIVE" "{}
rc=0"
# A GitHub origin with no login is still a failed scan (#462 fails closed), scp-style or https.
for url in git@github.com:acme/shop.git https://github.com/acme/shop.git; do
  mkdir -p "$TMP/ghorigin" && git -C "$TMP/ghorigin" init -q
  git -C "$TMP/ghorigin" remote remove origin 2>/dev/null; git -C "$TMP/ghorigin" remote add origin "$url"
  NATIVE=$(cd "$TMP/ghorigin" && bash -c "set -o pipefail; $GH_NOAUTH
    source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
  check "no gh login, GitHub origin $url: a failed scan, not no blockers" "$NATIVE" "rc=1"
done
# A page with data AND errors (a field-level error nulls that node's blockedBy) is a failed scan, not "unblocked".
NATIVE=$(bash -c "gh() { echo '{\"data\":{\"repository\":{\"issues\":{\"nodes\":[{\"number\":5,\"blockedBy\":null}]}}},\"errors\":[{\"message\":\"timeout\"}]}'; return 1; }
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_repo() { echo acme/shop; }; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "a page with errors beside its data fails the scan" "$NATIVE" "rc=1"

# #601: the scan reads one page at a time and retries a page that died in transport, without
# starting again from page one. The stub serves two pages; $TMP/scan/fail-page-<n> holds how
# many more times page <n> dies in transport (or, with "stall", is cut off with no output).
mkdir -p "$TMP/scanrepo" "$TMP/scan" && git -C "$TMP/scanrepo" init -q && git -C "$TMP/scanrepo" remote add origin https://github.com/acme/shop.git
cat > "$TMP/scan-gh.sh" <<SCANGH
gh() {
  local cursor="" a page
  for a in "\$@"; do case "\$a" in endCursor=*) cursor="\${a#endCursor=}" ;; esac; done
  page=1; [ "\$cursor" = c1 ] && page=2
  echo "\$page" >> "$TMP/scan/calls"
  if [ -f "$TMP/scan/fail-page-\$page" ]; then
    local left; left=\$(cat "$TMP/scan/fail-page-\$page")
    if [ "\$left" -gt 0 ]; then
      echo \$((left - 1)) > "$TMP/scan/fail-page-\$page"
      [ -f "$TMP/scan/stall" ] && return 124
      [ -f "$TMP/scan/ratelimit" ] && { echo '{"errors":[{"message":"API rate limit exceeded"}]}'; return 1; }
      echo 'Post "https://api.github.com/graphql": dial tcp 140.82.112.6:443: i/o timeout' >&2; return 1
    fi
  fi
  if [ "\$page" = 1 ]; then
    echo '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[{"number":5,"blockedBy":{"nodes":[{"number":3,"state":"OPEN"}]}}]}}}}'
  else
    echo '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":"c2"},"nodes":[{"number":6,"blockedBy":{"nodes":[{"number":4,"state":"OPEN"}]}}]}}}}'
  fi
}
SCANGH
scan() {  # scan [env...] — run the scan in the scan repo; stdout+rc, stderr to $TMP/scan/err
  (cd "$TMP/scanrepo" && env AUTOCODER_DEPS_RETRY_PAUSES="0 0 0" AUTOCODER_DEPS_SCAN_CACHE_DIR="$TMP/scan/cache" "$@" \
    bash -c "source '$TMP/scan-gh.sh'; source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_repo() { echo acme/shop; }; _ideps_gh_blockers; echo rc=\$?") 2>"$TMP/scan/err"
}
scan_reset() { rm -f "$TMP/scan/calls" "$TMP/scan/fail-page-"* "$TMP/scan/stall" "$TMP/scan/ratelimit"; }
scan_reset; rm -rf "$TMP/scan/cache"
check "a two-page scan reads both pages" "$(scan)" '{"5":[3],"6":[4]}
rc=0'
scan_reset; echo 2 > "$TMP/scan/fail-page-2"
check "a page that dies in transport twice is retried (#601)" "$(scan)" '{"5":[3],"6":[4]}
rc=0'
check "the retry asks again for the page that died, not page one (#601)" "$(tr '\n' ' ' < "$TMP/scan/calls")" "1 2 2 2 "
grep -q "page 2 died in transport (attempt 1 of 4).*i/o timeout" "$TMP/scan/err" && ok "the retry names the page and the cause" || bad "stderr: $(cat "$TMP/scan/err")"
grep -q "read 2 page(s); page 2 took 3 attempts (#601)" "$TMP/scan/err" && ok "a scan that needed retries says how many pages and which" || bad "stderr: $(cat "$TMP/scan/err")"
scan_reset; echo 2 > "$TMP/scan/fail-page-1"; touch "$TMP/scan/stall"
check "a page cut off with no output (exit 124) is retried like a transport error" "$(scan)" '{"5":[3],"6":[4]}
rc=0'
# A page that keeps dying: with no kept scan the scan fails closed (#462) and says which page died.
scan_reset; rm -rf "$TMP/scan/cache"; echo 9 > "$TMP/scan/fail-page-2"
check "a page that keeps dying in transport fails the scan with no kept scan (#462)" "$(scan)" "rc=1"
check "it gave up after four attempts" "$(tr '\n' ' ' < "$TMP/scan/calls")" "1 2 2 2 2 "
grep -q "page 2 died in transport after 4 attempts (Post .*i/o timeout), and no scan from the last 300s" "$TMP/scan/err" && ok "the failure names the dead page and its cause" || bad "stderr: $(cat "$TMP/scan/err")"
# A good scan is kept; a later scan that dies in transport within the window uses it.
scan_reset; scan >/dev/null; echo 9 > "$TMP/scan/fail-page-2"
check "a scan that dies in transport uses a scan kept minutes ago, marked as kept (#601)" "$(scan)" '{"5":[3],"6":[4],"__kept":true}
rc=0'
grep -q "page 2 died in transport after 4 attempts.*; using the scan from [0-9]*s ago (kept up to 300s)" "$TMP/scan/err" && ok "it says it used the kept scan and how old it is" || bad "stderr: $(cat "$TMP/scan/err")"
# ...but not one older than the window: a blocker read long ago is not trusted.
scan_reset; echo 9 > "$TMP/scan/fail-page-2"
f=$(ls "$TMP/scan/cache"/*.json); sed -i "1s/.*/$(( $(date +%s) - 301 ))/" "$f"
check "a kept scan older than the window is not used" "$(scan)" "rc=1"
# ...and never for a failure that is not a transport error (a rate limit is the tracker's answer).
scan_reset; scan >/dev/null; rm -f "$TMP/scan/calls"; echo 9 > "$TMP/scan/fail-page-2"; touch "$TMP/scan/ratelimit"
check "a rate-limited scan fails closed even with a fresh kept scan (#462)" "$(scan)" "rc=1"
check "a rate limit is not retried" "$(tr '\n' ' ' < "$TMP/scan/calls")" "1 2 "
# AUTOCODER_DEPS_SCAN_CACHE_SECS=0 turns the kept scan off.
scan_reset; scan >/dev/null; echo 9 > "$TMP/scan/fail-page-2"
check "a zero window keeps no fallback" "$(scan AUTOCODER_DEPS_SCAN_CACHE_SECS=0)" "rc=1"
# gh repo view dying in transport uses the kept scan too.
scan_reset; scan >/dev/null
OUT=$(cd "$TMP/scanrepo" && AUTOCODER_DEPS_SCAN_CACHE_DIR="$TMP/scan/cache" bash -c "gh() { echo 'Post \"https://api.github.com/graphql\": dial tcp 140.82.112.6:443: i/o timeout' >&2; return 1; }
  source '$SCRIPT_DIR/issue-deps.sh'; _ideps_gh_blockers; echo rc=\$?" 2>/dev/null)
check "gh repo view dying in transport falls back to the kept scan" "$OUT" '{"5":[3],"6":[4],"__kept":true}
rc=0'
# A kept scan cannot vouch for an issue filed since it was taken: the queue holds that one back
# as unreadable, never free (#462), and still frees the ones the kept scan lists as unblocked.
scan_reset; f=$(ls "$TMP/scan/cache"/*.json); printf '%s\n%s\n' "$(date +%s)" '{"5":[3],"6":[]}' > "$f"
echo 9 > "$TMP/scan/fail-page-1"
OUT=$(cd "$TMP/scanrepo" && AUTOCODER_DEPS_RETRY_PAUSES="0 0 0" AUTOCODER_DEPS_SCAN_CACHE_DIR="$TMP/scan/cache" bash -c "source '$TMP/scan-gh.sh'; source '$SCRIPT_DIR/issue-deps.sh'
  _ideps_gh_repo() { echo acme/shop; }; _ifns_BACKEND_BIN=/x/issues-gh.sh
  echo '[{\"number\":5,\"body\":\"\"},{\"number\":6,\"body\":\"\"},{\"number\":7,\"body\":\"\"}]' | _ideps_filter | jq -c '[.[].number]'" 2>"$TMP/scan/err")
check "an issue the kept scan does not list is held back; a listed unblocked one is free" "$OUT" "[6]"
grep -q "#7 waits on GitHub blocked-by (not in the kept scan)" "$TMP/scan/err" && ok "the queue says why the unlisted issue waits" || bad "stderr: $(cat "$TMP/scan/err")"

# #380: a dependency the tracker could not READ (a rate limit, an outage) is unmet and said so; a clean
# "no such issue" (#16's typo above) still counts as met. The stub backend proxies every call to the real
# file backend except `get 998`, which fails the way a rate-limited tracker does.
cat > "$TMP/bin/backend-rl" <<BACKEND
#!/bin/bash
if [ "\$1" = get ] && [ "\$2" = 998 ]; then echo "GraphQL: API rate limit already exceeded for user ID 1" >&2; exit 1; fi
exec python3 "$SCRIPT_DIR/issues-file.py" "\$@"
BACKEND
chmod +x "$TMP/bin/backend-rl"
issue open 60 "Typo dep (clean not-found)" "Depends on #999"
issue open 61 "Rate-limited dep" "Depends on #998"
RL=$(run "_ifns_BACKEND_BIN='$TMP/bin/backend-rl'; issue_list --state open | jq -c '[.[].number] | map(select(. == 60 or . == 61))'")
check "an unreadable dependency gates its issue; a typo'd one does not (#380)" "$RL" "[60]"
RL_ERR=$( (cd "$TMP" && PATH="$TMP/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; _ifns_BACKEND_BIN='$TMP/bin/backend-rl'; issue_list --state open >/dev/null") 2>&1 )
printf '%s' "$RL_ERR" | grep -q "#998 could not be read" && ok "the queue says which dependency could not be read" || bad "stderr: $RL_ERR"
UNMET=$(run "_ifns_BACKEND_BIN='$TMP/bin/backend-rl'; issue_unmet_dependencies 61; echo rc=\$?")
check "issue_unmet_dependencies names the unreadable dependency" "$UNMET" "#998
rc=1"
# #462: the issue's OWN record could not be read: its dependencies are unknown, so it waits.
UNMET=$(run "_ifns_BACKEND_BIN='$TMP/bin/backend-rl'; issue_unmet_dependencies 998; echo rc=\$?")
check "an issue whose own read fails is not free to start (#462)" "$UNMET" "#998's own record (unreadable)
rc=1"

# The GitHub backend reads the dependencies outside the open list in ONE batched GraphQL
# request (`_ideps_gh_lookup_many`), not one `gh issue view` each: a stub backend named
# issues-gh.sh proxies the file backend, and a gh shim answers `repo view` and `api graphql`
# from the same files, counting its calls. The ready set must equal the file backend's.
mkdir -p "$TMP/ghbin"
cat > "$TMP/ghbin/issues-gh.sh" <<BACKEND
#!/bin/bash
# get reads through gh like the real backend, so a per-number fallback shows in the gh call log.
if [ "\$1" = get ]; then exec gh issue view "\$2" --json number,title,body,labels,state; fi
exec python3 "$SCRIPT_DIR/issues-file.py" "\$@"
BACKEND
cat > "$TMP/ghbin/gh" <<GH
#!/bin/bash
echo "\$*" >> "$TMP/gh-batch-calls"
case "\$1 \$2" in
  "repo view") [ -f "$TMP/gh-repoview-fail" ] && { echo 'GraphQL: API rate limit exceeded' >&2; exit 1; }; echo 'acme/shop' ;;
  "issue view") python3 "$SCRIPT_DIR/issues-file.py" get "\$3" ;;
  "api graphql")
    query=\$(printf '%s\n' "\$@" | sed -n '/^query=/,\$p' | sed '1s/^query=//')
    # gh-outage: the batched dependency read fails (the blocked-by scan has its own flag below).
    [ -f "$TMP/gh-outage" ] && case "\$query" in *blockedBy*) ;; *) echo '{"errors":[{"message":"API rate limit exceeded"}]}'; exit 1 ;; esac
    # gh-blockers-outage: only the blocked-by scan fails (#462).
    [ -f "$TMP/gh-blockers-outage" ] && case "\$query" in *blockedBy*) echo '{"errors":[{"message":"Something went wrong"}]}'; exit 1 ;; esac
    # gh-outage-second-chunk: the request carrying alias i300 (the second chunk of a 101-number batch) fails alone.
    [ -f "$TMP/gh-outage-second-chunk" ] && case "\$query" in *"i300:"*) echo '{"errors":[{"message":"API rate limit exceeded"}]}'; exit 1 ;; esac
    case "\$query" in
      *blockedBy*) echo '{"data":{"repository":{"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}' ;;
      *)
        fields=""; errors=""
        for n in \$(printf '%s' "\$query" | grep -o 'number: [0-9]*)' | grep -o '[0-9]*'); do
          # 555 and 556 are pull requests (the file backend has none): an open one and a merged one.
          if [ "\$n" = 555 ]; then fields="\$fields\"i555\":{\"number\":555,\"state\":\"OPEN\",\"body\":\"\"},"
          elif [ "\$n" = 556 ]; then fields="\$fields\"i556\":{\"number\":556,\"state\":\"MERGED\",\"body\":\"\"},"
          # gh-flaky-70: alias i70 is null with an INTERNAL error (a timeout on one field), not a not-found.
          elif [ -f "$TMP/gh-flaky-70" ] && [ "\$n" = 70 ]; then
            fields="\$fields\"i70\":null,"; errors="\$errors{\"type\":\"INTERNAL\",\"message\":\"Something went wrong while executing your query.\",\"path\":[\"repository\",\"i70\"]},"
          elif f=\$(python3 "$SCRIPT_DIR/issues-file.py" get "\$n" 2>/dev/null | jq -c '{number, state: (.state | ascii_upcase), body}') && [ -n "\$f" ]; then
            fields="\$fields\"i\$n\":\$f,"
          else
            fields="\$fields\"i\$n\":null,"; errors="\$errors{\"type\":\"NOT_FOUND\",\"message\":\"Could not resolve to an issue or pull request with the number of \$n.\",\"path\":[\"repository\",\"i\$n\"]},"
          fi
        done
        echo "{\"data\":{\"repository\":{\${fields%,}}}\${errors:+,\"errors\":[\${errors%,}]}}"
        [ -z "\$errors" ] ;;
    esac ;;
  *) exit 97 ;;
esac
GH
chmod +x "$TMP/ghbin/gh" "$TMP/ghbin/issues-gh.sh"
# The GitHub readers short-circuit without an origin (a scratch repo); this throwaway repo gets a fake one.
git -C "$TMP" remote add origin https://example.invalid/acme/shop.git
run_gh() { (cd "$TMP" && PATH="$TMP/ghbin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; _ifns_BACKEND_BIN='$TMP/ghbin/issues-gh.sh'; $1") 2>"$TMP/gh-batch-err"; }
issue closed 70 "Batch: closed dep"  "Done."
issue open   71 "Batch: open dep"    "Sub-task of #9"
issue open   72 "Batch: waits on 70" "Depends on #70"
MANY=$(run_gh "_ideps_gh_lookup_many 70 71 999 | sort")
check "the batched read answers every number: a closed one, an open one with its parent, a typo'd one as not found" "$MANY" "70 CLOSED -
71 OPEN 9
999 - -"
HUGE=$(run_gh "_ideps_gh_lookup_many 70 4294967296 1e+23 | sort")
check "a number past GraphQL's Int, or one jq rendered as a float, is a clean not-found and does not fail its chunk" "$HUGE" "1e+23 - -
4294967296 - -
70 CLOSED -"
FILE_READY=$(run "issue_list --state open | jq -c '[.[].number] | sort'")
rm -f "$TMP/gh-batch-calls"
GH_READY=$(run_gh "issue_list --state open | jq -c '[.[].number] | sort'")
check "the GitHub backend's ready set equals the file backend's" "$GH_READY" "$FILE_READY"
BATCH_CALLS=$(grep -c 'issueOrPullRequest(number:' "$TMP/gh-batch-calls" 2>/dev/null); BATCH_CALLS=${BATCH_CALLS:-0}
check "the outside dependencies were read in one batched request" "$BATCH_CALLS" "1"
VIEW_CALLS=$(grep -c '^issue view' "$TMP/gh-batch-calls" 2>/dev/null); VIEW_CALLS=${VIEW_CALLS:-0}
check "no per-issue gh issue view behind the batch" "$VIEW_CALLS" "0"
# After the equality check: the file backend has no pull requests, so these two differ by design.
issue open 73 "Batch: waits on an open PR"   "Depends on #555"
issue open 74 "Batch: waits on a merged PR"  "Depends on #556"
PRS=$(run_gh "issue_list --state open | jq -c '[.[].number] | map(select(. == 73 or . == 74))'")
check "a dependency on a pull request is read for its state: open gates, merged frees" "$PRS" "[74]"
touch "$TMP/gh-outage"
OUTAGE_READY=$(run_gh "issue_list --state open | jq -c '[.[].number] | map(select(. == 72 or . == 16 or . == 60))'")
check "a failed batch request leaves every outside dependency unmet (#380), the typo'd ones included" "$OUTAGE_READY" "[]"
grep -q "#70 could not be read" "$TMP/gh-batch-err" && ok "the outage names the dependency that could not be read" || bad "outage stderr: $(cat "$TMP/gh-batch-err")"
[ "$(grep -c "batched read of .* dependencies failed" "$TMP/gh-batch-err")" = 1 ] && ok "the failed request is said once, not once per number" || bad "outage stderr: $(cat "$TMP/gh-batch-err")"
rm -f "$TMP/gh-outage"
# A null alias with an error that is NOT a not-found (a timeout on one field) is unreadable, never met (#380).
touch "$TMP/gh-flaky-70"
FLAKY=$(run_gh "issue_list --state open | jq -c '[.[].number] | map(select(. == 72))'")
check "a per-field error that is not a not-found leaves the dependent gated" "$FLAKY" "[]"
grep -q "#70 could not be read" "$TMP/gh-batch-err" && ok "the per-field error names its dependency" || bad "flaky stderr: $(cat "$TMP/gh-batch-err")"
rm -f "$TMP/gh-flaky-70"
# 101 outside dependencies are two requests; a failure of the second marks only its own numbers unreadable.
for n in $(seq 200 300); do issue closed "$n" "Batch dep $n" "Done."; done
issue open 301 "Batch: waits on 101 closed deps" "Depends on $(seq -s ', ' -f '#%g' 200 300)"
rm -f "$TMP/gh-batch-calls"
BIG=$(run_gh "issue_list --state open | jq -c '[.[].number] | map(select(. == 301))'")
check "a hundred and one closed dependencies read in two requests leave their issue free" "$BIG" "[301]"
BIG_CALLS=$(grep -c 'issueOrPullRequest(number:' "$TMP/gh-batch-calls" 2>/dev/null); BIG_CALLS=${BIG_CALLS:-0}
check "the batch is chunked at a hundred numbers per request" "$BIG_CALLS" "2"
touch "$TMP/gh-outage-second-chunk"
BIG2=$(run_gh "issue_list --state open | jq -c '[.[].number] | map(select(. == 301))'")
check "a failed second chunk gates the issue" "$BIG2" "[]"
grep -q "#300 could not be read" "$TMP/gh-batch-err" && ok "the failed chunk's numbers are named" || bad "chunk stderr: $(cat "$TMP/gh-batch-err")"
grep -q "#200 could not be read" "$TMP/gh-batch-err" && bad "the answered chunk was marked unreadable too" || ok "the answered chunk keeps its answers"
rm -f "$TMP/gh-outage-second-chunk"
# #462: a failed blocked-by scan fails the open listing (rc 1, nothing listed): a claim finds no work,
# and a lookup that checks the exit (the test-failure dedupe) errors instead of reading "none open".
touch "$TMP/gh-blockers-outage"
NB=$(run_gh "out=\$(issue_list --state open); echo rc=\$? n=\${#out}")
check "a failed blocked-by scan fails the open listing and lists nothing" "$NB" "rc=1 n=0"
grep -q "blocked-by relationships could not be read" "$TMP/gh-batch-err" && ok "the failed scan is said" || bad "blockers stderr: $(cat "$TMP/gh-batch-err")"
NB=$(run_gh "issue_any_claimable; echo rc=\$?")
check "issue_any_claimable reports the failed listing as a backend error, not as work" "$NB" "rc=2"
UNB=$(run_gh "issue_unmet_dependencies 11; echo rc=\$?")
check "explicit dispatch waits on a failed blocked-by scan" "$UNB" "GitHub blocked-by (unreadable)
rc=1"
rm -f "$TMP/gh-blockers-outage"
UNB=$(run_gh "issue_unmet_dependencies 11; echo rc=\$?")
check "with the scan answered, the same issue is free" "$UNB" "rc=0"
# A failed `gh repo view` (itself GraphQL, so rate-limited with the rest) is a failed scan, not "no origin".
touch "$TMP/gh-repoview-fail"
RV=$(run_gh "_IDEPS_GH_REPO=''; _ideps_gh_blockers; echo rc=\$?")
check "a failed repo view fails the blocked-by scan (#462)" "$RV" "rc=1"
rm -f "$TMP/gh-repoview-fail"

# #343: a native edge written by issue_link gates like a body line. The file
# backend keeps it in blocked_by: front-matter and reports it as blockedBy.
issue open 50 "Native dependent" "No dependency in the body."
issue open 51 "Native blocker"   "Nothing."
OUT=$(run "issue_link 50 --blocked-by 51; echo rc=\$?")
check "issue_link writes a native edge" "$OUT" "rc=0"
check "the edge is stored as blocked_by front-matter" "$(grep -c '^blocked_by: \[51\]$' "$ISSUES_DIR/open/050.md")" "1"
OUT=$(run "issue_get 50 | jq -c .blockedBy")
check "get reports the edge as blockedBy" "$OUT" "[51]"
OUT=$(run "issue_list --state open | jq -c '[.[].number | select(. == 50 or . == 51)]'")
check "the queue holds back an issue with an open native blocker" "$OUT" "[51]"
OUT=$(run "issue_unmet_dependencies 50")
check "explicit dispatch names the native blocker" "$OUT" "#51"
run "issue_close 51" >/dev/null
OUT=$(run "issue_unmet_dependencies 50; echo rc=\$?")
check "closing the native blocker frees the issue" "$OUT" "rc=0"

[ -f "$TMP/gh-was-called" ] && bad "gh was invoked: $(cat "$TMP/gh-was-called")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
