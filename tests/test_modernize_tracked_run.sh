#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_modernize_tracked_run.sh — /modernize hands its phases to the swarm (#493,
# a sub-task of #483).
#
# With autocoder present, /modernize files the plan's phases with modernize-file-plan.sh
# and stops; the fix-loop swarm works them. Without it, the single-session protocol runs.
# This checks both copies of the command (Claude and Antigravity):
#   - the old dispatcher and polling loop are gone (no gh issue create, tmux send-keys,
#     cmux send, sleep 180);
#   - the detection block picks the tracked run exactly when issue-fns.sh is found;
#   - the filer is called the way it accepts (a dry run against a sample plan);
#   - modernize's forked history script is deleted and nothing points at it;
#   - every script either copy names exists in plugins/autocoder/scripts/.
# The dry run touches no tracker; it still runs in a private temp repo with its own
# .autocoder.json (file backend), so nothing here can reach a real tracker.

set -uo pipefail

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
CLAUDE="$ROOT/plugins/modernize/commands/modernize.md"
AGY="$ROOT/.agent/workflows/modernize.md"

check() {  # check <name> <command...>
  local name="$1"; shift
  if "$@"; then echo "PASS: $name"; PASS=$((PASS + 1)); else echo "FAIL: $name"; FAIL=$((FAIL + 1)); fi
}
absent() { ! grep -qF -- "$2" "$1"; }
present() { grep -qF -- "$2" "$1"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# The detection block: the bash fence that assigns AUTOCODER_SCRIPTS.
detect_block() {
  awk '/^```bash/{inb=1; buf=""; next} /^```/{ if (inb && buf ~ /AUTOCODER_SCRIPTS=\$\(/) { printf "%s", buf; exit } inb=0; next } inb{buf=buf $0 "\n"}' "$1"
}

# Run a copy's detection block in a scratch directory; print MODE and AUTOCODER_SCRIPTS.
run_detect() {  # run_detect <command file> <dir>
  local block; block=$(detect_block "$1")
  ( cd "$2" && HOME="$TMP/home" bash -c "$block"'
      printf "MODE=%s\nAUTOCODER_SCRIPTS=%s\nPLAN_FILE=%s\n" "$MODE" "$AUTOCODER_SCRIPTS" "${PLAN_FILE:-}"' 2>/dev/null )
}
mkdir -p "$TMP/home"

for f in "$CLAUDE" "$AGY"; do
  n=$(basename "$(dirname "$(dirname "$f")")")/$(basename "$(dirname "$f")")
  for old in 'gh issue create' 'tmux send-keys' 'cmux send' 'sleep 180'; do
    check "$n: no '$old' left" absent "$f" "$old"
  done
  check "$n: files the plan with modernize-file-plan.sh --plan" present "$f" 'modernize-file-plan.sh" --plan "$PLAN_FILE"'
  check "$n: previews with --dry-run first" present "$f" '--plan "$PLAN_FILE" --dry-run'
  check "$n: logs through autocoder's append-to-history.sh --backend auto" present "$f" 'append-to-history.sh" --backend auto'
  check "$n: has a detection block" test -n "$(detect_block "$f")"

  # No autocoder anywhere: the single-session fallback.
  mkdir -p "$TMP/bare" && rm -rf "${TMP:?}/bare/"*
  out=$(run_detect "$f" "$TMP/bare")
  check "$n: without issue-fns.sh the fallback runs" grep -qx 'MODE=single-session' <<< "$out"

  # Autocoder's scripts in the checkout: a tracked run, pointed at them.
  W="$TMP/with"; rm -rf "$W"; mkdir -p "$W/plugins/autocoder/scripts" "$W/docs"
  : > "$W/plugins/autocoder/scripts/issue-fns.sh"; : > "$W/plugins/autocoder/scripts/fix-loop-gate.sh"
  : > "$W/docs/modernization-plan.md"
  out=$(run_detect "$f" "$W")
  check "$n: with issue-fns.sh it is a tracked run" grep -qx 'MODE=tracked' <<< "$out"
  check "$n: AUTOCODER_SCRIPTS names the scripts found" grep -qx "AUTOCODER_SCRIPTS=$W/plugins/autocoder/scripts" <<< "$out"
  check "$n: finds Antigravity's docs/modernization-plan.md" grep -qx 'PLAN_FILE=docs/modernization-plan.md' <<< "$out"

  # issue-fns.sh alone is not enough: the block wants a complete scripts tree.
  rm -f "$W/plugins/autocoder/scripts/fix-loop-gate.sh"
  out=$(run_detect "$f" "$W")
  check "$n: a partial scripts tree falls back" grep -qx 'MODE=single-session' <<< "$out"

  # Every script the command names is one of autocoder's.
  for s in $(grep -oE '[A-Za-z0-9_.-]+\.sh\b' "$f" | sort -u); do
    check "$n: named script $s exists in plugins/autocoder/scripts" test -f "$SCRIPTS/$s"
  done
done

# The forked history script is gone and nothing in modernize points at it.
check "plugins/modernize/scripts/append-to-history.sh is deleted" test ! -e "$ROOT/plugins/modernize/scripts/append-to-history.sh"
REFS=$(cd "$ROOT" && grep -rlF 'plugins/modernize/scripts/append-to-history.sh' \
  plugins/modernize plugins/autocoder .agent/workflows .agent/rules .agent/scripts \
  codex-plugins skills .pi .factory .factory-plugin scripts 2>/dev/null)
check "no modernize or plugin file references the deleted script${REFS:+ (found: $(echo $REFS))}" test -z "$REFS"
check "adr-lifecycle.md logs through autocoder's writer" \
  present "$ROOT/plugins/modernize/protocols/adr-lifecycle.md" 'append-to-history.sh" --backend auto'
check "adr-lifecycle.md has no ./scripts/append-to-history.sh call left" \
  absent "$ROOT/plugins/modernize/protocols/adr-lifecycle.md" './scripts/append-to-history.sh "'

# The filer accepts the call /modernize makes: a dry run against a sample plan, in a
# private repo with its own file-backend config. --dry-run calls no issue verb.
R="$TMP/repo"; mkdir -p "$R/issues"
git -C "$R" init -q 2>/dev/null
printf '{"issueSource":"file","issueDir":"%s"}\n' "$R/issues" > "$R/.autocoder.json"
cat > "$R/PLAN.md" <<'EOF'
# Plan

## Phase Breakdown

### Phase 0: Discovery
Lead: architect

#### Exit criteria
- Baseline recorded

### Phase 1: Security remediation
Lead: security

#### Exit criteria
- Zero CRITICAL vulnerabilities
EOF
DRY=$(cd "$R" && ISSUE_SOURCE=file ISSUE_DIR_PATH="$R/issues" "$SCRIPTS/modernize-file-plan.sh" --plan "$R/PLAN.md" --dry-run 2>&1); rc=$?
check "the documented dry run exits 0 (got $rc)" test "$rc" -eq 0
check "the dry run would file both phases" test "$(grep -cE '^phase-[01]	-	would-create' <<< "$DRY")" -eq 2
check "the dry run filed nothing" test -z "$(find "$R/issues" -type f 2>/dev/null)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
