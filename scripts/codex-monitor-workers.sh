#!/bin/bash
# Run the Codex worker monitor.
set -euo pipefail
# codex exec is headless and its default sandbox is read-only. workspace-write
# lets the monitor act, --ask-for-approval never (given before `exec`, the only
# place current codex accepts it, #661) keeps it off an approval prompt, and
# --add-dir lets git write a linked worktree's git dirs (#647).
# AUTOCODER_CODEX_FLAGS overrides it ("" defers to ~/.codex/config.toml).
# See codex-autocoder.sh (#286). Current codex rejects --full-auto.
# The Codex installer symlinks this file into the target repo: resolve the link so
# the helper is found next to the real file.
SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR=$(cd "$(dirname "$SOURCE_PATH")" && pwd)
GIT_DIR_FNS="$SCRIPT_DIR/agent-git-dir-fns.sh"
[ -f "$GIT_DIR_FNS" ] || GIT_DIR_FNS="$SCRIPT_DIR/../plugins/autocoder/scripts/agent-git-dir-fns.sh"
if [ -f "$GIT_DIR_FNS" ]; then
  # shellcheck source=../plugins/autocoder/scripts/agent-git-dir-fns.sh
  source "$GIT_DIR_FNS"
  agent_codex_exec_flags "$PWD"
else
  echo "⚠️  agent-git-dir-fns.sh not found; launching codex without --add-dir" >&2
  CODEX_GLOBAL_FLAGS=()
  if [ -n "${AUTOCODER_CODEX_FLAGS+set}" ]; then
    read -r -a CODEX_FLAGS <<< "$AUTOCODER_CODEX_FLAGS"
  else
    CODEX_GLOBAL_FLAGS=(--ask-for-approval never); CODEX_FLAGS=(--sandbox workspace-write)
  fi
fi
codex ${CODEX_GLOBAL_FLAGS[@]+"${CODEX_GLOBAL_FLAGS[@]}"} exec ${CODEX_FLAGS[@]+"${CODEX_FLAGS[@]}"} "/monitor-workers"
