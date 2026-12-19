#!/usr/bin/env bash
# manager-signal.sh — tell a running manager that something is waiting for it (#638, part of #637).
#
# Usage:
#   manager-signal.sh <issue> <kind> [detail]
#   manager-signal.sh --source github --subject pr-<N> <kind> [detail]     (an event source)
#
# Appends one line to the manager's inbox, which manager-watch.sh follows. Worker kinds: finished,
# blocked, verdict-ready. It writes nothing unless `manager.eventWatch` is true in the main
# checkout's .autocoder.json. A signal is a hint: a caller ignores this script's exit status.
#
# Exit: 0 written, or the setting is off; 1 could not write; 2 bad usage.
set -euo pipefail
SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
exec python3 "$(cd "$(dirname "$SOURCE_PATH")" && pwd)/manager_inbox.py" signal "$@"
