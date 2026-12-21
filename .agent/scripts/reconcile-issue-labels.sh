#!/usr/bin/env bash
#
# reconcile-issue-labels.sh — remove a stale `awaiting-integration` label (#79).
#
# `awaiting-integration` keeps an open issue out of the claimable queue while its
# work waits on something outside the worker: an open pull request, a detached
# merge job, or a landed commit the sentinel will close once it is green and
# shipped. Nothing removes the label when that wait ends without the issue
# closing, most often a pull request closed without merging. The issue then sits
# open, labelled and invisible to every worker. This script finds those issues.
#
# An open issue labelled `awaiting-integration` loses the label only when ALL hold:
#   1. It carries neither `working` nor `merging` (someone else owns it).
#   2. No open pull request refers to it: a head branch naming `issue-<N>` or
#      `hotfix/<N>`, a title naming `#<N>`, or a closing keyword (`Closes #<N>`)
#      in the body.
#   3. No merge job for it is recorded on this host (merge-launch.sh's pid file
#      under the private temp root). A live job keeps the label, and so does a
#      dead job with no recorded exit code: the sentinel decides that one.
#   4. Nothing of it has landed: no refs/autocoder/tips/<integration>/<sha>-<N>
#      on the remote and no commit on <remote>/<integration> whose subject starts
#      `#<N>:` or `#<N> `. Landed work is parked for the sentinel, which closes
#      the issue once the commit is green and shipped.
#   5. The issue is not parked as a branch pushed for review with no pull request
#      (revert-breaker.sh's "Pushed for review, not merged" comment).
# Whatever cannot be read is unknown, and an unknown state keeps the label: the
# script stops without changes when the issue list, the open pull requests, the
# remote's tip refs or the integration branch cannot be read, and keeps a single
# issue whose details cannot be read.
#
# Default is a dry run. --apply writes each change: a comment saying why, then the
# label removal, so the issue returns to the claimable queue with a visible reason.
#
# Usage:  reconcile-issue-labels.sh [--dry-run | --apply] [--remote <name>]
#                                   [--integration <branch>]
# Output: one line per labelled issue: `#N -awaiting-integration (<why>)` or
#         `#N kept (<why>)`.
# Exit:   0 on success (including nothing to do, and a non-GitHub backend, which
#         has no pull requests to observe); 1 when a source above cannot be read
#         (nothing is changed); 2 on a usage error.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=issue-fns.sh
source "${SCRIPT_DIR}/issue-fns.sh"
# shellcheck source=repo-id-fns.sh
source "${SCRIPT_DIR}/repo-id-fns.sh"

APPLY=false
REMOTE=origin
INTEGRATION="${INTEGRATION_BRANCH:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)     APPLY=false; shift ;;
    --apply)       APPLY=true; shift ;;
    --remote)      REMOTE="${2:?--remote needs a value}"; shift 2 ;;
    --integration) INTEGRATION="${2:?--integration needs a value}"; shift 2 ;;
    -h|--help)     sed -n '2,42p' "$0"; exit 0 ;;
    *) echo "reconcile-issue-labels: unknown argument '$1'" >&2; exit 2 ;;
  esac
done
LABEL=awaiting-integration
GH="${AUTOCODER_GH:-gh}"

if [ "${ISSUE_SOURCE:-}" != github ]; then
  echo "reconcile-issue-labels: issue source '${ISSUE_SOURCE:-none}' has no pull requests to observe; nothing to reconcile"
  exit 0
