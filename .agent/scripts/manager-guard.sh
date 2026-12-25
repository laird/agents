#!/bin/bash
# manager-guard.sh — one manager per repo (#709).
#
# After a restart a multiplexer can restore the old manager pane while the idle
# sentinel starts a new one, so two monitor loops tick in one repo. The manifest
# cannot settle it: it may already name the newer manager while the older one
# still ticks. The heartbeat can: each monitor-workers iteration ends by writing
# .autocoder/manager-heartbeat, and this script records who wrote it.
#
# Usage:
#   manager-guard.sh heartbeat <summary> [--pid PID]
#       Write the heartbeat line: "<ISO time> owner=<pid>:<start> pane=<pane> <summary>".
#       The time stays first; the sentinel reads only the file's mtime.
#   manager-guard.sh check [--interval MIN] [--pid PID] [--claim]
#       Exit 0 when this session may start a monitor loop. Exit 3, naming the
#       other manager's pane and pid and why, when a heartbeat newer than
#       3 x the interval (default 15 min) was written by a different process
#       that is still alive (same pid, same start time). A heartbeat with no
#       owner, an owner that has exited, or this session's own pid never blocks.
#       --claim: when the check passes, write this session's heartbeat at once
#       ("monitor-loop starting"), so a second manager reaching /monitor-loop
#       before this one's first iteration ends is refused too.
#   manager-guard.sh panes [--pid PID]
#       List the other agent panes whose directory is the repo root (herdr or
#       tmux; a worker's worktree is not the root), one per line:
#       "<mux> <pane> <directory>". Report only: no pane is ever closed.
#
#   --pid   this session's agent pid; default: the nearest agent CLI ancestor.
#
# Run from inside the repo. Exits 2 on bad arguments.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=swarm-manifest-lib.sh
source "$SCRIPT_DIR/swarm-manifest-lib.sh"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"

usage() { sed -n '2,31p' "$0"; }

CMD="${1:-}"
[ $# -gt 0 ] && shift
SUMMARY=""
INTERVAL=15
SELF_PID=""
CLAIM=false
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) INTERVAL="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --pid)      SELF_PID="${2:-}"; shift 2 || { usage >&2; exit 2; } ;;
    --claim)    CLAIM=true; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)
      if [ "$CMD" = heartbeat ] && [ -z "$SUMMARY" ]; then SUMMARY="$1"; shift
      else echo "manager-guard: unknown argument '$1'" >&2; exit 2; fi ;;
  esac
done
case "$INTERVAL" in ''|*[!0-9]*|0) echo "manager-guard: --interval must be a positive number of minutes" >&2; exit 2 ;; esac
case "$SELF_PID" in *[!0-9]*) echo "manager-guard: --pid must be a number" >&2; exit 2 ;; esac

TOP=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "manager-guard: not in a git checkout" >&2; exit 2; }
COMMON=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
  || COMMON=$(cd "$TOP" && cd "$(git rev-parse --git-common-dir)" && pwd)
ROOT=$(cd "$(dirname "$COMMON")" && pwd -P)
HEARTBEAT="$ROOT/.autocoder/manager-heartbeat"

[ -n "$SELF_PID" ] || SELF_PID=$(agent_ancestor_pid 2>/dev/null) || SELF_PID=""

# This pane, as "<mux>:<id>"; "-" when none is known.
self_pane() {
  if [ -n "${HERDR_PANE_ID:-}" ]; then printf 'herdr:%s\n' "$HERDR_PANE_ID"
  elif [ -n "${TMUX_PANE:-}" ]; then printf 'tmux:%s\n' "$TMUX_PANE"
  elif [ -n "${CMUX_WORKSPACE_ID:-}" ]; then printf 'cmux:%s\n' "$CMUX_WORKSPACE_ID"
  else printf -- '-\n'
  fi
}

file_mtime_epoch() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# start_token <pid>: process_start_time as one token. Off Linux it is the
# `ps -o lstart=` date, which has spaces; the heartbeat field must not.
start_token() { local t; t=$(process_start_time "$1") || return 1; printf '%s\n' "$t" | tr -s ' \t' '__'; }

cmd_heartbeat() {
  local owner="-" start pane
  if [ -n "$SELF_PID" ] && start=$(start_token "$SELF_PID"); then
    owner="$SELF_PID:$start"
  fi
  pane=$(self_pane)
  mkdir -p "$ROOT/.autocoder" || return 1
  # One token each: a summary can hold anything, the owner and pane fields never do.
  pane=$(printf '%s' "$pane" | tr -c 'A-Za-z0-9_.:@%-' '_')
  printf '%s owner=%s pane=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$owner" "$pane" \
    "$(printf '%s' "${SUMMARY:-iteration complete}" | tr '\n' ' ')" > "$HEARTBEAT.tmp.$$" \
    && mv -f "$HEARTBEAT.tmp.$$" "$HEARTBEAT"
}

