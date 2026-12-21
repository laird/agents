#!/usr/bin/env bash
# claimed-issue-numbers.sh — issue numbers that have a live remote branch.
#
# WHY THIS EXISTS (issue #48):
#   /fix builds its candidate list by filtering on labels alone. When a
#   `working` label is dropped while work is genuinely in flight (issue #14,
#   still live in workers running older code) the issue re-enters the claimable
#   pool. The post-selection arbitration from #15 then catches it, but only
#   AFTER a worker has claimed and had to back off — and the window between
#   claim and back-off is exactly where a second worker can also claim. That is
#   how #30 ended up with two workers on an 11-file structural merge.
#
#   A pushed branch is evidence that does not depend on a label surviving.
#   Workers push early, so this catches the observed cases at near-zero cost:
#   ONE ls-remote per pass, not one API call per candidate.
#
# Observed cases this excludes (all had no `working` label):
#   #20 -> feature/issue-20, fix/issue-20   #18 -> fix/issue-18
#   #36 -> feature/issue-36                 #25 -> feature/issue-25
#   #7177 -> hotfix/7177-retry-args (a hotfix lane's branch names its issue
#   first, without `issue-`; the gate re-claimed one of these twice)
#
# LIMITATION, stated plainly: this cannot see claims whose branch is not yet
# pushed, and it cannot see branches whose name does not encode an issue number
# (e.g. `merge/fix-line-to-master`, the wt-2 claim on #30). It narrows the race
# window; it does not close it. The post-selection arbitration must stay.
#
# Usage:  claimed-issue-numbers.sh [remote]
# Output: JSON array of integers on stdout, e.g. [18,20,25,36]
#         Empty array if the remote is unreachable — fail open, because failing
#         closed would stall the whole swarm on a network blip.
# Exit:   0, also for an unreachable remote (see above); 2 when the `branch`
#         block of .autocoder.json is invalid. Diagnostics go to stderr.

set -uo pipefail

REMOTE="${1:-origin}"
# shellcheck source=git-net-fns.sh
source "$(dirname "${BASH_SOURCE[0]}")/git-net-fns.sh"   # bounded: a stall fails open (#220)
# shellcheck source=branch-policy-fns.sh
source "$(dirname "${BASH_SOURCE[0]}")/branch-policy-fns.sh"

BRANCHES=$(git_net ls-remote --heads "$REMOTE" 2>/dev/null | sed 's#.*refs/heads/##')
if [ -z "$BRANCHES" ]; then
    echo "claimed-issue-numbers: no branches from '$REMOTE' (unreachable?) — failing open" >&2
    echo "[]"
    exit 0
fi

# A branch is a claim when the branch policy (#612: the `branch` block of
# .autocoder.json, branch_policy.py: its patterns and any configured `accept`)
# names an issue in it, or under the rules
# from before the policy: issue-<N> anywhere in the name (feature/, fix/,
# enhancement/ and any future prefix, trailing text tolerated: fix/issue-8-... -> 8)
# and a hotfix lane's hotfix/<N>-<slug> or hotfix/<N>. Branches naming no issue are
# skipped, and a listing with no match is an empty list, not an exit. An invalid
# `branch` block is a configuration error, not a network blip: exit 2, naming the key.
SCAN_RC=0
CLAIMS=$(printf '%s\n' "$BRANCHES" | issues_in_branches --claims) || SCAN_RC=$?
if [ "$SCAN_RC" -eq 2 ]; then
    echo "claimed-issue-numbers: the branch policy in .autocoder.json is invalid (see above)" >&2
    exit 2
elif [ "$SCAN_RC" -ne 0 ]; then
    echo "claimed-issue-numbers: the branch scan failed (exit $SCAN_RC) — failing open" >&2
    echo "[]"
    exit 0
fi
printf '%s\n' "$CLAIMS" | awk '$1 ~ /^[0-9]+$/ {print $1}' \
    | sort -un \
    | python3 -I -c 'import sys,json; print(json.dumps([int(n) for n in sys.stdin.read().split()]))'