fi
# The integration branch merge jobs land on: --integration, then $INTEGRATION_BRANCH, then
# the `### Integration Branch` section fix-config.sh reads (CLAUDE.md, then AGENTS.md), then
# the remote's default branch. Reading the wrong branch would find nothing landed and
# strip the label from landed work.
if [ -z "$INTEGRATION" ]; then
  TOP=$(git rev-parse --show-toplevel 2>/dev/null) || TOP=.
  for md in "$TOP/CLAUDE.md" "$TOP/AGENTS.md"; do
    [ -f "$md" ] && grep -q "^### Integration Branch" "$md" || continue
    INTEGRATION=$(sed -n "/^### Integration Branch/,/^###/{/^\`\`\`$/n;p;}" "$md" | grep -v "^#" | grep -v "^\`\`\`" | grep -v "^$" | head -1 | tr -d '[:space:]')
    [ -n "$INTEGRATION" ] && break
  done
fi
if [ -z "$INTEGRATION" ]; then
  INTEGRATION=$(git symbolic-ref --short "refs/remotes/${REMOTE}/HEAD" 2>/dev/null) && INTEGRATION="${INTEGRATION#"${REMOTE}/"}"
fi
[ -n "$INTEGRATION" ] || { echo "reconcile-issue-labels: cannot tell the integration branch; pass --integration" >&2; exit 2; }

fail() { echo "reconcile-issue-labels: $1; changing nothing" >&2; exit 1; }

# `--state open` is the claimable queue, which leaves out every issue carrying a blocking
# label, this one included; `all` lists by label alone, and the open ones are kept below.
ISSUES=$(issue_list --state all --label "$LABEL" --limit 200 2>/dev/null) \
  || fail "cannot list issues labelled $LABEL"
