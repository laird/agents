#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_fix_loop_idle.sh — verify Goal #2: zero-cost idle preflight.
# When .issues/open/ is empty, fix-loop-gate.sh should exit 1 (idle) and
# NOT write a work-plan file, so the outer loop never invokes /fix.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"

assert_eq() {
  local label="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    echo "PASS: $label"; PASS=$((PASS + 1))
  else
    echo "FAIL: $label — want '$want', got '$got'"; FAIL=$((FAIL + 1))
  fi
}

TMP=$(mktemp -d)
trap "rm -rf $TMP" EXIT
MAIN="$TMP/main"
mkdir -p "$MAIN"
cd "$MAIN"
git init --quiet
git config user.email test@example.com
git config user.name "Test"
echo "test" > README.md
git add README.md
git commit --quiet -m "initial"

mkdir -p "$MAIN/.issues/open" "$MAIN/.issues/working" "$MAIN/.issues/blocked" "$MAIN/.issues/closed"
cat > "$MAIN/.autocoder.json" <<EOF
{"issueSource": "file", "issueDir": "$MAIN/.issues"}
EOF

# ── Test 1: any-claimable exits 1 on empty open/ (no python spawn cost test
#           — we just verify the exit code, since that's what the gate uses) ─
cd "$MAIN"
bash -c "source $SCRIPT_DIR/issue-fns.sh && issue_any_claimable" 2>/dev/null
RC=$?
assert_eq "any-claimable exit code on empty open/" "1" "$RC"

# ── Test 2: fix-loop-gate.sh exits 1 on empty open/ ──────────────────────
WORK_JSON="$TMP/work.json"
rm -f "$WORK_JSON"
AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null
GATE_RC=$?
assert_eq "fix-loop-gate exit code on empty open/" "1" "$GATE_RC"
if [ ! -f "$WORK_JSON" ]; then
  echo "PASS: gate did NOT write work-plan JSON (no LLM dispatch)"; PASS=$((PASS + 1))
else
  echo "FAIL: gate wrote work-plan JSON despite empty queue"; FAIL=$((FAIL + 1))
fi

# ── Test 3: with claimable work, gate exits 0 and writes work plan ───────
cat > "$MAIN/.issues/open/001.md" <<EOF
---
number: 1
title: Real work
priority: P1
labels: [bug, P1]
status: open
---
Body.
EOF
rm -f "$WORK_JSON"
AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null
GATE_RC=$?
assert_eq "fix-loop-gate exit code when work exists" "0" "$GATE_RC"
if [ -f "$WORK_JSON" ]; then
  echo "PASS: gate wrote work-plan JSON when work exists"; PASS=$((PASS + 1))
  # Confirm the issue moved to working/ (claim succeeded)
  if [ -f "$MAIN/.issues/working/001.md" ]; then
    echo "PASS: gate claimed the issue (working/001.md exists)"; PASS=$((PASS + 1))
  else
    echo "FAIL: gate did not claim — issue not in working/"; FAIL=$((FAIL + 1))
  fi
else
  echo "FAIL: gate didn't write work-plan JSON"; FAIL=$((FAIL + 1))
fi

echo ""
# ── No issue source configured: exit 2, a configuration error, not idle (#667) ─
NOSRC="$TMP/nosrc"
mkdir -p "$NOSRC/.issues/open"
cd "$NOSRC" || exit 1
git init --quiet
rm -f "$WORK_JSON"
ERR=$(env -u ISSUE_SOURCE -u ISSUE_BACKEND AUTOCODER_WORK_JSON="$WORK_JSON" \
  bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>&1 >/dev/null </dev/null)
assert_eq "gate exit code with no issue source" "2" "$?"
assert_eq "the gate says why, once" "1" "$(printf '%s\n' "$ERR" | grep -c 'No issue source configured')"
[ -f "$WORK_JSON" ]; assert_eq "no work plan is written" "1" "$?"

# With a terminal attached the gate must still exit 2, never stop at a prompt.
TTY_RC=$(env -u ISSUE_SOURCE -u ISSUE_BACKEND AUTOCODER_WORK_JSON="$WORK_JSON" \
  python3 - "$SCRIPT_DIR/fix-loop-gate.sh" <<'PY_TTY'
import os, pty, subprocess, sys
_, tty = pty.openpty()
p = subprocess.Popen(["bash", sys.argv[1]], stdin=tty, stdout=tty, stderr=subprocess.DEVNULL)
try:
    print(p.wait(timeout=10))
except subprocess.TimeoutExpired:
    p.kill()
    print("hung")
PY_TTY
)
assert_eq "gate exit code with no issue source, on a terminal" "2" "$TTY_RC"
[ -e "$NOSRC/.autocoder.json" ]; assert_eq "the gate writes no config" "1" "$?"

# An ISSUE_SOURCE in the environment is still a configured source: empty queue, idle.
env ISSUE_SOURCE=file ISSUE_DIR_PATH="$NOSRC/.issues" AUTOCODER_WORK_JSON="$WORK_JSON" \
  bash "$SCRIPT_DIR/fix-loop-gate.sh" >/dev/null 2>&1 </dev/null
assert_eq "gate exit code with ISSUE_SOURCE only in the environment" "1" "$?"
cd "$MAIN" || exit 1

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
