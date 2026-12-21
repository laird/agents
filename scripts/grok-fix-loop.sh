#!/bin/bash
# grok-fix-loop.sh — the headless Grok worker loop: worker-loop.sh with the grok
# adapter (worker-loop-adapters/grok.sh, #657).
#
# Each tick runs fix-loop-gate.sh in shell, so an idle tick makes no model call;
# claimed work runs in a fresh `grok -p` session per issue. Stop, pause, dispatch and
# backoff are described in worker-loop.sh (.autocoder/loops/grok-fix-loop.*).
#
# Usage: bash grok-fix-loop.sh [--sleep MINUTES] [--model MODEL]
#                              [--max-iterations N] [--issue N]
#
# The plugin ships a byte-identical copy (plugins/autocoder/scripts/); edit both.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The plugin has worker-loop.sh beside this file; in the repo it is in the plugin tree.
LOOP="$SCRIPT_DIR/worker-loop.sh"
[ -f "$LOOP" ] || LOOP="$SCRIPT_DIR/../plugins/autocoder/scripts/worker-loop.sh"
exec bash "$LOOP" --agent grok "$@"
