#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_promote.sh — promote.sh moves an environment branch only to a commit that
# carries proof of a full-regression pass (the sentinel's green tip, the previous
# environment's tip, or a recorded tree pass), runs the environment's own test first,
# refuses rollbacks without --allow-rollback, and the sentinel auto-promotes auto:true
# environments after a green tick. Hermetic: the test_main_sentinel.sh fixture plus an
# .autocoder.json with staging → uat → prod; the regression gate fails iff BROKEN exists,
# prod's own test fails iff E2E_BROKEN exists, and origin counts every push it receives.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROMOTE="$ROOT/plugins/autocoder/scripts/promote.sh"
SENTINEL="$ROOT/plugins/autocoder/scripts/main-sentinel.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
unset ISSUE_BACKEND

# fixture <name> [staging-auto:true|false]
fixture() {
  local d="$TMP/$1" auto="${2:-false}"
  mkdir -p "$d/tmp" "$d/.issues/open" "$d/.issues/working" "$d/.issues/blocked" "$d/.issues/closed"
  echo 100 > "$d/.issues/.seq"
  git init -q --bare "$d/origin.git"
  git clone -q "$d/origin.git" "$d/repo" 2>/dev/null
  REPO="$d/repo"; ORIGIN="$d/origin.git"; ISSUES="$d/.issues"; RUNS="$d/runs"; E2E_RUNS="$d/e2e-runs"; PUSHES="$d/pushes"
  : > "$RUNS"; : > "$E2E_RUNS"; : > "$PUSHES"
  cat > "$ORIGIN/hooks/post-receive" <<EOF
#!/bin/sh
while read old new ref; do echo "\$ref \$new" >> "$PUSHES"; done
EOF
  chmod +x "$ORIGIN/hooks/post-receive"
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name T
  git -C "$REPO" checkout -q -b main
  echo base > "$REPO/README.md"
  cat > "$REPO/.autocoder.json" <<EOF
{
  "environments": [
    {"name": "staging", "ref": "env/staging", "requires": "green", "auto": $auto},
    {"name": "uat",     "ref": "env/uat",     "requires": "staging"},
    {"name": "prod",    "ref": "env/prod",    "requires": "uat", "test": "echo e2e >> $E2E_RUNS; test ! -e E2E_BROKEN"}
  ]
}
EOF
  git -C "$REPO" add -A && git -C "$REPO" commit -qm "base" && git -C "$REPO" push -q -u origin main 2>/dev/null
  TEST_CMD="echo run >> $RUNS; test ! -e BROKEN"
  export ISSUE_SOURCE=file ISSUE_DIR_PATH="$ISSUES"
  export AUTOCODER_GATE_CACHE_DIR="$d/gate-cache" AUTOCODER_SENTINEL_STATE_DIR="$d/state" AUTOCODER_TMP="$d/tmp"
}
sentinel() { bash "$SENTINEL" --repo "$REPO" --test-cmd "$TEST_CMD" "$@"; }
promote()  { bash "$PROMOTE"  --repo "$REPO" --test-cmd "$TEST_CMD" "$@"; }
e2e_runs() { wc -l < "$E2E_RUNS"; }
pushes_to() { grep -c "^refs/heads/$1 " "$PUSHES"; }
origin_sha() { git -C "$ORIGIN" rev-parse -q --verify "refs/heads/$1" 2>/dev/null; }
commit_on_main() { echo "$1" > "$REPO/$1"; git -C "$REPO" add -A; git -C "$REPO" commit -qm "$2"; git -C "$REPO" push -q origin main 2>/dev/null; }

echo "── 1. no green ref yet ──"
fixture pipeline
OUT=$(promote --to staging); RC=$?
check "exit 2" '[ "$RC" -eq 2 ]'
check "env/staging absent" '[ -z "$(origin_sha env/staging)" ]'
check "reason names the missing green ref" 'grep -q "main-green does not exist" <<< "$OUT"'

