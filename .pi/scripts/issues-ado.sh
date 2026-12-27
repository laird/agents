#!/bin/bash
# issues-ado.sh — Azure DevOps backend implementing the uniform 9-verb CLI.
#
# Counterpart to issues-gh.sh, issues-file.py, and issues-jira.sh. All backends
# honor the same contract:
#   <backend> list [--state open|working|blocked|closed|all] [--label L] [--limit N]
#   <backend> get <number>
#   <backend> update <number> [--add-label L] [--remove-label L] [--status S] [--assignee A]
#   <backend> comment <number> --body "..."
#   <backend> close <number> [--comment "..."]
#   <backend> create --title "..." --body "..." [--label L ...] [--priority P0-P3]   (unknown flags exit 2)
#   <backend> claim <number>
#   <backend> release <number>
#   <backend> any-claimable
#   <backend> link <number> --blocked-by <number>   (a Predecessor relation, #343)
#
# Exit codes:
#   0 — success / work exists
#   1 — clean negative (no claimable, race lost, work item not found)
#   2 — usage error
#   3 — backend error (curl failure, auth failure, parse error, config missing)
#
# Output schema for list/get matches the other backends' gh-compatible shape
# (number, title, body, state OPEN|CLOSED, labels[{name}], comments[]), plus
# blockedBy[]: the ids of this item's Predecessors (relation
# System.LinkTypes.Dependency-Reverse), which issue-deps.sh gates on (#343).
#
# Identifier mapping:
#   Azure DevOps work items have org-wide integer IDs, so `number` IS the work
#   item id directly — no prefix juggling (unlike Jira's PROJ-N keys).
#
# Model mapping:
#   - "labels"  → work-item **Tags** (System.Tags, a "; "-joined string).
#   - "state"   → System.State, classified via a done-state set that covers the
#     default Agile/Basic/Scrum/CMMI processes (Closed/Done/Resolved/Removed/
#     Completed). Override the state `close` writes with ADO_CLOSED_STATE.
#   - create uses work-item type $Task by default (present in every default
#     process); override with ADO_WORKITEM_TYPE.
#
# Configuration (env wins over .autocoder.json's `ado` object; the PAT is
# env-only and never read from JSON / committed):
#   ADO_ORG_URL   e.g. https://dev.azure.com/myorg   (json: ado.orgUrl)
#   ADO_ORG       org name, if ADO_ORG_URL unset      (json: ado.org)
#   ADO_PROJECT   project name or id                  (json: ado.project)
#   ADO_PAT       personal access token (Basic auth, empty user) — env only
#
# Notes:
#   - claim is BEST-EFFORT (like the github/jira backends): Azure DevOps tag
#     edits are not atomic single-writer ops, so concurrent claims can race.
#   - Unlike Jira/GitHub, WIQL's `[System.Tags] NOT CONTAINS 'x'` already
#     matches work items that have NO tags, so the claimable query needs no
#     special "empty" clause. A test asserts an untagged item stays claimable.

# NOT `set -e`: network failures must map to specific exit codes (1 vs 3), which
# is clearer with explicit checks than an errexit trap firing mid-pipeline.

API_VERSION="7.0"
COMMENTS_API_VERSION="7.0-preview.3"

# Tags that gate claimability; same taxonomy as the other backends.
ADO_BLOCKING_TAGS='working needs-design needs-clarification needs-feedback needs-approval too-complex blocked-external future proposal awaiting-integration merging'
ADO_BLOCKED_TAGS='needs-design needs-clarification needs-feedback needs-approval too-complex blocked-external future proposal'
# States treated as "done" across the default processes.
ADO_DONE_STATES="Closed Done Resolved Removed Completed"

# ── config resolution ───────────────────────────────────────────────────────
_ado_cfg() {
  local key="$1" root json
  root=$(git worktree list --porcelain 2>/dev/null | awk '/^worktree / {print substr($0, 10); exit}')
  [ -n "$root" ] || root="$(pwd)"
  json="${root}/.autocoder.json"
  [ -f "$json" ] || return 0
  python3 -I - "$json" "$key" <<'PY' 2>/dev/null
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(path)).get("ado", {}) or {}
    v = d.get(key, "")
    print(v if v is not None else "")
