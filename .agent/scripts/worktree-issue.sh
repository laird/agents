#!/bin/bash
# worktree-issue.sh: which issue each swarm worktree was working, and what to
# send its worker (#274, part of #271).
#
# After a reboot the manager restarts one worker per worktree on the issue that
# worktree already holds: the branch, its commits and its uncommitted edits are
# still there. This prints, for every linked worktree named <repo>-wt-*:
#
#   <path>\t<branch>\t<issue|->\t<state>\t<command>
#
#   issue    N from the branch name, by the branch-naming policy (issue_from_branch:
#            feature/issue-N or enhancement/issue-N-auto unless `branch` says otherwise)
#   state    claimed  issue open and holding a `working` claim
#            open     issue open, no `working` claim (corroboration missing;
#                     the worker still resumes it, /fix re-claims)
#            closed   issue closed: the worktree is free
#            none     the branch names no issue
#            unknown  the issue backend could not answer
#   command  /autocoder:fix-loop for claimed (the loop's first tick resumes the
#            worktree's own claim: its record, or the dispatch the manager writes
#            with dispatch-issue.sh, and the loop carries on afterwards), closed
#            and none; /autocoder:fix N for open and unknown, where the loop would
#            not resume it (no `working` claim to resume, or an unanswered
#            backend) and /fix re-claims. Non-claude agents (AUTOCODER_AGENT) get
#            bare names.
#
# With --orphan-claims it prints instead the `working` claims whose worktree is
# gone, one "N\t<worktree-or-->" per line. File backend (a tracker local to this
# checkout): claims whose fix branch no worktree holds. Shared trackers (GitHub,
# Jira, ADO), which also hold other hosts' and clones' claims: only claims whose
# newest marker (`🔒 claim <host>-<pid> <ms> ... wt=<path>`, #202) names this host
# and a worktree directory that no longer exists, and every claim marker since
# the last 🔓 release must be such (the claim race lets the earliest marker win).
# A worker whose AUTOCODER_WORKER_ID replaces the <host>-<pid> id is never
# recognised as this host's, so its claims are never released here (a missed
# release, never a wrong one). AUTOCODER_HOST_ID overrides the host name, for tests.
#
# Usage: worktree-issue.sh [--project DIR] [--orphan-claims]
# Exit: 0, 1 bad usage or not inside a git checkout.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$PWD"
MODE=table
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || { echo "worktree-issue: --project needs a directory" >&2; exit 1; }
               PROJECT_DIR="$2"; shift 2 ;;
    --orphan-claims) MODE=orphans; shift ;;
    --marker-orphan) MODE=marker; shift ;;
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "worktree-issue: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

# marker_orphan: issue JSON on stdin → the worktree path when the newest claim
# marker names THIS host and a worktree directory that no longer exists.
marker_orphan() {
  local host
  host=$(hostname 2>/dev/null || echo host); host="${host//[[:space:]]/_}"
  HOST_ID="${AUTOCODER_HOST_ID:-$host}" python3 -I -c '
import json, os, re, sys
host = os.environ["HOST_ID"]
# Claims since the last release. The claim race lets the EARLIEST live marker
# win (fix-loop-gate.sh), so the newest may be a losing claim: every one must
# belong to this host, on a worktree that is gone, or the claim may be live elsewhere.
claims = []
for c in json.load(sys.stdin).get("comments") or []:
    body = c.get("body") or ""
    if body.lstrip().startswith("\U0001f513"):
        claims = []
        continue
    m = re.match(r"\s*🔒 claim (\S+) \d+(?: start=\d+)?(?: wt=([^\n]*))?\s*$", body)
    if m:
        claims.append(m)
def orphaned(m):
    return bool(m.group(2)) and re.fullmatch(re.escape(host) + r"-\d+", m.group(1)) \
        and not os.path.isdir(m.group(2).strip())
if claims and all(orphaned(m) for m in claims):
    print(claims[0].group(2).strip())' 2>/dev/null
}

# Internal (tests): classify one issue JSON on stdin.
[ "$MODE" = marker ] && { marker_orphan; exit 0; }

COMMON=$(cd "$PROJECT_DIR" 2>/dev/null && git rev-parse --git-common-dir 2>/dev/null) \
  || { echo "worktree-issue: $PROJECT_DIR is not inside a git checkout" >&2; exit 1; }
