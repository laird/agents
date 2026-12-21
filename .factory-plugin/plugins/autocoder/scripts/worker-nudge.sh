#!/bin/bash
# worker-nudge.sh — send one line of text to the pane of the worker that holds an issue (#563).
#
# WHY: a hold the merge train tells on an issue (a `conflict` with the integration branch, say) waits
# for its owner to read the comment. The owner is an agent at a prompt; a line in its pane reaches it
# at once. This script is the generic send: it finds the worker, checks it is idle, sends, and records
# that it did. The daemon decides when to call it (#564); nothing here posts a comment or changes a label.
#
# WHAT IT DOES
#   1. Finds the worktree whose branch names the issue, and that worktree's pane in the swarm manifest
#      (worker-pane-lib.sh, the resolution worker-verdict-watchdog.sh uses).
#   2. Probes the pane with worker-idle.sh: a busy pane is left alone (exit 1), so the caller retries.
#   3. Sends the text with send_agent_prompt (mux-send-lib.sh), and on success writes a `hold-nudged`
#      lifecycle event for the issue (issue-events-lib.sh, via issue-fns.sh).
#
# Usage:
#   worker-nudge.sh --issue N --text 'TEXT' [--dry-run] [--json] [--repo DIR] [--mux tmux|cmux|herdr]
#
# Exit status:
#   0  sent (or, with --dry-run, would send)
#   1  the pane is busy, or worker-idle could not probe it: nothing sent; try again later
#   2  no worktree checks out a branch naming the issue, or no pane for it in a swarm manifest;
#      or bad usage
#   3  the send was withheld (a consent dialog in the pane) or failed
#
# Environment:
#   AUTOCODER_WORKER_IDLE   the idle probe (default: worker-idle.sh beside this script)
#   AUTOCODER_MUX           the multiplexer, as --mux

set -u

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"
# shellcheck source=worker-pane-lib.sh
source "$SCRIPT_DIR/worker-pane-lib.sh"

usage() { sed -n '2,/^set -u$/p' "$SOURCE_PATH" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "worker-nudge: $*" >&2; exit 2; }

ISSUE=""; TEXT=""; DRY=false; JSON=false; REPO=""; MUX="${AUTOCODER_MUX:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --issue|--text|--repo|--mux)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in --issue) ISSUE="$2" ;; --text) TEXT="$2" ;; --repo) REPO="$2" ;; --mux) MUX="$2" ;; esac
      shift 2 ;;
    --dry-run) DRY=true; shift ;;
    --json) JSON=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1' (--help lists them)" ;;
  esac
done
[[ "$ISSUE" =~ ^[0-9]+$ ]] || die "--issue takes an issue number"
[ -n "$TEXT" ] || die "--text is required"

if [ -z "$REPO" ]; then
  REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && REPO="$(dirname "$REPO")"
  [ -n "$REPO" ] && [ -d "$REPO" ] || die "not inside a git checkout; name the repository with --repo DIR"
fi
REPO="$(cd "$REPO" && pwd -P)" || die "cannot enter --repo $REPO"
pane_lib_detect_mux
WORKER_IDLE="${AUTOCODER_WORKER_IDLE:-$SCRIPT_DIR/worker-idle.sh}"

# report <exit> <result> <worktree> <pane> <detail>: one line (or one JSON object), then exit
report() {
  if [ "$JSON" = true ]; then
    python3 -I -c 'import json,sys; print(json.dumps(dict(zip(["issue","result","worktree","pane","detail"], sys.argv[1:]))))' \
      "$ISSUE" "$2" "$3" "$4" "$5"
  else
    echo "worker-nudge: #$ISSUE $2${3:+ wt=$3}${4:+ pane=$4}: $5"
  fi
  exit "$1"
}

WT="$(worktree_of_issue "$ISSUE" || true)"
[ -n "$WT" ] || report 2 no-worktree "" "" "no worktree of $REPO checks out a branch naming #$ISSUE"
PANE="$(pane_of_worktree "$WT" || true)"
[ -n "$PANE" ] || report 2 no-pane "$WT" "" "no $MUX pane for $WT in $REPO/.autocoder/swarm/*.json"

"$WORKER_IDLE" --pane "$PANE" ${MUX:+--mux "$MUX"} >/dev/null 2>&1
case $? in
  0) ;;
  1) report 1 busy "$WT" "$PANE" "the pane is working; nothing sent" ;;
  *) report 1 unknown "$WT" "$PANE" "worker-idle could not probe the pane; nothing sent" ;;
esac

[ "$DRY" = true ] && report 0 dry-run "$WT" "$PANE" "would send: $TEXT"

if ! send_agent_prompt "$MUX" "$PANE" "$TEXT"; then
  report 3 send-failed "$WT" "$PANE" "send_agent_prompt refused or failed (a consent dialog, or the pane is gone)"
fi

# The lifecycle event, from the repository root so the backend is the project's (.autocoder.json).
(
  cd "$REPO" 2>/dev/null || exit 0
  # shellcheck source=issue-fns.sh
  source "$SCRIPT_DIR/issue-fns.sh" 2>/dev/null || exit 0
  AUTOCODER_WORKER="$(basename "$WT")" AUTOCODER_EVENT_BRANCH="$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" \
    issue_event hold-nudged "$ISSUE" pane="$PANE" 2>/dev/null || true
)
report 0 sent "$WT" "$PANE" "sent"