except Exception:
    print("")
PY
}

# The approved-work gate: when a required label is configured, only work items
# carrying it as a tag are claimable. See issue-approval-lib.sh.
_iado_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=issue-approval-lib.sh
source "${_iado_DIR}/issue-approval-lib.sh"
REQUIRED_LABEL="$(required_issue_label)"

ADO_ORG_URL="${ADO_ORG_URL:-$(_ado_cfg orgUrl)}"
if [ -z "$ADO_ORG_URL" ]; then
  _ado_org="${ADO_ORG:-$(_ado_cfg org)}"
  [ -n "$_ado_org" ] && ADO_ORG_URL="https://dev.azure.com/${_ado_org}"
fi
ADO_PROJECT="${ADO_PROJECT:-$(_ado_cfg project)}"
ADO_PAT="${ADO_PAT:-}"

_ado_require_config() {
  local missing=""
  [ -n "$ADO_ORG_URL" ] || missing="$missing ADO_ORG_URL(or ADO_ORG)"
  [ -n "$ADO_PROJECT" ] || missing="$missing ADO_PROJECT"
  [ -n "$ADO_PAT" ]     || missing="$missing ADO_PAT"
  if [ -n "$missing" ]; then
    echo "issues-ado.sh: missing configuration:$missing" >&2
    echo "  Set them in the environment, or add an \"ado\" object to .autocoder.json" >&2
    echo "  ({\"orgUrl\":\"https://dev.azure.com/myorg\",\"project\":\"MyProject\"}). The PAT is env-only." >&2
    exit 3
  fi
}

# ── low-level HTTP ──────────────────────────────────────────────────────────
# Sets _ADO_BODY and _ADO_CODE. Returns non-zero only on transport failure.
# Usage: _ado_request METHOD PATH [DATA] [CONTENT_TYPE]
#   PATH is appended to "<org>/<project>" and must include ?api-version=...
_ado_request() {
  local method="$1" path="$2" data="${3:-}" ctype="${4:-application/json}"
  local url="${ADO_ORG_URL%/}/${ADO_PROJECT}${path}"
  local args=(-sS -X "$method" -H "Accept: application/json" -u ":${ADO_PAT}" -w $'\n%{http_code}')
  if [ -n "$data" ]; then
    args+=(-H "Content-Type: ${ctype}" --data "$data")
  fi
  local raw
  raw=$(curl "${args[@]}" "$url" 2>/dev/null) || { _ADO_BODY=""; _ADO_CODE="000"; return 1; }
  _ADO_CODE="${raw##*$'\n'}"
  _ADO_BODY="${raw%$'\n'*}"
  return 0
}

# Request that treats HTTP >= 400 as a backend error (exit 3).
_ado_request_ok() {
  if ! _ado_request "$@"; then
    echo "issues-ado.sh: request to Azure DevOps failed (network/curl error)" >&2
    exit 3
  fi
  if [ "$_ADO_CODE" -ge 400 ] 2>/dev/null; then
    echo "issues-ado.sh: Azure DevOps returned HTTP $_ADO_CODE for $1 $2" >&2
    [ -n "$_ADO_BODY" ] && echo "  $_ADO_BODY" >&2
    exit 3
  fi
}

# ── WIQL builders ────────────────────────────────────────────────────────────
_ado_done_in() {   # -> 'Closed','Done',...
  local out="" s
  for s in $ADO_DONE_STATES; do [ -n "$out" ] && out="$out, "; out="$out'$s'"; done
  printf '%s' "$out"
}
_ado_not_tags() {  # AND [System.Tags] NOT CONTAINS 'x' ... for each blocking tag
  local out="" t
  for t in $ADO_BLOCKING_TAGS; do out="$out AND [System.Tags] NOT CONTAINS '$t'"; done
  printf '%s' "$out"
}
_ado_required_tag() { # AND [System.Tags] CONTAINS 'swarm', or nothing
  [ -n "$REQUIRED_LABEL" ] || return 0
  printf " AND [System.Tags] CONTAINS '%s'" "$REQUIRED_LABEL"
}
_ado_blocked_or() { # ([System.Tags] CONTAINS 'a' OR ...)
  local out="" t
  for t in $ADO_BLOCKED_TAGS; do [ -n "$out" ] && out="$out OR "; out="$out[System.Tags] CONTAINS '$t'"; done
  printf '(%s)' "$out"
}

