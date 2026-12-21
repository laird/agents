#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# probe-codex-goals.sh keeps its verdict cache per user and trusts only 0 or 1 (#666).
set -uo pipefail

PROBE="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/probe-codex-goals.sh"
TMP=$(mktemp -d)
mkdir -p "$TMP/bin"
export XDG_CACHE_HOME="$TMP/cache"
CACHE_DIR="$XDG_CACHE_HOME/autocoder"
STRAY="/tmp/codex-goals-probe-codex-cli-0.0.0-test-666-$$"
trap 'rm -rf "$TMP"; rm -f "$STRAY"' EXIT

PASS=0; FAIL=0
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS: $1"
  else FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected '$3', got '$2')"; fi
}

# stub_codex VERSION_LINE GOALS_VALUE: counts `features list` calls in $TMP/calls.
stub_codex() {
  cat > "$TMP/bin/codex" <<SH
#!/bin/bash
case "\$1" in
  --version) printf '%s\n' "$1" ;;
  features) echo x >> "$TMP/calls"; echo "goals    stable    $2" ;;
esac
SH
  chmod +x "$TMP/bin/codex"
  rm -f "$TMP/calls"
}
calls() { [ -f "$TMP/calls" ] && wc -l < "$TMP/calls" | tr -d ' ' || echo 0; }
probe() { PATH="$TMP/bin:$PATH" bash "$PROBE" 2>"$TMP/err"; echo $?; }

V="codex-cli 0.0.0-test-666-$$"
F="$CACHE_DIR/codex-goals-probe-codex-cli-0.0.0-test-666-$$"

# 1. The verdict lands in the per-user cache, not in /tmp.
stub_codex "$V" true
check "goals true: available" "$(probe)" 0
check "verdict cached under XDG_CACHE_HOME" "$(cat "$F" 2>/dev/null)" 0
check "nothing written to /tmp" "$([ -e "$STRAY" ] && echo yes || echo no)" no

# 2. A valid cached verdict is used without re-probing.
stub_codex "$V" false
check "cached 0 is trusted" "$(probe)" 0
check "cached verdict: features list not run" "$(calls)" 0

# 3. Garbage or an empty file is re-probed and replaced, never a bash error.
for bad in "" "garbage" "2" "0 1" "-1"; do
  printf '%s' "$bad" > "$F"
  stub_codex "$V" false
  check "cache '$bad': re-probed to 1" "$(probe)" 1
  check "cache '$bad': probe ran" "$(calls)" 1
  check "cache '$bad': no error output" "$(cat "$TMP/err")" ""
  check "cache '$bad': replaced with 1" "$(cat "$F")" 1
done

# 4. A planted /tmp verdict (the old location) is ignored.
rm -f "$F"; printf '0' > "$STRAY"
stub_codex "$V" false
check "old /tmp verdict ignored" "$(probe)" 1

# 5. No version: probe, but cache nothing (no codex-goals-probe- file with an empty name).
stub_codex "" true
check "empty version: still probes" "$(probe)" 0
check "empty version: nothing cached" "$(ls "$CACHE_DIR" | grep -cx 'codex-goals-probe-')" 0
cat > "$TMP/bin/codex" <<SH
#!/bin/bash
case "\$1" in
  --version) exit 3 ;;
  features) echo "goals    stable    true" ;;
esac
SH
check "failing --version: still probes" "$(probe)" 0
check "failing --version: nothing cached" "$(ls "$CACHE_DIR" | grep -cx 'codex-goals-probe-')" 0

# 6. An unwritable cache dir does not break the probe.
rm -rf "$CACHE_DIR"; mkdir -p "$XDG_CACHE_HOME"; : > "$CACHE_DIR"   # a file where the dir should be
stub_codex "$V" true
check "unusable cache dir: still answers" "$(probe)" 0

# 7. No HOME and no XDG_CACHE_HOME (cron, env -i): answers without an unbound-variable error.
stub_codex "$V" true
out=$(env -u HOME -u XDG_CACHE_HOME PATH="$TMP/bin:$PATH" bash "$PROBE" 2>&1; echo "rc=$?")
check "no HOME: answers 0 with no error" "$out" "rc=0"

# 8. A relative XDG_CACHE_HOME is ignored (XDG spec); HOME's cache is used instead.
mkdir -p "$TMP/home" "$TMP/cwd"
stub_codex "$V" true
( cd "$TMP/cwd" && XDG_CACHE_HOME=relcache HOME="$TMP/home" PATH="$TMP/bin:$PATH" bash "$PROBE" ) >/dev/null 2>&1
check "relative XDG_CACHE_HOME: nothing under the cwd" "$([ -e "$TMP/cwd/relcache" ] && echo yes || echo no)" no
check "relative XDG_CACHE_HOME: HOME cache used" "$(cat "$TMP/home/.cache/autocoder/codex-goals-probe-codex-cli-0.0.0-test-666-$$" 2>/dev/null)" 0

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
