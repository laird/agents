#!/bin/bash
# needs-design-next-step.sh — the one place that says what to run next on a
# `needs-design` issue.
#
# Usage:
#   needs-design-next-step.sh <issue> [--stage scout|prototype|prd]
#   needs-design-next-step.sh --installed     # exit 0 when nlyu-pm is installed
#   needs-design-next-step.sh --guide <issue> # the manager's opening for a needs-design issue
#   needs-design-next-step.sh --guide-idea    # the manager's opening for a new idea (no issue yet)
#
# --guide and --guide-idea are the one gate for the manager's initiate-and-guide
# behaviour (references/pm-path-guide.md). Without nlyu-pm they print exactly
# what the manager said before: --guide prints the plain /brainstorm-issue line,
# and --guide-idea prints nothing, so the existing brainstorm / record-issue
# path runs unchanged and nothing names nlyu-pm or its stages.
#
# Every surface that parks or lists a needs-design issue (add-blocking-label.sh,
# /list-needs-design, /review-blocked, /brainstorm-issue, /autocoder-help) prints
# this script's line instead of carrying its own copy of the rule.
#
# With the optional nlyu-pm plugin installed, the suggestion names the PM stage
# that fits the issue and points at /brainstorm-issue, which runs nlyu-pm's
# staged path with a person. The caller picks the stage from the issue:
#   scout     — the problem, or the evidence for it, is unclear
#   prototype — the problem is chosen but the user flow is unsettled
#   prd       — ready to specify
# With no --stage it prints all three with their conditions. Without nlyu-pm
# it suggests /brainstorm-issue <issue>.
#
# The script only prints. It never starts an nlyu-pm stage: those need a person,
# and an unattended worker that parks an issue only leaves this line for one.
#
# Detection: AUTOCODER_NLYU_PM=on|off overrides; otherwise the plugin is looked
# for in the Claude Code and Codex plugin caches. An agent that sees an nlyu-pm:*
# skill in its available-skills list treats that as the primary signal; this
# check is the secondary one, and the only one a shell surface can make.

set -u

nlyu_pm_installed() {
  case "${AUTOCODER_NLYU_PM:-}" in
    on|1|true) return 0 ;;
    off|0|false) return 1 ;;
  esac
  local root found
  for root in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/cache" "${CODEX_HOME:-$HOME/.codex}/plugins/cache"; do
    [ -d "$root" ] || continue
    found=$(find "$root" -maxdepth 6 -path '*nlyu-pm*/skills/scout/SKILL.md' -print 2>/dev/null | head -1)
    [ -n "$found" ] && return 0
  done
  return 1
}

if [ "${1:-}" = "--installed" ]; then
  nlyu_pm_installed
  exit $?
fi

if [ "${1:-}" = "--guide-idea" ]; then
  nlyu_pm_installed || exit 0
  echo "Before we file issues for this idea, shall we define it together first? I can run scout now to ground it in evidence, then, if you want, a prototype to try the flow, and then the PRD, which I break into implementation issues with you. If the idea is already clear we can start at the prototype or the PRD. Shall I run scout now? I will sum up what each stage produces and ask you each decision; nothing moves on without your say. (You can also run a stage yourself: /nlyu-pm:scout, /nlyu-pm:prototype, /nlyu-pm:prd.)"
  exit 0
fi

if [ "${1:-}" = "--guide" ]; then
  G_ISSUE="${2:-}"
  if [ -z "$G_ISSUE" ]; then
    echo "Usage: needs-design-next-step.sh --guide <issue>" >&2
    exit 2
  fi
  if ! nlyu_pm_installed; then
    echo "Next step for #${G_ISSUE}: /brainstorm-issue ${G_ISSUE}"
    exit 0
  fi
  echo "#${G_ISSUE} needs product definition before it can be built. Shall I run scout now to ground the problem in evidence, or is the problem clear enough to go straight to a prototype or the PRD? I will run the stage you choose, sum up what it produces, and ask you each decision; nothing moves on without your say. (You can also run a stage yourself: /nlyu-pm:scout, /nlyu-pm:prototype, /nlyu-pm:prd.)"
  exit 0
fi

ISSUE="${1:-}"
if [ -z "$ISSUE" ]; then
  echo "Usage: needs-design-next-step.sh <issue> [--stage scout|prototype|prd] | --installed" >&2
  exit 2
fi
shift
STAGE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --stage) STAGE="${2:-}"; shift 2 ;;
    *) echo "needs-design-next-step.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

why_for() {
  case "$1" in
    scout) echo "the problem or its evidence is unclear" ;;
    prototype) echo "the problem is chosen but the user flow is unsettled" ;;
    prd) echo "ready to specify" ;;
    *) return 1 ;;
  esac
}

if [ -n "$STAGE" ] && ! why_for "$STAGE" >/dev/null; then
  echo "needs-design-next-step.sh: --stage must be scout, prototype or prd, not '$STAGE'" >&2
  exit 2
fi

if ! nlyu_pm_installed; then
  echo "Next step for #${ISSUE}: /brainstorm-issue ${ISSUE}"
  exit 0
fi

PATH_NOTE="/brainstorm-issue ${ISSUE} runs nlyu-pm's scout → prototype → PRD path with you, asking at each stage, then files the PRD as implementation issues"
if [ -n "$STAGE" ]; then
  echo "Next step for #${ISSUE}: nlyu-pm:${STAGE} ($(why_for "$STAGE")); ${PATH_NOTE}"
else
  echo "Next step for #${ISSUE}: nlyu-pm:scout if $(why_for scout), nlyu-pm:prototype if $(why_for prototype), nlyu-pm:prd if $(why_for prd); ${PATH_NOTE}"
fi
