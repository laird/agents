#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_grep_count_zero.sh — a zero count is one 0 (#507). `grep -c` prints 0 and exits 1
# when nothing matches, so `$(grep -c ... || echo "0")` captured "0\n0". Runs the count lines of
# the modernize security-scanning protocol and of autocoder-help (both copies of each) with zero
# matches; tmux is a stub. /retro's counts are covered by test_retro_history_stats.sh (#506).

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
d="$TMP/sec"; mkdir -p "$d/bin"
printf 'nothing vulnerable\n' > "$d/current.txt"; cp "$d/current.txt" "$d/baseline.txt"
printf '#!/bin/bash\necho "no server running" >&2; exit 1\n' > "$d/bin/tmux"; chmod +x "$d/bin/tmux"

for copy in plugins/modernize/protocols/security-scanning-protocol.md .agent/protocols/security-scanning-protocol.md \
            plugins/autocoder/commands/autocoder-help.md .agent/workflows/autocoder-help.md; do
  if grep -qE 'grep -c [^)]*\|\| *echo' "$ROOT/$copy"; then
    bad "$copy: a count still appends an echo to grep -c"
  else
    ok "$copy: no count appends an echo to grep -c"
  fi
  lines=$(grep -E '^[[:space:]]*[A-Z_]+=\$\(.*grep -c ' "$ROOT/$copy" | sed 's/^[[:space:]]*//')
  [ -n "$lines" ] || { bad "$copy: no count lines found"; continue; }
  # Under set -e (the security protocol's block sets it), and with tmux failing (no server): a zero
  # count must neither abort the block nor print 0 twice.
  out=$(cd "$d" && PATH="$d/bin:$PATH" CURRENT="$d/current.txt" BASELINE="$d/baseline.txt" bash -c "
    set -e
    $lines
    for v in CRITICAL HIGH MEDIUM LOW NEW FIXED ACTIVE_SESSIONS; do
      [ -n \"\${!v+x}\" ] && printf '%s=[%s]\n' \"\$v\" \"\${!v}\"
    done")
  if [ -n "$out" ] && ! printf '%s\n' "$out" | grep -qvE '^[A-Z_]+=\[0\]$'; then
    ok "$copy: every zero count is one 0"
  else
    bad "$copy: a zero count is not one 0: $(printf '%s' "$out" | tr '\n' ' ')"
  fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
