#!/usr/bin/env bash
# retro-scope.sh — limit /retro's data sources to the issues carrying one label (#492, #483).
#
# `/retro --label <name>` runs every data source through this script, so the scoping is
# code the command and its test both call, not prose. Without --label, /retro does not
# call it and its output is unchanged.
#
# Usage:
#   retro-scope.sh issues  --label L                 the numbers of every issue (open or
#                                                     closed) carrying L, one per line, sorted
#   retro-scope.sh open    --label L                 the open issues carrying L, as the JSON
#                                                     array `issue_list` prints (whoever holds
#                                                     them), for the blocked and proposal counts
#   retro-scope.sh history --issues N,N [FILE|-]     the history log keeping only the entries
#                                                     whose `## <time> - <title>` heading names
#                                                     one of the issues as `#N`
#   retro-scope.sh events  --issues N,N [--repo ID|--any-repo] [FILE|-]
#                                                     the JSON lines of an issue or merge event
#                                                     log whose "issue" is one of the issues and
#                                                     whose "repo" is this repository's id
#
# --issues takes a comma- or space-separated list (`#` optional). An empty list keeps nothing.
# The history log is HISTORY.md, or the `history-log` issue's comments on GitHub: both are
# `## ` headed entries, separated by `---` lines. A line that is not JSON is dropped from an
# event log. Event logs are shared by every repo on the host, so `events` keeps only this
# repo's lines (autocoder_repo_id) unless --repo or --any-repo says otherwise.
#
# Exit status: 0, 1 when the tracker cannot be read, 2 on a usage error.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[ $# -ge 1 ] || usage
CMD="$1"; shift
LABEL="" ISSUES="" HAVE_ISSUES=0 REPO="" ANY_REPO=0 INPUT="-"
while [ $# -gt 0 ]; do
  case "$1" in
    --label)    [ $# -ge 2 ] || usage; LABEL="$2"; shift 2 ;;
    --issues)   [ $# -ge 2 ] || usage; ISSUES="$2"; HAVE_ISSUES=1; shift 2 ;;
    --repo)     [ $# -ge 2 ] || usage; REPO="$2"; shift 2 ;;
    --any-repo) ANY_REPO=1; shift ;;
    -h|--help)  usage ;;
    -)          INPUT="-"; shift ;;
    -*)         echo "retro-scope: unknown option '$1'" >&2; usage ;;
    *)          INPUT="$1"; shift ;;
  esac
done

need_label() {
  [ -n "$LABEL" ] || { echo "retro-scope: $CMD needs --label" >&2; exit 2; }
}
need_issues() {
  [ "$HAVE_ISSUES" -eq 1 ] || { echo "retro-scope: $CMD needs --issues" >&2; exit 2; }
}
read_input() {
  if [ "$INPUT" = "-" ]; then cat; else
    [ -r "$INPUT" ] || { echo "retro-scope: cannot read '$INPUT'" >&2; exit 2; }
    cat -- "$INPUT"
  fi
}
# The issue list as a JSON array of numbers, for the python filters below.
issues_json() {
  printf '%s' "$ISSUES" | tr ',' ' ' | tr -s ' \t\n' '\n' | sed 's/^#//' \
    | grep -E '^[0-9]+$' | python3 -I -c 'import json,sys; print(json.dumps(sorted({int(l) for l in sys.stdin})))'
}

case "$CMD" in
  issues)
    need_label
    # shellcheck source=issue-fns.sh
    source "${SCRIPT_DIR}/issue-fns.sh"
    out=$(issue_list --state all --label "$LABEL" --limit "${AUTOCODER_LABEL_LIST_LIMIT:-1000}") \
      || { echo "retro-scope: could not list the '$LABEL' issues" >&2; exit 1; }
    printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1 \
      || { echo "retro-scope: the '$LABEL' listing is not a JSON array" >&2; exit 1; }
    # Re-check the label: a backend may match it loosely.
    printf '%s' "$out" | jq -r --arg l "$LABEL" '
      [ .[] | select([(.labels // [])[] | if type == "object" then .name else . end] | index($l)) | .number ]
      | unique | .[]'
    ;;
  open)
    need_label
    # shellcheck source=issue-fns.sh
    source "${SCRIPT_DIR}/issue-fns.sh"
    issue_list_open_labelled "$LABEL" \
      || { echo "retro-scope: could not list the open '$LABEL' issues" >&2; exit 1; }
    ;;
  history)
    need_issues
    keep=$(issues_json)
    read_input | python3 -I -c '
import json, re, sys
keep = set(json.loads(sys.argv[1]))
text = sys.stdin.read()
# Entries start at a "## " heading; everything before the first one is the file header.
parts = re.split(r"(?m)^(?=## )", text)
out = []
for part in parts:
    if not part.startswith("## "):
        continue
    heading = part.splitlines()[0]
    named = {int(n) for n in re.findall(r"#(\d+)\b", heading)}
    if named & keep:
        # Drop the trailing separator so the kept entries join cleanly.
        body = re.sub(r"\n-{3,}\s*$", "\n", part.rstrip() + "\n")
        out.append(body.rstrip() + "\n")
sys.stdout.write("\n---\n\n".join(out))
' "$keep"
    ;;
  events)
    need_issues
    keep=$(issues_json)
    if [ "$ANY_REPO" -eq 0 ] && [ -z "$REPO" ]; then
      # shellcheck source=repo-id-fns.sh
      [ -f "${SCRIPT_DIR}/repo-id-fns.sh" ] && source "${SCRIPT_DIR}/repo-id-fns.sh"
      if declare -F autocoder_repo_id >/dev/null; then
        REPO=$(autocoder_repo_id "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" 2>/dev/null || true)
      fi
      [ -n "$REPO" ] || { echo "retro-scope: cannot tell this repo's id; pass --repo or --any-repo" >&2; exit 2; }
    fi
    read_input | python3 -I -c '
import json, sys
keep = set(json.loads(sys.argv[1]))
repo = sys.argv[2]
for line in sys.stdin:
    try:
        ev = json.loads(line)
    except ValueError:
        continue
    iss = ev.get("issue") if isinstance(ev, dict) else None
    # Only an integer issue can match; a list, object or bool here is never one of ours.
    if not isinstance(iss, int) or isinstance(iss, bool) or iss not in keep:
        continue
    if repo and ev.get("repo") != repo:
        continue
    sys.stdout.write(line if line.endswith("\n") else line + "\n")
' "$keep" "$([ "$ANY_REPO" -eq 1 ] && echo "" || echo "$REPO")"
    ;;
  *)
    echo "retro-scope: unknown command '$CMD'" >&2; usage ;;
esac