ROWS=$(printf '%s' "$ISSUES" | python3 -I -c '
import json, sys
for r in json.load(sys.stdin):
    if str(r.get("state", "OPEN")).upper() != "OPEN" or r.get("number") is None:
        continue
    names = {l.get("name") if isinstance(l, dict) else l for l in r.get("labels", [])}
    if "awaiting-integration" in names:
        print(r["number"], ",".join(sorted(n for n in names if n)))
') || fail "cannot parse the issue list"
[ -n "$ROWS" ] || { echo "No open issue is labelled $LABEL."; exit 0; }

# Issue number -> open PR number, from every open pull request.
PR_LIMIT=1000
PRS=$("$GH" pr list --state open --limit "$PR_LIMIT" --json number,title,body,headRefName 2>/dev/null) \
  || fail "cannot list open pull requests"
# A full page may be a truncated one: an open PR past the cutoff would read as none.
[ "$(printf '%s' "$PRS" | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)" -lt "$PR_LIMIT" ] \
  || fail "the open pull request list may be truncated at $PR_LIMIT"
PR_REFS=$(printf '%s' "$PRS" | python3 -I -c '
import json, re, sys
close = re.compile(r"\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+#(\d+)\b", re.I)
for pr in json.load(sys.stdin):
    nums = set(re.findall(r"(?:^|[^0-9])issue-(\d+)(?![0-9])", pr.get("headRefName") or ""))
    nums |= set(re.findall(r"^hotfix/(\d+)(?![0-9])", pr.get("headRefName") or ""))
    nums |= set(re.findall(r"#(\d+)\b", pr.get("title") or ""))
    nums |= set(close.findall(pr.get("body") or ""))
    for n in nums:
        print(int(n), pr["number"])
') || fail "cannot parse the open pull requests"

# Landed work: tip refs on the remote, and commit subjects on the integration branch.
TIP_REFS=$(git ls-remote "$REMOTE" "refs/autocoder/tips/${INTEGRATION}/*" 2>/dev/null) \
  || fail "cannot read tip refs from '$REMOTE'"
# Fetch into a ref of our own: FETCH_HEAD is shared with any fetch running in this checkout.
OWN_REF="refs/autocoder/reconcile/${INTEGRATION}"
git fetch -q "$REMOTE" "+refs/heads/${INTEGRATION}:${OWN_REF}" 2>/dev/null || fail "cannot fetch ${REMOTE}/${INTEGRATION}"
SUBJECTS=$(git log --format='%h %s' "$OWN_REF" 2>/dev/null) || fail "cannot read ${REMOTE}/${INTEGRATION}"

TMP_ROOT=$(autocoder_tmp_root) || fail "cannot find the merge job state directory"
REPO_ID=$(autocoder_repo_id "$PWD") || fail "cannot tell this repository's id"

# Prints why issue $1 (labels $2) keeps the label; prints nothing when it can lose it.
keep_reason() {
  local n="$1" labels=",$2," pr base pid sha line
  case "$labels" in *,working,*) echo "labelled working"; return ;; esac
  case "$labels" in *,merging,*) echo "labelled merging"; return ;; esac
  pr=$(printf '%s\n' "$PR_REFS" | awk -v n="$n" '$1 == n { print $2; exit }')
  [ -n "$pr" ] && { echo "open PR #${pr}"; return; }
  for base in "$TMP_ROOT/autocoder-merge-${REPO_ID}-${n}" "$TMP_ROOT/autocoder-merge-${n}"; do
    # A fresh run.sh (or .rerun) with no pid and no exit code is a job being launched, or
    # one the sentinel is re-running (it drops the pid first). An old one is a leftover the
    # sentinel already gave up on, and waits on nothing.
    if [ ! -f "$base.pid" ]; then
      if [ -f "$base.run.sh" ] && [ ! -f "$base.exit" ] \
         && [ -n "$(find "$base.run.sh" "$base.rerun" -maxdepth 0 -mmin -10 2>/dev/null)" ]; then
        echo "merge job starting with no pid yet; the sentinel decides"; return
      fi
      continue
    fi
    pid=$(cat "$base.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "merge job running (pid ${pid})"; return; fi
    [ -f "$base.exit" ] || { echo "merge job ended with no recorded exit code; the sentinel decides"; return; }
  done
  sha=$(printf '%s\n' "$TIP_REFS" | awk -v suf="-${n}" '{ r = $2; if (substr(r, length(r) - length(suf) + 1) == suf) { print $1; exit } }')
  [ -n "$sha" ] && { echo "landed as ${sha:0:8} (tip ref); the sentinel closes it once green and shipped"; return; }
  line=$(printf '%s\n' "$SUBJECTS" | awk -v a="#${n}:" -v b="#${n} " '{ s = substr($0, index($0, " ") + 1); if (index(s, a) == 1 || index(s, b) == 1) { print $1; exit } }')
  [ -n "$line" ] && { echo "landed on ${INTEGRATION} as ${line}; the sentinel closes it once green and shipped"; return; }
  local detail
  detail=$(issue_get "$n" 2>/dev/null) || { echo "cannot read the issue"; return; }
  printf '%s' "$detail" | grep -qF "Pushed for review, not merged" \
    && { echo "pushed for review without a pull request"; return; }
}

CHANGED=0
while read -r n labels; do
  [ -n "$n" ] || continue
  why=$(keep_reason "$n" "$labels")
  if [ -n "$why" ]; then
    echo "#${n} kept (${why})"
    continue
  fi
  echo "#${n} -${LABEL} (no open PR, no merge job, nothing landed)"
  CHANGED=$((CHANGED + 1))
  "$APPLY" || continue
  issue_comment "$n" --body "🔁 **Removed \`${LABEL}\`**

Nothing is waiting on this issue any more: no open pull request refers to it, no merge job is running for it, and nothing of it has landed on \`${INTEGRATION}\`. A pull request closed without merging leaves an issue like this. It is back in the claimable queue.

🤖 reconcile-issue-labels.sh" >/dev/null 2>&1 \
    || { echo "  ⚠️  could not comment on #${n}; label left in place" >&2; continue; }
  issue_update "$n" --remove-label "$LABEL" >/dev/null 2>&1 \
    || echo "  ⚠️  could not remove ${LABEL} from #${n}" >&2
done <<< "$ROWS"

if ! "$APPLY" && [ "$CHANGED" -gt 0 ]; then
  echo "Dry run: nothing changed. Pass --apply to remove the label from ${CHANGED} issue(s)."
fi
exit 0
