#!/usr/bin/env bash
# branch-policy-fns.sh: shell wrappers for the branch-naming resolver (#620, #612).
#
#   source "$SCRIPT_DIR/branch-policy-fns.sh"
#
#   issue_branch_name <issue> [fix|enhance] [title]  prints the branch to cut
#   issue_from_branch <branch>                       prints the issue it names (exit 1: none)
#   issue_branch_glob [fix|enhance]                  the pattern with each placeholder as '*'
#   branch_policy_check                              exit 0 when the `branch` block is valid
#
# The policy is the `branch` block of .autocoder.json (see branch_policy.py and
# scripts/README.md). Every function exits 2, naming the key on stderr, when the
# block is invalid. A caller treats 2 as a configuration error and stops; it
# never falls back to a literal branch name.
#
# issue_from_branch exits 1 for "names no issue", which is not an error. Under
# `set -e`, call it as `if n=$(issue_from_branch "$b"); then ...` or test `$?`
# for 1 versus 2, never as a bare `n=$(issue_from_branch "$b")`.

_BRANCH_POLICY_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/branch_policy.py"

issue_branch_name() {
  python3 "$_BRANCH_POLICY_PY" name "$@"
}

issue_from_branch() {
  python3 "$_BRANCH_POLICY_PY" issue-of "$@"
}

issue_branch_glob() {
  python3 "$_BRANCH_POLICY_PY" glob "$@"
}

branch_policy_check() {
  python3 "$_BRANCH_POLICY_PY" check
}
