#!/bin/bash
# gemini-fix-loop.sh — the headless Gemini worker loop: worker-loop.sh with the gemini
# adapter (worker-loop-adapters/gemini.sh, #655).
#
# Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model call; claimed
# work runs in a fresh `gemini -p` per issue. Stop, pause, dispatch and backoff are
# described in worker-loop.sh (.autocoder/loops/gemini-fix-loop.*, which replace
# .codex/loops/fix-loop.*).
#
# Usage: bash gemini-fix-loop.sh [--issue N] [--sleep MINUTES] [--max-iterations N]
#                                [--model MODEL]
# --issue runs that issue once and stops; with --max-iterations it runs first and the
# loop goes on.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HAS_ISSUE=false; HAS_MAX=false
for arg in "$@"; do
  case "$arg" in
    --issue)          HAS_ISSUE=true ;;
    --max-iterations) HAS_MAX=true ;;
  esac
done
# worker-loop.sh alone would go on to the queue after --issue; this script never has.
if [ "$HAS_ISSUE" = true ] && [ "$HAS_MAX" = false ]; then set -- "$@" --max-iterations 1; fi
# A package ships worker-loop.sh beside this file; in the repo it is in the plugin tree.
LOOP="$SCRIPT_DIR/worker-loop.sh"
[ -f "$LOOP" ] || LOOP="$SCRIPT_DIR/../plugins/autocoder/scripts/worker-loop.sh"
exec bash "$LOOP" --agent gemini "$@"