_ado_state_wiql() {
  local done_in; done_in=$(_ado_done_in)
  case "$1" in
    # Gated at the single definition of "claimable" that both `list --state
    # open` and any-claimable share.
    open)    printf "SELECT [System.Id] FROM WorkItems WHERE [System.State] NOT IN (%s)%s%s" \
               "$done_in" "$(_ado_not_tags)" "$(_ado_required_tag)" ;;
    working) printf "SELECT [System.Id] FROM WorkItems WHERE [System.State] NOT IN (%s) AND [System.Tags] CONTAINS 'working'" "$done_in" ;;
    blocked) printf "SELECT [System.Id] FROM WorkItems WHERE [System.State] NOT IN (%s) AND %s" "$done_in" "$(_ado_blocked_or)" ;;
    closed)  printf "SELECT [System.Id] FROM WorkItems WHERE [System.State] IN (%s)" "$done_in" ;;
    all)     printf "SELECT [System.Id] FROM WorkItems WHERE [System.Id] > 0" ;;
    *)       echo "Unknown state: $1" >&2; exit 2 ;;
  esac
}

# Run a WIQL query; leaves the matched ids (space-separated) in _ADO_IDS.
_ado_wiql_ids() {
  local wiql="$1"
  local payload
  payload=$(WIQL="$wiql" python3 -I -c 'import json,os; print(json.dumps({"query": os.environ["WIQL"]}))')
  _ado_request_ok POST "/_apis/wit/wiql?api-version=${API_VERSION}" "$payload"
  _ADO_IDS=$(printf '%s' "$_ADO_BODY" | python3 -I -c 'import json,sys; print(" ".join(str(w["id"]) for w in json.load(sys.stdin).get("workItems",[])))' 2>/dev/null) || exit 3
}

