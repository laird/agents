#!/bin/bash
# Probe whether Codex /goal is available in the current installation.
# Exit 0 = /goal available, exit 1 = not available.
# Caches result in /tmp/codex-goals-probe-<version> to avoid repeated invocations.

set -euo pipefail

if ! command -v codex &>/dev/null; then
  exit 1
fi

VERSION=$(codex --version 2>/dev/null | tr ' ' '-')
CACHE_FILE="/tmp/codex-goals-probe-${VERSION}"

if [ -f "$CACHE_FILE" ]; then
  exit "$(cat "$CACHE_FILE")"
fi

# Read the whole list before matching (#662). Piping it into `grep -q` let grep
# exit at the first match, codex died of SIGPIPE, and pipefail turned a found row
# into a failure that was then cached for this version.
# A list that could not be read is not a verdict: fail without caching it.
if ! FEATURES=$(codex features list 2>/dev/null); then
  exit 1
fi

# Decide on the goals row's own field (#526): `true` as a whole field after the
# name, not the word anywhere in the row.
if grep -qE '^goals[[:space:]](.*[[:space:]])?true([[:space:]]|$)' <<<"$FEATURES"; then
  echo -n "0" > "$CACHE_FILE"
  exit 0
else
  echo -n "1" > "$CACHE_FILE"
  exit 1
fi
