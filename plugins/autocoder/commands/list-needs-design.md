# List Issues Needing Design

Display all open issues that require design work before implementation. Uses the configured issue source (file or GitHub).

## Usage

```bash
/list-needs-design
```

## What This Does

Lists all open issues with the `needs-design` label, showing:
- Issue number and title
- Priority level (P0-P3)
- Creation date
- Brief description

## Instructions

```bash
# Resolve SCRIPT_DIR — see scripts/README.md#script-dir
SCRIPT_DIR=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; exit 0; fi
  done
  # Fallback: the installed plugin. Only <ver>/scripts is a complete tree;
  # <ver>/skills/autocoder/scripts is a subset that sorts after it (#142).
  # Rank by the <ver> directory alone, not the whole path: with two marketplaces
  # in the cache, a whole-path sort lets the marketplace name decide (#201).
  found=$(
  find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
  )
  if [ -n "$found" ]; then echo "$found"; exit 0; fi
  # Grok installs to ~/.grok/installed-plugins/<name>-<hash>/. The hash is in
  # the directory name, so the Claude cache glob */autocoder/* does not match.
  find "$HOME/.grok/installed-plugins" -type d -name "scripts" -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ ! -f "${SCRIPT_DIR}/issue-fns.sh" ]; then
  echo "autocoder: cannot locate issue-fns.sh (resolved SCRIPT_DIR='${SCRIPT_DIR}')" >&2
  exit 1
fi
source "${SCRIPT_DIR}/issue-fns.sh"

echo "🎨 Fetching issues needing design..."
echo ""

# Ensure the needs-design label exists (GitHub backend only)
if [ "$ISSUE_SOURCE" = "github" ]; then
  if ! gh label list --json name --jq '.[].name' 2>/dev/null | grep -qFx "needs-design"; then
    echo "Creating 'needs-design' label..."
    gh label create "needs-design" --description "Issue requires design/architecture work before implementation" --color "7057ff" 2>/dev/null || true
  fi
fi

# Fetch all open issues with the needs-design label
issue_list --state blocked --label "needs-design" --limit 50 > /tmp/needs-design.json

ISSUE_COUNT=$(cat /tmp/needs-design.json | python3 -c "import json,sys; print(len(json.load(sys.stdin)))")

if [ "$ISSUE_COUNT" -eq 0 ]; then
  echo "✅ No issues need design work!"
  echo ""
  echo "All issues requiring design have been addressed."
  echo "Use '/update-issue <number> --add-label needs-design' to flag an issue for design."
  exit 0
fi

echo "═══════════════════════════════════════════════════════════════"
echo "                 ISSUES NEEDING DESIGN ($ISSUE_COUNT)"
echo "═══════════════════════════════════════════════════════════════"
echo ""

# Backend-specific view hint (no neutral slash command for single-issue view)
if [ "$ISSUE_SOURCE" = "file" ]; then
  VIEW_CMD_TMPL="cat \"${ISSUE_DIR_PATH}/{num}.md\""
else
  VIEW_CMD_TMPL="gh issue view {num}"
fi

# The next step for each issue comes from the one shared rule (nlyu-pm stage
# when installed, /brainstorm-issue otherwise); {num} is filled in per issue.
NEXT_STEP_TMPL=$(bash "${SCRIPT_DIR}/needs-design-next-step.sh" "{num}" 2>/dev/null) \
  || NEXT_STEP_TMPL="Next step for #{num}: /brainstorm-issue {num}"

# Display each issue
cat /tmp/needs-design.json | VIEW_CMD_TMPL="$VIEW_CMD_TMPL" NEXT_STEP_TMPL="$NEXT_STEP_TMPL" python3 -c "
import json
import os
import sys
from datetime import datetime

view_cmd_tmpl = os.environ['VIEW_CMD_TMPL']
next_step_tmpl = os.environ['NEXT_STEP_TMPL']
issues = json.load(sys.stdin)

for i in issues:
    num = i['number']
    title = i['title']
    created = i.get('createdAt', 'Unknown')[:10]
    body = i.get('body', '')[:200].replace('\n', ' ')

    # Get priority label
    priority = 'P?'
    for label in i.get('labels', []):
        if label['name'] in ['P0', 'P1', 'P2', 'P3']:
            priority = label['name']
            break

    print(f'┌─ #{num} [{priority}] {title}')
    print(f'│  Created: {created}')
    print(f'│  {body}...')
    print(f'│')
    print(f'│  {next_step_tmpl.replace("{num}", str(num))}')
    print(f'│')
    print(f'│  Actions:')
    print(f'│    Brainstorm:    /brainstorm-issue {num}')
    print(f'│    Mark Complete: /update-issue {num} --remove-label \"needs-design\"')
    print(f'│    View:          {view_cmd_tmpl.format(num=num)}')
    print(f'└────────────────────────────────────────────────────────────')
    print()
"

echo "═══════════════════════════════════════════════════════════════"
echo ""
echo "📖 Quick Reference:"
echo ""
echo "  Brainstorm design for an issue:"
echo "    /brainstorm-issue <number>"
echo ""
echo "  Mark design as complete:"
echo "    /update-issue <number> --remove-label \"needs-design\""
echo ""
echo "  Flag another issue for design:"
echo "    /update-issue <number> --add-label \"needs-design\""
echo ""
echo "  View full issue details:"
if [ "$ISSUE_SOURCE" = "file" ]; then
  echo "    cat \"${ISSUE_DIR_PATH}/<number>.md\""
else
  echo "    gh issue view <number>"
fi
echo ""
echo "═══════════════════════════════════════════════════════════════"
```

## Design Workflow

```
┌─────────────────┐
│  Issue Created  │
│  or Identified  │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Flag for       │
│  Design Work    │
│  (needs-design) │
└────────┬────────┘
         │
         ▼
┌─────────────────┐
│  Review Issues  │◄──────────────────┐
│/list-needs-design                   │
└────────┬────────┘                   │
         │                            │
    ┌────┴────┐                       │
    │         │                       │
    ▼         ▼                       │
┌───────┐ ┌───────────┐              │
│Brainstorm│ │Skip/Defer│              │
└───┬───┘ └─────┬─────┘              │
    │           │                     │
    ▼           │                     │
┌───────────┐   │                     │
│Design     │   │                     │
│Complete   │   │                     │
└───┬───────┘   │                     │
    │           │                     │
    ▼           │                     │
┌───────────┐   │                     │
│Remove     │   │                     │
│Label      │   │                     │
└───┬───────┘   │                     │
    │           └─────────────────────┘
    ▼
┌─────────────────┐
│  Ready for      │
│  Implementation │
└─────────────────┘
```

## See Also

- `/brainstorm-issue` - Use AI to brainstorm design for an issue; on a feature issue with the optional `nlyu-pm` plugin installed, it offers nlyu-pm's scout, prototype and PRD stages instead and files the PRD's requirements as implementation issues (`docs/NLYU-PM.md`)
- `/list-needs-feedback` - List issues needing feedback
- `/list-proposals` - List AI-generated proposals awaiting approval
- `/fix` - Autonomous issue resolution
