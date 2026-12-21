#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# probe-codex-goals.sh reads the whole `codex features list` before matching (#662).
set -uo pipefail

PROBE="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/probe-codex-goals.sh"
TMP=$(mktemp -d)
# The probe caches under ${XDG_CACHE_HOME:-$HOME/.cache}/autocoder (#666); a private
# XDG_CACHE_HOME keeps each case's per-version verdict inside this run.
export XDG_CACHE_HOME="$TMP/cache"
TAG="test-662-$$"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

PASS=0; FAIL=0
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS: $1"
  else FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected '$3', got '$2')"; fi
}

# stub_codex VERSION GOALS_VALUE FEATURES_EXIT
# The goals row comes early, then far more output than a pipe buffer holds, so a
# reader that stops at the first match leaves codex writing into a closed pipe.
stub_codex() {
  cat > "$TMP/bin/codex" <<SH
#!/bin/bash
case "\$1" in
  --version) echo "codex-cli 0.0.0-${TAG}-$1" ;;
  features)
    for i in \$(seq 1 85); do printf 'feature_%03d    stable    false\n' "\$i"; done
    echo "goals    stable    $2"
    for i in \$(seq 1 20000); do printf 'later_feature_%05d    experimental    false\n' "\$i"; done
    exit $3 ;;
esac
SH
  chmod +x "$TMP/bin/codex"
}
cache_of() { cat "$XDG_CACHE_HOME/autocoder/codex-goals-probe-codex-cli-0.0.0-${TAG}-$1" 2>/dev/null || echo none; }
probe() { PATH="$TMP/bin:$PATH" bash "$PROBE"; echo $?; }

stub_codex early true 0
check "goals row early in long output: available" "$(probe)" 0
check "goals row early in long output: verdict cached as 0" "$(cache_of early)" 0

stub_codex off false 0
check "goals false: not available" "$(probe)" 1
check "goals false: verdict cached as 1" "$(cache_of off)" 1

stub_codex broken true 3
check "features list fails: not available" "$(probe)" 1
check "features list fails: no verdict cached" "$(cache_of broken)" none

# A cached verdict is used without asking codex again.
stub_codex off true 0
check "cached verdict wins over a changed list" "$(probe)" 1

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
