#!/bin/bash
# codex-fix-loop.sh — the headless Codex worker loop: worker-loop.sh with the codex
# adapter (worker-loop-adapters/codex.sh, #654).
#
# Kept as its own entry point so launch scripts (worker-launch-lib.sh) and docs keep
# working. Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model
# call; claimed work runs in a fresh `codex exec` per issue. Stop, pause, dispatch
# and backoff are described in worker-loop.sh.

set -euo pipefail

usage() {
  cat <<USAGE
Usage: $0 [--issue N] [--sleep MINUTES] [--max-iterations N] [--model MODEL]

  --issue N           run issue N once, then stop (with --max-iterations: run it
                      first, then keep looping)
  --sleep MINUTES     sleep after an idle tick (default: \$IDLE_SLEEP_MINUTES or 4)
  --max-iterations N  stop after N ticks (0 = run forever)
  --model MODEL       Codex model for this worker

Control files, under .autocoder/loops/ in the worktree:
  codex-fix-loop.stop      end the loop after the current pass
  codex-fix-loop.pause     skip ticks while the file exists
  codex-fix-loop.dispatch  an issue number to run next
  codex-fix-loop.status    written by the loop
They replace .codex/loops/fix-loop.{stop,dispatch,status}, which are no longer read.
USAGE
}

HAS_ISSUE=false; HAS_MAX=false
for arg in "$@"; do
  case "$arg" in
    -h|--help)        usage; exit 0 ;;
    --issue)          HAS_ISSUE=true ;;
    --max-iterations) HAS_MAX=true ;;
  esac
done
# --issue has always meant "this issue, then stop" here; worker-loop.sh would go on
# to the queue.
if [ "$HAS_ISSUE" = true ] && [ "$HAS_MAX" = false ]; then set -- "$@" --max-iterations 1; fi

# The Codex installer links this file into other repos: follow the links to its real place.
SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# A package ships worker-loop.sh beside this file; in the repo it is in the plugin tree.
LOOP="$SCRIPT_DIR/worker-loop.sh"
[ -f "$LOOP" ] || LOOP="$SCRIPT_DIR/../plugins/autocoder/scripts/worker-loop.sh"
exec bash "$LOOP" --agent codex "$@"