echo "── 2. first green tick, then promote staging ──"
sentinel >/dev/null
BASE=$(origin_sha main)
check "sentinel recorded main-green" '[ "$(origin_sha main-green)" = "$BASE" ]'
OUT=$(promote --to staging); RC=$?
check "exit 0" '[ "$RC" -eq 0 ]'
check "env/staging == origin/main-green" '[ "$(origin_sha env/staging)" = "$BASE" ]'
check "prints ✅ staging → sha" 'grep -q "✅ staging → ${BASE:0:7}" <<< "$OUT"'
check "exactly one push to env/staging" '[ "$(pushes_to env/staging)" -eq 1 ]'
check "HISTORY.md got a line" 'grep -q "Promoted staging to ${BASE:0:7}" "$REPO/docs/HISTORY.md"'
OUT=$(promote --to staging); RC=$?
check "second call: exit 0, says already there" '[ "$RC" -eq 0 ] && grep -q "already at ${BASE:0:7}" <<< "$OUT"'
check "second call pushed nothing" '[ "$(pushes_to env/staging)" -eq 1 ]'

echo "── 3. a main tip the sentinel has not gated is not proof ──"
commit_on_main f2 "add f2"
UNGATED=$(origin_sha main)
OUT=$(promote --to staging --commit origin/main); RC=$?
check "staging --commit origin/main: exit 2" '[ "$RC" -eq 2 ]'
check "env/staging unmoved" '[ "$(origin_sha env/staging)" = "$BASE" ]'
check "reason names the missing proof" 'grep -q "no recorded full-regression pass" <<< "$OUT"'
OUT=$(promote --to uat --commit origin/main); RC=$?
check "uat --commit origin/main: exit 2" '[ "$RC" -eq 2 ]'
check "env/uat absent" '[ -z "$(origin_sha env/uat)" ]'
sentinel >/dev/null
check "setup: sentinel greened the new tip" '[ "$(origin_sha main-green)" = "$UNGATED" ]'
OUT=$(promote --to uat --commit origin/main-green); RC=$?
check "a green tip staging has not absorbed cannot skip to uat: exit 2" '[ "$RC" -eq 2 ]'
check "reason says it has never been on staging" 'grep -q "has never been on origin/env/staging" <<< "$OUT"'
check "env/uat still absent" '[ -z "$(origin_sha env/uat)" ]'
OUT=$(promote --to uat); RC=$?
check "uat with the default commit (staging tip): exit 0" '[ "$RC" -eq 0 ]'
check "env/uat == env/staging" '[ "$(origin_sha env/uat)" = "$BASE" ]'
check "proof line says tip of origin/env/staging" 'grep -q "tip of origin/env/staging" <<< "$OUT"'
promote --to staging >/dev/null
check "setup: staging advanced to the green tip" '[ "$(origin_sha env/staging)" = "$UNGATED" ]'
OUT=$(promote --to uat --commit "$BASE"); RC=$?
check "an older green commit staging already contains is still promotable (already there)" '[ "$RC" -eq 0 ]'

echo "── 4. prod runs its own test on the candidate tree ──"
echo broken > "$REPO/E2E_BROKEN"
commit_on_main f3 "add f3 with E2E_BROKEN"
X=$(origin_sha main)
sentinel >/dev/null
promote --to staging >/dev/null; promote --to uat >/dev/null
check "setup: env/uat is at the E2E_BROKEN commit" '[ "$(origin_sha env/uat)" = "$X" ]'
OUT=$(promote --to prod); RC=$?
check "prod refused: exit 2" '[ "$RC" -eq 2 ]'
check "env/prod absent" '[ -z "$(origin_sha env/prod)" ]'
check "the e2e test ran once" '[ "$(e2e_runs)" -eq 1 ]'
check "reason names the failing test" 'grep -q "E2E_BROKEN.*failed on ${X:0:7}" <<< "$OUT"'
check "no throwaway worktree left behind" '[ "$(git -C "$REPO" worktree list | wc -l)" -eq 1 ]'
git -C "$REPO" rm -q E2E_BROKEN
commit_on_main f4 "fix e2e"
Y=$(origin_sha main)
sentinel >/dev/null
promote --to staging >/dev/null; promote --to uat >/dev/null
OUT=$(promote --to prod --dry-run); RC=$?
check "dry-run: exit 0, runs the test, moves nothing" '[ "$RC" -eq 0 ] && [ "$(e2e_runs)" -eq 2 ] && [ -z "$(origin_sha env/prod)" ] && grep -q "dry-run: would move prod" <<< "$OUT"'
OUT=$(promote --to prod); RC=$?
check "prod promoted: exit 0" '[ "$RC" -eq 0 ]'
check "env/prod == Y" '[ "$(origin_sha env/prod)" = "$Y" ]'
check "same tree: the test did not run again" '[ "$(e2e_runs)" -eq 2 ]'
OUT=$(promote --to prod); RC=$?
check "repeat: already there, no run, no push" '[ "$RC" -eq 0 ] && [ "$(e2e_runs)" -eq 2 ] && [ "$(pushes_to env/prod)" -eq 1 ]'

