#!/usr/bin/env bash
# branch-policy-fns.sh: shell wrappers for the branch-naming resolver (#620, #612).
#
#   source "$SCRIPT_DIR/branch-policy-fns.sh"
#
#   issue_branch_name <issue> [fix|enhance] [title]  prints the branch to cut
#   issue_from_branch <branch>                       prints the issue it names (exit 1: none)
#   issue_branch_glob [fix|enhance]                  the pattern with each placeholder as '*'
#   branch_policy_check                              exit 0 when the `branch` block is valid
#   issues_in_branches [--claims]                    branch names on stdin -> "<issue> <branch>" lines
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

# issue_branch_for <issue> [fix|enhance] [title] (#621)
#   The branch this checkout should work <issue> on: a local branch (or a fetched
#   origin/ one) that the policy reads as <issue>, else the name the policy would cut.
#   An existing branch wins, so a title edit under a `{slug}` pattern resumes
#   the branch that is already there instead of forking a second one. Exit 2: invalid config.
issue_branch_for() {
  local issue="$1" kind="${2:-fix}" title="${3:-}" glob ref n
  glob=$(issue_branch_glob "$kind") || return 2
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    n=$(issue_from_branch "$ref") || continue
    if [ "$n" = "$((10#$issue))" ]; then
      printf '%s\n' "${ref#origin/}"
      return 0
    fi
  done < <(git for-each-ref --format='%(refname:lstrip=2)' "refs/heads/${glob}" 2>/dev/null
           git for-each-ref --format='%(refname:lstrip=2)' "refs/remotes/origin/${glob}" 2>/dev/null)
  issue_branch_name "$issue" "$kind" "$title"
}

# issue_remote_branches <issue> [fix|enhance] [remote] (#621)
#   Prints each branch on <remote> (default origin) that the policy reads as
#   <issue>, one per line; prints nothing when there is none. Exit 2: invalid config.
issue_remote_branches() {
  local issue="$1" kind="${2:-fix}" remote="${3:-origin}" glob ref n
  glob=$(issue_branch_glob "$kind") || return 2
  while read -r _ ref; do
    ref="${ref#refs/heads/}"
    [ -n "$ref" ] || continue
    n=$(issue_from_branch "$ref") || continue
    [ "$n" = "$((10#$issue))" ] && printf '%s\n' "$ref"
  done < <(git ls-remote --heads "$remote" "refs/heads/${glob}" 2>/dev/null)
  return 0
}

# issues_in_branches [--claims] — branch names on stdin; prints "<issue> <branch>"
# for each one that names an issue. With --claims a branch also counts under the
# pre-#612 claim rules (`issue-<N>` anywhere, `hotfix/<N>`), so a branch cut
# before a `branch` block was added is still a claim lock (#622). One python
# process for the whole listing. Exit 2 on an invalid config.
issues_in_branches() {
  python3 "$_BRANCH_POLICY_PY" scan "$@"
}
