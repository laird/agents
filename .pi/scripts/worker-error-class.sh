#!/bin/bash
# worker-error-class.sh — class a failed headless pass as auth_error, quota_exhausted or other (#686, part of #651).
#
# Source this file; do not execute it. worker-loop.sh calls worker_error_class after a pass that exited
# non-zero, unless the agent's adapter defines adapter_classify_error (see worker-loop.sh's adapter contract).
#
#   worker_error_class <agent> <log>
#       Prints "<class><TAB><matched line>". The class is auth_error when the log's error text matches
#       WORKER_AUTH_ERROR_RE, quota_exhausted when it shows that agent's usage-limit banner (quota_py, the
#       patterns quota-failover.sh reads panes with), and other otherwise, with an empty line. A missing or
#       empty log is other. Always returns 0.
#
# The error text is never the whole log: a session's own work quotes these very strings (a worker on this
# repo reads this file), and quota-failover.sh acts on a headless quota_exhausted without looking at a pane.
# From a stream-json log (one JSON object per line) only the error events count: a `result` with is_error set
# or an error subtype (its `result` and `errors`), a top-level `error`, and an event of type `error`. Tool
# results and assistant text never count. Lines that are not JSON count only among the last
# WORKER_ERROR_TAIL_LINES (default 10), where a CLI prints the error it stopped on.

# shellcheck source=quota-failover-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/quota-failover-lib.sh"

# The auth-error signatures worker-auth-watchdog.sh scrapes panes for (its ERROR_RE default). A test keeps the
# two lists equal.
WORKER_AUTH_ERROR_RE='Could not load Google Cloud credentials|invalid_rapt|reauth related error|OAuth token has expired|Please run /login|authentication_error|Invalid API key'

# _worker_error_text <log>: the lines of the log that can carry the error the session stopped on.
_worker_error_text() {
  python3 -I -c '
import json, sys

def texts(ev):
    out = []
    kind = ev.get("type")
    if kind == "result" and (ev.get("is_error") is True or str(ev.get("subtype") or "").startswith("error")):
        out.append(ev.get("result"))
        errs = ev.get("errors")
        out.extend(errs if isinstance(errs, list) else [errs])
    err = ev.get("error")
    if isinstance(err, dict):
        err = err.get("message") or json.dumps(err)
    out.append(err)
    if kind == "error":
        out.append(ev.get("message"))
    return [t for t in out if isinstance(t, str) and t.strip()]

try:
    tail = max(0, int(sys.argv[2]))
except ValueError:
    tail = 10
found, plain = [], []
with open(sys.argv[1], errors="replace") as f:
    for line in f:
        line = line.rstrip("\n")
        try:
            ev = json.loads(line)
        except Exception:   # not JSON, or nested past the parser (RecursionError)
            ev = None
        if isinstance(ev, dict):
            found.extend(texts(ev))
        elif line.strip():
            plain.append(line)
for t in found + (plain[-tail:] if tail else []):
    print(t)
' "$1" "${WORKER_ERROR_TAIL_LINES:-10}" 2>/dev/null
}

worker_error_class() {
  local agent="${1:-}" log="${2:-}" text="" line=""
  if [ -n "$log" ] && [ -s "$log" ]; then
    text=$(_worker_error_text "$log") || text=""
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
