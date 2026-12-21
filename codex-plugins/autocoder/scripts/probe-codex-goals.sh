#!/bin/bash
# Probe whether Codex /goal is available in the current installation.
# Exit 0 = /goal available, exit 1 = not available, or codex could not say.
# Nothing is cached (#668): the list depends on the user's config as well as the codex
# version, so a kept verdict went stale when the goals flag changed. The call takes about
# 20 ms and runs once per worker launch.

set -euo pipefail

if ! command -v codex &>/dev/null; then
  exit 1
fi

# Read the whole list before matching (#662). Piping it into `grep -q` let grep
# exit at the first match, codex died of SIGPIPE, and pipefail turned a found row
# into a failure.
FEATURES=$(codex features list 2>/dev/null) || exit 1

# Decide on the goals row's own field (#526): `true` as a whole field after the
# name, not the word anywhere in the row.
grep -qE '^goals[[:space:]](.*[[:space:]])?true([[:space:]]|$)' <<<"$FEATURES" || exit 1