COMMON=$(cd "$PROJECT_DIR" && cd "$COMMON" && pwd -P)
case "$COMMON" in */.git) ROOT="${COMMON%/.git}" ;; *) echo "worktree-issue: bare repository" >&2; exit 1 ;; esac
cd "$ROOT" || exit 1
# The issue layer reads .autocoder.json from the main checkout.
# shellcheck source=issue-fns.sh
source "$SCRIPT_DIR/issue-fns.sh"
case "${AUTOCODER_AGENT:-claude}" in claude) PFX="autocoder:" ;; *) PFX="" ;; esac

# issue_of_branch <branch>: N, or nothing. The branch-naming policy decides
# (`branch` in .autocoder.json, #623), checked once here: an invalid block stops
# the script rather than reading every worktree as `none`.
# shellcheck source=branch-policy-fns.sh
source "$SCRIPT_DIR/branch-policy-fns.sh"
branch_policy_check || { echo "worktree-issue: fix the \`branch\` block in .autocoder.json" >&2; exit 1; }
issue_of_branch() {
  issue_from_branch "$1" || true
}

# "<path>\t<branch>" for every worktree, main first.
WORKTREES=$(git worktree list --porcelain | awk '
  /^worktree / { if (p != "") print p "\t" b; p = substr($0, 10); b = "" }
  /^branch refs\/heads\// { b = substr($0, 19) }
  END { if (p != "") print p "\t" b }')

if [ "$MODE" = orphans ]; then
  # `--state working`, not `open`: the open state is the claimable queue, which drops
  # every `working` issue before a label filter sees it (#474). The label filter stays:
  # the file backend's working/ bucket also holds merging and parked issues.
  claims=$(issue_list --state working --label working --limit 200 2>/dev/null | python3 -I -c '
import json, sys
try:
    for i in json.load(sys.stdin):
        print(i["number"])
except Exception:
    sys.exit(1)') || { echo "worktree-issue: could not list working claims" >&2; exit 1; }
  if [ "${ISSUE_SOURCE:-}" = file ]; then
    # The file tracker lives in this checkout: every claim in it is this swarm's,
    # so one whose branch no worktree holds has lost its worktree.
    # The issue each worktree's branch names, read once (one resolver call per
    # worktree, not one per claim and worktree).
    held_issues=" "
    while IFS='	' read -r _ b; do
      [ -n "$b" ] && held_issues="$held_issues$(issue_of_branch "$b") "
    done <<< "$WORKTREES"
    for n in $claims; do
      case "$held_issues" in *" $n "*) ;; *) printf '%s\t-\n' "$n" ;; esac
    done
    exit 0
  fi
  # A shared tracker (GitHub, Jira, ADO) also holds other hosts' and other
  # clones' claims, which no worktree here would hold. Only a claim whose newest
  # marker (`🔒 claim <host>-<pid> <ms> ... wt=<path>`, #202) names THIS host and a
  # worktree directory that no longer exists has lost its worktree.
  for n in $claims; do
    json=$(issue_get "$n" 2>/dev/null) || continue
    wt=$(printf '%s' "$json" | marker_orphan)
    [ -n "$wt" ] && printf '%s\t%s\n' "$n" "$wt"
  done
  exit 0
fi

BASE=$(basename "$ROOT")
while IFS='	' read -r path branch; do
  case "$(basename "$path")" in "$BASE"-wt-*) ;; *) continue ;; esac
  n=$(issue_of_branch "$branch")
  if [ -z "$n" ]; then
    state=none
  elif ! json=$(issue_get "$n" 2>/dev/null) || [ -z "$json" ]; then
    state=unknown
  else
    state=$(printf '%s' "$json" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
if str(d.get("state", "")).lower() == "closed":
    print("closed")
elif any((l.get("name") if isinstance(l, dict) else l) == "working" for l in d.get("labels", [])):
    print("claimed")
else:
    print("open")' 2>/dev/null) || state=unknown
  fi
  case "$state" in
    claimed|closed|none) cmd="/${PFX}fix-loop" ;;
    *) cmd="/${PFX}fix $n" ;;
  esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$path" "${branch:--}" "${n:--}" "$state" "$cmd"
done <<< "$WORKTREES"