echo "── 5. a red main tip is never promotable ──"
echo broken > "$REPO/BROKEN"
commit_on_main f5 "break the build"
RED=$(origin_sha main)
sentinel >/dev/null
OUT=$(promote --to staging --commit "$RED"); RC=$?
check "exit 2" '[ "$RC" -eq 2 ]'
check "env/staging stays at Y" '[ "$(origin_sha env/staging)" = "$Y" ]'
OUT=$(promote --to staging); RC=$?
check "default commit (the sentinel's revert) promotes" '[ "$RC" -eq 0 ] && [ "$(origin_sha env/staging)" = "$(origin_sha main-green)" ] && [ "$(origin_sha env/staging)" != "$RED" ]'
GREEN_NOW=$(origin_sha main-green)

echo "── 6. rollback needs --allow-rollback ──"
OUT=$(promote --to staging --commit "$X"); RC=$?
check "older green commit without the flag: exit 2" '[ "$RC" -eq 2 ]'
check "env/staging unmoved" '[ "$(origin_sha env/staging)" = "$GREEN_NOW" ]'
check "reason says not a fast-forward" 'grep -q "not a fast-forward" <<< "$OUT"'
OUT=$(promote --to staging --commit "$X" --allow-rollback); RC=$?
check "with the flag: exit 0" '[ "$RC" -eq 0 ]'
check "env/staging == X" '[ "$(origin_sha env/staging)" = "$X" ]'
check "prints rolled back" 'grep -q "🔄 staging rolled back → ${X:0:7}" <<< "$OUT"'
check "proof was the recorded tree pass" 'grep -q "recorded full-regression pass" <<< "$OUT"'

echo "── 8. --list and --dry-run ──"
BEFORE=$(wc -l < "$PUSHES")
OUT=$(promote --list); RC=$?
check "--list exits 0" '[ "$RC" -eq 0 ]'
check "names all three environments with their tips" 'grep -q "^staging .*${X:0:7}" <<< "$OUT" && grep -q "^uat .*${Y:0:7}" <<< "$OUT" && grep -q "^prod .*${Y:0:7}" <<< "$OUT"'
check "staging shows the green tip as promotable" 'grep "^staging" <<< "$OUT" | grep -q "${GREEN_NOW:0:7}"'
check "uat shows staging's tip as a rollback" 'grep "^uat" <<< "$OUT" | grep -q "${X:0:7} (needs --allow-rollback)"'
check "prod names its extra test" 'grep "^prod" <<< "$OUT" | grep -q "after .echo e2e"'
OUT=$(promote --to staging --dry-run); RC=$?
check "--dry-run exits 0 and prints the decision" '[ "$RC" -eq 0 ] && grep -q "dry-run: would move staging" <<< "$OUT"'
check "nothing was pushed" '[ "$(wc -l < "$PUSHES")" -eq "$BEFORE" ] && [ "$(origin_sha env/staging)" = "$X" ]'

echo "── 7. auto:true follows the sentinel ──"
fixture auto true
OUT=$(sentinel); RC=$?
check "green tick exits 0" '[ "$RC" -eq 0 ]'
check "env/staging moved by itself" '[ "$(origin_sha env/staging)" = "$(origin_sha main-green)" ]'
check "env/uat did not" '[ -z "$(origin_sha env/uat)" ]'
check "tick output carries the promotion line" 'grep -q "✅ staging → " <<< "$OUT"'
OUT=$(sentinel); RC=$?
check "idle tick: no promotion attempt" '[ "$RC" -eq 0 ] && [ "$(pushes_to env/staging)" -eq 1 ]'
echo broken > "$REPO/BROKEN"
commit_on_main f6 "break the build"
RED=$(origin_sha main)
OUT=$(sentinel --auto-revert); RC=$?
check "repaired tick exits 0" '[ "$RC" -eq 0 ]'
check "env/staging followed the revert, not the red tip" '[ "$(origin_sha env/staging)" = "$(origin_sha main-green)" ] && [ "$(origin_sha env/staging)" != "$RED" ]'