# ── list ─────────────────────────────────────────────────────────────────────
cmd_list() {
  local label="" state="open" limit=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --label) label="$2"; shift 2 ;;
      --state) state="$2"; shift 2 ;;
      --limit) limit="$2"; shift 2 ;;
      *)       shift ;;
    esac
  done
  local wiql; wiql=$(_ado_state_wiql "$state")
  [ -n "$label" ] && wiql="$wiql AND [System.Tags] CONTAINS '$label'"
  _ado_wiql_ids "$wiql"

  # Apply --limit client-side (WIQL has no reliable TOP in the body).
  local ids="$_ADO_IDS"
  if [ -n "$limit" ] && [ -n "$ids" ]; then
    ids=$(printf '%s' "$ids" | tr ' ' '\n' | head -n "$limit" | tr '\n' ' ')
  fi
  if [ -z "${ids// }" ]; then echo "[]"; return 0; fi

  # workitemsbatch takes at most 200 ids per request (#499): send them in chunks and keep each
  # response, one per line, in a file for the parser below to join (a file, not an environment
  # variable: one variable is capped at 128 KiB on Linux, and five batches of descriptions exceed it).
  local batch chunk responses n=0
  responses=$(mktemp "${TMPDIR:-/tmp}/issues-ado-batch.XXXXXX") || exit 3
  # _ado_request_ok exits the script on a failed request, so the file goes on EXIT, not in a branch.
  # The path is expanded now: $responses is local and gone by the time the EXIT trap runs.
  trap "rm -f '$responses'" EXIT
  local -a all=($ids)
  while [ "$n" -lt "${#all[@]}" ]; do
    chunk="${all[*]:$n:200}"
    batch=$(IDS="$chunk" python3 -I -c '
import json, os
ids = [int(x) for x in os.environ["IDS"].split()]
print(json.dumps({"ids": ids, "$expand": "Relations"}))')
    _ado_request_ok POST "/_apis/wit/workitemsbatch?api-version=${API_VERSION}" "$batch"
    # One compact JSON document per line: a newline inside a string value is already escaped
    # as \n, so only the pretty-printer's own newlines are removed.
    printf '%s' "$_ADO_BODY" | python3 -I -c 'import json,sys; print(json.dumps(json.load(sys.stdin)))' >> "$responses" \
      || { echo "issues-ado.sh: could not parse workitemsbatch response" >&2; exit 3; }
    n=$((n + 200))
  done
  DONE="$ADO_DONE_STATES" RESP_FILE="$responses" python3 -I - <<'PY' || exit 3
import json, os
done = set(os.environ["DONE"].split())
data = {"value": []}
try:
    with open(os.environ["RESP_FILE"]) as fh:
        for line in fh:
            if line.strip():
                data["value"] += json.loads(line).get("value", [])
except Exception:
    print("issues-ado.sh: could not parse workitemsbatch response", file=__import__("sys").stderr)
    raise SystemExit(3)
PRED = "System.LinkTypes.Dependency-Reverse"
def blocked_by(it):
    # A Predecessor relation names the item this one waits on (#343).
    out = []
    for r in (it.get("relations") or []):
        if r.get("rel") != PRED:
            continue
        tail = (r.get("url") or "").rstrip("/").rsplit("/", 1)[-1]
        if tail.isdigit() and int(tail) not in out:
            out.append(int(tail))
    return out
out = []
for it in data.get("value", []):
    f = it.get("fields", {}) or {}
    tags = [t.strip() for t in (f.get("System.Tags") or "").split(";") if t.strip()]
    out.append({
        "number": it.get("id"),
        "title": f.get("System.Title") or "",
        "body": f.get("System.Description") or "",
        "labels": [{"name": t} for t in tags],
        "state": "CLOSED" if (f.get("System.State") in done) else "OPEN",
        "blockedBy": blocked_by(it),
    })
print(json.dumps(out))
PY
}

# GET one page of comments, trying again when the server is busy or unreachable (#736).
# Leaves _ADO_CODE and _ADO_BODY. AUTOCODER_ADO_RETRY_DELAY: seconds before the first retry.
_ado_comment_page() {
  local try delay="${AUTOCODER_ADO_RETRY_DELAY:-1}"
  for try in 1 2 3; do
    _ado_request GET "$1"
    case "$_ADO_CODE" in 000|408|429|5??) ;; *) return 0 ;; esac
    [ "$try" -eq 3 ] || sleep "$((delay * try))"
  done
}

