#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# Tests for multiplexer auto-detect liveness probing (issue #18).
#
# The bug: auto-detect chose cmux whenever the `cmux` binary was on $PATH.
# The cask keeps it there permanently, so a machine with cmux installed but not
# running selected cmux and then failed on every subsequent cmux call, even
# though a working tmux was available.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/plugins/autocoder/scripts/mux-send-lib.sh"

PLUGIN_SCRIPTS=(
  "$ROOT/plugins/autocoder/scripts/start-parallel-agents.sh"
  "$ROOT/plugins/autocoder/scripts/add-worker.sh"
  "$ROOT/plugins/autocoder/scripts/join-parallel-agents.sh"
)
AGENT_SCRIPTS=(
  "$ROOT/.agent/scripts/start-parallel-agents.sh"
  "$ROOT/.agent/scripts/join-parallel-agents.sh"
)

fail() { echo "FAIL: $1" >&2; exit 1; }

STUB_DIR=$(mktemp -d)
trap 'rm -rf "$STUB_DIR"' EXIT

# Build a stub `cmux` whose `tree` subcommand behaves per $CMUX_STUB_MODE.
make_cmux_stub() {
  cat > "$STUB_DIR/cmux" <<'STUB'
#!/bin/bash
case "$CMUX_STUB_MODE" in
  running) exit 0 ;;
  dead)    echo "cmux: could not connect to daemon" >&2; exit 1 ;;
  hang)    sleep 60; exit 0 ;;
esac
exit 0
STUB
  chmod +x "$STUB_DIR/cmux"
}

# ── 1. Every script is syntactically valid ───────────────────────────────────
for s in "${PLUGIN_SCRIPTS[@]}" "${AGENT_SCRIPTS[@]}" "$LIB"; do
  [ -f "$s" ] || fail "missing script: $s"
  bash -n "$s" || fail "syntax error in $s"
done

# ── 2. The lib exposes a liveness probe ──────────────────────────────────────
grep -q 'cmux_is_running()' "$LIB" || fail "mux-send-lib.sh does not define cmux_is_running"

# ── 3. Behavior of the probe against stub cmux ───────────────────────────────
# shellcheck source=/dev/null
source "$LIB"
make_cmux_stub

# 3a. cmux not installed at all -> probe must fail (and not error out).
# PATH is an empty directory, not the system dirs, which may hold a real cmux
# (same flaw as #194's herdr case). bash is run by absolute path.
NO_TOOLS_DIR="$STUB_DIR/no-tools"
mkdir -p "$NO_TOOLS_DIR"
BASH_BIN=$(command -v bash)
PATH="$NO_TOOLS_DIR" "$BASH_BIN" -c "
  source '$LIB'
  cmux_is_running && exit 1 || exit 0
" || fail "probe should fail when cmux is not installed"

# 3b. cmux installed AND running -> probe succeeds
if ! CMUX_STUB_MODE=running PATH="$STUB_DIR:$PATH" bash -c "source '$LIB'; cmux_is_running"; then
  fail "probe should succeed when cmux is running"
fi

# 3c. cmux installed but NOT running -> probe fails (this is the bug)
if CMUX_STUB_MODE=dead PATH="$STUB_DIR:$PATH" bash -c "source '$LIB'; cmux_is_running"; then
  fail "probe should fail when cmux is installed but not running"
fi

# 3d. wedged cmux -> probe must time out, not hang the fleet start
START=$(date +%s)
if CMUX_STUB_MODE=hang AUTOCODER_CMUX_PROBE_SECONDS=2 PATH="$STUB_DIR:$PATH" \
   bash -c "source '$LIB'; cmux_is_running"; then
  fail "probe should fail when cmux hangs"
fi
ELAPSED=$(( $(date +%s) - START ))
[ "$ELAPSED" -lt 20 ] || fail "probe did not honor its timeout (took ${ELAPSED}s)"

# ── 4. Auto-detect uses the probe, not bare presence ─────────────────────────
# start-parallel-agents.sh asks mux_detect (section 7); the scripts that still
# detect for themselves must gate on cmux_is_running. A bare
# `command -v cmux` deciding MUX is exactly the regression being fixed.
#
# The precise invariant: `MUX="cmux"` may only be reached through a
# cmux_is_running guard. A `command -v cmux` still appears legitimately in the
# fallback branch (to decide whether to print the notice), so presence of that
# string is not itself the regression — selecting cmux from it is.
for s in "${PLUGIN_SCRIPTS[@]}" "${AGENT_SCRIPTS[@]}"; do
  name=$(basename "$s")
  [ "$name" = start-parallel-agents.sh ] && continue
  grep -q 'cmux_is_running' "$s" || fail "$name: auto-detect does not use cmux_is_running"
  python3 - "$s" "$name" <<'PY' || exit 1