echo "── 10. the green ref follows the integration branch ──"
OUT=$(promote --to staging --integration master); RC=$?
check "--integration master looks for origin/master-green" '[ "$RC" -eq 2 ] && grep -q "master-green does not exist" <<< "$OUT"'
OUT=$(AUTOCODER_GREEN_REF=proof promote --to staging); RC=$?
check "AUTOCODER_GREEN_REF overrides the default" '[ "$RC" -eq 2 ] && grep -q "origin/proof does not exist" <<< "$OUT"'
OUT=$(AUTOCODER_GREEN_REF=proof promote --to staging --green-ref main-green); RC=$?
check "--green-ref overrides both" '[ "$RC" -eq 0 ] && grep -q "already at" <<< "$OUT"'

echo "── 11. a failed history entry warns and never fails the promotion (#726) ──"
fixture history
sentinel >/dev/null
BASE=$(origin_sha main)
cp -r "$ROOT/plugins/autocoder/scripts" "$TMP/scripts"
# hist_stub <body>: promote.sh runs from a copy whose append-to-history.sh is <body>.
hist_stub() { printf '#!/bin/bash\n%s\n' "$1" > "$TMP/scripts/append-to-history.sh"; }
stubbed() { bash "$TMP/scripts/promote.sh" --repo "$REPO" --test-cmd "$TEST_CMD" "$@"; }
hist_stub 'echo "Could not look up the log:" >&2; echo "gh: HTTP 401" >&2; exit 1'
OUT=$(stubbed --to staging 2>"$TMP/err"); RC=$?
check "staging still promoted: exit 0" '[ "$RC" -eq 0 ] && [ "$(origin_sha env/staging)" = "$BASE" ] && grep -q "✅ staging → ${BASE:0:7}" <<< "$OUT"'
check "one warning line, on stderr" '[ "$(wc -l < "$TMP/err")" -eq 1 ] && [ "$(wc -l <<< "$OUT")" -eq 1 ]'
check "it names the environment and every line the script said" 'grep -q "staging .*Could not look up the log: gh: HTTP 401" "$TMP/err"'
hist_stub 'exit 1'
stubbed --to uat >/dev/null 2>"$TMP/err"; RC=$?
check "a script that fails silently still gets a warning naming uat" '[ "$RC" -eq 0 ] && [ "$(wc -l < "$TMP/err")" -eq 1 ] && grep -q "uat .*printed nothing" "$TMP/err"'
hist_stub 'echo "✅ Entry added"'
OUT=$(stubbed --to prod 2>"$TMP/err"); RC=$?
check "a written entry prints nothing extra" '[ "$RC" -eq 0 ] && [ ! -s "$TMP/err" ] && ! grep -qx "✅ Entry added" <<< "$OUT"'
# The real script on the file backend: docs/HISTORY.md is a directory, so the append fails.
fixture unwritable
sentinel >/dev/null
mkdir -p "$REPO/docs/HISTORY.md"
promote --to staging >/dev/null 2>"$TMP/err"; RC=$?
check "an unwritable docs/HISTORY.md: promoted, one warning naming the file" \
  '[ "$RC" -eq 0 ] && [ "$(origin_sha env/staging)" = "$(origin_sha main)" ] && [ "$(wc -l < "$TMP/err")" -eq 1 ] && grep -q "staging .*Could not write the history entry to docs/HISTORY.md" "$TMP/err"'

