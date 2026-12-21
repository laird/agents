#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# The Codex /goal worker prompt and commands/fix.md must agree on how an issue
# is landed (#658). The goal used to land with merge-to-integration.sh straight
# from the worker, skipping /fix's pre-landing review and the merge job's
# working -> merging hand-off. Everything this test compares against is read
# from fix.md, so a change to /fix's landing step fails here until the goal
# follows it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
FIX_MD="$ROOT/plugins/autocoder/commands/fix.md"

TMP=$(mktemp -d)
probe_cache=""
trap 'rm -rf "$TMP"; [ -z "$probe_cache" ] || rm -f "$probe_cache"' EXIT
FAILS=0
fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
pass() { echo "PASS: $*"; }

REPO="$TMP/repo"
mkdir -p "$REPO" "$TMP/bin"
git -C "$REPO" init -q

# A codex that reports goal support, so resolve_worker_launch takes the /goal path.
VERSION="codex-cli 0.0.0-test-goal-parity-$$"
cat > "$TMP/bin/codex" <<SH
#!/bin/sh
case "\$1" in
  --version) echo "$VERSION" ;;
  features)  echo "goals    true" ;;
esac
exit 0
SH
chmod +x "$TMP/bin/codex"
# The probe caches per user (#666): keep this run's verdict out of the real ~/.cache.
export XDG_CACHE_HOME="$TMP/cache"
probe_cache="$XDG_CACHE_HOME/autocoder/codex-goals-probe-${VERSION// /-}"
rm -f "$probe_cache"

goal_from() {  # <lib dir>: print the Codex worker goal that lib builds
  ( source "$1/worker-launch-lib.sh"
    PATH="$TMP/bin:$PATH" resolve_worker_launch codex "$REPO" >/dev/null
    printf '%s' "$WORKER_CMD" )
}
GOAL=$(goal_from "$SCRIPTS")
rm -f "$probe_cache"

case "$GOAL" in
  "/goal "*) pass "codex worker command is a /goal" ;;
  *) fail "expected a /goal worker command, got: $GOAL" ;;
esac

# 1. The goal names fix.md as its protocol, by a path that exists.
case "$GOAL" in
  *"'$FIX_MD'"*) pass "goal names the plugin's fix.md" ;;
  *) fail "goal does not name $FIX_MD" ;;
esac

# 2. The landing script is the one fix.md's "Landing the Work" block calls with --own-issue.
landing_from() {  # <fix.md>: the script fix.md's landing block runs with --own-issue
  python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
start = text.index("### Landing the Work")
section = text[start:text.index("\n## ", start)]
m = re.search(r'"\$\{SCRIPT_DIR\}/([\w.-]+\.sh)"((?:[^\n]*\\\n)*?)[^\n]*--own-issue', section)
print(m.group(1) if m else "")
PY
}
LAND=$(landing_from "$FIX_MD")
if [ -z "$LAND" ]; then
  fail "could not find the --own-issue landing call in fix.md's Landing the Work section"
else
  case "$GOAL" in
    *"/$LAND' --own-issue"*) pass "goal lands with fix.md's $LAND --own-issue" ;;
    *) fail "goal does not land with '$LAND --own-issue' as fix.md does" ;;
  esac
fi
# 3. The goal runs /fix's review gate before landing, by fix.md's own heading.
grep -q '^## Pre-Landing Review Gate' "$FIX_MD" || fail "fix.md has no '## Pre-Landing Review Gate' section"
case "$GOAL" in
  *"Pre-Landing Review Gate"*) pass "goal runs the Pre-Landing Review Gate" ;;
  *) fail "goal skips fix.md's Pre-Landing Review Gate" ;;
esac

# 4. The worker does not land by calling the merge gate itself, and opens no PR.
case "$GOAL" in
  *merge-to-integration*) fail "goal still lands with merge-to-integration.sh directly" ;;
  *) pass "goal does not call merge-to-integration.sh directly" ;;
esac
case "$GOAL" in
  *"Do not open a pull request."*) pass "goal keeps the no-PR rule" ;;
  *) fail "goal lost 'Do not open a pull request.'" ;;
esac

# 5. Every script the goal names exists in the plugin's scripts.
for s in $(printf '%s' "$GOAL" | grep -oE '[A-Za-z0-9_.-]+\.sh' | sort -u); do
  [ -f "$SCRIPTS/$s" ] && pass "goal script $s exists" || fail "goal names $s, which is not in $SCRIPTS"
done

# 6. A packaged copy of the lib with no commands/ beside it names the command,
#    never a path that does not exist; with a repo copy present it names that.
mkdir -p "$TMP/pkg/scripts"
cp "$SCRIPTS"/*.sh "$TMP/pkg/scripts/"
PKG_GOAL=$(goal_from "$TMP/pkg/scripts")
rm -f "$probe_cache"
case "$PKG_GOAL" in
  *"'commands/fix.md in the autocoder plugin'"*) pass "a lib with no fix.md anywhere names the command" ;;
  *) fail "a lib with no fix.md anywhere should name the command: $PKG_GOAL" ;;
esac
mkdir -p "$REPO/plugins/autocoder/commands"
cp "$FIX_MD" "$REPO/plugins/autocoder/commands/fix.md"
PKG_GOAL=$(goal_from "$TMP/pkg/scripts")
rm -f "$probe_cache"
case "$PKG_GOAL" in
  *"'$REPO/plugins/autocoder/commands/fix.md'"*) pass "a lib with no commands/ names the repo's fix.md" ;;
  *) fail "a lib with no commands/ does not fall back to the repo's fix.md: $PKG_GOAL" ;;
esac

# 7. An installed plugin (<ver>/scripts beside <ver>/commands) names its own fix.md,
#    ahead of the repo's copy, and lands with the merge-launch.sh it ships.
mkdir -p "$TMP/inst/scripts" "$TMP/inst/commands"
cp "$SCRIPTS"/*.sh "$TMP/inst/scripts/"
cp "$FIX_MD" "$TMP/inst/commands/fix.md"
INST_GOAL=$(goal_from "$TMP/inst/scripts")
rm -f "$probe_cache"
case "$INST_GOAL" in
  *"'$TMP/inst/commands/fix.md'"*) pass "an installed plugin names its own commands/fix.md" ;;
  *) fail "an installed plugin does not name its own commands/fix.md: $INST_GOAL" ;;
esac
case "$INST_GOAL" in
  *"bash '$TMP/inst/scripts/$LAND' --own-issue"*) pass "an installed plugin lands with its shipped $LAND" ;;
  *) fail "an installed plugin does not land with its shipped $LAND: $INST_GOAL" ;;
esac

echo ""
if [ "$FAILS" -gt 0 ]; then
  echo "test_codex_goal_parity: $FAILS failure(s)"
  exit 1
fi
echo "test_codex_goal_parity: all passed"