import re, sys
path, name = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines()
for i, line in enumerate(lines):
    if re.search(r'MUX="cmux"', line):
        # Walk back to the nearest enclosing `if`/`elif` condition.
        guard = None
        for j in range(i, max(-1, i - 4), -1):
            if re.search(r'\b(if|elif)\b', lines[j]):
                guard = lines[j]
                break
        if guard is None or 'cmux_is_running' not in guard:
            print(f"FAIL: {name}: MUX=\"cmux\" set at line {i+1} without a "
                  f"cmux_is_running guard (guard was: {guard!r})", file=sys.stderr)
            sys.exit(1)
sys.exit(0)
PY
done

# ── 5. Fallback is announced, not silent ─────────────────────────────────────
for s in "${PLUGIN_SCRIPTS[@]}" "${AGENT_SCRIPTS[@]}"; do
  name=$(basename "$s")
  grep -qi 'cmux installed but not running' "$s" \
    || fail "$name: no notice emitted when falling back to tmux"
done

# ── 6. Explicit --mux cmux is still honored and fails loudly ─────────────────
# The fallback is auto-detect behavior ONLY. An explicit choice must not be
# silently rewritten, so validation still rejects on absence rather than
# switching multiplexers.
for s in "$ROOT/plugins/autocoder/scripts/start-parallel-agents.sh" \
         "$ROOT/.agent/scripts/start-parallel-agents.sh"; do
  name=$(basename "$s")
  grep -q 'Unknown multiplexer' "$s" || fail "$name: lost explicit --mux validation"
  sed -n '/Validate multiplexer choice/,/^esac$/p' "$s" | grep -q 'cmux_is_running' \
    && fail "$name: explicit --mux path must not silently fall back"
done

# ── 7. One order, shared (#684) ──────────────────────────────────────────────
# start-parallel-agents.sh, worker-pane-lib.sh and worker-idle.sh each ask
# mux_detect, so all three must give the same answer for the same host.
SD="$ROOT/plugins/autocoder/scripts"
START_SCRIPTS=("$SD/start-parallel-agents.sh" "$ROOT/.agent/scripts/start-parallel-agents.sh")

# 7a. None of them holds an order of its own.
for s in "${START_SCRIPTS[@]}" "$SD/worker-pane-lib.sh" "$SD/worker-idle.sh"; do
  grep -q '\$(mux_detect)' "$s" || fail "$s does not call mux_detect"
  if grep -nE 'HERDR_ENV|\$\{?TMUX[:}"]|MUX="?(cmux|herdr)"?( |;|$)' "$s" | grep -v 'TMUX:-}" \]; then$'; then
    fail "$s still decides the multiplexer itself"
  fi
done

# 7b. A host with chosen multiplexers. PATH holds only links to the tools the
# scripts need plus the stubs, so what this machine has installed cannot matter.
HOST="$STUB_DIR/host"; mkdir -p "$HOST/tools" "$HOST/tmux" "$HOST/cmux" "$HOST/herdr"
for t in bash env cat dirname readlink grep sed tr tail head sleep basename; do
  ln -s "$(command -v "$t")" "$HOST/tools/$t"
