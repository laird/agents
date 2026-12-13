#!/bin/bash
# issue-deps.sh — issue dependencies: an issue is claimable only once every
# issue it depends on is closed. Sourced by issue-fns.sh; do not execute.
#
# Why this exists: workers self-claim the highest-priority open issue, and the
# decomposition template writes "Depends on: #N" into sub-task bodies — but
# nothing read it. A worker that finished one sub-task promptly claimed its
# dependents, released them by hand, and left stale `working` labels behind.
#
# A dependency is declared either way:
#   - in the issue body, on a line that STARTS with "Depends on" or "Blocked by"
#     (case-insensitive). List markers, a checkbox, a "[", quote marks and bold
#     or italics may come first: "Depends on: #11, #12", "- **Blocked by #12**",
#     "- [Depends on: #11 — reason]". Every #N on such a line is a dependency.
#     The words mid-sentence are prose, not a declaration (#181): "this depends
#     on how #12 lands" declares nothing. Template placeholders like
#     "#<sibling-subtask-number>" carry no number.
#   - on GitHub, as a native "blocked by" relationship (issue dependencies),
#     read for every open issue in one GraphQL query. Prefer these where you
#     can: they are explicit and no wording can create one by accident.
#   - on the file, Jira and Azure DevOps backends, as a native edge their
#     list/get report in a `blockedBy` array of issue numbers (#343): the
#     file backend's `blocked_by:` front-matter, a Jira "Blocks" issue link,
#     an ADO Predecessor relation. `issue_link <n> --blocked-by <m>` writes one
#     on any backend. These count exactly like body lines.
#
# An issue never waits on itself, on its parent (the "Sub-task of #N" line), or
# on its own sub-tasks (issues whose body says "Sub-task of #<it>"): a parent
# that lists its children next to "Depends on" would otherwise gate itself on
# work that can only start after it.
#
# A dependency is met when its state is closed (closed, done, resolved,
# completed, removed). One the tracker could not READ (a rate limit, an outage,
# a 5xx) is UNMET and said so (#380): under a rate limit every lookup fails, and
# "unreadable counts as met" let gated issues read as claimable and woke managers
# for work that could not start. A clean "no such issue" (a typo'd number) still
# counts as met: a typo must never wedge the queue. The same holds for the issue's
# own record and for GitHub's blocked-by scan (#462): a read that could not be made
# is waiting, never free. AUTOCODER_IGNORE_DEPENDENCIES=1 turns the filter off.
#
# Issues that wait on each other can never start. They stay gated (which one
# goes first is a human call), but the cycle is reported on stderr every time
# the queue is read: "⚠ cycle: #367 ↔ #387".
#
# Expects $_ifns_BACKEND_BIN (set by issue-fns.sh).

# jq definitions shared by the parsers below.
#   decl_prefix: what may precede a declaration at the start of a line: quote
#                marks, a heading, a list marker, a checkbox, "[", bold/italics.
#   parent_num:  issue object → the number on its "Sub-task of #N" line (a line
#                that starts with it, like a dependency), or null.
#   decl_deps:   issue object → sorted numbers its body declares or its
#                `blockedBy` array names, minus itself and its parent.
_IDEPS_JQ_DEFS='
def decl_prefix:
  "(?i)^\\s*(>\\s*)*(#{1,6}\\s+)?([-*+]\\s+|[0-9]+[.)]\\s+)?(\\[[ xX]\\]\\s+)?\\[?\\s*([*_]{1,2}\\s*)?";
