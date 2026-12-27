#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# monitor-workers.md has two shell blocks that match a process by its working
# directory: the Step 4b kill fallback (#745) and the Step 6b quiescence check
# (#742). Both must work where /proc is missing (macOS), by asking lsof. This
# runs the blocks as written, in every copy: once with the real /proc (Linux
# only), once with /proc pointed at a missing directory and lsof stubbed.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); PIDS=""
trap 'for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$T"' EXIT
mkdir -p "$T/wt one/sub" "$T/wt one-2" "$T/wt verX" "$T/bin"

# block <file> <text>: the ```bash block that contains <text>
block() {
  awk -v want="$2" '
    /^```bash$/ { inb=1; b=""; next }
    /^```$/     { if (inb && index(b, want)) { printf "%s", b; exit } inb=0; next }
    inb         { b = b $0 "\n" }' "$1"
}

( cd "$T/wt one"     && exec sleep 300 ) & IN=$!
( cd "$T/wt one/sub" && exec sleep 300 ) & SUB=$!
( cd "$T/wt one-2"   && exec sleep 300 ) & OUT=$!
# Simulates the macOS case (#749): argv0 is "claude" (what a versioned install
# invokes it as) but `comm` is not, so a plain `pgrep -x claude` finds nothing.
( cd "$T/wt verX"    && exec -a claude sleep 300 ) & VER=$!
PIDS="$IN $SUB $OUT $VER"

# pgrep lists the three processes; lsof answers as macOS does, and only for the
# exact query (without -a, lsof ORs its filters and lists other processes too).
cat > "$T/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' $FAKE_PIDS
STUB
cat > "$T/bin/lsof" <<STUB
#!/usr/bin/env bash
[ "\$1 \$2 \$4 \$5 \$6" = "-a -p -d cwd -Fn" ] || exit 1
case "\$3" in
  $IN)  d="$T/wt one" ;;
  $SUB) d="$T/wt one/sub" ;;
  $OUT) d="$T/wt one-2" ;;
  $VER) d="$T/wt verX" ;;
  *) exit 1 ;;
esac
printf 'p%s\nfcwd\nn%s\n' "\$3" "\$d"
STUB
chmod +x "$T/bin/"*

# run <dir> <pids> <script>: kill is a function that only prints its target
run() { ( cd "$1" && FAKE_PIDS="$2" PATH="$T/bin:$PATH" bash -c 'kill() { echo "kill $*"; }
'"$3" 2>&1 ); }

MODES="noproc"; [ -d /proc/self ] && MODES="proc noproc"
# The subshells above may not have reached their directory yet.
if [ -d /proc/self ]; then
  for _ in $(seq 50); do
    [ "$(readlink "/proc/$IN/cwd")|$(readlink "/proc/$SUB/cwd")|$(readlink "/proc/$OUT/cwd")|$(readlink "/proc/$VER/cwd")" \
      = "$T/wt one|$T/wt one/sub|$T/wt one-2|$T/wt verX" ] && break
    sleep 0.1
  done
fi

for f in plugins/autocoder/commands/monitor-workers.md .agent/workflows/monitor-workers.md \
         .pi/prompts/monitor-workers.md; do
  # Only the kill loop of Step 4b: the rest of the block types into a pane.
  KILL=$(block "$f" 'pgrep -x claude' | sed '/^# 2\./,$d')
  QUIET=$(block "$f" 'echo "inflight=$INFLIGHT"')
  [ -n "$KILL" ]  && ok "$f: found the Step 4b kill loop" || bad "$f: no Step 4b kill loop"
  [ -n "$QUIET" ] && ok "$f: found the Step 6b check"     || bad "$f: no Step 6b check"
  KILL_VER=${KILL//<worktree>/$T/wt verX}
  KILL=${KILL//<worktree>/$T/wt one}
  for m in $MODES; do
    k=$KILL; kv=$KILL_VER; q=$QUIET
    if [ "$m" = noproc ]; then k=${k//\/proc\//$T/noproc/}; kv=${kv//\/proc\//$T/noproc/}; q=${q//\/proc\//$T/noproc/}; fi
    eq "$f ($m): kills only the agent in that worktree" "$(run "$T" "$IN $SUB $OUT" "$k")" "kill $IN"
    eq "$f ($m): kills nothing when no agent is there"  "$(run "$T" "$OUT" "$k")" ""
    # #749: pgrep finds nothing (FAKE_PIDS empty, as a plain `pgrep -x claude`
    # would on macOS for a versioned install); the fix still finds and kills
    # it via its argv0, matched against this worktree's path.
    eq "$f ($m): kills a versioned-binary agent via argv0 (#749)" "$(run "$T" "" "$kv")" "kill $VER"
    eq "$f ($m): a gate below this checkout is in flight" "$(run "$T/wt one" "$SUB" "$q")" "inflight=yes"
    eq "$f ($m): a gate in another checkout is not"       "$(run "$T/wt one" "$OUT" "$q")" "inflight=no"
  done
done

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
