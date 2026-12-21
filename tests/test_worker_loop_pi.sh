#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_loop_pi.sh — the Pi adapter of the shared headless loop (#656).
#
# A stub `pi` on PATH records every call; a stub `sleep` returns at once. Each case
# runs in its own private temp repo with `issueSource: file`. The loop itself is
# covered by tests/test_worker_loop.sh.

AGENT=pi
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
mkdir -p "$BIN" "$TMP/home"

# The stub logs its arguments (one bracketed word each) and what it finds on stdin,
# prints STUB_SAY, and can touch a file or fail on given call numbers.
cat > "$BIN/$AGENT" <<'STUB'
#!/bin/bash
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/count"
{ printf '[%s]' "$@"; echo; } >> "$STUB_DIR/calls.log"
head -c 1 >> "$STUB_DIR/stdin.log"
printf '%b\n' "${STUB_SAY:-all done}"
[ -z "${STUB_TOUCH:-}" ] || touch "$STUB_TOUCH"
case " ${STUB_FAIL_CALLS:-} " in *" $n "*) exit 1 ;; esac
exit 0
STUB
printf '#!/bin/bash\necho "$*" >> "$STUB_DIR/sleep.log"\n' > "$BIN/sleep"
chmod +x "$BIN/$AGENT" "$BIN/sleep"

# new_repo <name>: a private repo with the file backend; sets R and STUB_DIR.
new_repo() {
  R="$TMP/$1"; STUB_DIR="$TMP/$1.stub"
  mkdir -p "$R/.issues/open" "$R/.issues/working" "$R/.issues/blocked" "$R/.issues/closed" "$STUB_DIR" "$R/.autocoder/loops"
  git -C "$R" init -q
  git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource": "file", "issueDir": "%s/.issues"}\n' "$R" > "$R/.autocoder.json"
  : > "$STUB_DIR/calls.log"; : > "$STUB_DIR/sleep.log"; : > "$STUB_DIR/stdin.log"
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
     -u AUTOCODER_WORKER_MODEL -u AUTOCODER_DROID_FLAGS -u PI_BIN -u PI_ARGS -u PI_LOOP_SLEEP \
     -u PI_CODING_AGENT_DIR -u IDLE_SLEEP_MINUTES HOME="$TMP/home" WORKER_MODEL=sonnet \
     PATH="$BIN:$PATH" STUB_DIR="$STUB_DIR" AUTOCODER_LOG_DIR="$STUB_DIR/logs" AUTOCODER_LOOP_POLL_S=5 \
     ${LOOP_ENV[@]+"${LOOP_ENV[@]}"} timeout 60 bash "$script" "$@" 2>&1 <<< "typed input")
}
run() { loop "$SCRIPTS/worker-loop.sh" --agent "$AGENT" "$@"; }
STATE() { echo "$R/.autocoder/loops/$AGENT-fix-loop.$1"; }
calls() { wc -l < "$STUB_DIR/calls.log" | tr -d ' '; }
backoffs() { printf '%s\n' "$OUT" | grep -o 'backing off [0-9]*s' | awk '{print $3}' | paste -sd' '; }

# These repos have no /fix template, so the adapter loads the checkout's own.
SHIPPED="$SCRIPTS/worker-loop-adapters/../../../../.pi/prompts/fix.md"
CALL="[-p][-a][--prompt-template][$SHIPPED]"

# ── Idle: the CLI is never started ────────────────────────────────────────
new_repo idle
OUT=$(run --sleep 1 --max-iterations 2); RC=$?
check "idle: loop ends 0" 0 "$RC"
check "idle: no model call" 0 "$(calls)"
has   "idle: sleeps" "no work; sleeping 1m" "$OUT"

# ── The gate's issue goes to one headless session ─────────────────────────
new_repo work
add_issue 1 P1
OUT=$(run --sleep 1 --max-iterations 1); RC=$?
check "work: loop ends 0" 0 "$RC"
check "work: the gate claimed #1" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
check "work: one session, the old driver's flags, no Claude model name" "$CALL[/fix 1]" "$(cat "$STUB_DIR/calls.log")"
check "work: stdin is empty" "" "$(cat "$STUB_DIR/stdin.log")"
has   "work: the output reaches the pane" "all done" "$OUT"
check "work: and the transcript" "all done" "$(cat "$STUB_DIR"/logs/worker-*-fix-1-*.jsonl)"

# ── "No work" on a claimed issue backs off; the words mid-answer do not ───
new_repo nowork
add_issue 1 P1
LOOP_ENV=(STUB_SAY='nothing to do\nIDLE_NO_WORK_AVAILABLE \n')
OUT=$(run --sleep 4 --max-iterations 2)
check "no work: counts as a failed pass" "60s 120s" "$(backoffs)"
LOOP_ENV=(STUB_SAY='IDLE_NO_WORK_AVAILABLE\nis what an idle tick prints')
OUT=$(run --sleep 4 --max-iterations 1)
LOOP_ENV=()
check "no work: only the last line counts" "" "$(backoffs)"

# ── Triage names the plan file and the issue functions ────────────────────
new_repo triage
add_issue 3
OUT=$(run --sleep 1 --max-iterations 1)
check "triage: one session" 1 "$(calls)"
has   "triage: names this worktree's plan" "'$(git -C "$R" rev-parse --absolute-git-dir)/autocoder-work.json'" "$(cat "$STUB_DIR/calls.log")"
has   "triage: names the issue functions" "source '$SCRIPTS/issue-fns.sh'" "$(cat "$STUB_DIR/calls.log")"

