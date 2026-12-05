#!/bin/bash
# worker-nudge.sh — type one message into the pane of the worker who owns an issue.
#
# The merge train's `conflict` hold (the branch conflicts with the integration branch before any
# train) has one exit, the owner's rebase, and the comment on the issue waited for a person to
# relay it. This sends the owner's pane the message itself, through the same resolution the
# verdict watchdog uses (worker-pane-lib.sh): the worktree of the repository whose branch names
# the issue (`issue-N`, `issue/N`, a leading `N-`), then that worktree's pane in a swarm manifest
# (.autocoder/swarm/*.json: tmuxTarget, cmuxWorkspace or herdrPane by mux). An IDLE pane only
# (worker-idle.sh): text typed into a working agent interleaves with its turn.
#
#   worker-nudge.sh --issue N --text '...' [--repo DIR] [--tip SHA] [--mux tmux|cmux|herdr]
#                   [--dry-run] [--json]
#
# Exit status (the caller decides what to retry):
#   0  sent: a `hold-nudged` lifecycle event records the issue, the pane and the tip
#   1  the pane is busy: nothing sent; try again later
#   2  no worktree checks out a branch naming the issue, or no pane for it in a manifest
#   3  withheld (a consent or trust dialog is showing) or the send failed, or the pane could not
#      be probed
#   4  bad usage
# The last line always says which: `worker-nudge: #N <sent|busy|no-worktree|no-pane|withheld|
# send-failed|unprobed> (<detail>)`. --dry-run resolves and probes but sends nothing (exit 0 with
# `would-send`). --json prints the same facts as one object before that line.
#
# AUTOCODER_WORKER_IDLE names another idle probe (tests); AUTOCODER_MUX the multiplexer when
# neither tmux nor a running cmux or herdr says.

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

usage() { sed -n '2,/^set -u$/p' "$SOURCE_PATH" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "worker-nudge: $*" >&2; exit 4; }

ISSUE=""; TEXT=""; TIP=""; REPO=""; MUX="${AUTOCODER_MUX:-}"; DRY=false; JSON=false
while [ $# -gt 0 ]; do
  case "$1" in
    --issue) ISSUE="$2"; shift 2 ;;
    --text) TEXT="$2"; shift 2 ;;
    --tip) TIP="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --mux) MUX="$2"; shift 2 ;;
    --dry-run) DRY=true; shift ;;
    --json) JSON=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1' (--help lists them)" ;;
  esac
done
[[ "$ISSUE" =~ ^[0-9]+$ ]] || die "--issue takes a number"
[ -n "$TEXT" ] || die "--text is required"

if [ -z "$REPO" ]; then
  REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && REPO="$(dirname "$REPO")"
  [ -n "$REPO" ] && [ -d "$REPO" ] || die "not inside a git checkout; name the repository with --repo DIR"
fi
REPO="$(cd "$REPO" && pwd -P)" || die "cannot enter --repo $REPO"
[ -f "$REPO/.git" ] || [ -d "$REPO/.git" ] || die "--repo $REPO is not a git checkout"
WORKER_IDLE="${AUTOCODER_WORKER_IDLE:-$SCRIPT_DIR/worker-idle.sh}"
if [ -z "$MUX" ]; then
  if [ -n "${AUTOCODER_TMUX_SOCKET:-}" ] || [ -n "${TMUX:-}" ]; then MUX=tmux
  elif herdr_is_running 2>/dev/null; then MUX=herdr
  elif cmux_is_running 2>/dev/null; then MUX=cmux
  else MUX=tmux; fi
fi
cd "$REPO" || die "cannot enter $REPO"
# shellcheck source=issue-fns.sh
source "$SCRIPT_DIR/issue-fns.sh" 2>/dev/null || die "cannot source issue-fns.sh beside this script"
# shellcheck source=worker-pane-lib.sh
source "$SCRIPT_DIR/worker-pane-lib.sh"

WT=""; PANE=""
finish() { # finish <outcome> <exit> <detail>
  if [ "$JSON" = true ]; then
    python3 -c 'import json,sys; print(json.dumps(dict(zip(["issue","outcome","worktree","pane","mux","tip","detail"], sys.argv[1:]))))' \
      "$ISSUE" "$1" "$WT" "$PANE" "$MUX" "$TIP" "$3"
  fi
  echo "worker-nudge: #$ISSUE $1 ($3)"
  exit "$2"
}

WT="$(worktree_of_issue "$ISSUE" || true)"
[ -n "$WT" ] || finish no-worktree 2 "no worktree of $REPO checks out a branch naming #$ISSUE"
PANE="$(pane_of_worktree "$WT" || true)"
[ -n "$PANE" ] || finish no-pane 2 "no $MUX pane for $WT in $REPO/.autocoder/swarm/*.json"
pane_idle "$PANE"; case $? in
  1) finish busy 1 "the pane $PANE is working; nothing typed" ;;
  2) finish unprobed 3 "worker-idle could not probe $PANE" ;;
esac
[ "$DRY" = true ] && finish would-send 0 "idle pane $PANE; dry run, nothing typed"
send_agent_prompt "$MUX" "$PANE" "$TEXT"; rc=$?
case $rc in
  0)
    AUTOCODER_WORKER="$(basename "$WT")" AUTOCODER_EVENT_BRANCH="$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" \
      issue_event hold-nudged "$ISSUE" pane="$PANE" tip="$TIP" mux="$MUX" || true
    finish sent 0 "typed into $PANE"
    ;;
  3) finish withheld 3 "a consent or trust dialog is showing on $PANE; nothing submitted" ;;
  *) finish send-failed 3 "send_agent_prompt returned $rc for $PANE" ;;
esac