echo "── 12. a history write that hangs is cut off, and the next environment still moves (#732) ──"
fixture hung true
sed -i.bak 's|"requires": "staging"|"requires": "staging", "auto": true|' "$REPO/.autocoder.json"
git -C "$REPO" push -q origin main:main-green
BASE=$(origin_sha main)
hist_stub 'echo "looking up the log"; sleep 20'
SECONDS=0
AUTOCODER_HISTORY_TIMEOUT=1 stubbed --auto >/dev/null 2>"$TMP/err"; RC=$?; TOOK=$SECONDS
check "both auto environments promoted: exit 0" '[ "$RC" -eq 0 ] && [ "$(origin_sha env/staging)" = "$BASE" ] && [ "$(origin_sha env/uat)" = "$BASE" ]'
check "without waiting for the hung writes (took ${TOOK}s)" '[ "$TOOK" -lt 15 ]'
check "one warning line each, saying it timed out and what the script had said" \
  '[ "$(wc -l < "$TMP/err")" -eq 2 ] && grep -q "staging .*timed out after 1s: looking up the log" "$TMP/err" && grep -q "uat .*timed out after 1s" "$TMP/err"'
# Stock macOS has no timeout: the entry is written with no limit.
mkdir "$TMP/no-timeout"
IFS=: read -r -a DIRS <<< "$PATH"
for d in "${DIRS[@]}"; do
  for f in "$d"/*; do
    case "${f##*/}" in timeout|gtimeout) ;; *) [ -x "$f" ] && [ ! -e "$TMP/no-timeout/${f##*/}" ] && printf '%s\0' "$f" ;; esac
  done
done | xargs -0 sh -c 'd=$1; shift; ln -s "$@" "$d" 2>/dev/null' _ "$TMP/no-timeout"
hist_stub "echo written >> '$TMP/entries'"
PATH="$TMP/no-timeout" stubbed --to prod >/dev/null 2>"$TMP/err"; RC=$?
check "no timeout command: promoted, entry written, no warning" \
  '[ ! -e "$TMP/no-timeout/timeout" ] && [ "$RC" -eq 0 ] && [ "$(origin_sha env/prod)" = "$BASE" ] && [ "$(cat "$TMP/entries")" = written ] && [ ! -s "$TMP/err" ]'

echo "── 9. config errors ──"
OUT=$(promote --to qa 2>&1); RC=$?
check "unknown environment: exit 2" '[ "$RC" -eq 2 ] && grep -q "unknown environment" <<< "$OUT"'
cp "$REPO/.autocoder.json" "$TMP/cfg.bak"
cat > "$REPO/.autocoder.json" <<'EOF'
{"environments": [{"name": "uat", "requires": "staging"}, {"name": "staging", "requires": "green"}]}
EOF
OUT=$(promote --to uat 2>&1); RC=$?
check "requires a later environment: exit 1" '[ "$RC" -eq 1 ] && grep -q "listed before it" <<< "$OUT"'
cat > "$REPO/.autocoder.json" <<'EOF'
{"environments": [{"name": "example-host", "requires": "integration", "deploy": "true"},
                  {"name": "release", "requires": "example-host"},
                  {"name": "staging", "requires": "green"}]}
EOF
OUT=$(promote --list 2>&1); RC=$?
check "deploy-recorded environments (requires integration) are accepted and skipped" \
  '[ "$RC" -eq 0 ] && grep -q "^staging" <<< "$OUT" && ! grep -qE "^(example-host|release) " <<< "$OUT"'
OUT=$(promote --to example-host 2>&1); RC=$?
check "a deploy-recorded environment cannot be promoted to" '[ "$RC" -eq 2 ] && grep -q "unknown environment" <<< "$OUT"'
cat > "$REPO/.autocoder.json" <<'EOF'
{"environments": [{"name": "example-host", "requires": "integration"}, {"name": "release", "requires": "example-host"}]}
EOF
OUT=$(promote --auto 2>&1); RC=$?
check "--auto with only deploy-recorded environments: exit 0, silent (the sentinel's every green tick)" '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'
echo '{}' > "$REPO/.autocoder.json"
OUT=$(promote --to staging 2>&1); RC=$?
check "no environments: exit 1" '[ "$RC" -eq 1 ]'
OUT=$(promote --auto 2>&1); RC=$?
check "--auto with no environments: exit 0, silent" '[ "$RC" -eq 0 ] && [ -z "$OUT" ]'
cp "$TMP/cfg.bak" "$REPO/.autocoder.json"
promote --to 2>/dev/null; RC=$?
check "a flag without a value exits 1" '[ "$RC" -eq 1 ]'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
