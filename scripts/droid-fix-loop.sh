#!/bin/bash
# droid-fix-loop.sh — the headless Droid worker loop: worker-loop.sh with the droid
# adapter (worker-loop-adapters/droid.sh, #656).
#
# Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model call; claimed
# work runs in a fresh `droid exec` per issue. Stop, pause, dispatch and backoff are
# described in worker-loop.sh (.autocoder/loops/droid-fix-loop.*).
#
# Usage: bash droid-fix-loop.sh [--sleep MINUTES] [--model MODEL]
#                               [--max-iterations N] [--issue N]
set -euo pipefail
# The Droid installer links this file into other repos: follow the links to the real one.
SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" = /* ]] || SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# A package ships worker-loop.sh beside this file; in the repo it is in the plugin tree.
LOOP="$SCRIPT_DIR/worker-loop.sh"
[ -f "$LOOP" ] || LOOP="$SCRIPT_DIR/../plugins/autocoder/scripts/worker-loop.sh"
exec bash "$LOOP" --agent droid "$@"
