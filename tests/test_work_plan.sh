#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_work_plan.sh — pins #574: the fix-loop gate's work plan is private to
# the worktree. Two worktrees' gates never read each other's plan, a plan written
# for another worktree is refused with a named reason, and AUTOCODER_WORK_JSON
# still overrides the path.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
WP="$SCRIPT_DIR/work-plan.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'git -C "$TMP/a" worktree prune 2>/dev/null; rm -rf "$TMP"' EXIT
A="$TMP/a"; B="$TMP/b"
mkdir -p "$A" && cd "$A" || exit 1
git init -q
git config user.email t@example.com && git config user.name T
echo base > README.md && git add README.md && git commit -q -m base
git branch -M master
git worktree add -q --detach "$B" master
A="$(cd "$A" && pwd -P)"; B="$(cd "$B" && pwd -P)"

unset AUTOCODER_WORK_JSON CLAUDE_CODE_SESSION_ID AUTOCODER_NEXT_FIX_FILE
export ISSUE_SOURCE=file
export ISSUE_DIR_PATH="$TMP/issues"   # one tracker, shared by both worktrees
mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
add_issue() {  # add_issue <num> <labels>
  cat > "$ISSUE_DIR_PATH/open/$(printf '%03d' "$1").md" <<MD
---
number: $1
title: Issue $1
labels: [$2]
status: open
---
Body.
MD
}

# ── 1. Each worktree resolves its own path, inside its own git dir ──────────
PA="$(cd "$A" && bash "$WP" path)"; PB="$(cd "$B" && bash "$WP" path)"
assert_eq "worktree A's plan is in A's git dir" "$(cd "$A" && git rev-parse --absolute-git-dir)/autocoder-work.json" "$PA"
assert_eq "worktree B's plan is in B's git dir" "$(cd "$B" && git rev-parse --absolute-git-dir)/autocoder-work.json" "$PB"
[ "$PA" != "$PB" ] && ok "the two worktrees' plan paths differ" || bad "both worktrees resolve $PA"
case "$PA$PB" in */tmp/autocoder-work.json*) bad "a default path is the shared /tmp file" ;; *) ok "no default path is the shared /tmp file" ;; esac

# ── 2. Two gates, two worktrees, state never cleared: each sees only its own ─
add_issue 5 "P1"; add_issue 6 "P2"
(cd "$A" && bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null); assert_eq "gate in A claims" "0" "$?"
(cd "$B" && bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null); assert_eq "gate in B claims" "0" "$?"
assert_eq "A's plan names #5" "5" "$(jq -r .issue "$PA")"
assert_eq "B's plan names #6 (not A's #5)" "6" "$(jq -r .issue "$PB")"
assert_eq "A's plan records worktree A" "$A" "$(jq -r .worktree "$PA")"
assert_eq "B's plan records worktree B" "$B" "$(jq -r .worktree "$PB")"
(cd "$A" && bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null)
assert_eq "A's next tick still plans its own #5 after B's tick" "5" "$(jq -r .issue "$PA")"
(cd "$A" && bash "$WP" check) && ok "A accepts its own plan" || bad "A refused its own plan"
(cd "$B" && bash "$WP" check) && ok "B accepts its own plan" || bad "B refused its own plan"

# ── 3. A plan written for another worktree is refused, with a named reason ──
ERR="$(cd "$B" && bash "$WP" check "$PA" 2>&1)"; RC=$?
assert_eq "B refuses A's plan with exit 3" "3" "$RC"
case "$ERR" in *"written for worktree $A"*"($B)"*) ok "the refusal names both worktrees" ;; *) bad "refusal reason: $ERR" ;; esac
echo '{"phase":"fix","issue":9}' > "$TMP/legacy.json"
(cd "$B" && bash "$WP" check "$TMP/legacy.json") && ok "a plan naming no worktree is accepted" || bad "a plan with no worktree was refused"
echo 'not json' > "$TMP/bad.json"
(cd "$B" && bash "$WP" check "$TMP/bad.json" 2>/dev/null); assert_eq "an unreadable plan exits 1" "1" "$?"

# ── 4. The override still wins, for the path and for the gate's write ──────
OV="$TMP/override.json"
assert_eq "path honours AUTOCODER_WORK_JSON" "$OV" "$(cd "$A" && AUTOCODER_WORK_JSON="$OV" bash "$WP" path)"
(cd "$A" && AUTOCODER_WORK_JSON="$OV" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>/dev/null)
assert_eq "the gate writes to the override" "5" "$(jq -r .issue "$OV" 2>/dev/null)"
assert_eq "...naming its worktree" "$A" "$(jq -r .worktree "$OV" 2>/dev/null)"

# ── 5. A failed write leaves the old plan whole and no temp file behind ─────
before="$(cat "$PA")"
(cd "$A" && echo 'not json' | bash "$WP" write 2>/dev/null); assert_eq "a bad plan is not written" "1" "$?"
assert_eq "the previous plan is intact" "$before" "$(cat "$PA")"
left="$(ls "$(dirname "$PA")" | grep -c '^autocoder-work\.json\.')"
assert_eq "no temp files are left beside the plan" "0" "$left"

# ── 6. The shell loop hands its sessions the resolved, per-worktree path ───
grep -q 'AUTOCODER_WORK_JSON="$(bash "$SCRIPT_DIR/work-plan.sh" path)"' "$SCRIPT_DIR/claude-worker-loop.sh" \
  && grep -q '^export AUTOCODER_WORK_JSON$' "$SCRIPT_DIR/claude-worker-loop.sh" \
  && ok "claude-worker-loop.sh exports the resolved plan path" \
  || bad "claude-worker-loop.sh does not export the work-plan.sh path"
assert_eq "the plan is readable like a plain redirect's (0644)" "644" "$(stat -c %a "$PA" 2>/dev/null || stat -f %Lp "$PA")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