# ── get ──────────────────────────────────────────────────────────────────────
# --no-comments: for a caller that wants only the state, labels or links. It makes no
# comments request, so a comments outage cannot hide them (#736).
cmd_get() {
  local id="$1" with_comments=1
  [ "${2:-}" != --no-comments ] || with_comments=0
  if ! _ado_request GET "/_apis/wit/workitems/${id}?\$expand=relations&api-version=${API_VERSION}"; then
    echo "issues-ado.sh: request to Azure DevOps failed (network/curl error)" >&2; exit 3
  fi
  if [ "$_ADO_CODE" = "404" ]; then
    echo "issues-ado.sh: work item $id not found" >&2; exit 1
  fi
  if [ "$_ADO_CODE" -ge 400 ] 2>/dev/null; then
    echo "issues-ado.sh: Azure DevOps returned HTTP $_ADO_CODE for GET $id" >&2; exit 3
  fi
  local wi_body="$_ADO_BODY"
  # Comments live behind a separate (preview) endpoint, a page at a time (#736). Callers read
  # them by position, so ask for oldest first: the API does not document its default order.
  # Each page goes on its own line of a file, not in an environment variable (128 KiB cap).
  # A page that cannot be read fails the whole get: a missing comment could be another
  # worker's claim or a newer READY, and every caller treats a failed get as "unreadable".
  local pages token="" next incomplete=""
  pages=$(mktemp "${TMPDIR:-/tmp}/issues-ado-comments.XXXXXX") || exit 3
  # shellcheck disable=SC2064  # expanded now: $pages is local and gone when the EXIT trap runs
  trap "rm -f '$pages'" EXIT
  while [ "$with_comments" -eq 1 ]; do
    _ado_comment_page "/_apis/wit/workItems/${id}/comments?order=asc&api-version=${COMMENTS_API_VERSION}${token:+&continuationToken=$token}"
    case "$_ADO_CODE" in
      2??) ;;
      4*) # No comments endpoint here, or no right to read it: a thread with no comments.
          # A 4xx after the first page, or a throttled one, is a thread cut short.
          if [ -n "$token" ] || [ "$_ADO_CODE" = 429 ] || [ "$_ADO_CODE" = 408 ]; then incomplete="HTTP $_ADO_CODE"; fi
          break ;;
      *) incomplete="HTTP $_ADO_CODE"; break ;;
    esac
    next=$(printf '%s' "$_ADO_BODY" | PAGES="$pages" python3 -I -c '
import json, os, sys, urllib.parse
page = json.load(sys.stdin)
with open(os.environ["PAGES"], "a") as fh:
    fh.write(json.dumps(page) + "\n")
print(urllib.parse.quote(str(page.get("continuationToken") or ""), safe=""))' 2>/dev/null) \
      || { incomplete="unreadable response"; break; }
    [ -n "$next" ] || break
    if [ "$next" = "$token" ]; then incomplete="the pages do not advance"; break; fi
    token="$next"
  done
  if [ -n "$incomplete" ]; then
    echo "issues-ado.sh: could not read all comments of work item $id ($incomplete)" >&2; exit 3
  fi
  DONE="$ADO_DONE_STATES" WI="$wi_body" PAGES="$pages" python3 -I - <<'PY' || exit 3
import json, os
done = set(os.environ["DONE"].split())
try:
    it = json.loads(os.environ["WI"])
    with open(os.environ["PAGES"]) as fh:
        raw = [c for line in fh for c in (json.loads(line).get("comments") or [])]
except Exception:
    print("issues-ado.sh: could not parse work item response", file=__import__("sys").stderr)
    raise SystemExit(3)
PRED = "System.LinkTypes.Dependency-Reverse"
def blocked_by(it):
    # A Predecessor relation names the item this one waits on (#343).
    out = []
    for r in (it.get("relations") or []):
        if r.get("rel") != PRED:
            continue
        tail = (r.get("url") or "").rstrip("/").rsplit("/", 1)[-1]
        if tail.isdigit() and int(tail) not in out:
            out.append(int(tail))
    return out
f = it.get("fields", {}) or {}
tags = [t.strip() for t in (f.get("System.Tags") or "").split(";") if t.strip()]
def when(c):
    # "2019-01-17T02:03:12.88Z": the fraction varies in length, so pad it before comparing.
    head, _, frac = c["createdDate"].rstrip("Z").partition(".")
    return (head, frac.ljust(7, "0"), c.get("id") or 0)
if all(c.get("createdDate") for c in raw):
    raw.sort(key=when)   # for a server that ignores order=asc
comments = []
for c in raw:
    out = {"body": c.get("text") or ""}
    if c.get("createdDate"):
        out["createdAt"] = c["createdDate"]   # the resume check dates a note by it (#735)
    comments.append(out)
print(json.dumps({
    "number": it.get("id"),
    "title": f.get("System.Title") or "",
    "body": f.get("System.Description") or "",
    "labels": [{"name": t} for t in tags],
    "state": "CLOSED" if (f.get("System.State") in done) else "OPEN",
    "comments": comments,
    "blockedBy": blocked_by(it),
}))
PY
}

