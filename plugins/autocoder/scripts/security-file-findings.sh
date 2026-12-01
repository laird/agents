#!/bin/bash
# security-file-findings.sh — turn finding lines into deduplicated, labelled issues (#486, #482).
#
# Usage:
#   security-file-findings.sh [--dry-run] [FILE | -]
#
# Reads finding JSON lines (from FILE, or stdin when FILE is absent or `-`) in the schema
# the scanner (security-scan.sh) and the dependency checker (dependency-currency.sh) print:
#
#   {"key": str, "source": str, "kind": "security"|"dependency",
#    "severity": "critical"|"high"|"medium"|"low", "package": str|null,
#    "current": str|null, "fixed": str|null, "update": "major"|"minor"|"patch"|null,
#    "title": str, "url": str|null, "detail": str}
#
# and files one issue per new `key` through issue-fns.sh, so it works on every backend
# (file, GitHub, Jira, Azure DevOps).
#
# Each filed issue gets:
#   - the label `security` (kind=security) or `dependencies` (kind=dependency);
#   - a priority: severity critical→P0, high→P1, medium→P2, low→P3 for security findings;
#     a dependency update (no CVE) is P3, or P2 for a major update;
#   - the body marker `<!-- autocoder-finding key=<key> -->`, plus a state marker
#     `<!-- autocoder-finding-state key=<key> sha=<hash> -->` that records what was reported;
#   - the package, the versions, the advisory URL and the fix guidance.
#
# Dedup: before filing, it lists the issues under the kind's label (every state) and looks
# for the key's marker. An open issue, or a closed one closed within the last
# AUTOCODER_FINDINGS_REOPEN_DAYS days (default 30), already covers the key. A closed
# issue whose row carries no closing date (no backend lists one today) counts as recent,
# so a closed finding is not refiled every tick. When the covering issue's newest state
# marker (body, then comments) differs from the finding's (a new fixed version, a severity
# change, a moved current version), it comments the new state on that issue instead of
# filing a duplicate; otherwise it leaves the issue alone.
#
# On GitHub it creates the `security` and `dependencies` labels before filing, because
# `gh issue create --label` refuses an unknown label. The other backends take any label.
#
# --dry-run reads the tracker as usual but writes nothing: it prints what it would do.
#
# Output: one line per finding on stdout, tab-separated:
#   filed <key> #<n> | would-file <key> | comment <key> #<n> | would-comment <key> #<n> |
#   known <key> #<n>
# Problems go to stderr as `autocoder-security: skip <source>: <reason>` (a bad line) or
# `autocoder-security: error <key>: <reason>` (a tracker call failed). Neither stops the
# remaining findings.
#
# Exit: 0 when every finding was handled, 1 when any tracker call failed (the rest were
# still handled), 2 on a usage error.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
LIST_LIMIT="${AUTOCODER_FINDINGS_LIST_LIMIT:-1000}"
REOPEN_DAYS="${AUTOCODER_FINDINGS_REOPEN_DAYS:-30}"
case "$REOPEN_DAYS" in ''|*[!0-9]*) REOPEN_DAYS=30 ;; esac

usage() { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

DRY_RUN=false
INPUT="-"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage ;;
    --) shift; [ $# -gt 0 ] && { INPUT="$1"; shift; } ;;
    -*) [ "$1" = "-" ] && { INPUT="-"; shift; continue; }
        echo "security-file-findings: unknown option '$1'" >&2; usage ;;
    *) INPUT="$1"; shift ;;
  esac