def parent_num:
  [ (.body // "") | split("\n")[]
    | select(test(decl_prefix + "sub-?task of\\s*#[0-9]"))
    | capture("(?i)sub-?task of\\s*#(?<n>[0-9]+)").n | tonumber ][0];
def decl_deps:
  (.number | tonumber? // .) as $self | parent_num as $parent
  | [ ( (.body // "") | split("\n")[]
        | select(test(decl_prefix + "(depends on|blocked by)\\b"))
        | scan("#([0-9]+)") | .[0] | tonumber ),
      ( (.blockedBy // [])[] | tonumber? ) ]
  | map(select(. != $self and . != $parent))
  | unique;
'

# Body-declared dependencies: JSON array of issues on stdin →
# {"<number>": [dep, ...]} on stdout.
_ideps_body_deps() {
  jq -c "$_IDEPS_JQ_DEFS"'[ .[] | { key: (.number | tostring), value: decl_deps } ] | from_entries'
}

# Parents: JSON array of issues on stdin → {"<number>": parent} for each issue
# that names one.
_ideps_parents() {
  jq -c "$_IDEPS_JQ_DEFS"'[ .[] | parent_num as $p | select($p != null)
                           | { key: (.number | tostring), value: $p } ] | from_entries'
}

# The blocked-by scan dies in transport the way any tracker call does (#601): a dial that timed
# out at one of the API edge's addresses, a reset, a gateway 5xx. These are the forms
# TRACKER_TRANSPORT_ERROR in train_lib.py retries; keep the two lists in step.
_IDEPS_TRANSPORT_RE='i/o timeout|connection reset|connection refused|TLS handshake timeout|unexpected EOF|no such host|network is unreachable|context deadline exceeded|HTTP (502|503|504)([^0-9]|$)|Bad Gateway|Service Unavailable|Gateway Timeout|(Post|Get|Put|Patch|Delete) "https?://[^"]*": |(dial|read|write) tcp|error connecting to|(^|[[:space:]:])EOF[[:space:]]*$'

# _ideps_is_transport <stderr> — true when the text names a transport failure. grep -c reads
# all its input, so a caller under pipefail never sees printf's SIGPIPE as "no match".
_ideps_is_transport() {
  [ -n "$1" ] && printf '%s\n' "$1" | grep -ciE "$_IDEPS_TRANSPORT_RE" >/dev/null
}

# The last good scan, kept for a bounded window (#601) so one bad minute at the API edge does
# not void every listing. It is read ONLY when a fresh scan died in transport, and only while
# it is younger than AUTOCODER_DEPS_SCAN_CACHE_SECS (default 300; 0 turns it off). A kept scan
# carries "__kept": true, and an issue it does not list (filed since) is held back as unreadable,
# never read as unblocked (#462). What it cannot see is a blocked-by link added to a listed issue
# inside the window: that staleness is bounded by the window. It is keyed by origin's URL, which
# needs no API call to know.
_ideps_scan_cache_file() {
  local url key
  url=$(git remote get-url origin 2>/dev/null) || return 1
  key=$(printf '%s' "$url" | cksum | cut -d' ' -f1)
  printf '%s/%s.json\n' "${AUTOCODER_DEPS_SCAN_CACHE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/blocked-by}" "$key"
}

# _ideps_scan_remember <json> — keep a good scan: its time on line 1, the scan on line 2.
_ideps_scan_remember() {
  local f tmp
  [ "${AUTOCODER_DEPS_SCAN_CACHE_SECS:-300}" -gt 0 ] 2>/dev/null || return 0
  f=$(_ideps_scan_cache_file) || return 0
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  tmp=$(mktemp "$f.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n%s\n' "$(date +%s)" "$1" > "$tmp"; then mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp"
  else rm -f "$tmp"; fi
  return 0
}

# _ideps_scan_fallback <why> — a fresh scan died in transport: print the kept scan if it
# is young enough and say so, else fail as #462 does.
_ideps_scan_fallback() {
  local window f at scan age
  window="${AUTOCODER_DEPS_SCAN_CACHE_SECS:-300}"
  if [ "$window" -gt 0 ] 2>/dev/null && f=$(_ideps_scan_cache_file) && [ -f "$f" ]; then
    at=$(sed -n 1p "$f"); scan=$(sed -n 2p "$f")
    if [ -n "$at" ] && [ "$at" -eq "$at" ] 2>/dev/null; then
      age=$(( $(date +%s) - at ))
      if [ "$age" -ge 0 ] && [ "$age" -le "$window" ] && printf '%s' "$scan" | jq -e 'type == "object"' >/dev/null 2>&1; then
        echo "⏳ GitHub blocked-by scan: $1; using the scan from ${age}s ago (kept up to ${window}s) (#601)" >&2
        printf '%s' "$scan" | jq -c '. + {"__kept": true}'
        return 0
      fi
    fi
  fi
  echo "⏳ GitHub's blocked-by relationships could not be read: $1, and no scan from the last ${window}s to fall back on (#462, #601)" >&2
  return 1
}

# Native GitHub blockers that are still open: {"<number>": [blocker, ...]}.
# {} when there is nothing to ask (no origin, no gh) or the server has no issue
# dependencies (its schema has no `blockedBy`). A scan that was made and failed
# (a rate limit, an outage, a 5xx, a page with no data or with errors, or a failed
# `gh repo view`, itself a GraphQL call) prints nothing and exits 1 (#462): every
# open issue's blockers are then unknown, never "no blockers".
_ideps_gh_blockers() {
  local repo out
  # No origin (a scratch repo, a test fixture) or no gh: nothing to ask GitHub about.
  if ! git remote get-url origin >/dev/null 2>&1 || ! command -v gh >/dev/null 2>&1; then
    echo '{}'; return 0
  fi
  if ! repo=$(_ideps_gh_repo); then
    # An origin that is a local path (a bare repo, a test fixture) is no GitHub repository.
    # Without a login gh fails its auth check before it reads the remote, so its error text
    # never says so; that failure must not read as a failed scan (#479). gh is still asked
    # first: a stand-in gh (the eval harness's fake) answers for a local origin.
    if _ideps_origin_is_local; then
      echo '{}'; return 0
    fi
    # An origin that is not a GitHub repository (a local bare repo, another host) has nothing
    # to ask: gh says so plainly. Any other failure (a rate limit, an outage) is a failed scan.
    # Text first, then match: a caller under pipefail (fix-loop-gate.sh) would read gh's exit 1 as no match.
    local why
    why=$(gh repo view --json nameWithOwner 2>&1 >/dev/null) || true
    if printf '%s' "$why" | grep -qiE 'known GitHub host|no git remotes|not a git repository'; then
      echo '{}'; return 0
    fi
    if _ideps_is_transport "$why"; then
      _ideps_scan_fallback "gh repo view died in transport ($(printf '%s' "$why" | head -n 1 | cut -c1-160))"
      return
    fi
    echo "⏳ GitHub's blocked-by relationships could not be read (gh repo view failed: a rate limit, an outage, or no auth) (#462)" >&2
    return 1
  fi
  # One page at a time on an explicit cursor (#601), not `gh api --paginate`: a page that dies in
  # transport is retried alone, so a nine-page scan does not restart from page one, and a page
  # that keeps dying is named. gh prints a GraphQL error body on stdout and exits 1, and a
  # transport error on stderr: read both whatever the exit.
  local query='
    query($owner: String!, $name: String!, $endCursor: String) {
      repository(owner: $owner, name: $name) {
        issues(states: OPEN, first: 100, after: $endCursor) {
          pageInfo { hasNextPage endCursor }
          nodes { number blockedBy(first: 50) { nodes { number state } } }
        }
      }
    }'
  local pauses=() errf cursor="" page=0 attempt rc err pages="" next retried="" cause=""
  read -r -a pauses <<<"${AUTOCODER_DEPS_RETRY_PAUSES-2 8 30}"
  errf=$(mktemp "${TMPDIR:-/tmp}/autocoder-deps-scan.XXXXXX") || {
    echo "⏳ GitHub's blocked-by relationships could not be read: no temporary file (#462)" >&2; return 1; }
  while :; do
    page=$((page + 1)); attempt=0
    while :; do
      attempt=$((attempt + 1))
      if [ -n "$cursor" ]; then
        out=$(gh api graphql -f owner="${repo%%/*}" -f name="${repo#*/}" -f query="$query" -f endCursor="$cursor" 2>"$errf")
      else
        out=$(gh api graphql -f owner="${repo%%/*}" -f name="${repo#*/}" -f query="$query" 2>"$errf")
      fi
      rc=$?; err=$(cat "$errf" 2>/dev/null)
      # A server without issue dependencies rejects the field itself: nothing to read there.
      if printf '%s' "$out" | jq -s -e 'any(.[]; any((.errors // [])[]; (.message // "") | test("blockedBy"; "i") and test("doesn.t exist|undefined|not exist"; "i")))' >/dev/null 2>&1; then
        rm -f "$errf"; echo '{}'; return 0
      fi
      # A page must carry its node list and no errors (a field-level error nulls that node's
      # blockedBy, which would read as unblocked).
      if printf '%s' "$out" | jq -e '(.data.repository.issues.nodes | type) == "array" and ((.errors // []) | length == 0)' >/dev/null 2>&1; then
        pages="$pages$out"$'\n'
        [ "$attempt" -gt 1 ] && retried="$retried page $page took $attempt attempts;"
        break
      fi
      # Died in transport: a client-side error naming the connection, or a call a timeout(1)
      # wrapper cut off with nothing said. Retried after each pause; anything else fails at once.
      if [ "$rc" -ne 0 ] && { _ideps_is_transport "$err" || { case "$rc" in 124|137) [ -z "$err$out" ] ;; *) false ;; esac; }; }; then
        cause=$(printf '%s' "${err:-exit $rc, no output (the call was cut off)}" | head -n 1 | cut -c1-160)
        if [ "$attempt" -le "${#pauses[@]}" ]; then
          echo "⏳ GitHub blocked-by scan: page $page died in transport (attempt $attempt of $(( ${#pauses[@]} + 1 ))): $cause; retrying in ${pauses[$((attempt - 1))]}s (#601)" >&2
          sleep "${pauses[$((attempt - 1))]}"
          continue
        fi
        rm -f "$errf"
        _ideps_scan_fallback "page $page died in transport after $attempt attempts ($cause)"
        return
      fi
      rm -f "$errf"
      echo "⏳ GitHub's blocked-by relationships could not be read: page $page failed (a rate limit, an outage, or a failed request) (#462)" >&2
      return 1
    done
    next=$(printf '%s' "$out" | jq -r 'if .data.repository.issues.pageInfo.hasNextPage == true then (.data.repository.issues.pageInfo.endCursor // "") else "-" end' 2>/dev/null)
    [ "$next" = "-" ] && break
    if [ -z "$next" ] || [ "$next" = "$cursor" ]; then
      rm -f "$errf"
      echo "⏳ GitHub's blocked-by relationships could not be read: page $page says more follow but gives no new cursor (#462)" >&2
      return 1
    fi
    cursor="$next"
  done
  rm -f "$errf"
  local result
  result=$(printf '%s' "$pages" \
    | jq -s -c '[ .[].data.repository.issues.nodes[]
                  | { key: (.number | tostring),
                      value: [ (.blockedBy.nodes // [])[] | select(.state == "OPEN") | .number ] } ]
                | from_entries' 2>/dev/null) && [ -n "$result" ] || {
    echo "⏳ GitHub's blocked-by relationships could not be read (a rate limit, an outage, or a failed request) (#462)" >&2
    return 1; }
  [ -n "$retried" ] && echo "⏳ GitHub blocked-by scan read $page page(s);${retried%;} (#601)" >&2
  _ideps_scan_remember "$result"
  printf '%s\n' "$result"
}

# _ideps_origin_is_local — true when origin's URL names a path on this machine: a file://
# URL, or no scheme and no scp-style "host:" (git reads such a URL as a path).
_ideps_origin_is_local() {
  local url
  url=$(git remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    file://*) return 0 ;;
    *://*|*:*) return 1 ;;
    *) return 0 ;;
  esac
}

# _ideps_state_is_met <state> — true (exit 0) for a closed state, or none.
_ideps_state_is_met() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    ''|closed|done|resolved|completed|removed|merged) return 0 ;;
    *) return 1 ;;
  esac
}

# _ideps_say_unreadable <n> — the one wording for a dependency the tracker could not read (#380).
# A clean "no such issue" never reaches here: it is a met not-found. This line is a tracker error.
_ideps_say_unreadable() {
  echo "⏳ #$1 could not be read (a tracker error): counted as unmet until it can be" >&2
}

# _ideps_unreadable_lines <n>... — the batched read's line for each number it could not read.
_ideps_unreadable_lines() { local n; for n in "$@"; do echo "$n unreadable -"; done; }

# _ideps_gh_repo — the repository the GitHub readers ask about, resolved once per shell
# (both readers run on every queue read; one `gh repo view`, not two). Empty with no origin
# or no gh.
_IDEPS_GH_REPO=""
_ideps_gh_repo() {
  if [ -z "$_IDEPS_GH_REPO" ]; then
    git remote get-url origin >/dev/null 2>&1 || return 1
    _IDEPS_GH_REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null) || { _IDEPS_GH_REPO=""; return 1; }
  fi
  [ -n "$_IDEPS_GH_REPO" ] && printf '%s\n' "$_IDEPS_GH_REPO"
}

# _ideps_lookup <n> [<back>] — one backend read of issue <n>: prints
# "<state> <parent> <waits-back>" ("-" for an unknown state or parent;
# <waits-back> is 1 when <n> declares a dependency on <back>, else 0). An
# unreadable issue prints "- - 0".
_ideps_lookup() {
  local raw out err
  # A read the backend could not make is "unreadable", never silently "no state" (#380), EXCEPT
  # a clean "no such issue" (the backend's not-found text, or a silent negative exit as the file
  # backend gives), which is a typo'd number and must never wedge the queue: that reads as before.
  err=$(mktemp "${TMPDIR:-/tmp}/ideps-err.XXXXXX") || err=""
  if ! raw=$("$_ifns_BACKEND_BIN" get "$1" 2>"${err:-/dev/null}"); then
    local text=""
    [ -n "$err" ] && { text=$(cat "$err" 2>/dev/null); rm -f "$err"; }
    if [ -z "$text" ] || printf '%s' "$text" | grep -qiE 'could not resolve|not found|no such issue|does not exist'; then
      echo "- - 0"; return 0
    fi
    echo "unreadable - 0"; return 0
  fi
  [ -n "$err" ] && rm -f "$err"
  out=$(printf '%s' "$raw" \
    | jq -r --argjson back "${2:-0}" "$_IDEPS_JQ_DEFS"'
        "\(.state // "-" | if . == "" then "-" else . end) \(parent_num // "-") \(if (decl_deps | index($back)) then 1 else 0 end)"' 2>/dev/null)
  echo "${out:-unreadable - 0}"
}

# _ideps_gh_lookup_many <n>... — the GitHub backend's batched read of the
# dependencies outside the open list: ONE GraphQL request per 100 numbers
# (aliased `issueOrPullRequest(number:)` fields, so a dependency on a pull
# request is read for its state: open gates, merged or closed frees, where the
# per-number `gh issue view` could not read a pull request at all),
# where `_ideps_lookup` costs one `gh issue view` per number. Measured on a
# 500-issue backlog, the per-number reads took 0.7 to 0.9 s each and put the
# claim tick past its ceiling; the batch is one round trip.
#
# Prints one line per number: "<n> <state> <parent>" ("-" for no parent).
#   - a number GitHub answered: its state (OPEN, CLOSED, MERGED) and the
#     "Sub-task of #N" parent read from its body;
#   - a clean not-found (the alias is null AND its error is NOT_FOUND, "Could
#     not resolve"): state "-", met as before (a typo'd number never wedges the
#     queue);
#   - anything else (no origin, no gh, no repo, a failed request, a null alias
#     with any other error or none): state "unreadable", unmet and said (#380).
#     A failed request marks ONLY its own chunk's numbers unreadable; the
#     chunks GitHub answered keep their answers.
_ideps_gh_lookup_many() {
  local repo owner name n query aliases out chunk
  [ $# -gt 0 ] || return 0
  if ! repo=$(_ideps_gh_repo); then
    echo "⏳ the dependencies could not be read: no origin or no gh here; each is counted as unmet" >&2
    _ideps_unreadable_lines "$@"; return 0
  fi
  owner="${repo%%/*}"; name="${repo#*/}"
  while [ $# -gt 0 ]; do
    chunk=("${@:1:100}"); shift "${#chunk[@]}"
    aliases=""
    for n in "${chunk[@]}"; do
      # Not an integer (jq 1.6 renders a pasted twenty-digit id as 1e+23) or past GraphQL's Int, which
      # would fail the whole request's validation: a pasted id, not an issue, so a clean not-found.
      case "$n" in ''|*[!0-9]*) echo "$n - -"; continue ;; esac
      [ "${#n}" -le 10 ] && [ "$n" -le 2147483647 ] 2>/dev/null || { echo "$n - -"; continue; }
      aliases="$aliases i$n: issueOrPullRequest(number: $n) { ... on Issue { number state body } ... on PullRequest { number state body } }"
    done
    [ -n "$aliases" ] || continue
    query="query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) {$aliases } }"
    # gh exits 1 when any alias is an error, with the data of the others beside the errors:
    # read the data whatever the exit; only a missing repository object is a failed request.
    out=$(gh api graphql -f owner="$owner" -f name="$name" -f query="$query" 2>/dev/null) || true
    if ! printf '%s' "$out" | jq -e '.data.repository | type == "object"' >/dev/null 2>&1; then
      echo "⏳ the batched read of ${#chunk[@]} dependencies failed (gh api graphql returned no data: a rate limit, an outage, or no gh); each is counted as unmet" >&2
      _ideps_unreadable_lines "${chunk[@]}"
      continue
    fi
    printf '%s' "$out" | jq -r "$_IDEPS_JQ_DEFS"'
      ( [ (.errors // [])[] | select((.path // []) | length >= 2) | { key: (.path[1] | tostring), value: . } ] | from_entries ) as $errs
      | .data.repository | to_entries[] | select(.key | test("^i[0-9]+$"))
      | (.key | ltrimstr("i")) as $n
      | if .value == null then
          ( $errs[.key] // {} ) as $e
          | if ($e.type // "") == "NOT_FOUND" or (($e.message // "") | test("could not resolve|not found|does not exist"; "i"))
            then "\($n) - -" else "\($n) unreadable -" end
        else "\($n) \(.value.state // "unreadable") \(.value | parent_num // "-")" end' 2>/dev/null \
      || _ideps_unreadable_lines "${chunk[@]}"
  done
}

# Cycles in a wait graph: {"<n>": [m, ...]} on stdin → one line per cycle,
# each found once, starting from its lowest number: "⚠ cycle: #3 ↔ #7" or
# "⚠ cycle: #3 → #5 → #7 → #3".
_ideps_cycles() {
  jq -r '
    . as $g
    | def from($start; $path):
        ($path[-1] | tostring) as $cur
        | ($g[$cur] // [])[] as $next
        | if $next == $start then $path
          elif ($next < $start) or ($path | index([$next])) or ($path | length) > 25 then empty
          else from($start; $path + [$next]) end;
      [ keys[] | tonumber ] | sort[] as $s | from($s; [$s])
    | if length == 2 then "⚠ cycle: #\(.[0]) ↔ #\(.[1])"
      else "⚠ cycle: \(map("#\(.)") | join(" → ")) → #\(.[0])" end' 2>/dev/null
}

# Split a JSON array of issues (stdin) into those whose dependencies are all
# met (stdout, same shape) and those still waiting (one line each on stderr:
# "⏳ #350 waits on #347, #348", then any cycles among them). Non-array input
# passes through untouched. When the split cannot be made (GitHub's blocked-by
# scan failed, or the final pass failed) it prints nothing and exits 1 (#462):
# the listing fails like any other failed read, so a claim finds no work and a
# lookup that checks the exit (ci-watch.sh's test-failure dedupe) errors instead
# of reading "none open" and filing a duplicate.
_ideps_filter() {
  local issues body_deps parents native unmet='[]' n result state parent
  issues=$(cat)
  if [ "${AUTOCODER_IGNORE_DEPENDENCIES:-}" = "1" ] \
     || ! printf '%s' "$issues" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
    printf '%s\n' "$issues"; return 0
  fi
  body_deps=$(printf '%s' "$issues" | _ideps_body_deps 2>/dev/null) || body_deps='{}'
  [ -n "$body_deps" ] || body_deps='{}'
  parents=$(printf '%s' "$issues" | _ideps_parents 2>/dev/null) || parents='{}'
  [ -n "$parents" ] || parents='{}'
  native='{}'
  case "$_ifns_BACKEND_BIN" in
    *issues-gh.sh)
      native=$(_ideps_gh_blockers) || {
        echo "⏳ the open-issue listing fails until it can be read: no issue is counted as free meanwhile" >&2
        return 1; } ;;
  esac
  # Resolve each distinct body dependency once. One that is itself in this
  # (open) list is unmet without asking the backend; one outside it is read
  # once, for its state and for its parent (a sub-task being worked must not
  # gate its parent). On the GitHub backend the outside ones are read in ONE
  # batched request (`_ideps_gh_lookup_many`); any other backend reads each.
  # One jq pass splits the two sets, and one more adds the unmet ones, so a
  # backlog of a hundred dependencies costs a handful of processes, not hundreds.
  local split outside=() lines unmet_add=() seen split_failed="" prev
  split=$(printf '%s' "$issues" | jq -c --argjson deps "$body_deps" '
    [ .[].number | tonumber? // . ] as $open
    | ([ $deps[][] ] | unique) as $all
    | { inside: [ $all[] | select(IN($open[])) ], outside: [ $all[] | select(IN($open[]) | not) ] }' 2>/dev/null) || split=""
  if [ -z "$split" ]; then
    # The split could not be made: every dependency is unreadable, never silently met (#380).
    split_failed=1
    split=$(printf '%s' "$body_deps" | jq -c '{ inside: [], outside: ([ .[][] ] | unique) }' 2>/dev/null) || split='{"inside":[],"outside":[]}'
  fi
  prev="$unmet"
  unmet=$(jq -n -c --argjson u "$unmet" --argjson s "$split" '$u + $s.inside | unique' 2>/dev/null) || unmet="$prev"
  # No mapfile: macOS's /bin/bash is 3.2, where it is not a builtin and the list would silently stay empty.
  while IFS= read -r n; do [ -n "$n" ] && outside+=("$n"); done < <(printf '%s' "$split" | jq -r '.outside[] | select(type == "number") | tostring' 2>/dev/null)
  if [ ${#outside[@]} -gt 0 ]; then
    if [ -n "$split_failed" ]; then
      lines=$(_ideps_unreadable_lines "${outside[@]}")
    else
      case "$_ifns_BACKEND_BIN" in
        *issues-gh.sh) lines=$(_ideps_gh_lookup_many "${outside[@]}") ;;
        *) lines=$(for n in "${outside[@]}"; do read -r state parent _ <<<"$(_ideps_lookup "$n")"; echo "$n $state $parent"; done) ;;
      esac
    fi
    seen=" "
    while read -r n state parent _; do
      case "$n" in ''|*[!0-9]*) continue ;; esac   # not a number: no line of ours; the number stays unanswered below
      seen="$seen$n "
      [ "$state" = "-" ] && state=""
      if [ "$state" = "unreadable" ]; then
        _ideps_say_unreadable "$n"; unmet_add+=("$n"); continue
      fi
      _ideps_state_is_met "$state" || unmet_add+=("$n")
    done <<<"$lines"
    # A number no line answered (a read that produced nothing) is unreadable, never silently met.
    for n in "${outside[@]}"; do
      case "$seen" in *" $n "*) ;; *) _ideps_say_unreadable "$n"; unmet_add+=("$n") ;; esac
    done
    # The parents the answered dependencies named, in one pass over the same lines.
    prev="$parents"
    parents=$(printf '%s\n' "$lines" | jq -R -s -c --argjson p "$parents" '
      $p + ( [ split("\n")[] | select(length > 0) | split(" ")
               | select(length >= 3 and (.[0] | test("^[0-9]+$")) and (.[2] | test("^[0-9]+$")))
               | { key: .[0], value: (.[2] | tonumber) } ] | from_entries )' 2>/dev/null) || parents="$prev"
    if [ ${#unmet_add[@]} -gt 0 ]; then
      prev="$unmet"
      unmet=$(printf '%s\n' "${unmet_add[@]}" | jq -R -s -c --argjson u "$unmet" '$u + (split("\n") | map(select(test("^[0-9]+$")) | tonumber)) | unique' 2>/dev/null) || unmet="$prev"
    fi
  fi
  result=$(printf '%s' "$issues" | jq -c --argjson deps "$body_deps" --argjson native "$native" \
                                        --argjson unmet "$unmet" --argjson parents "$parents" '
    [ .[] | (.number | tostring) as $k | (.number | tonumber? // .) as $self
      | { issue: .,
          waiting: ( ((($deps[$k] // []) | map(select(IN($unmet[])))) + ($native[$k] // [])
                      + (if $native.__kept == true and $native[$k] == null then ["GitHub blocked-by (not in the kept scan)"] else [] end))
                     | map(select(. != $self and . != $parents[$k] and $parents[tostring] != $self))
                     | unique ) } ]
    | { ready: [ .[] | select(.waiting | length == 0) | .issue ],
        waiting: [ .[] | select(.waiting | length > 0) | "⏳ #\(.issue.number) waits on \(.waiting | map(if type == "number" then "#\(.)" else . end) | join(", "))" ],
        graph: ( [ .[] | (.issue.number | tostring) ] as $open
                 | [ .[] | select(.waiting | length > 0)
                     | { key: (.issue.number | tostring),
                         value: [ .waiting[] | select((tostring) | IN($open[])) ] } ]
                 | from_entries ) }') \
    || { echo "⏳ the dependency filter failed: the open-issue listing fails until it can run (#462)" >&2; return 1; }
  printf '%s' "$result" | jq -r '.waiting[]' >&2
  printf '%s' "$result" | jq -c '.graph' | _ideps_cycles >&2
  printf '%s' "$result" | jq -c '.ready'
}

# issue_unmet_dependencies <number> — print the dependencies of <number> that
# are not closed yet, space-separated (empty when it is free to start).
# Exit 0 when none, 1 when some. For explicit dispatch ("/fix 350"). A
# dependency that in turn waits on <number> is reported on stderr as a cycle.
issue_unmet_dependencies() {
  local n="$1" issue deps native parent waiting=() d state dparent back
  [ "${AUTOCODER_IGNORE_DEPENDENCIES:-}" = "1" ] && return 0
  # The issue itself could not be read (#462): its dependencies are unknown, so it waits.
  if ! issue=$("$_ifns_BACKEND_BIN" get "$n" 2>/dev/null) || ! printf '%s' "$issue" | jq -e 'type == "object"' >/dev/null 2>&1; then
    _ideps_say_unreadable "$n"
    echo "#$n's own record (unreadable)"
    return 1
  fi
  deps=$(printf '%s' "$issue" | jq -c '[.]' | _ideps_body_deps 2>/dev/null | jq -r --arg k "$n" '.[$k] // [] | .[]' 2>/dev/null)
  parent=$(printf '%s' "$issue" | jq -r "$_IDEPS_JQ_DEFS"'parent_num // empty' 2>/dev/null)
  for d in $deps; do
    read -r state dparent back <<<"$(_ideps_lookup "$d" "$n")"
    [ "$state" = "-" ] && state=""
    if [ "$state" = "unreadable" ]; then
      _ideps_say_unreadable "$d"; waiting+=("#$d"); continue
    fi
    [ "$dparent" = "$n" ] && continue        # its own sub-task
    _ideps_state_is_met "$state" && continue
    waiting+=("#$d")
    [ "$back" = "1" ] && echo "⚠ cycle: #$n ↔ #$d" >&2
  done
  case "$_ifns_BACKEND_BIN" in
    *issues-gh.sh)
      local blockers
      if ! blockers=$(_ideps_gh_blockers); then
        waiting+=("GitHub blocked-by (unreadable)")
        blockers='{}'
      fi
      if printf '%s' "$blockers" | jq -e --arg k "$n" '.__kept == true and .[$k] == null' >/dev/null 2>&1; then
        waiting+=("GitHub blocked-by (not in the kept scan)")
      fi
      native=$(printf '%s' "$blockers" | jq -r --arg k "$n" '.[$k] // [] | .[]' 2>/dev/null)
      for d in $native; do
        { [ "$d" = "$n" ] || [ "$d" = "$parent" ]; } && continue
        case " ${waiting[*]} " in *" #$d "*) continue ;; esac
        read -r _ dparent _ <<<"$(_ideps_lookup "$d")"
        [ "$dparent" = "$n" ] && continue    # its own sub-task
        waiting+=("#$d")
      done ;;
  esac
  [ ${#waiting[@]} -eq 0 ] && return 0
  local IFS=,; echo "${waiting[*]}" | sed 's/,/, /g'
  return 1
}
