#!/usr/bin/env bash
# work-plan.sh — the fix-loop gate's work plan: where it lives, how it is
# written, and whose it is (#574).
#
# Why this exists: the plan used to default to one host-wide file,
# /tmp/autocoder-work.json. Every worktree's gate on a host read and wrote it,
# so a tick could act on a peer's plan: resume another worktree's in-flight
# issue, or read a plan half-written by a gate that died mid-write. Each
# worktree now gets its own file, every reader resolves the path here, and the
# plan names the worktree it was written for, so a shared override is caught.
#
# Usage:
#   work-plan.sh path          print the plan path: $AUTOCODER_WORK_JSON when
#                              set, else <this worktree's git dir>/autocoder-work.json
#                              (outside a git checkout:
#                              ${TMPDIR:-/tmp}/autocoder-work-<sha1 of $PWD>.json)
#   work-plan.sh write         read one JSON object on stdin, add
#                              "worktree":"<this worktree>", and replace the plan
#                              atomically (a temp file, then mv), so a reader never
#                              sees half a plan
#   work-plan.sh check [file]  exit 0 when the plan (default: `path`) was written
#                              for this worktree or names none; exit 3, naming
#                              both worktrees on stderr, when it was written for
#                              another; exit 1 when it cannot be read
#
# This worktree is `git rev-parse --show-toplevel`, else $PWD, resolved through
# symlinks so two spellings of one directory compare equal.
set -euo pipefail

this_worktree() {
  local top
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || top="$PWD"
  (cd "$top" 2>/dev/null && pwd -P) || printf '%s\n' "$top"
}

plan_path() {
  if [ -n "${AUTOCODER_WORK_JSON:-}" ]; then
    printf '%s\n' "$AUTOCODER_WORK_JSON"
    return 0
  fi
  local gitdir
  if gitdir="$(git rev-parse --absolute-git-dir 2>/dev/null)"; then
    printf '%s/autocoder-work.json\n' "$gitdir"
  else
    local sum
    sum="$(printf '%s' "$(pwd -P)" | { sha1sum 2>/dev/null || shasum -a 1; } | cut -c1-16)"
    printf '%s/autocoder-work-%s.json\n' "${TMPDIR:-/tmp}" "$sum"
  fi
}

case "${1:-}" in
  path)
    plan_path
    ;;
  write)
    dest="$(plan_path)"
    tmp="$(mktemp "${dest}.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    WT="$(this_worktree)" python3 -I -c '
import json, os, sys
plan = json.loads(sys.stdin.read())
if not isinstance(plan, dict):
    sys.exit("work-plan: a plan must be a JSON object")
plan["worktree"] = os.environ["WT"]
print(json.dumps(plan, separators=(",", ":")))
' > "$tmp"
    chmod 644 "$tmp"   # mktemp makes it 0600; keep the mode a plain redirect gave
    mv -f "$tmp" "$dest"
    trap - EXIT
    ;;
  check)
    file="${2:-$(plan_path)}"
    owner="$(python3 -I -c '
import json, sys
try:
    plan = json.load(open(sys.argv[1]))
except (OSError, ValueError) as e:
    sys.exit("work-plan: cannot read %s: %s" % (sys.argv[1], e))
w = plan.get("worktree") if isinstance(plan, dict) else None
print(w if isinstance(w, str) else "")
' "$file")" || exit 1
    [ -z "$owner" ] && exit 0
    mine="$(this_worktree)"
    owner_real="$( (cd "$owner" 2>/dev/null && pwd -P) || printf '%s' "$owner")"
    if [ "$owner_real" != "$mine" ]; then
      echo "work-plan: refusing $file: it was written for worktree $owner, not this one ($mine). Two worktrees share one plan path; unset AUTOCODER_WORK_JSON or give each worktree its own." >&2
      exit 3
    fi
    ;;
  *)
    echo "usage: work-plan.sh path | write | check [file]" >&2
    exit 2
    ;;
esac
