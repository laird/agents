#!/bin/bash
# issue-fns.sh — thin dispatcher to issues-<backend>.{sh,py}.
# Source this file; do not execute it directly.
# Exposes: issue_list, issue_get, issue_update, issue_comment, issue_close,
#          issue_create, issue_claim, issue_release, issue_any_claimable,
#          and the lifecycle verbs a merge job drives after a claim:
#          issue_handoff (working -> merging), issue_park (-> awaiting-integration),
#          issue_escalate --label L (-> blocked), issue_requeue (-> open),
#          and issue_unmet_dependencies (issue-deps.sh).
#
# Two policies live here rather than in a backend. The claimable queue
# (`issue_list --state open`, the default) leaves out issues whose
# dependencies are not closed yet (issue-deps.sh), so every caller (the
# fix-loop gate, /fix, the manager, the idle sentinel) works issues in an
# order their dependencies allow. It also leaves out `decomposed` parents
# (#296): their work is the sub-tasks, and /fix and the gate never
# take them, so a probe that counted them would wake a manager for nothing.
#
# Each function shells out to the configured backend script with the verb
# name and the caller's arguments. No backend logic lives here — backends
# are self-contained in issues-file.py, issues-gh.sh, and any future
# issues-<other>.{sh,py}.

# Bootstrap: ALWAYS resolve the backend through issue-config.sh. Skipping this
# whenever ISSUE_SOURCE happened to be set is what let a stale exported value
# override the repo's .autocoder.json and point the whole workflow at the wrong
# backend. issue-config.sh decides precedence (config wins, env is fallback).
_ifns_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=issue-config.sh
source "${_ifns_DIR}/issue-config.sh"

case "${ISSUE_SOURCE:-}" in
  github) _ifns_BACKEND_SCRIPT="issues-gh.sh"   ;;
  file)   _ifns_BACKEND_SCRIPT="issues-file.py" ;;
  jira)   _ifns_BACKEND_SCRIPT="issues-jira.sh" ;;
  ado)    _ifns_BACKEND_SCRIPT="issues-ado.sh"  ;;
  *)      _ifns_BACKEND_SCRIPT="${ISSUE_BACKEND:-}" ;;
esac
_ifns_BACKEND_BIN="${_ifns_DIR}/${_ifns_BACKEND_SCRIPT}"
# Dependency policy. A scripts dir without issue-deps.sh (an older package, a
# partial copy) keeps working, just without the filter.
if [ -f "${_ifns_DIR}/issue-deps.sh" ]; then
  # shellcheck source=issue-deps.sh
  source "${_ifns_DIR}/issue-deps.sh"
else
  _ideps_filter() { cat; }
  issue_unmet_dependencies() { return 0; }
fi
# Lifecycle events (#190): claim, release, escalate and the label edits that are
# lifecycle steps append to issue-events.jsonl. Optional, like issue-deps.sh.
if [ -f "${_ifns_DIR}/issue-events-lib.sh" ]; then
  # shellcheck source=issue-events-lib.sh
  source "${_ifns_DIR}/issue-events-lib.sh"
else
  issue_event() { :; }
  _issue_events_after_update() { :; }
  _issue_events_flag_value() { :; }
fi

# The claimable queue is `list` with no --state, or --state open.
_ifns_is_open_list() {
  local prev="" a
  for a in "$@"; do
    case "$a" in --state=*) [ "${a#--state=}" = "open" ]; return ;; esac
    [ "$prev" = "--state" ] && { [ "$a" = "open" ]; return; }
    prev="$a"
  done
  return 0
}

# Drop `decomposed` parents from a list (#296). Input that is not a JSON array
# of issues, or that has none, passes through unchanged.
_ifns_drop_decomposed() {
  local in
  in=$(cat)
  if printf '%s' "$in" | jq -e 'type == "array" and any(.[]; [(.labels // [])[] | if type == "object" then .name else . end] | index("decomposed"))' >/dev/null 2>&1; then
    printf '%s' "$in" | jq -c '[.[] | select([(.labels // [])[] | if type == "object" then .name else . end] | index("decomposed") | not)]'
  else
    printf '%s\n' "$in"
  fi
}

