#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_idle.sh — pin the idle-detection rules that a manager got
# wrong in production: it read a bare `❯` prompt as idle and dispatched work
# over three workers that were 7, 19 and 23 minutes into live tasks, and it
# treated its own pane as a fourth worker so one dispatch typed itself into the
# manager's own input box.
#
# Runs against a real tmux server (its own throwaway socket), so the checks
# exercise capture-pane/display-message rather than a mock. Skips cleanly when
# tmux is unavailable.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDLE="$ROOT/plugins/autocoder/scripts/worker-idle.sh"

assert_eq() {
  local label="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    echo "PASS: $label"; PASS=$((PASS + 1))
  else
    echo "FAIL: $label — want '$want', got '$got'"; FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local label="$1" needle="$2" hay="$3"
  case "$hay" in
    *"$needle"*) echo "PASS: $label"; PASS=$((PASS + 1)) ;;
    *) echo "FAIL: $label — '$needle' not in: $hay"; FAIL=$((FAIL + 1)) ;;
  esac
}

# ── cmux (#684): runs first, since it needs no tmux. cmux is macOS only, so this
#    is a stub. Its `tree --all --json` has the shape cmux's CLI source builds:
#    windows > workspaces (id, ref, title) > panes > surfaces (title, here).
if command -v jq >/dev/null 2>&1; then
  C=$(mktemp -d)
  SELF_ID=AAAAAAAA-0000-4000-8000-000000000001
  IDLE_ID=AAAAAAAA-0000-4000-8000-000000000010
  cat > "$C/cmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$CMUX_STUB/calls"
tick() { local n; n=$(cat "$CMUX_STUB/$1" 2>/dev/null || echo 0); echo $((n + 1)) | tee "$CMUX_STUB/$1"; }
case "$*" in
  "tree --all") exit 0 ;;                       # cmux_is_running's probe
  "--json --id-format both tree --all")
    [ -z "$CMUX_TREE_FAIL" ] || exit 1
    # focus moves between samples; that alone is not activity
    jq -n --arg here "$CMUX_HERE" --arg t "$(tick tree)" '
      def ws($n; $id; $title): {ref: "workspace:\($n)", id: "AAAAAAAA-0000-4000-8000-0000000000\($id)",
        title: "ws\($n)", active: ($t | tonumber % 2 == 0),
        panes: [{ref: "pane:\($n)", surfaces: [{ref: "surface:\($n)", title: $title, here: ($here == "\($n)")}]}]};
      {windows: [{workspaces: [ws(1; "01"; "manager"), ws(10; "10"; "zsh"), ws(2; "02"; "zsh")]},
                 {workspaces: [ws(3; "03"; "build \($t)"), ws(4; "04"; "gone")]}]}' ;;
  "read-screen --workspace "*)
    case "$3" in
      workspace:2) printf 'compiling %s\n❯ \n' "$(tick screen)" ;;
      workspace:4) echo "not_found" >&2; exit 1 ;;
      *) printf 'IDLE_NO_WORK_AVAILABLE\n❯ \n' ;;
    esac ;;
  *) echo "unexpected: $*" >&2; exit 64 ;;
