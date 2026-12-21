#!/bin/bash
# pi-fix-loop.sh — the headless Pi worker loop: worker-loop.sh with the pi adapter
# (worker-loop-adapters/pi.sh, #656).
#
# Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model call; claimed
# work runs in a fresh `pi -p` per issue, so no issue inherits the last one's context.
# Stop, pause, dispatch and backoff are described in worker-loop.sh
# (.autocoder/loops/pi-fix-loop.*).
#
# Usage: bash pi-fix-loop.sh [--sleep MINUTES] [--model MODEL]
#                            [--max-iterations N] [--issue N]
# PI_LOOP_SLEEP (seconds, this script's old setting) still sets the idle sleep, rounded
# up to whole minutes, unless --sleep or IDLE_SLEEP_MINUTES does.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "${IDLE_SLEEP_MINUTES:-}" ] && [[ "${PI_LOOP_SLEEP:-}" =~ ^[0-9]+$ ]]; then
  IDLE_SLEEP_MINUTES=$(( (10#$PI_LOOP_SLEEP + 59) / 60 ))
  [ "$IDLE_SLEEP_MINUTES" -gt 0 ] || IDLE_SLEEP_MINUTES=1   # 0 would run the gate non-stop
  export IDLE_SLEEP_MINUTES
fi
# A package ships worker-loop.sh beside this file; in the repo it is in the plugin tree.
LOOP="$SCRIPT_DIR/worker-loop.sh"
[ -f "$LOOP" ] || LOOP="$SCRIPT_DIR/../plugins/autocoder/scripts/worker-loop.sh"
echo "PI_FIX_LOOP_STARTED"
exec bash "$LOOP" --agent pi "$@"
