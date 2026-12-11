---
model: haiku
---
<!--
Phase 3 fix-loop token-efficiency (spec §5.3, §10 Phase 3, §7.1.1 verified
2026-05-21). Haiku gate; fix work dispatched to Sonnet/Opus via Task `model=`.

`model:` frontmatter convention verified 2026-05-21 against the official
Claude Code slash-commands docs (code.claude.com/docs/en/slash-commands —
"Frontmatter reference") and the bundled plugin-dev `command-development`
skill: valid values are the short aliases `haiku`, `sonnet`, `opus`, or
`inherit`. Dated model IDs like `claude-haiku-4-5-20251001` are NOT a
documented value here. The Task-tool `model="haiku"` call inside the body
is the actually-load-bearing routing path (§7.1.1); this frontmatter is a
belt-and-braces pin for the slash-command invocation itself.

First repo command using `model:` frontmatter. Opt in via `LOOP_MODEL_SPLIT=1`.
See docs/notes/2026-05-21-frontmatter-model-convention.md.
-->

# Fix-Loop Dispatch (Haiku gate, Sonnet/Opus worker)

Pre-LLM gate; triage on Haiku, fix/enhance dispatched to stronger model.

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
# The plan is private to this worktree (#574): work-plan.sh resolves its path.
WORK_JSON="$(bash "$SCRIPT_DIR/work-plan.sh" path)"; export AUTOCODER_WORK_JSON="$WORK_JSON"
bash "$SCRIPT_DIR/fix-loop-gate.sh"; GATE_RC=$?
# A plan written for another worktree (one AUTOCODER_WORK_JSON shared by two) is
# refused with a named reason; re-plan once, then treat it as a config error.
if [ "$GATE_RC" -eq 0 ] && ! bash "$SCRIPT_DIR/work-plan.sh" check; then
  bash "$SCRIPT_DIR/fix-loop-gate.sh"; GATE_RC=$?
  if [ "$GATE_RC" -eq 0 ] && ! bash "$SCRIPT_DIR/work-plan.sh" check; then GATE_RC=2; fi
fi
```

Branch on `$GATE_RC`:

- **1 (idle):** emit `IDLE_NO_WORK_AVAILABLE` and stop.
- **2 (config error):** emit `GATE_DISPATCH_CONFIG_ERROR` and stop.
- **0 (work):** `PHASE=$(jq -r .phase "$WORK_JSON")` then act.

### phase = `triage`

Run on Haiku here. For each `N` in `.issues[]`: `issue_get N`, apply matrix, then:

```bash
issue_update N --add-label "<P0|P1|P2|P3>"
issue_comment N --body "Triage: <priority> — <one-line rationale>"
```

| Indicator | P0 | P1 | P2 | P3 |
|---|---|---|---|---|
| Impact | Down | Major | Partial | Minimal |
| Scope | All | Many | Some | Few |
| Workaround | None | Hard | Yes | Easy |
| Data risk | Loss | Possible | Unlikely | None |
| Security | Exploit | Vuln | Potential | None |
| Keywords | crash/down/urgent/security | broken/fails/blocking | issue/bug | minor/cosmetic |

Do not load `/autocoder:fix`. Stop after all triaged.

### phase = `fix` or `enhance`

Dispatch via Task tool (NOT Skill — Skill inherits Haiku):

```bash
ISSUE=$(jq -r .issue "$WORK_JSON")
LABELS=$(jq -r '.labels // [] | join(",")' "$WORK_JSON")
```

Worker model (§10 escalation matrix): `$LABELS` contains `P0` → `opus`; else `sonnet`.

```
Use the Task tool with:
  model: <opus|sonnet>
  prompt: |
    You are the autocoder fix-worker for issue #<ISSUE>.
    Load and execute `/autocoder:fix <ISSUE>` via the Skill tool.
    Gate (Haiku) already classified phase=<fix|enhance>; do not re-triage.
    Complete the full skill chain (systematic-debugging → TDD →
    verification → finishing-a-development-branch). Report branch
    name and commit SHA in your final message.
```

Subagent runs in its own conversation/model; Haiku stops after dispatch (§7.1.1).
