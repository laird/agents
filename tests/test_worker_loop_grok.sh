#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_loop_grok.sh — the Grok adapter of the shared headless loop (#657).
#
# A stub `grok` on PATH records every call; a stub `sleep` returns at once. Each case
# runs in its own private temp repo with `issueSource: file`. The loop itself is
# covered by tests/test_worker_loop.sh.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$2', got '$3'"; fi; }
has()   { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "no '$2' in: $3" ;; esac; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN"

# Stub grok: log the arguments (one bracketed word each), print a real-shaped stream,
# optionally hand an issue back, touch a file, or fail on given call numbers.
cat > "$BIN/grok" <<'EOF'
#!/bin/bash
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/count"
{ printf '[%s]' "$@"; echo; } >> "$STUB_DIR/grok.log"
head -c 1 >> "$STUB_DIR/stdin.log"
if [ -n "${STUB_NO_PLUGIN:-}" ]; then
  case "$*" in
    *streaming-messages-json*)
      echo '{"type":"system","subtype":"init","session_id":"01a298a1-9d19","model":"grok-4.7","cwd":"/tmp","slash_commands":["compact","fix-loop"]}'
      echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"Unknown command: /fix","total_cost_usd":0.0,"usage":{"input_tokens":0,"output_tokens":0}}' ;;
    *) echo "Unknown command: /fix" ;;
  esac
  exit 0
fi
case "$2" in /gate) [ -z "${STUB_HANDOFF:-}" ] || echo "$STUB_HANDOFF" > "$AUTOCODER_NEXT_FIX_FILE" ;; esac
[ -z "${STUB_TOUCH:-}" ] || touch "$STUB_TOUCH"
case "$*" in *streaming-messages-json*)
  echo '{"type":"system","subtype":"init","session_id":"01a298a1-9d19","model":"grok-4.7","cwd":"/tmp","slash_commands":["fix","gate","full-regression-test"]}'
  echo '{"type":"assistant","message":{"model":"grok-4.7","content":[{"type":"text","text":"working"}],"usage":{"input_tokens":128000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}'
  echo '{"type":"result","subtype":"success","is_error":false,"duration_ms":2511,"num_turns":3,"result":"done","total_cost_usd":0.25,"usage":{"input_tokens":100,"output_tokens":7,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}' ;;
esac
case " ${STUB_FAIL_CALLS:-} " in *" $n "*) exit 1 ;; esac
exit 0
EOF
printf '#!/bin/bash\necho "$*" >> "$STUB_DIR/sleep.log"\n' > "$BIN/sleep"
chmod +x "$BIN/grok" "$BIN/sleep"

# new_repo <name>: a private repo with the file backend; sets R and STUB_DIR.
new_repo() {
  R="$TMP/$1"; STUB_DIR="$TMP/$1.stub"
  mkdir -p "$R/.issues/open" "$R/.issues/working" "$R/.issues/blocked" "$R/.issues/closed" "$STUB_DIR" "$R/.autocoder/loops"
  git -C "$R" init -q
  git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource": "file", "issueDir": "%s/.issues"}\n' "$R" > "$R/.autocoder.json"
  : > "$STUB_DIR/grok.log"; : > "$STUB_DIR/sleep.log"; : > "$STUB_DIR/stdin.log"
}
add_issue() {  # add_issue <n> [priority]
  { printf -- '---\nnumber: %s\ntitle: Issue %s\n' "$1" "$1"
    [ -z "${2:-}" ] || printf 'priority: %s\n' "$2"
    printf 'labels: [bug%s]\nstatus: open\n---\nBody.\n' "${2:+, $2}"
  } > "$R/.issues/open/$(printf '%03d' "$1").md"
}
LOOP_ENV=()
loop() {  # loop <script path> [args...]
  local script="$1"; shift
  (cd "$R" && env -u ISSUE_SOURCE -u AUTOCODER_WORK_JSON -u AUTOCODER_LOOP_DIR -u AUTOCODER_NEXT_FIX_FILE \
     -u AUTOCODER_WORKER_MODEL -u AUTOCODER_GROK_BACKGROUND_S -u WORKER_MODEL -u AUTOCODER_STREAM -u AUTOCODER_METRICS \
     PATH="$BIN:$PATH" STUB_DIR="$STUB_DIR" AUTOCODER_LOG_DIR="$STUB_DIR/logs" AUTOCODER_LOOP_POLL_S=5 \
     ${LOOP_ENV[@]+"${LOOP_ENV[@]}"} timeout 60 bash "$script" "$@" 2>&1 <<< "typed input")
}
STATE() { echo "$R/.autocoder/loops/grok-fix-loop.$1"; }
calls() { wc -l < "$STUB_DIR/grok.log" | tr -d ' '; }
FLAGS="[--trust][--always-approve][--background-wait-timeout][7200]"
JSON="[--output-format][streaming-messages-json]"

# ── Idle: no Grok call ────────────────────────────────────────────────────
new_repo idle
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 2); RC=$?
check "idle: loop ends 0" 0 "$RC"
check "idle: grok is never started" 0 "$(calls)"
has   "idle: sleeps" "no work; sleeping 1m" "$OUT"