done
ln -s "$(python3 -c 'import sys; print(sys.executable)')" "$HOST/tools/python3"
HAVE_JQ=1
if command -v jq >/dev/null 2>&1; then ln -s "$(command -v jq)" "$HOST/tools/jq"; else HAVE_JQ=0; fi
# Each stub hosts no panes, so worker-idle ends with "no <mux> panes found".
printf '#!/bin/bash\nexit 0\n' > "$HOST/tmux/tmux"
cat > "$HOST/cmux/cmux" <<'STUB'
#!/bin/bash
[ "$CMUX_UP" = 1 ] || exit 1
echo '{"windows": [{"workspaces": []}]}'
STUB
cat > "$HOST/herdr/herdr" <<'STUB'
#!/bin/bash
[ "$HERDR_UP" = 1 ] || exit 1
echo '{"result": {"agents": []}}'
STUB
chmod +x "$HOST"/*mux/*mux "$HOST/herdr/herdr"

# on_host "<installed>" "<VAR=value ...>" <bash code> [args]: run code on that host.
on_host() {
  local installed="$1" vars="$2" path="$HOST/tools" m; shift 2
  for m in $installed; do path="$path:$HOST/$m"; done
  # shellcheck disable=SC2086
  env -i HOME="$HOST" PATH="$path" $vars bash -c "$@" 2>&1
}
ALL="tmux cmux herdr"

# start_block <script>: its detection block, run as written.
start_block() { sed -n '/^if \[ -z "\$MUX" \]; then$/,/^fi$/p' "$1"; }
for s in "${START_SCRIPTS[@]}"; do
  start_block "$s" | grep -q 'mux_detect' || fail "could not extract the detection block of $s"
done
start_mux() { # <script> <installed> <vars>: every line the block prints, then MUX=<answer>
  on_host "$2" "$3" "source '$LIB'; MUX=''; $(start_block "$1")
echo \"MUX=\$MUX\""
}

expect() { # <label> <installed> <vars> <want>
  local label="$1" got s
  got=$(on_host "$2" "$3" "source '$LIB'; mux_detect") || got="none"
  [ "$got" = "$4" ] || fail "mux_detect, $label: want $4, got '$got'"
  for s in "${START_SCRIPTS[@]}"; do
    got=$(start_mux "$s" "$2" "$3" | tail -1)
    [ "$got" = "MUX=$4" ] || fail "$s, $label: want $4, got '$got'"
  done
  got=$(on_host "$2" "$3" "source '$LIB'; source '$SD/worker-pane-lib.sh'; MUX=''; pane_lib_detect_mux; echo \$MUX")
  [ "$got" = "$4" ] || fail "worker-pane-lib.sh, $label: want $4, got '$got'"
  [ "$HAVE_JQ" = 1 ] || return 0
  got=$(on_host "$2" "$3" "'$SD/worker-idle.sh' --all" || true)
  [ "$got" = "worker-idle: no $4 panes found" ] || fail "worker-idle.sh, $label: want $4, got '$got'"
}
UP="CMUX_UP=1 HERDR_UP=1"
IN_ALL="$UP HERDR_ENV=1 TMUX=/tmp/s,1,0"
for m in tmux cmux herdr; do
  expect "AUTOCODER_MUX=$m beats everything" "$ALL" "$IN_ALL AUTOCODER_TMUX_SOCKET=x AUTOCODER_MUX=$m" "$m"
done
expect "a pinned tmux socket beats HERDR_ENV"  "$ALL" "$IN_ALL AUTOCODER_TMUX_SOCKET=x" tmux
expect "inside herdr beats \$TMUX and cmux"    "$ALL" "$IN_ALL" herdr
expect "HERDR_ENV left over, herdr down"       "$ALL" "CMUX_UP=1 HERDR_ENV=1 TMUX=/tmp/s,1,0" tmux
expect "HERDR_ENV left over, only cmux up"     "$ALL" "CMUX_UP=1 HERDR_ENV=1" cmux
expect "inside tmux beats running cmux, herdr" "$ALL" "$UP TMUX=/tmp/s,1,0" tmux
expect "cmux and herdr both running"           "$ALL" "$UP" cmux
expect "herdr running, cmux not"               "$ALL" "HERDR_UP=1" herdr
expect "cmux running, herdr not"               "$ALL" "CMUX_UP=1" cmux
expect "neither running"                       "$ALL" "" tmux
expect "only tmux installed"                   "tmux" "" tmux
expect "cmux without tmux"                     "cmux" "CMUX_UP=1" cmux

# 7c. No multiplexer: mux_detect says so, and each caller reports it its own way.
if on_host "cmux herdr" "" "source '$LIB'; mux_detect"; then fail "mux_detect found a multiplexer where none runs"; fi
for s in "${START_SCRIPTS[@]}"; do
  if OUT=$(start_mux "$s" "cmux herdr" ""); then fail "$s carried on without a multiplexer"; fi
  case "$OUT" in *"No terminal multiplexer found"*) ;; *) fail "$s: lost its no-multiplexer error: $OUT" ;; esac
done
OUT=$(on_host "" "" "'$SD/worker-idle.sh' --all") && fail "worker-idle.sh carried on without a multiplexer"
[ "$OUT" = "worker-idle: tmux not found" ] || fail "worker-idle.sh without a multiplexer: $OUT"

# 7d. The fallback notes appear when tmux is the fallback, and only then: inside
# tmux nothing was probed, so "not running" could be false.
for s in "${START_SCRIPTS[@]}"; do
  OUT=$(start_mux "$s" "$ALL" "")
  for m in cmux herdr; do
    case "$OUT" in *"$m installed but not running"*) ;; *) fail "$s: no $m note on fallback: $OUT" ;; esac
  done
  for vars in "$UP TMUX=/tmp/s,1,0" "$UP AUTOCODER_MUX=tmux" "$UP"; do
    case "$(start_mux "$s" "$ALL" "$vars")" in *"not running"*) fail "$s: false fallback note with $vars" ;; esac
  done
done

# 7e. --mux still wins over every signal, AUTOCODER_MUX included.
if [ "$HAVE_JQ" = 1 ]; then
  for m in tmux cmux herdr; do
    OUT=$(on_host "$ALL" "$IN_ALL AUTOCODER_MUX=bogus" "'$SD/worker-idle.sh' --all --mux $m" || true)
    [ "$OUT" = "worker-idle: no $m panes found" ] || fail "worker-idle.sh --mux $m did not win: $OUT"
  done
fi
for s in "${START_SCRIPTS[@]}"; do
  OUT=$(on_host "$ALL" "$IN_ALL AUTOCODER_MUX=herdr" "source '$LIB'; MUX=cmux; $(start_block "$s")
echo \$MUX")
  [ "$OUT" = cmux ] || fail "$s: --mux did not win: $OUT"
done

echo "ok mux-autodetect"