esac
STUB
  chmod +x "$C/cmux"
  cidle() { # <env ...> -- <worker-idle args>
    local vars=()
    while [ "$1" != "--" ]; do vars+=("$1"); shift; done; shift
    env -u TMUX -u HERDR_ENV -u CMUX_WORKSPACE_ID -u CMUX_SURFACE_ID -u AUTOCODER_MUX -u AUTOCODER_TMUX_SOCKET \
      PATH="$C:$PATH" CMUX_STUB="$C" AUTOCODER_IDLE_SETTLE_SECONDS=0.2 ${vars[@]+"${vars[@]}"} "$IDLE" "$@" 2>&1
  }

  OUT=$(cidle -- --mux cmux --pane workspace:10); RC=$?
  assert_eq "cmux: a finished workspace is IDLE (exit 0)" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
  OUT=$(cidle -- --mux cmux --pane "$IDLE_ID"); RC=$?
  assert_eq "cmux: a workspace can be named by UUID" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
  OUT=$(cidle -- --mux cmux --pane workspace:2); RC=$?
  assert_eq "cmux: a changing screen is BUSY (exit 1)" "1" "$RC"
  assert_contains "cmux: and says why" "content changed" "$OUT"
  OUT=$(cidle -- --mux cmux --pane workspace:3); RC=$?
  assert_eq "cmux: a changing title is BUSY" "1 BUSY" "$RC $(awk '{print $2}' <<< "$OUT")"
  OUT=$(cidle -- --mux cmux --pane workspace:4)
  assert_contains "cmux: an unreadable workspace is not IDLE" "UNKNOWN" "$OUT"

  OUT=$(cidle CMUX_HERE=1 CMUX_WORKSPACE_ID=$SELF_ID -- --mux cmux --all); RC=$?
  assert_eq "cmux: --all covers every window, minus our own" \
    "workspace:1 SELF,workspace:10 IDLE,workspace:2 BUSY,workspace:3 BUSY,workspace:4 UNKNOWN" \
    "$(awk '{print $1 " " $2}' <<< "$OUT" | paste -sd, -)"
  assert_eq "cmux: --all exits 0 with an idle workspace" "0" "$RC"
  OUT=$(cidle CMUX_HERE=1 -- --mux cmux --all --json)
  assert_eq "cmux: --all --json is valid and leaves our own out" "workspace:10,workspace:2,workspace:3,workspace:4" \
    "$(jq -r 'map(.pane) | join(",")' <<< "$OUT")"

  # Our own workspace is refused under either name, however cmux tells us who we are.
  for me in "CMUX_HERE=1" "CMUX_WORKSPACE_ID=$SELF_ID" "CMUX_WORKSPACE_ID=workspace:1"; do
    for name in workspace:1 "$SELF_ID" "$(tr 'A-F' 'a-f' <<< "$SELF_ID")"; do
      OUT=$(cidle "$me" -- --mux cmux --pane "$name"); RC=$?
      assert_eq "cmux: own workspace refused ($me, $name)" "2 yes" \
        "$RC $(grep -q 'own pane' <<< "$OUT" && echo yes || echo no)"
    done
  done
  OUT=$(cidle CMUX_HERE=1 -- --mux cmux --pane 1); RC=$?
  assert_eq "cmux: a bare index is refused, it could be our own" "2" "$RC"
  OUT=$(cidle CMUX_TREE_FAIL=1 -- --mux cmux --pane workspace:10); RC=$?
  assert_eq "cmux: cannot tell which is ours, so it refuses to judge" "2" "$RC"
  assert_eq "cmux: it only ever reads" "" "$(grep -vE '^(tree --all|--json --id-format both tree --all|read-screen .*)$' "$C/calls")"
  rm -rf "$C"
else
  echo "SKIP: jq not installed, cmux checks not run"
fi

# ── herdr (#700): a stub too. A pane whose `agent read` fails while `agent list`
#    still gives it a title is UNKNOWN, not IDLE: the title alone never changes.
if command -v jq >/dev/null 2>&1; then
  H=$(mktemp -d)
  cat > "$H/herdr" <<'STUB'
#!/bin/bash
case "$*" in
  "workspace list") exit 0 ;;                   # herdr_is_running's probe
  "pane current") exit 1 ;;                     # not inside a herdr pane
  "agent list")
    printf '%s\n' '{"result":{"agents":[{"pane_id":"p1","agent_status":"idle","terminal_title":"zsh"},{"pane_id":"p2","agent_status":"idle","terminal_title":"claude"}]}}' ;;
  "agent read p1 "*) printf 'IDLE_NO_WORK_AVAILABLE\n❯ \n' ;;
  "agent read p2 "*) echo "pane not readable" >&2; exit 1 ;;
  *) echo "unexpected: $*" >&2; exit 64 ;;
esac
STUB
  chmod +x "$H/herdr"
  hidle() {
    env -u TMUX -u HERDR_ENV -u CMUX_WORKSPACE_ID -u CMUX_SURFACE_ID -u AUTOCODER_MUX -u AUTOCODER_TMUX_SOCKET \
      PATH="$H:$PATH" AUTOCODER_IDLE_SETTLE_SECONDS=0.2 "$IDLE" "$@" 2>&1
  }
  OUT=$(hidle --mux herdr --pane p1); RC=$?
  assert_eq "herdr: a readable finished pane is IDLE (exit 0)" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
  OUT=$(hidle --mux herdr --pane p2); RC=$?
  assert_eq "herdr: an unreadable pane with a title is UNKNOWN (exit 2)" "2 UNKNOWN" "$RC $(awk '{print $2}' <<< "$OUT")"
  rm -rf "$H"
else
  echo "SKIP: jq not installed, herdr checks not run"
fi

if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not installed"
  echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
  [ "$FAIL" -eq 0 ]; exit