done
[ $# -eq 0 ] || usage
command -v jq >/dev/null 2>&1 || { echo "security-file-findings: jq is required" >&2; exit 2; }
if [ "$INPUT" != "-" ] && [ ! -r "$INPUT" ]; then
  echo "security-file-findings: cannot read '$INPUT'" >&2; exit 2
fi

# shellcheck source=issue-fns.sh
source "${SCRIPT_DIR}/issue-fns.sh"

ERRORS=0
log_skip()  { echo "autocoder-security: skip $1: $2" >&2; }
log_error() { echo "autocoder-security: error $1: $2" >&2; ERRORS=$((ERRORS + 1)); }

# ── Read and validate the finding lines ──────────────────────────────────────
# A key goes inside an HTML comment and is matched back by a regex, so it is limited to
# the characters stable keys use (`osv:npm:@scope/pkg:GHSA-xxxx`, `dependabot:12`).
# The last line for a key wins when the input repeats one.
FINDINGS=$(mktemp "${TMPDIR:-/tmp}/autocoder-findings.XXXXXX")
trap 'rm -f "$FINDINGS"' EXIT
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  [ -n "${line//[[:space:]]/}" ] || continue
  if ! obj=$(printf '%s' "$line" | jq -cse 'if length == 1 and (.[0] | type) == "object" then .[0] else error("not one object") end' 2>/dev/null) || [ -z "$obj" ]; then
    log_skip "line $lineno" "not a JSON object"; continue
  fi
  src=$(printf '%s' "$obj" | jq -r '.source // "unknown" | tostring')
  why=$(printf '%s' "$obj" | jq -r '
    if (.key | type) != "string" or (.key | length) == 0 then "no key"
    elif (.key | test("^[A-Za-z0-9._:/@+=~-]+$") | not) then "key \(.key | @json) has characters a marker cannot carry"
    elif (.kind != "security" and .kind != "dependency") then "kind \(.kind | @json) is neither security nor dependency"
    elif (.title | type) != "string" or (.title | length) == 0 then "no title"
    else "" end')
  if [ -n "$why" ]; then log_skip "$src" "line $lineno: $why"; continue; fi
  printf '%s\n' "$obj" >> "$FINDINGS"
done < <(if [ "$INPUT" = "-" ]; then cat; else cat -- "$INPUT"; fi)

# Last line per key wins, first-seen order kept. Every field is upstream text (an advisory's
# detail, a package name, a URL), so here, once, before anything is built from them, every
# non-null value is made a string (an array or object becomes its JSON text, nested strings
# and keys included) and `<!--` and `-->` are broken in it. No field can then carry a forged
# finding or state marker that would make the dedup treat another key as known. A key
# cannot hold either sequence (see the check above), so it is unchanged.
DEDUPED=$(jq -sc 'reduce .[] as $f ({order: [], by: {}};
  (if .by[$f.key] then . else .order += [$f.key] end) | .by[$f.key] = $f)
  | [.order[] as $k | .by[$k]]
  | map(with_entries(if .value == null then .
      else .value |= ((if type == "string" then . else tojson end)
                      | gsub("<!--"; "<!- -") | gsub("-->"; "-- >")) end))' "$FINDINGS")
COUNT=$(printf '%s' "$DEDUPED" | jq 'length')
[ "$COUNT" -gt 0 ] || exit 0

# ── Mapping ──────────────────────────────────────────────────────────────────
# label_for <kind>
label_for() { [ "$1" = "security" ] && echo security || echo dependencies; }

# One jq program computes everything filed or compared for a finding.
FINDING_JQ='
# Fields arrive already neutralised (see DEDUPED); `safe` repeats it for any value that
# reaches the body by another route.
def safe: tostring | gsub("<!--"; "<!- -") | gsub("-->"; "-- >");
def v($x): if $x == null or $x == "" then null else ($x | safe) end;
def sev: (.severity // "" | tostring | ascii_downcase);
def priority:
  if .kind == "dependency" then (if .update == "major" then "P2" else "P3" end)
  else ({"critical": "P0", "high": "P1", "medium": "P2", "low": "P3"}[sev] // "P2") end;
def state: {severity: sev, current: v(.current), fixed: v(.fixed), update: v(.update), url: v(.url)};
def guidance:
  if v(.fixed) != null and v(.package) != null then
    "Upgrade `\(.package)`" + (if v(.current) != null then " from \(.current)" else "" end)
    + " to \(.fixed) or later"
    + (if .update == "major" then " (a major update: check the release notes for breaking changes)" else "" end) + "."
  elif v(.fixed) != null then "Upgrade to \(.fixed) or later."
  elif .kind == "dependency" then "Update the dependency to its latest version and run the test suite."
  else "No fixed version is published yet. Follow the advisory for a workaround, or remove the affected code path." end;
def field($name; $value): if $value == null then empty else "**\($name)**: \($value)" end;
def details:
  [ field("Source"; v(.source)),
    field("Severity"; (if sev == "" then null else sev end)),
    field("Package"; (if v(.package) == null then null else "`\(.package)`" end)),
    field("Current version"; v(.current)),
    field("Fixed version"; v(.fixed)),
    field("Update"; v(.update)),
    field("Advisory"; v(.url)) ] | join("\n");
'

# finding_field <json> <jq-expr>
ff() { printf '%s' "$1" | jq -r "$FINDING_JQ $2"; }

state_sha() {
  ff "$1" 'state | tojson' | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16
}

# ── Existing issues per label ────────────────────────────────────────────────
# EXISTING_<label> holds the listing as a JSON array, or the literal FAILED.
declare -A EXISTING=()
declare -A CLOSED_AT=()   # GitHub closing dates looked up this run, by issue number
load_label() {
  local label="$1" out
  [ -n "${EXISTING[$label]:-}" ] && return 0
  if out=$(issue_list --state all --label "$label" --limit "$LIST_LIMIT" 2>/dev/null) \
     && printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    EXISTING[$label]="$out"
  else
    EXISTING[$label]="FAILED"
  fi
}

# covering_issue <label> <key> → prints the number of the issue that covers the key
# (the newest open one, else the newest recently closed one), or nothing.
covering_issue() {
  local label="$1" key="$2" rows kind num closed
  # One row per marked issue: "open <n>" first (newest first), then "closed <n> <closedAt|->".
  rows=$(printf '%s' "${EXISTING[$label]}" | jq -r --arg key "$key" '
    [ .[] | select((.body // "") | contains("<!-- autocoder-finding key=\($key) -->")) ] as $hits
    | ([ $hits[] | select(((.state // "OPEN") | ascii_upcase) == "OPEN") ] | sort_by(.number) | reverse | .[] | "open \(.number)"),
      ([ $hits[] | select(((.state // "OPEN") | ascii_upcase) != "OPEN") ] | sort_by(.number) | reverse | .[]
        | "closed \(.number) \(.closedAt // .closed_at // "-")")')
  while read -r kind num closed; do
    [ -n "$kind" ] || continue
    if [ "$kind" = "open" ]; then echo "$num"; return 0; fi
    # GitHub's listing carries no closing date; ask for it. A backend that cannot say
    # when an issue closed counts it as recent, so a closed finding is not refiled every tick.
    if [ "$closed" = "-" ] && [ "${ISSUE_SOURCE:-}" = "github" ]; then
      if [ -z "${CLOSED_AT[$num]:-}" ]; then
        CLOSED_AT[$num]=$(gh issue view "$num" --json closedAt --jq '.closedAt // "-"' 2>/dev/null) || CLOSED_AT[$num]="-"
      fi
      closed="${CLOSED_AT[$num]}"
    fi
    if closed_recently "${closed:--}"; then echo "$num"; return 0; fi
  done <<< "$rows"
  return 0
}

# closed_recently <iso8601|-> → true when the date is unknown or within REOPEN_DAYS.
closed_recently() {
  [ "$1" = "-" ] && return 0
  jq -en --arg c "$1" --argjson days "$REOPEN_DAYS" '
    try (($c | sub("\\.[0-9]+"; "") | fromdateiso8601) > (now - $days * 86400)) catch true' >/dev/null
}

# last_state_sha <number> <key> → the newest state marker for the key on the issue.
last_state_sha() {
  local n="$1" key="$2" json
  json=$(issue_get "$n" 2>/dev/null) || return 1
  # Split on the literal marker prefix rather than build a regex from the key, so a key's
  # `.`, `+` or `/` needs no escaping.
  printf '%s' "$json" | jq -r --arg key "$key" '
    "<!-- autocoder-finding-state key=\($key) sha=" as $prefix
    | [ (.body // ""), ((.comments // [])[] | (.body // "")) ]
    | [ .[] | split($prefix)[1:][] | capture("^(?<sha>[0-9a-f]+) -->").sha ]
    | last // ""'
}

# ── GitHub needs the labels to exist ─────────────────────────────────────────
declare -A LABEL_READY=()
ensure_label() {
  local label="$1" desc color out
  [ "${ISSUE_SOURCE:-}" = "github" ] || return 0
  [ -n "${LABEL_READY[$label]:-}" ] && return 0
  case "$label" in
    security)     desc="Security finding to fix before feature work"; color="B60205" ;;
    dependencies) desc="Dependency update"; color="0366D6" ;;
    *)            desc=""; color="EDEDED" ;;
  esac
  if out=$(gh label create "$label" --color "$color" --description "$desc" 2>&1) \
     || printf '%s' "$out" | grep -qi 'already exists'; then
    LABEL_READY[$label]=1
    return 0
  fi
  log_error "label:$label" "could not create the label on GitHub: $(printf '%s' "$out" | head -1)"
  return 1
}

# ── File, comment or leave alone ─────────────────────────────────────────────
for i in $(seq 0 $((COUNT - 1))); do
  f=$(printf '%s' "$DEDUPED" | jq -c ".[$i]")
  key=$(printf '%s' "$f" | jq -r '.key')
  kind=$(printf '%s' "$f" | jq -r '.kind')
  label=$(label_for "$kind")
  sha=$(state_sha "$f")
  state_marker="<!-- autocoder-finding-state key=${key} sha=${sha} -->"

  load_label "$label"
  if [ "${EXISTING[$label]}" = "FAILED" ]; then
    log_error "$key" "could not list the '$label' issues, so it cannot tell a new finding from a known one; not filed"
    continue
  fi

  n=$(covering_issue "$label" "$key")
  if [ -n "$n" ]; then
    if ! prev=$(last_state_sha "$n" "$key"); then
      log_error "$key" "could not read #$n to compare the finding's state"
      continue
    fi
    if [ "$prev" = "$sha" ]; then
      printf 'known\t%s\t#%s\n' "$key" "$n"
      continue
    fi
    if $DRY_RUN; then
      printf 'would-comment\t%s\t#%s\n' "$key" "$n"
      continue
    fi
    comment="🔄 **This finding changed since it was last reported.**

$(ff "$f" 'details')

**Fix guidance**: $(ff "$f" 'guidance')

${state_marker}"
    if issue_comment "$n" --body "$comment" >/dev/null 2>&1; then
      printf 'comment\t%s\t#%s\n' "$key" "$n"
    else
      log_error "$key" "could not comment on #$n"
    fi
    continue
  fi

  priority=$(ff "$f" 'priority')
  if $DRY_RUN; then
    printf 'would-file\t%s\t%s %s\n' "$key" "$label" "$priority"
    continue
  fi
  ensure_label "$label" || continue
  prefix=$([ "$kind" = "security" ] && echo "Security" || echo "Dependency")
  title="${prefix}: $(ff "$f" '.title | gsub("[\r\n]+"; " ")')"
  detail=$(ff "$f" '(.detail // "") | safe')
  body="<!-- autocoder-finding key=${key} -->
${state_marker}

$(ff "$f" 'details')
${detail:+
$detail
}
**Fix guidance**: $(ff "$f" 'guidance')

---
Filed by autocoder's security pass (\`security-file-findings.sh\`). The marker above keeps it from being filed twice."
  if out=$(issue_create --title "$title" --body "$body" --label "$label" --priority "$priority" 2>/dev/null) \
     && num=$(printf '%s' "$out" | jq -er '.number' 2>/dev/null); then
    printf 'filed\t%s\t#%s\n' "$key" "$num"
    # A later finding with the same key in this run now sees this issue.
    EXISTING[$label]=$(printf '%s' "${EXISTING[$label]}" | jq -c --argjson n "$num" --arg body "$body" \
      '. + [{number: $n, state: "OPEN", body: $body, labels: []}]')
  else
    log_error "$key" "could not file the issue"
  fi
done

[ "$ERRORS" -eq 0 ] || exit 1
exit 0
