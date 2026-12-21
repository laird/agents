#!/bin/bash
# Probe whether Codex /goal is available in the current installation.
# Exit 0 = /goal available, exit 1 = not available.
# Caches the verdict per codex version in ${XDG_CACHE_HOME:-$HOME/.cache}/autocoder/
# (a per-user directory, not world-writable /tmp: #666) to avoid repeated invocations.

set -euo pipefail

if ! command -v codex &>/dev/null; then
  exit 1
fi

VERSION=$(codex --version 2>/dev/null | tr ' ' '-') || VERSION=""
# No version, no cache (#666): every failing `codex --version` would share one file.
# XDG says to ignore a relative XDG_CACHE_HOME; with no usable base, cache nothing.
CACHE_BASE="${XDG_CACHE_HOME:-}"
case "$CACHE_BASE" in
  /*) ;;
  *) CACHE_BASE="${HOME:+$HOME/.cache}" ;;
esac
CACHE_FILE=""
if [ -n "$VERSION" ] && [ -n "$CACHE_BASE" ]; then
  CACHE_DIR="$CACHE_BASE/autocoder"
  if mkdir -p "$CACHE_DIR" 2>/dev/null; then
    CACHE_FILE="$CACHE_DIR/codex-goals-probe-${VERSION//\//-}"
  fi
fi

# Trust only a verdict of exactly 0 or 1 (#666); anything else is re-probed and replaced.
if [ -n "$CACHE_FILE" ] && [ -f "$CACHE_FILE" ]; then
  CACHED=$(cat "$CACHE_FILE" 2>/dev/null || true)
  case "$CACHED" in
    0|1) exit "$CACHED" ;;
  esac
fi

cache_verdict() {
  [ -n "$CACHE_FILE" ] || return 0
  printf '%s' "$1" > "$CACHE_FILE" 2>/dev/null || true
}

# Decide on the goals row's own field (#526): `true` as a whole field after the
# name, not the word anywhere in the row.
if codex features list 2>/dev/null | grep -qE '^goals[[:space:]](.*[[:space:]])?true([[:space:]]|$)'; then
  cache_verdict 0
  exit 0
else
  cache_verdict 1
  exit 1
fi