fi

SOCK="worker-idle-test-$$"
TM="tmux -L $SOCK"
cleanup() { $TM kill-server >/dev/null 2>&1; }
trap cleanup EXIT

# ── Fixture 1: a pane that LOOKS idle the way the old heuristic looked at it —
#    a bare `❯` prompt on the last line — but is actively working: a status
#    line above it ticks an elapsed timer, exactly like the real TUI. The old
#    rule called this idle. It must read BUSY.
$TM new-session -d -s busy -x 100 -y 20 \
  "printf '● Bash(npm run build)\n'; i=0; while :; do i=\$((i+1)); printf '\r✽ Determining… (%dm %ds · ↓ 25.8k tokens)\n❯ \n' \$((i/60)) \$((i%60)); sleep 1; done" \
  >/dev/null 2>&1
BUSY_PANE=$($TM list-panes -t busy -F '#{pane_id}' | head -1)

# ── Fixture 2: a genuinely finished worker — emitted the idle sentinel and
#    stopped producing output.
$TM new-session -d -s idle -x 100 -y 20 \
  "printf 'IDLE_NO_WORK_AVAILABLE\n❯ \n'; sleep 600" >/dev/null 2>&1
IDLE_PANE=$($TM list-panes -t idle -F '#{pane_id}' | head -1)

sleep 2  # let both panes render

export AUTOCODER_IDLE_SETTLE_SECONDS=3
export AUTOCODER_TMUX_SOCKET="$SOCK"

# ── Test 1: the regression itself. Bare prompt + live work => BUSY, exit 1.
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$BUSY_PANE" 2>&1); RC=$?
assert_eq "working pane with bare prompt is BUSY (exit 1)" "1" "$RC"
assert_contains "busy verdict is reported" "BUSY" "$OUT"

# ── Test 2: a truly finished pane reads IDLE, exit 0. Guards against
#    over-correcting into "always busy", which would stall every dispatch.
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$IDLE_PANE" 2>&1); RC=$?
assert_eq "finished pane is IDLE (exit 0)" "0" "$RC"
assert_contains "idle verdict is reported" "IDLE" "$OUT"

# ── Test 2b (#690): a pane that is not there is UNKNOWN, never IDLE. tmux
#    display-message answers "|" with exit 0 for a missing pane, which used to
#    make two equal samples and send work to a dead worker.
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane %999 --settle-seconds 0.2 2>&1); RC=$?
assert_eq "missing pane is UNKNOWN (exit 2)" "2 UNKNOWN" "$RC $(awk '{print $2}' <<< "$OUT")"
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane %999 --settle-seconds 0.2 --json 2>&1)
assert_contains "missing pane is UNKNOWN in --json" '"state":"UNKNOWN"' "$OUT"

$TM new-session -d -s gone -x 100 -y 20 "printf 'IDLE_NO_WORK_AVAILABLE\n'; sleep 600" >/dev/null 2>&1
GONE_PANE=$($TM list-panes -t gone -F '#{pane_id}' | head -1)
(sleep 1.5; $TM kill-session -t gone) >/dev/null 2>&1 &
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$GONE_PANE" --settle-seconds 5 2>&1); RC=$?
wait
assert_eq "pane that goes away between the samples is UNKNOWN" "2 UNKNOWN" "$RC $(awk '{print $2}' <<< "$OUT")"
assert_contains "and the second sample is what noticed" "during the settle window" "$OUT"

# A pane with nothing on its screen is still there: it is judged, not UNKNOWN.
$TM new-session -d -s blank -x 100 -y 20 "sleep 600" >/dev/null 2>&1
BLANK_PANE=$($TM list-panes -t blank -F '#{pane_id}' | head -1)
sleep 1
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$BLANK_PANE" --settle-seconds 1 2>&1); RC=$?
assert_eq "blank but live pane is still IDLE" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"

