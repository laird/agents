#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# probe-codex-goals.sh reads the whole `codex features list` before matching (#662) and
# keeps no verdict between runs (#668).
set -uo pipefail

PROBE="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/probe-codex-goals.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
export HOME="$TMP/home" XDG_CACHE_HOME="$TMP/cache"
V="codex-cli 0.0.0-test-668-$$"

PASS=0; FAIL=0
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS: $1"
  else FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected '$3', got '$2')"; fi
}

# stub_codex FEATURES_EXIT < the list it prints; the version never changes.
stub_codex() {
  cat > "$TMP/list"
  cat > "$TMP/bin/codex" <<SH
#!/bin/bash
case "\$1" in
  --version) echo "$V" ;;
  features) cat "$TMP/list"; exit $1 ;;
esac
SH
  chmod +x "$TMP/bin/codex"
}
# The goals row comes early, then far more output than a pipe buffer holds, so a
# reader that stops at the first match leaves codex writing into a closed pipe.
long_list() {
  for i in $(seq 1 85); do printf 'feature_%03d    stable    false\n' "$i"; done
  echo "goals    stable    $1"
  seq -f 'later_feature_%05.0f    experimental    false' 1 20000
}
probe() { PATH="$TMP/bin:$PATH" bash "$PROBE" 2>"$TMP/err"; echo $?; }

stub_codex 0 < <(long_list true)
check "goals row early in long output: available" "$(probe)" 0
stub_codex 0 < <(long_list false)
check "goals turned off within one version: not available" "$(probe)" 1
stub_codex 0 < <(long_list true)
check "goals turned back on within one version: available" "$(probe)" 0

stub_codex 0 </dev/null
check "empty list, exit 0: not available" "$(probe)" 1
check "empty list: no error output" "$(cat "$TMP/err")" ""
stub_codex 3 < <(long_list true)
check "features list fails: not available" "$(probe)" 1
stub_codex 0 <<<"goals    stable    true"
check "after an empty and a failed list: available again" "$(probe)" 0

stub_codex 0 <<<"defer_goal_tools    stable    true"
check "another feature's row is not the goals row" "$(probe)" 1

# A verdict an older probe cached is not read.
mkdir -p "$XDG_CACHE_HOME/autocoder"
printf 1 > "$XDG_CACHE_HOME/autocoder/codex-goals-probe-${V// /-}"
stub_codex 0 <<<"goals    stable    true"
check "an old cached verdict is ignored" "$(probe)" 0
rm -rf "$XDG_CACHE_HOME"
probe >/dev/null
check "nothing is written" "$(find "$XDG_CACHE_HOME" "$HOME" -type f 2>/dev/null)" ""

out=$(env -u HOME -u XDG_CACHE_HOME PATH="$TMP/bin:$PATH" bash "$PROBE" 2>&1; echo "rc=$?")
check "no HOME: answers 0 with no error" "$out" "rc=0"

mkdir "$TMP/nocodex"; ln -s "$(command -v bash)" "$TMP/nocodex/bash"
PATH="$TMP/nocodex" bash "$PROBE" >/dev/null 2>&1
check "no codex: not available" "$?" 1

# scripts/ holds a second copy that the packager does not write.
cmp -s "$PROBE" "$(dirname "$PROBE")/../../../scripts/probe-codex-goals.sh"
check "scripts/probe-codex-goals.sh is the same script" "$?" 0

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
