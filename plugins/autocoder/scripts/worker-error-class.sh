#!/bin/bash
# worker-error-class.sh — class a failed headless pass as auth_error, quota_exhausted or other (#686, part of #651).
#
# Source this file; do not execute it. worker-loop.sh calls worker_error_class after a pass that exited
# non-zero, unless the agent's adapter defines adapter_classify_error (see worker-loop.sh's adapter contract).
#
#   worker_error_class <agent> <log>
#       Prints "<class><TAB><matched line>". The class is auth_error when the log's tail matches
#       WORKER_AUTH_ERROR_RE, quota_exhausted when it shows that agent's usage-limit banner (quota_py, the
#       patterns quota-failover.sh reads panes with), and other otherwise, with an empty line. A missing or
#       empty log is other. Always returns 0.
#
# Only the last WORKER_ERROR_TAIL_LINES lines (default 60) are read: a session that failed on its credentials
# or its allowance says so at the end, and the work before it may quote these very strings.

# shellcheck source=quota-failover-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/quota-failover-lib.sh"

# The auth-error signatures worker-auth-watchdog.sh scrapes panes for (its ERROR_RE default). A test keeps the
# two lists equal.
WORKER_AUTH_ERROR_RE='Could not load Google Cloud credentials|invalid_rapt|reauth related error|OAuth token has expired|Please run /login|authentication_error|Invalid API key'

worker_error_class() {
  local agent="${1:-}" log="${2:-}" text="" line="" lines="${WORKER_ERROR_TAIL_LINES:-60}"
  case "$lines" in ''|*[!0-9]*) lines=60 ;; esac
  if [ -n "$log" ] && [ -s "$log" ]; then
    text=$(tail -n "$lines" "$log" 2>/dev/null) || text=""
  fi
  if [ -n "$text" ]; then
    line=$(printf '%s\n' "$text" | grep -E -- "$WORKER_AUTH_ERROR_RE" | tail -n 1) || line=""
    if [ -n "$line" ]; then
      printf 'auth_error\t%s\n' "$line"
      return 0
    fi
    if quota_known_agent "$agent" && line=$(quota_py line "$agent" "$text" 2>/dev/null); then
      printf 'quota_exhausted\t%s\n' "$line"
      return 0
    fi
  fi
  printf 'other\t\n'
  return 0
}
