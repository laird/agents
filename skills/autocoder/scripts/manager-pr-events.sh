#!/usr/bin/env bash
# manager-pr-events.sh — follow the workers' open PRs and signal the manager's inbox (#641, part of #637).
#
# Usage: manager-pr-events.sh [--poll SECONDS] [--backoff SECONDS]     (manager-watch.sh runs it)
#
# Runs one `gh event listen --follow` per open PR whose branch names an issue. An event only says
# "look again": the PR's state is read and each difference becomes a signal through
# manager-signal.sh, of kind checks, head-changed, merge-conflict or state-changed.
# It stops, with its listeners, when its stdin reaches end-of-file.
#
# Exit: 0 stopped, or nothing to do here (another issue backend, `manager.eventWatch` not true, or
# `gh event` missing or refused: said once on stderr); 1 error; 2 bad usage.
set -euo pipefail
SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# In a subshell with no terminal: issue-config.sh exits when no source is configured, and never asks.
# shellcheck source=issue-config.sh
BACKEND=$(source "$DIR/issue-config.sh" </dev/null >/dev/null 2>&1; printf '%s' "${ISSUE_SOURCE:-}") || BACKEND=""
[ "$BACKEND" = "github" ] || exit 0
exec python3 "$DIR/manager_pr_events.py" "$@"