# ── tag edits (read-modify-write, since System.Tags is one string) ──────────
_ado_edit_tags() {
  # _ado_edit_tags ID "add:a add:b remove:c"
  local id="$1" ops="$2"
  _ado_request_ok GET "/_apis/wit/workitems/${id}?fields=System.Tags&api-version=${API_VERSION}"
  local newtags
  newtags=$(OPS="$ops" RESP="$_ADO_BODY" python3 -I - <<'PY'
import json, os
try:
    cur = (json.loads(os.environ["RESP"]).get("fields", {}) or {}).get("System.Tags") or ""
except Exception:
    cur = ""
tags = [t.strip() for t in cur.split(";") if t.strip()]
for op in os.environ["OPS"].split():
    action, _, val = op.partition(":")
    if not val:
        continue
    if action == "add" and val not in tags:
        tags.append(val)
    elif action == "remove" and val in tags:
        tags.remove(val)
print("; ".join(tags))
PY
)
  local patch
  patch=$(V="$newtags" python3 -I -c 'import json,os; print(json.dumps([{"op":"add","path":"/fields/System.Tags","value":os.environ["V"]}]))')
  _ado_request_ok PATCH "/_apis/wit/workitems/${id}?api-version=${API_VERSION}" "$patch" "application/json-patch+json" >/dev/null
}

_ado_set_state() {
  local id="$1" state="$2" patch
  patch=$(V="$state" python3 -I -c 'import json,os; print(json.dumps([{"op":"add","path":"/fields/System.State","value":os.environ["V"]}]))')
  _ado_request_ok PATCH "/_apis/wit/workitems/${id}?api-version=${API_VERSION}" "$patch" "application/json-patch+json" >/dev/null
}

# ── update ───────────────────────────────────────────────────────────────────
cmd_update() {
  local id="$1"; shift
  local ops="" status="" assignee=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --add-label)    ops="$ops add:$2";    shift 2 ;;
      --remove-label) ops="$ops remove:$2"; shift 2 ;;
      --status)       status="$2";          shift 2 ;;
      --assignee)     assignee="$2";        shift 2 ;;
      *)              shift ;;
    esac
  done
  if [ -n "$status" ]; then
    case "$status" in
      closed)  _ado_set_state "$id" "${ADO_CLOSED_STATE:-Closed}" ;;
      open)    _ado_set_state "$id" "${ADO_OPEN_STATE:-Active}" ;;
      working) ops="$ops add:working" ;;
    esac
  fi
  [ -n "$ops" ] && _ado_edit_tags "$id" "$ops"
  if [ -n "$assignee" ]; then
    local patch
    patch=$(V="$assignee" python3 -I -c 'import json,os; print(json.dumps([{"op":"add","path":"/fields/System.AssignedTo","value":os.environ["V"]}]))')
    _ado_request_ok PATCH "/_apis/wit/workitems/${id}?api-version=${API_VERSION}" "$patch" "application/json-patch+json" >/dev/null
  fi
}

