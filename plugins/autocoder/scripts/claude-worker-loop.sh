#!/bin/bash
# claude-worker-loop.sh — the headless Claude worker loop: worker-loop.sh with the
# claude adapter (worker-loop-adapters/claude.sh, #653).
#
# Kept as its own entry point so launch scripts (worker-launch-lib.sh) and docs keep
# working. Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model
# call; claimed work runs in a fresh headless `claude -p` session per issue, rendered
# live in this pane and logged as JSONL. Stop, pause, dispatch and backoff are
# described in worker-loop.sh (state files under .autocoder/loops/claude-fix-loop.*).
#
# Usage:
#   bash claude-worker-loop.sh [--sleep MINUTES] [--model MODEL]
#                              [--max-iterations N] [--issue N]
#
# Environment: see worker-loop.sh and worker-loop-adapters/claude.sh
# (AUTOCODER_WORKER_MODEL, AUTOCODER_CLAUDE_PERMISSION_MODE, IDLE_SLEEP_MINUTES,
# AUTOCODER_LOG_DIR, AUTOCODER_STREAM, AUTOCODER_METRICS).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$SCRIPT_DIR/worker-loop.sh" --agent claude "$@"