# ── The gate's issue goes to one headless session ─────────────────────────
new_repo work
add_issue 1 P1
LOOP_ENV=(WORKER_MODEL=sonnet)
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 1); RC=$?
LOOP_ENV=()
check "work: loop ends 0" 0 "$RC"
check "work: the gate claimed #1" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
check "work: one session with the headless flags, and no Claude model name" "[-p][/fix 1]$FLAGS$JSON" "$(cat "$STUB_DIR/grok.log")"
check "work: stdin is empty" "" "$(cat "$STUB_DIR/stdin.log")"
has   "work: the stream is rendered" "grok-4.7" "$OUT"
has   "work: the context share is of Grok's 256k window" "ctx 50%" "$OUT"
check "work: the raw transcript is kept" 3 "$(cat "$STUB_DIR"/logs/worker-*-fix-1-*.jsonl | wc -l | tr -d ' ')"
has   "work: the session's cost is posted on the issue" "0.25" "$(cat "$R/.issues/working/001.md")"

new_repo plain
add_issue 1 P1
LOOP_ENV=(AUTOCODER_STREAM=0 AUTOCODER_GROK_BACKGROUND_S=60)
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 1 --model grok-4.6)
LOOP_ENV=()
check "plain: --model and the background limit reach grok" \
  "[-p][/fix 1][--trust][--always-approve][--background-wait-timeout][60][-m][grok-4.6]" "$(cat "$STUB_DIR/grok.log")"

# ── Without the plugin, Grok does nothing and exits 0: that is a failed pass ─
for stream in 1 0; do
  new_repo "noplugin$stream"
  add_issue 1 P1
  LOOP_ENV=(STUB_NO_PLUGIN=1 AUTOCODER_STREAM=$stream)
  OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 4 --max-iterations 2); RC=$?
  LOOP_ENV=()
  check "no plugin (stream $stream): the loop goes on" 0 "$RC"
  has   "no plugin (stream $stream): says why" "no /fix command" "$OUT"
  has   "no plugin (stream $stream): backs off" "backing off 120s" "$OUT"
  check "no plugin (stream $stream): no metrics comment on the issue" 0 "$(grep -c 'autocoder-metrics' "$R/.issues/working/001.md")"
done

# ── Triage, and an issue the session hands back ───────────────────────────
new_repo triage
add_issue 3
LOOP_ENV=(STUB_HANDOFF=5)
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 2)
LOOP_ENV=()
check "triage: a /gate session, then the handed-back issue" "[-p][/gate] [-p][/fix 5]" \
  "$(grep -oE '^\[-p\]\[[^]]*\]' "$STUB_DIR/grok.log" | tr '\n' ' ' | sed 's/ $//')"

# ── Stop, pause, backoff ──────────────────────────────────────────────────
new_repo stop
add_issue 1 P1
LOOP_ENV=(STUB_TOUCH="$(STATE stop)")
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 5); RC=$?
LOOP_ENV=()
check "stop: loop ends 0" 0 "$RC"
check "stop: ends after the current pass" 1 "$(calls)"

new_repo pause
add_issue 1 P1
touch "$(STATE pause)"
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 1 --max-iterations 2)
check "pause: grok is not started" 0 "$(calls)"
check "pause: the gate did not run" yes "$([ -f "$R/.issues/open/001.md" ] && echo yes || echo no)"

new_repo backoff
add_issue 1 P1
LOOP_ENV=(STUB_FAIL_CALLS="1 2 4")
OUT=$(loop "$SCRIPTS/worker-loop.sh" --agent grok --sleep 4 --max-iterations 4); RC=$?
LOOP_ENV=()
check "backoff: failed passes do not end the loop" 0 "$RC"
check "backoff: doubles, and a success resets it" "60s 120s 60s" \
  "$(printf '%s\n' "$OUT" | grep -o 'backing off [0-9]*s' | awk '{print $3}' | tr '\n' ' ' | sed 's/ $//')"

# ── The entry point, in the repo and in the plugin ────────────────────────
for script in "$ROOT/scripts/grok-fix-loop.sh" "$SCRIPTS/grok-fix-loop.sh"; do
  where="$(basename "$(dirname "$(dirname "$script")")")/scripts"
  new_repo "entry-$(basename "$(dirname "$(dirname "$script")")")"
  OUT=$(loop "$script" --sleep 1 --max-iterations 1 --issue 7); RC=$?
  check "grok-fix-loop.sh ($where): ends 0" 0 "$RC"
  has   "grok-fix-loop.sh ($where): runs the issue in grok" "[-p][/fix 7]" "$(cat "$STUB_DIR/grok.log")"
done
cmp -s "$ROOT/scripts/grok-fix-loop.sh" "$SCRIPTS/grok-fix-loop.sh" \
  && ok "both copies of grok-fix-loop.sh match" || bad "both copies of grok-fix-loop.sh match" "copy one over the other"

# ── Refusals ──────────────────────────────────────────────────────────────
OUT=$(bash -c 'source "$1/worker-loop-adapters/grok.sh"; PATH=/nonexistent; adapter_check' _ "$SCRIPTS" 2>&1); RC=$?
check "adapter_check: fails without the grok CLI" 1 "$RC"
has   "adapter_check: says why" "not on PATH" "$OUT"
OUT=$(bash -c 'source "$1/worker-loop-adapters/grok.sh"; adapter_run nonsense "" /dev/null' _ "$SCRIPTS" 2>&1); RC=$?
check "adapter_run: refuses an unknown phase" 2 "$RC"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