# ── comment ──────────────────────────────────────────────────────────────────
cmd_comment() {
  local id="$1"; shift
  local body=""
  while [[ $# -gt 0 ]]; do case "$1" in --body) body="$2"; shift 2 ;; *) shift ;; esac; done
  local payload
  payload=$(T="$body" python3 -I -c 'import json,os; print(json.dumps({"text": os.environ["T"]}))')
  _ado_request_ok POST "/_apis/wit/workItems/${id}/comments?api-version=${COMMENTS_API_VERSION}" "$payload" >/dev/null
}

# ── close ────────────────────────────────────────────────────────────────────
cmd_close() {
  local id="$1"; shift
  local comment=""
  while [[ $# -gt 0 ]]; do case "$1" in --comment) comment="$2"; shift 2 ;; *) shift ;; esac; done
  if [ -n "$comment" ]; then
    local payload
    payload=$(T="$comment" python3 -I -c 'import json,os; print(json.dumps({"text": os.environ["T"]}))')
    _ado_request_ok POST "/_apis/wit/workItems/${id}/comments?api-version=${COMMENTS_API_VERSION}" "$payload" >/dev/null
  fi
  _ado_set_state "$id" "${ADO_CLOSED_STATE:-Closed}"
}

# ── create ───────────────────────────────────────────────────────────────────
cmd_create() {
  local title="" body="" tags=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --title) title="$2"; shift 2 ;;
      --body)  body="$2"; shift 2 ;;
      --label) tags="$tags${tags:+; }$2"; shift 2 ;;
      --priority)
        # #199: --priority was silently dropped. It is a priority label; only P0-P3.
        case "${2:-}" in P[0-3]) tags="$tags${tags:+; }$2" ;;
          *) echo "create: --priority must be P0, P1, P2 or P3 (got '${2:-}')" >&2; exit 2 ;; esac
        shift 2 ;;
      *) echo "create: unknown argument '$1' (expected --title, --body, --label, --priority)" >&2; exit 2 ;;
    esac
  done
  local patch
  patch=$(TITLE="$title" BODY="$body" TAGS="$tags" python3 -I - <<'PY'
import json, os
ops = [
    {"op": "add", "path": "/fields/System.Title", "value": os.environ["TITLE"]},
    {"op": "add", "path": "/fields/System.Description", "value": os.environ["BODY"]},
]
if os.environ.get("TAGS"):
    ops.append({"op": "add", "path": "/fields/System.Tags", "value": os.environ["TAGS"]})
print(json.dumps(ops))
PY
)
  local wtype="${ADO_WORKITEM_TYPE:-Task}"
  # The work-item type goes in the path as $Type and must be URL-escaped ($ -> %24).
  _ado_request_ok POST "/_apis/wit/workitems/%24${wtype}?api-version=${API_VERSION}" "$patch" "application/json-patch+json"
  RESP="$_ADO_BODY" python3 -I - <<'PY' || exit 3
import json, os
try:
    it = json.loads(os.environ["RESP"])
except Exception:
    print("issues-ado.sh: could not parse create response", file=__import__("sys").stderr)
    raise SystemExit(3)
print(json.dumps({"number": it.get("id")}))
PY
}

# ── claim / release (best-effort) ────────────────────────────────────────────
# Gate the claim itself, not just the queue: work items reach a worker by id
# from paths the queue never filters (manager dispatch, /fix N, a resumed
# loop). Exit 1 is the clean negative callers already handle.
cmd_claim() {
  if [ -n "$REQUIRED_LABEL" ]; then
    _ado_request_ok GET "/_apis/wit/workitems/${1}?fields=System.Tags&api-version=${API_VERSION}"
    local tags
    tags=$(printf '%s' "$_ADO_BODY" | python3 -I -c \
      'import json,sys; print(" ".join(t.strip() for t in ((json.load(sys.stdin).get("fields",{}) or {}).get("System.Tags") or "").split(";") if t.strip()))' 2>/dev/null) || exit 3
    if ! issue_labels_approved "$tags"; then
      issue_approval_refusal "$1" "$REQUIRED_LABEL"
      exit 1
    fi
  fi
  _ado_edit_tags "$1" "add:working"
}
cmd_release() { _ado_edit_tags "$1" "remove:working"; }

# ── lifecycle verbs (see issues-file.py's docstring for the state machine) ───
# _ado_edit_tags computes the new tag set locally, so removing an absent tag is
# a no-op and each verb converges.
_ado_lifecycle_args() {
  LC_LABEL=""; LC_COMMENT=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --label)   LC_LABEL="$2";   shift 2 ;;
      --comment) LC_COMMENT="$2"; shift 2 ;;
      *)         shift ;;
    esac
  done
}
cmd_handoff() { _ado_edit_tags "$1" "add:merging remove:working"; }
cmd_park() {
  local id="$1"; shift
  _ado_lifecycle_args "$@"
  _ado_edit_tags "$id" "add:awaiting-integration remove:working remove:merging"
  [ -n "$LC_COMMENT" ] && cmd_comment "$id" --body "$LC_COMMENT"
  return 0
}
cmd_escalate() {
  local id="$1"; shift
  _ado_lifecycle_args "$@"
  [ -n "$LC_LABEL" ] || { echo "escalate: --label <blocking-label> is required" >&2; exit 2; }
  _ado_edit_tags "$id" "add:${LC_LABEL} remove:working remove:merging remove:awaiting-integration"
  [ -n "$LC_COMMENT" ] && cmd_comment "$id" --body "$LC_COMMENT"
  return 0
}
cmd_requeue() {
  local id="$1"; shift
  _ado_lifecycle_args "$@"
  _ado_edit_tags "$id" "remove:working remove:merging remove:awaiting-integration"
  [ -n "$LC_COMMENT" ] && cmd_comment "$id" --body "$LC_COMMENT"
  return 0
}