# Dispatch each verb through the configured backend.
issue_list() {
  if _ifns_is_open_list "$@"; then
    local out
    out=$("$_ifns_BACKEND_BIN" list "$@") || return $?
    # A dependency filter that could not decide fails the listing (#462), never lists all or none.
    out=$(printf '%s' "$out" | _ideps_filter) || return 1
    printf '%s' "$out" | _ifns_drop_decomposed
  else
    "$_ifns_BACKEND_BIN" list "$@"
  fi
}
# Open issues carrying label $1, whoever holds them (#473). `list --state open` is the
# claimable queue: every backend drops an issue under `working`, `merging` or
# `awaiting-integration` there, so a lookup by label lists every state and keeps the
# open rows. A failed listing, or one that is not a JSON array, fails the call. Closed
# rows count toward the limit (AUTOCODER_LABEL_LIST_LIMIT, default 1000; newest first on
# GitHub), so a label with more closed issues than that can hide its oldest open ones.
issue_list_open_labelled() {
  local out
  out=$("$_ifns_BACKEND_BIN" list --state all --label "$1" --limit "${AUTOCODER_LABEL_LIST_LIMIT:-1000}") || return $?
  printf '%s' "$out" | jq -ce 'if type == "array" then [.[] | select(((.state // "OPEN") | ascii_upcase) == "OPEN")] else error("not a list") end'
}
issue_get()           { "$_ifns_BACKEND_BIN" get           "$@"; }
# issue_get for a caller that decides something from the comments, such as who holds a claim:
# also fails (3) when the backend could read only part of the thread (#736), because the
# comment that is missing may be the one that matters.
issue_get_thread() {
  local out
  out=$(issue_get "$@") || return $?
  case "$out" in
    *'"commentsIncomplete"'*)
      if printf '%s' "$out" | jq -e '.commentsIncomplete == true' >/dev/null 2>&1; then
        echo "issue_get_thread: only part of the comments of #$1 could be read" >&2
        return 3
      fi ;;
  esac
  printf '%s\n' "$out"
}
issue_update() {
  "$_ifns_BACKEND_BIN" update "$@" || return $?
  _issue_events_after_update "$@"
}
issue_comment()       { "$_ifns_BACKEND_BIN" comment       "$@"; }
issue_close()         { "$_ifns_BACKEND_BIN" close         "$@"; }
issue_create()        { "$_ifns_BACKEND_BIN" create        "$@"; }
issue_claim() {
  "$_ifns_BACKEND_BIN" claim "$@" || return $?
  issue_event claimed "${1:-}"
}
issue_release() {
  "$_ifns_BACKEND_BIN" release "$@" || return $?
  issue_event released "${1:-}"
}
# The backend answers cheaply when nothing is open; when something is, check
# that at least one open issue is free of unmet dependencies. A listing that
# fails (a tracker error, or a dependency filter that could not decide, #462) is
# exit 2, a backend error: never "work exists", which would pay for a /fix run
# on work nobody can claim, and never "none".
issue_any_claimable() {
  "$_ifns_BACKEND_BIN" any-claimable || return $?
  local ready
  ready=$(issue_list --state open 2>/dev/null) || return 2
  [ "$(printf '%s' "$ready" | jq 'length' 2>/dev/null || echo 1)" -gt 0 ]
}
issue_handoff()       { "$_ifns_BACKEND_BIN" handoff       "$@"; }
# issue_link <n> --blocked-by <m>: a native dependency edge on any backend (#343);
# issue-deps.sh gates <n> on <m> through it exactly as on a "Blocked by #m" line.
issue_link()          { "$_ifns_BACKEND_BIN" link          "$@"; }
issue_park()          { "$_ifns_BACKEND_BIN" park          "$@"; }
issue_escalate() {
  "$_ifns_BACKEND_BIN" escalate "$@" || return $?
  local reason
  reason=$(_issue_events_flag_value --comment "$@" | head -1 | cut -c1-200) || true
  issue_event escalated "${1:-}" label="$(_issue_events_flag_value --label "$@")" reason="$reason"
}
# A requeue (the sentinel giving back a dead merge job's issue) is a release (#190);
# handoff and park are hand-offs, not releases, and record nothing here.
issue_requeue() {
  "$_ifns_BACKEND_BIN" requeue "$@" || return $?
  issue_event released "${1:-}" via=requeue
}