# ── Test 2d (#687): a live headless heartbeat decides without a capture. Written through the library and owned
#    by a throwaway sleep; AUTOCODER_OWNER_PID makes it headless, and an interactive one is the same file with
#    its mode rewritten. The test's private XDG_STATE_HOME holds them.
LIB="$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh"
HB_DIR=$(mktemp -d)
trap 'cleanup; kill $HB_OWNERS 2>/dev/null; rm -rf "$HB_DIR"' EXIT
HB_OWNERS=""
beat() { # beat <tmux pane> <mode> <state> [key=value ...]; starts a new owner, in $HB_OWNER
  local pane="$1" mode="$2" f; shift 2
  sleep 300 & HB_OWNER=$!; HB_OWNERS="$HB_OWNERS $HB_OWNER"
  ( cd "$HB_DIR" && env -u HERDR_PANE_ID -u CMUX_WORKSPACE_ID TMUX_PANE="$pane" AUTOCODER_OWNER_PID="$HB_OWNER" \
      bash -c 'source "$1"; shift; heartbeat_write "$@"' _ "$LIB" "$@" )
  [ "$mode" = interactive ] || return 0
  f=$(cd "$HB_DIR" && bash -c 'source "$1"; heartbeat_path' _ "$LIB")
  python3 -I -c 'import json, sys; h = json.load(open(sys.argv[1])); h["mode"] = "interactive"
json.dump(h, open(sys.argv[1], "w"))' "$f"
}
verdict() { env -u TMUX -u TMUX_PANE "$IDLE" --pane "$1" --settle-seconds 1 2>&1; }

beat "$BLANK_PANE" headless working issue=7
OUT=$(verdict "$BLANK_PANE"); RC=$?
assert_eq "a silent pane with a live headless working heartbeat is BUSY" "1 BUSY" "$RC $(awk '{print $2}' <<< "$OUT")"
assert_contains "the heartbeat is the reason" "headless heartbeat: working #7" "$OUT"
kill "$HB_OWNER"; wait "$HB_OWNER" 2>/dev/null
OUT=$(verdict "$BLANK_PANE"); RC=$?
assert_eq "the same pane with a stale heartbeat falls back to scraping" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
assert_contains "and says why" "no output for" "$OUT"

beat "$BLANK_PANE" headless testing issue=7
OUT=$(verdict "$BLANK_PANE"); RC=$?
assert_eq "a headless testing heartbeat is BUSY" "1 BUSY" "$RC $(awk '{print $2}' <<< "$OUT")"
kill "$HB_OWNER"; wait "$HB_OWNER" 2>/dev/null

beat "$BUSY_PANE" headless idle
OUT=$(verdict "$BUSY_PANE"); RC=$?
assert_eq "a live headless idle heartbeat is IDLE without a capture" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
kill "$HB_OWNER"; wait "$HB_OWNER" 2>/dev/null

beat "$BLANK_PANE" headless auth_error issue=7
OUT=$(verdict "$BLANK_PANE"); RC=$?
assert_eq "a headless auth_error is not IDLE" "1 BUSY" "$RC $(awk '{print $2}' <<< "$OUT")"
assert_contains "the error state is named in the reason" "headless heartbeat: auth_error #7" "$OUT"
kill "$HB_OWNER"; wait "$HB_OWNER" 2>/dev/null

beat "$BLANK_PANE" interactive working issue=7
OUT=$(verdict "$BLANK_PANE"); RC=$?
assert_eq "an interactive working heartbeat is not trusted: the pane is scraped" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --all --json --settle-seconds 0.2 2>&1)
assert_contains "--all scrapes it too" "\"pane\":\"$BLANK_PANE\",\"state\":\"IDLE\"" "$OUT"
kill "$HB_OWNER"; wait "$HB_OWNER" 2>/dev/null

# ── Test 2c (#691): with remain-on-exit, a pane whose process has ended stays on
#    screen and can still be captured. It is a dead worker, not a free one.
$TM new-session -d -s dead -x 100 -y 20 "printf 'IDLE_NO_WORK_AVAILABLE\n'; read -r _" >/dev/null 2>&1
$TM set-option -w -t dead remain-on-exit on
DEAD_PANE=$($TM list-panes -t dead -F '#{pane_id}' | head -1)
sleep 1
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$DEAD_PANE" --settle-seconds 0.2 2>&1); RC=$?
assert_eq "remain-on-exit pane is IDLE while its process runs" "0 IDLE" "$RC $(awk '{print $2}' <<< "$OUT")"
$TM send-keys -t "$DEAD_PANE" Enter
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$($TM display-message -p -t "$DEAD_PANE" '#{pane_dead}')" = 1 ] && break
  sleep 0.5
done
assert_eq "fixture: the pane is dead but still on screen" "1" "$($TM display-message -p -t "$DEAD_PANE" '#{pane_dead}')"
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --pane "$DEAD_PANE" --settle-seconds 0.2 2>&1); RC=$?
assert_eq "dead pane kept by remain-on-exit is UNKNOWN (exit 2)" "2 UNKNOWN" "$RC $(awk '{print $2}' <<< "$OUT")"
OUT=$(env -u TMUX -u TMUX_PANE "$IDLE" --all --settle-seconds 0.2 2>&1)
assert_eq "--all reports the dead pane UNKNOWN too" "UNKNOWN" "$(awk -v p="$DEAD_PANE" '$1 == p {print $2}' <<< "$OUT")"