# ── link (#343) ──────────────────────────────────────────────────────────────
# "N is blocked by M": add M to N as a Predecessor. ADO rejects a relation that
# already exists, and one to a missing item, with HTTP 400, so both are checked
# for first: a missing blocker is a clean negative (exit 1), not a backend error.
cmd_link() {
  local n="${1:-}" blocker=""; shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in --blocked-by) blocker="$2"; shift 2 ;; *) echo "link: unknown option $1" >&2; exit 2 ;; esac
  done
  [ -n "$n" ] && [ -n "$blocker" ] || { echo "Usage: issues-ado.sh link <number> --blocked-by <number>" >&2; exit 2; }
  case "$n$blocker" in *[!0-9]*) echo "issues-ado.sh: link takes issue numbers, got '$n' and '$blocker'" >&2; exit 2 ;; esac
  [ "$n" != "$blocker" ] || { echo "issues-ado.sh: an issue cannot be blocked by itself" >&2; exit 2; }
  local current
  current=$(cmd_get "$n" --no-comments) || exit $?
  printf '%s' "$current" | jq -e --argjson b "$blocker" '(.blockedBy // []) | index($b)' >/dev/null 2>&1 && return 0
  ( cmd_get "$blocker" --no-comments >/dev/null ) || exit $?
  local patch
  patch=$(URL="${ADO_ORG_URL%/}/_apis/wit/workItems/${blocker}" python3 -I -c '
import json, os
print(json.dumps([{"op": "add", "path": "/relations/-",
                   "value": {"rel": "System.LinkTypes.Dependency-Reverse", "url": os.environ["URL"]}}]))')
  if ! _ado_request PATCH "/_apis/wit/workitems/${n}?api-version=${API_VERSION}" "$patch" "application/json-patch+json"; then
    echo "issues-ado.sh: request to Azure DevOps failed (network/curl error)" >&2; exit 3
  fi
  case "$_ADO_CODE" in
    2??) return 0 ;;
    404) echo "issues-ado.sh: work item $n or $blocker not found" >&2; exit 1 ;;
    *)   echo "issues-ado.sh: Azure DevOps returned HTTP $_ADO_CODE linking $n to $blocker" >&2; exit 3 ;;
  esac
}

# ── any-claimable ────────────────────────────────────────────────────────────
cmd_any_claimable() {
  _ado_wiql_ids "$(_ado_state_wiql open)"
  [ -n "${_ADO_IDS// }" ]
}

# ── dispatch ─────────────────────────────────────────────────────────────────
verb="${1:-}"
case "$verb" in
  "")            echo "Usage: issues-ado.sh <verb> [args...]" >&2; exit 2 ;;
  list|get|update|comment|close|create|claim|release|handoff|park|escalate|requeue|link|any-claimable) ;;
  *)             echo "Unknown verb: $verb" >&2; exit 2 ;;
esac

_ado_require_config

case "$verb" in
  list)          shift; cmd_list "$@" ;;
  get)           shift; cmd_get "$@" ;;
  update)        shift; cmd_update "$@" ;;
  comment)       shift; cmd_comment "$@" ;;
  close)         shift; cmd_close "$@" ;;
  create)        shift; cmd_create "$@" ;;
  claim)         shift; cmd_claim "$@" ;;
  release)       shift; cmd_release "$@" ;;
  handoff)       shift; cmd_handoff "$@" ;;
  park)          shift; cmd_park "$@" ;;
  escalate)      shift; cmd_escalate "$@" ;;
  requeue)       shift; cmd_requeue "$@" ;;
  link)          shift; cmd_link "$@" ;;
  any-claimable) cmd_any_claimable ;;
esac
