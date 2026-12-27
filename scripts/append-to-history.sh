#!/bin/bash
# append-to-history.sh - Universal history logging
# Shared between modernize and autocoder plugins.
#
# SYNC NOTE: This file is the canonical source. Keep all copies in sync:
#   plugins/autocoder/scripts/append-to-history.sh
#   .agent/scripts/append-to-history.sh
#   plugins/modernize/protocols/protocols-overview.md (inline heredoc)
# When updating this file, update ALL copies above.

# Parse flags
BACKEND="auto"
HISTORY_FILE="docs/HISTORY.md"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)
      BACKEND="$2"
      shift 2
      ;;
    --history-file)
      HISTORY_FILE="$2"
      shift 2
      ;;
    *)
      break
      ;;
  esac
done

# Validate positional parameters
if [ $# -ne 4 ]; then
    echo "Error: Requires exactly 4 positional parameters"
    echo "Usage: $0 [--backend file|github|auto] [--history-file PATH] \"TITLE\" \"WHAT_CHANGED\" \"WHY_CHANGED\" \"IMPACT\""
    exit 1
fi

TITLE="$1"
WHAT_CHANGED="$2"
WHY_CHANGED="$3"
IMPACT="$4"
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

# Resolve backend from $ISSUE_SOURCE if auto
if [ "$BACKEND" = "auto" ]; then
  if [ "${ISSUE_SOURCE:-}" = "github" ]; then
    BACKEND="github"
  else
    BACKEND="file"
  fi
fi

if [ "$BACKEND" = "github" ]; then
  # Ensure the history-log label exists (idempotent — safe to call repeatedly)
  gh label create "history-log" --description "Autocoder history log" --color "0075ca" 2>/dev/null || true

  GH_ERR=$(mktemp) || exit 1
  trap 'rm -f "$GH_ERR"' EXIT

  # The history log is the oldest open history-log issue; /retro reads the same one.
  # Labels are matched here, not with --label: that is a search, and its index can miss an
  # issue created seconds ago. Not `gh api` either: it asks gh's default host, which need
  # not be the one this repo is on.
  find_history_issue() {
    gh issue list --state open --limit 1000 --json number,labels \
      --jq '[.[] | select(any(.labels[]; .name == "history-log")) | .number] | min // empty' 2>"$GH_ERR"
  }

  # A failed lookup is not "no issue": creating one then would start a second log.
  if ! HISTORY_ISSUE=$(find_history_issue); then
    echo "⚠️  Could not look up the history-log issue: $(cat "$GH_ERR")" >&2
    exit 1
  fi

  if [ -z "$HISTORY_ISSUE" ]; then
    # `gh issue create` has no --json: it prints the new issue's URL (#724).
    CREATED=$(gh issue create \
      --label "history-log" \
      --title "Autocoder History Log" \
      --body "Auto-created by autocoder to track agent activity. Each comment is one history entry." \
      2>"$GH_ERR") || CREATED=""
    CREATED=$(printf '%s\n' "$CREATED" | sed -nE 's#^https?://.*/issues/([0-9]+)$#\1#p' | tail -1)
    if [ -z "$CREATED" ]; then
      echo "⚠️  Could not create history-log issue: $(cat "$GH_ERR")" >&2
      exit 1
    fi
    # Another worker may have created one at the same moment. Everyone uses the oldest;
    # whoever made a later one closes it.
    HISTORY_ISSUE=$(find_history_issue) || HISTORY_ISSUE=""
    if [ -n "$HISTORY_ISSUE" ] && [ "$HISTORY_ISSUE" -lt "$CREATED" ]; then
      gh issue close "$CREATED" --comment "Duplicate of #${HISTORY_ISSUE}, created at the same moment by another worker." >/dev/null 2>&1 \
        || echo "⚠️  Could not close duplicate history-log issue #${CREATED}; entries go to #${HISTORY_ISSUE}" >&2
    else
      HISTORY_ISSUE=$CREATED
      echo "✅ Created history-log issue #${HISTORY_ISSUE}"
    fi
  fi

  # Post history entry as a comment
  gh issue comment "$HISTORY_ISSUE" --body "## ${TIMESTAMP} — ${TITLE}

**What Changed**: ${WHAT_CHANGED}

**Why Changed**: ${WHY_CHANGED}

**Impact**: ${IMPACT}" || { echo "⚠️  Could not post the history entry to issue #${HISTORY_ISSUE}" >&2; exit 1; }
  echo "✅ History entry posted to issue #${HISTORY_ISSUE}"

else
  # File backend
  # If given a bare filename (no directory component, e.g. "HISTORY.md"), resolve
  # to the main git worktree root so parallel fix-loop workers all write to one file.
  if [[ "$HISTORY_FILE" != */* ]]; then
    # See plugins/autocoder/scripts/issue-config.sh for why this is two steps:
    # piping git straight into grep -m1 races git's own write completion
    # under a caller's pipefail.
    _ath_WORKTREE_LIST=$(git worktree list --porcelain 2>/dev/null)
    MAIN_WT=$(printf '%s\n' "$_ath_WORKTREE_LIST" | grep -m1 '^worktree ' | sed 's/^worktree //')
    if [ -n "$MAIN_WT" ] && [ "$MAIN_WT" != "$(pwd)" ]; then
      HISTORY_FILE="${MAIN_WT}/${HISTORY_FILE}"
    fi
  fi

  # Create file if it doesn't exist
  if [ ! -f "$HISTORY_FILE" ]; then
    HISTORY_DIR=$(dirname "$HISTORY_FILE")
    [ "$HISTORY_DIR" != "." ] && mkdir -p "$HISTORY_DIR"
    echo "# Project History" > "$HISTORY_FILE"
    echo "" >> "$HISTORY_FILE"
    echo "This file tracks all significant changes, migrations, and decisions." >> "$HISTORY_FILE"
    echo "" >> "$HISTORY_FILE"
  fi

  # Append entry
  if ! cat >> "$HISTORY_FILE" << EOF

---

## $TIMESTAMP - $TITLE

**What Changed**: $WHAT_CHANGED

**Why Changed**: $WHY_CHANGED

**Impact**: $IMPACT

EOF
  then
    echo "⚠️  Could not write the history entry to $HISTORY_FILE" >&2
    exit 1
  fi
  echo "✅ Entry added to $HISTORY_FILE"
fi
