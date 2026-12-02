#!/bin/bash
# marker-fns.sh: delimited markers that match only on purpose (#526).
#
# A sentinel one script writes for another to find is a whole line `@@name@@`, or
# `@@name:nonce@@` when each writer needs its own. No sha, uuid, base64 blob, number,
# path or sentence produces that line by accident, and the reader matches the whole
# line, so a log that merely mentions the name never trips it. Python twin:
# marker_lib.py. Rule: REVIEW.md, Recurring findings.
#
#   source marker-fns.sh
#   marker_line DONE "$RUN_ID" >> "$LOG"            # writes @@DONE:<run id>@@
#   marker_grep DONE "$LOG" "$RUN_ID" && echo finished
#
# NAME and NONCE are letters, digits, `_ . -`; anything else returns 2, so a
# variable that expanded to free text cannot become a pattern.

_marker_text() {  # NAME [NONCE] -> the marker on stdout, or exit 2
  local name="${1:-}" nonce="${2:-}"
  [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "marker: bad name '${name}'" >&2; return 2; }
  if [ -n "$nonce" ]; then
    [[ "$nonce" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "marker: bad nonce '${nonce}'" >&2; return 2; }
    printf '@@%s:%s@@' "$name" "$nonce"
  else
    printf '@@%s@@' "$name"
  fi
}

# marker_line NAME [NONCE]: print the marker as one line.
marker_line() {
  local m
  m=$(_marker_text "$@") || return 2
  printf '%s\n' "$m"
}

# marker_grep NAME FILE [NONCE]: 0 when FILE holds the marker as a whole line, 1 when
# it does not, 2 on a bad name or nonce or an unreadable FILE. FILE "-" reads stdin.
marker_grep() {
  local name="${1:-}" file="${2:-}" nonce="${3:-}" m rc
  m=$(_marker_text "$name" "$nonce") || return 2
  [ -n "$file" ] || { echo "marker_grep: no file" >&2; return 2; }
  grep -qxF -- "$m" "$file"; rc=$?
  [ "$rc" -le 1 ] && return "$rc"
  return 2
}