# ── Stop, pause, backoff ──────────────────────────────────────────────────
new_repo stop
add_issue 1 P1
LOOP_ENV=(STUB_TOUCH="$(STATE stop)")
OUT=$(run --sleep 1 --max-iterations 5); RC=$?
LOOP_ENV=()
check "stop: loop ends 0" 0 "$RC"
check "stop: ends after the current pass" 1 "$(calls)"

new_repo pause
add_issue 1 P1
touch "$(STATE pause)"
OUT=$(run --sleep 1 --max-iterations 2)
check "pause: no model call" 0 "$(calls)"
check "pause: the gate did not run" yes "$([ -f "$R/.issues/open/001.md" ] && echo yes || echo no)"

new_repo backoff
add_issue 1 P1
LOOP_ENV=(STUB_FAIL_CALLS="1 2 4")
OUT=$(run --sleep 4 --max-iterations 4); RC=$?
LOOP_ENV=()
check "backoff: failed passes do not end the loop" 0 "$RC"
check "backoff: doubles, and a success resets it" "60s 120s 60s" "$(backoffs)"

# ── The /fix template: the project's own, the user's, or the shipped copy ──
new_repo project
mkdir -p "$R/.pi/prompts"; echo 'Fix $@' > "$R/.pi/prompts/fix.md"
LOOP_ENV=(PI_ARGS="--thinking high")
OUT=$(run --sleep 1 --max-iterations 1 --issue 7 --model openai/gpt-5)
check "template: the project's own is used; PI_ARGS and --model reach pi" \
  "[-p][-a][--thinking][high][--model][openai/gpt-5][/fix 7]" "$(cat "$STUB_DIR/calls.log")"
new_repo user
mkdir -p "$TMP/agent/prompts"; echo 'Fix $@' > "$TMP/agent/prompts/fix.md"
LOOP_ENV=(PI_CODING_AGENT_DIR="$TMP/agent")
OUT=$(run --sleep 1 --max-iterations 1 --issue 7)
LOOP_ENV=()
check "template: the user's own is used" "[-p][-a][/fix 7]" "$(cat "$STUB_DIR/calls.log")"
new_repo none
mkdir -p "$TMP/bare/a/b/c/worker-loop-adapters"; cp "$SCRIPTS/worker-loop-adapters/pi.sh" "$TMP/bare/a/b/c/worker-loop-adapters/"
OUT=$(cd "$R" && env -u PI_ARGS -u PI_CODING_AGENT_DIR HOME="$TMP/home" PATH="$BIN:$PATH" \
  bash -c 'source "$1"; adapter_check' _ "$TMP/bare/a/b/c/worker-loop-adapters/pi.sh" 2>&1); RC=$?
check "template: refuses to start without one" 1 "$RC"
has   "template: says why" "no /fix prompt template" "$OUT"

# ── Regression, and the old sleep setting ─────────────────────────────────
STUB_DIR="$STUB_DIR" PATH="$BIN:$PATH" bash -c 'SCRIPT_DIR=/s; source "$1"; adapter_run regression "" "$2"' _ \
  "$SCRIPTS/worker-loop-adapters/pi.sh" "$TMP/regression.log" >/dev/null 2>&1
has   "regression: names the runner" "bash '/s/regression-test.sh'" "$(tail -n 1 "$STUB_DIR/calls.log")"
new_repo sleep
LOOP_ENV=(PI_LOOP_SLEEP=90)
OUT=$(loop "$ROOT/scripts/pi-fix-loop.sh" --max-iterations 1)
LOOP_ENV=()
has   "PI_LOOP_SLEEP: seconds, rounded up to minutes" "sleeping 2m" "$OUT"
LOOP_ENV=(PI_LOOP_SLEEP=0)
OUT=$(loop "$ROOT/scripts/pi-fix-loop.sh" --max-iterations 1)
LOOP_ENV=()
has   "PI_LOOP_SLEEP: 0 still sleeps a minute" "sleeping 1m" "$OUT"

# ── The entry point ───────────────────────────────────────────────────────
new_repo entry
OUT=$(loop "$ROOT/scripts/$AGENT-fix-loop.sh" --sleep 1 --max-iterations 1 --issue 7); RC=$?
check "$AGENT-fix-loop.sh: ends 0" 0 "$RC"
check "$AGENT-fix-loop.sh: runs the issue" "$CALL[/fix 7]" "$(cat "$STUB_DIR/calls.log")"

# ── Refusals ──────────────────────────────────────────────────────────────
OUT=$(bash -c 'source "$1"; PATH=/nonexistent; adapter_check' _ "$SCRIPTS/worker-loop-adapters/$AGENT.sh" 2>&1); RC=$?
check "adapter_check: fails without the CLI" 1 "$RC"
has   "adapter_check: says why" "not on PATH" "$OUT"
OUT=$(bash -c 'source "$1"; adapter_run nonsense "" /dev/null' _ "$SCRIPTS/worker-loop-adapters/$AGENT.sh" 2>&1); RC=$?
check "adapter_run: refuses an unknown phase" 2 "$RC"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
