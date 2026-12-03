#!/bin/bash
# keep-open-fns.sh — landed but not finished: `keepOpenOnLandLabels` (#532).
#
# Some issues have two halves: a repo half that a landing puts on the integration
# branch, and a second half that happens elsewhere afterwards (an environment
# apply, an import into a registry, a human approval). `.autocoder.json` may list
# the labels that mean "the landing does not finish this issue":
#
#   "keepOpenOnLandLabels": ["needs-azure", "needs-approval"]
#
# A close-out that would close such an issue posts its landing comment and parks
# it under `awaiting-integration` instead, and the sentinels leave it there for a
# person to close. The default list is empty: nothing changes.
#
# Sourced by merge-to-integration.sh, main-sentinel.sh and idle-sentinel.sh, after
# issue-fns.sh (keep_open_labels_on calls issue_get). The merge train reads the
# same key in train_lib.py (kept_open_by).

# keep_open_config_labels [dir] — the configured labels, one per line. Read from the
# main worktree's .autocoder.json (the file is per checkout and not committed; the
# main worktree's copy is the one every worktree's tooling reads).
keep_open_config_labels() {
  local dir="${1:-.}" main cfg
  main="$(git -C "$dir" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')"
  cfg="${main:-$dir}/.autocoder.json"
  [ -f "$cfg" ] || return 0
  jq -r '(.keepOpenOnLandLabels // []) | if type == "array" then .[] | strings | select(length > 0) else empty end' "$cfg" 2>/dev/null
}

# keep_open_labels_on <issue> [dir] — prints the configured labels <issue> carries, one
# per line, and returns 0 when there is at least one. Returns 1 when none is configured
# (no tracker read) or none matches, and 2 when a list is configured but the issue cannot
# be read: a caller must then not close it (a premature close is what the list prevents).
keep_open_labels_on() {
  local issue="$1" dir="${2:-.}" want json have out="" l
  want="$(keep_open_config_labels "$dir")"
  [ -n "$want" ] || return 1
  json="$(issue_get "$issue" 2>/dev/null)" || return 2
  have="$(jq -er '.labels | if type == "array" then .[] | if type == "object" then .name else . end | strings else error end' <<< "$json" 2>/dev/null)" \
    || { jq -e '.labels == [] or .labels == null' <<< "$json" >/dev/null 2>&1 && return 1; return 2; }
  while IFS= read -r l; do
    [ -n "$l" ] && grep -qxF -- "$l" <<< "$have" && out="${out:+$out$'\n'}$l"
  done <<< "$want"
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# keep_open_note <labels, one per line> — the sentence a landing comment ends with.
keep_open_note() {
  local l out=""
  while IFS= read -r l; do [ -n "$l" ] && out="${out:+$out, }\`$l\`"; done <<< "$1"
  printf 'Kept open: %s (`keepOpenOnLandLabels`); close it when that half is done.' "$out"
}

# KEEP_OPEN_UNREAD — the note for a landing whose labels could not be read.
KEEP_OPEN_UNREAD='Kept open: its labels could not be read to check `keepOpenOnLandLabels`; close it by hand if no second half is pending.'