# ── Test 3: the caller's own pane is refused as a dispatch target. This is the
#    bug where the manager typed a worker prompt into its own input box.
OUT=$(TMUX_PANE="$IDLE_PANE" "$IDLE" --pane "$IDLE_PANE" 2>&1); RC=$?
assert_eq "own pane is refused (exit 2)" "2" "$RC"
assert_contains "own-pane refusal explains itself" "own pane" "$OUT"

# ── Test 4: --all excludes the caller's pane rather than classifying it.
OUT=$(TMUX_PANE="$IDLE_PANE" "$IDLE" --all 2>&1)
assert_contains "--all marks own pane SELF" "SELF" "$OUT"
assert_contains "--all still classifies the other pane BUSY" "BUSY" "$OUT"

# ── Test 5: the removed heuristic must not come back into the docs. A bare
#    prompt listed as an idle indicator is what caused this.
for doc in "$ROOT/plugins/autocoder/commands/monitor-workers.md" \
           "$ROOT/.agent/workflows/monitor-workers.md" \
           "$ROOT/plugins/autocoder/commands/manager-handoff.md" \
           "$ROOT/plugins/autocoder/commands/manager-resume.md"; do
  if grep -qE '^- Bare prompt .❯. with no active tool calls' "$doc" 2>/dev/null; then
    echo "FAIL: $(basename "$doc") still lists a bare prompt as an idle indicator"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: $(basename "$doc") does not list a bare prompt as an idle indicator"
    PASS=$((PASS + 1))
  fi
done

# ── Test 6: modernize's swarm dispatch is EXECUTABLE code, and it carried the
#    same bug in a worse form: it grepped the last 15 lines for `❯|╰|$` and
#    auto-dispatched on a hit. `╰` is part of the TUI's own border, so every
#    busy worker matched. It must not pattern-match a prompt again.
MOD="$ROOT/plugins/modernize/commands/modernize.md"
if grep -qE 'grep -qiE "\(no\.\*issues\|waiting\|idle\|╰\|❯' "$MOD" 2>/dev/null; then
  echo "FAIL: modernize.md still dispatches on a prompt-character grep"; FAIL=$((FAIL + 1))
else
  echo "PASS: modernize.md does not dispatch on a prompt-character grep"; PASS=$((PASS + 1))
fi
# Since #493 modernize dispatches nothing itself: it files the plan's phases as issues
# and the fix-loop swarm claims them, so no idle-pane detection is left to get wrong.
assert_eq "modernize.md types nothing into worker panes (#493)" "no" \
  "$(grep -qE 'tmux send-keys|cmux send' "$MOD" && echo yes || echo no)"

# ── Test 7: the README's "How Dispatching Works" examples are copy-pasted by
#    operators, so a stale `capture-pane | tail -15  # Check` there reintroduces
#    the rule regardless of what the commands say.
RM="$ROOT/plugins/autocoder/README.md"
assert_eq "README does not teach a tail-based idle check" "0" \
  "$(grep -cE 'read-screen .*# Check if idle|capture-pane .*tail -15 +# Check' "$RM")"
assert_eq "README points at worker-idle" "yes" \
  "$(grep -q 'worker-idle' "$RM" && echo yes || echo no)"

# ── Test 8: Claude and Antigravity copies of Step 3 stay in parity (CLAUDE.md
#    requires it; the wrong rule lived in both).
A=$(sed -n '/### Step 3: Decide Which Workers Are Idle/,/### Step 4:/p' "$ROOT/plugins/autocoder/commands/monitor-workers.md")
B=$(sed -n '/### Step 3: Decide Which Workers Are Idle/,/### Step 4:/p' "$ROOT/.agent/workflows/monitor-workers.md")
assert_eq "Step 3 is identical in plugins/ and .agent/" "same" "$([ "$A" = "$B" ] && echo same || echo differs)"
assert_eq "Step 3 is non-empty" "yes" "$([ -n "$A" ] && echo yes || echo no)"

TOTAL=$((PASS + FAIL))
echo "$PASS passed / $FAIL failed / $TOTAL total"
[ "$FAIL" -eq 0 ]
