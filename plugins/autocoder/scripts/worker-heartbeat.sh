#!/bin/bash
# worker-heartbeat.sh — write or read a worker's heartbeat from the command line (#685, part of #651).
# The file, its fields and how far to trust them: worker-heartbeat-lib.sh.
#
# Usage:
#   worker-heartbeat.sh set <state> [key=value ...]   write the current worktree's heartbeat
#   worker-heartbeat.sh get [--worktree DIR]          print it: exit 0 live, 1 absent or unparsable, 2 stale
#   worker-heartbeat.sh list                          every live heartbeat on this host, one JSON per line
#   worker-heartbeat.sh testing -- <command...>       record `testing`, run the command, put the earlier state
#                                                     back, and exit with the command's exit code
#
# `set` and `testing` never fail because a heartbeat could not be written: that is one warning on stderr.
# A usage error is exit 64, so it cannot be read as `get`'s 1 or 2.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=worker-heartbeat-lib.sh
source "$SCRIPT_DIR/worker-heartbeat-lib.sh"

usage() { sed -n '5,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
bad_usage() { echo "worker-heartbeat: $1" >&2; usage >&2; exit 64; }

# The live heartbeat's state, or nothing. No jq: a host without it would be left in `testing`. The quotes
# inside a JSON string are escaped, so only the real field matches.
current_state() { heartbeat_read "$PWD" | sed -n 's/.*"state":"\([a-z_]*\)".*/\1/p'; }

# Put back the state recorded before `testing`, unless the command itself recorded another one.
restore() {
  [ "$(current_state)" = testing ] || return 0
  if [ -n "$BEFORE" ]; then heartbeat_write "$BEFORE"; else _heartbeat_remove; fi
}

CMD="${1:-}"
[ $# -eq 0 ] || shift
case "$CMD" in
  set)
    [ $# -ge 1 ] || bad_usage "set needs a state"
    case " $HEARTBEAT_STATES " in *" $1 "*) ;; *) bad_usage "unknown state '$1' ($HEARTBEAT_STATES)" ;; esac
    heartbeat_write "$@"
    ;;
  get)
    WT="$PWD"
    if [ $# -gt 0 ]; then
      { [ "$1" = --worktree ] && [ $# -eq 2 ]; } || bad_usage "get takes only --worktree DIR"
      WT="$2"
    fi
    heartbeat_read "$WT"
    ;;
  list) heartbeat_list ;;
  testing)
    { [ "${1:-}" = "--" ] && [ $# -ge 2 ]; } || bad_usage "testing needs -- and a command"
    shift
    BEFORE=$(current_state)
    # bash runs the EXIT trap when a signal ends it too. Do not trap TERM or HUP themselves: bash would then
    # hold the signal until the command ended, which can be a whole test run.
    trap restore EXIT
    heartbeat_write testing
    "$@"
    exit $?
    ;;
  -h|--help) usage ;;
  *) bad_usage "unknown command '$CMD'" ;;
esac