cmd_check() {
  [ -f "$HEARTBEAT" ] || { echo "manager-guard: no heartbeat yet; no other manager is ticking"; return 0; }
  local line owner pid start pane mtime age limit cur
  line=$(head -n 1 "$HEARTBEAT" 2>/dev/null)
  owner=$(printf '%s\n' "$line" | sed -n 's/^[^ ]* owner=\([0-9][0-9]*:[^ ]*\) .*/\1/p')
  pane=$(printf '%s\n' "$line" | sed -n 's/^[^ ]* owner=[^ ]* pane=\([^ ]*\).*/\1/p')
  if [ -z "$owner" ]; then
    echo "manager-guard: the heartbeat names no owner; nothing to check"
    return 0
  fi
  pid="${owner%%:*}"; start="${owner#*:}"
  if [ -n "$SELF_PID" ] && [ "$pid" = "$SELF_PID" ]; then
    echo "manager-guard: the heartbeat is this session's own (pid $pid)"
    return 0
  fi
  mtime=$(file_mtime_epoch "$HEARTBEAT") || mtime=0
  age=$(( $(date +%s) - mtime ))
  limit=$(( INTERVAL * 60 * 3 ))
  if [ "$age" -gt "$limit" ]; then
    echo "manager-guard: the last heartbeat (pid $pid) is ${age}s old, past ${limit}s; no other manager is ticking"
    return 0
  fi
  if ! cur=$(start_token "$pid") || [ "$cur" != "$start" ]; then
    echo "manager-guard: the heartbeat's writer (pid $pid) has exited; no other manager is ticking"
    return 0
  fi
  echo "manager-guard: another manager is live in $ROOT: pid $pid in pane ${pane:--}, heartbeat ${age}s ago."
  echo "manager-guard: not starting a second monitor loop. Use that pane, or stop its loop first."
  return 3
}

# toplevel_of <dir>: the checkout <dir> is in, as a physical path. A worker's
# worktree is its own checkout, so only panes in the repo root itself match.
toplevel_of() {
  local top
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1
  (cd "$top" && pwd -P)
}

cmd_panes() {
  local me pane cwd cmd found=0
  me=$(self_pane)
  if command -v herdr >/dev/null 2>&1; then
    local ids info
    ids=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" herdr agent list 2>/dev/null | python3 -I -c '
import json, sys
try:
    agents = json.load(sys.stdin)["result"]["agents"]
except Exception:
    sys.exit(0)
for a in agents:
    if a.get("pane_id"):
        print(a["pane_id"])' 2>/dev/null)
    for pane in $ids; do
      [ "herdr:$pane" = "$me" ] && continue
      info=$(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" herdr pane get "$pane" 2>/dev/null | python3 -I -c '
import json, sys
try:
    p = json.load(sys.stdin)["result"]["pane"]
except Exception:
    sys.exit(0)
print(p.get("foreground_cwd") or p.get("cwd") or "")' 2>/dev/null)
      [ -n "$info" ] || continue
      [ "$(toplevel_of "$info")" = "$ROOT" ] || continue
      printf 'herdr %s %s\n' "$pane" "$info"; found=$((found + 1))
    done
  fi
  if command -v tmux >/dev/null 2>&1; then
    while IFS='	' read -r pane cwd cmd; do
      [ -n "${pane:-}" ] || continue
      [ "tmux:$pane" = "$me" ] && continue
      case "${cmd##*/}" in claude|codex|gemini|droid|pi|grok|node|claude-*) ;; *) continue ;; esac
      [ "$(toplevel_of "$cwd")" = "$ROOT" ] || continue
      printf 'tmux %s %s\n' "$pane" "$cwd"; found=$((found + 1))
    done < <(run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux list-panes -a \
               -F '#{pane_id}	#{pane_current_path}	#{pane_current_command}' 2>/dev/null)
  fi
  [ "$found" -gt 0 ] || echo "(none)"
  return 0
}

case "$CMD" in
  heartbeat) cmd_heartbeat ;;
  check)
    cmd_check; rc=$?
    if [ "$rc" -eq 0 ] && [ "$CLAIM" = true ]; then
      SUMMARY="monitor-loop starting"; cmd_heartbeat || true
    fi
    exit "$rc" ;;
  panes)     cmd_panes ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
