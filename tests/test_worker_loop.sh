#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_loop.sh — the shared headless loop and its claude adapter (#653).
#
# worker-loop.sh runs fix-loop-gate.sh in shell each tick, so an idle tick must not
# start an agent session. A stub `claude` on PATH records every call; a stub `sleep`
# returns at once, so backoff and idle sleeps cost nothing. Each case runs in its
# own private temp repo with `issueSource: file`, never in this checkout's config.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$2', got '$3'"; fi; }
has()   { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "no '$2' in: $3" ;; esac; }
lacks() { case "$3" in *"$2"*) bad "$1" "found '$2' in: $3" ;; *) ok "$1" ;; esac; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN"

# Stub claude: log the call and the loop's exports; optionally hand an issue back
# (STUB_HANDOFF), touch a file (STUB_TOUCH), or fail on given call numbers.
cat > "$BIN/claude" <<'EOF'
#!/bin/bash
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/count"
printf '%s\n' "$*" >> "$STUB_DIR/claude.log"
printf 'owner=%s work=%s next=%s\n' "${AUTOCODER_OWNER_PID:-}" "${AUTOCODER_WORK_JSON:-}" "${AUTOCODER_NEXT_FIX_FILE:-}" >> "$STUB_DIR/env.log"
case "$*" in *"/autocoder:gate"*) [ -z "${STUB_HANDOFF:-}" ] || echo "$STUB_HANDOFF" > "$AUTOCODER_NEXT_FIX_FILE" ;; esac
[ -z "${STUB_TOUCH:-}" ] || touch "$STUB_TOUCH"
case " ${STUB_FAIL_CALLS:-} " in *" $n "*) exit 1 ;; esac
exit 0
EOF
cat > "$BIN/sleep" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB_DIR/sleep.log"
EOF
chmod +x "$BIN/claude" "$BIN/sleep"

# new_repo <name>: a private repo with the file backend; sets R and STUB_DIR.
new_repo() {
  R="$TMP/$1"; STUB_DIR="$TMP/$1.stub"
  mkdir -p "$R/.issues/open" "$R/.issues/working" "$R/.issues/blocked" "$R/.issues/closed" "$STUB_DIR"
  git -C "$R" init -q
  git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource": "file", "issueDir": "%s/.issues"}\n' "$R" > "$R/.autocoder.json"
  : > "$STUB_DIR/claude.log"; : > "$STUB_DIR/sleep.log"; : > "$STUB_DIR/env.log"
}

# add_issue <n> [priority]: an open issue; no priority makes it unprioritized.
add_issue() {
  local n="$1" p="${2:-}" labels="bug"
  [ -z "$p" ] || labels="bug, $p"
  printf -- '---\nnumber: %s\ntitle: Issue %s\n%slabels: [%s]\nstatus: open\n---\nBody.\n' \
    "$n" "$n" "${p:+priority: $p\n}" "$labels" | sed 's/\\n/\n/g' > "$R/.issues/open/$(printf '%03d' "$n").md"
}

# loop <script> [args...]: run a loop in $R with the stubs first on PATH.
# Extra environment goes in LOOP_ENV (an array of NAME=value).
LOOP_ENV=()
loop() {
  local script="$1"; shift
  (cd "$R" && env -u ISSUE_SOURCE -u AUTOCODER_WORK_JSON -u AUTOCODER_LOOP_DIR -u AUTOCODER_NEXT_FIX_FILE \
     PATH="$BIN:$PATH" STUB_DIR="$STUB_DIR" AUTOCODER_STREAM=0 AUTOCODER_METRICS=0 \
     AUTOCODER_LOG_DIR="$STUB_DIR/logs" AUTOCODER_LOOP_POLL_S=5 \
     ${LOOP_ENV[@]+"${LOOP_ENV[@]}"} \
     timeout 60 bash "$SCRIPTS/$script" "$@" 2>&1)
}
STATE() { echo "$R/.autocoder/loops/claude-fix-loop.$1"; }

# ── 1. An idle gate sleeps and never starts a claude session ──────────────
new_repo idle
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 3); RC=$?
check "idle: loop ends 0 at --max-iterations" 0 "$RC"
check "idle: no claude call on an idle tick" "" "$(cat "$STUB_DIR/claude.log")"
has   "idle: reports the idle tick" "no work; sleeping 1m" "$OUT"
check "idle: sleeps the full minute per idle tick (5 s steps)" 36 "$(wc -l < "$STUB_DIR/sleep.log" | tr -d ' ')"
has   "idle: status file ends 'stopped'" "	stopped" "$(cat "$(STATE status)")"
has   "idle: prints the idle sentinel worker-idle.sh reads" "IDLE_NO_WORK_AVAILABLE" "$OUT"
check "idle: the loop state is ignored by git" "" "$(git -C "$R" status --porcelain --untracked-files=all -- .autocoder)"
OUT=$(loop worker-loop.sh --agent claude --sleep 08 --max-iterations 1); RC=$?
check "idle: --sleep 08 is read as 8 minutes, not a bad octal" 0 "$RC"
has   "idle: --sleep 08 sleeps 8m" "sleeping 8m" "$OUT"

# ── 2. Gate exit 0 runs the adapter once with the plan's issue ────────────
new_repo work
add_issue 1 P1
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 1); RC=$?
check "work: loop ends 0" 0 "$RC"
check "work: the gate claimed #1" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
check "work: one headless fix session for #1" "-p --permission-mode bypassPermissions /autocoder:fix 1" "$(cat "$STUB_DIR/claude.log")"
WANT_PLAN="$(git -C "$R" rev-parse --absolute-git-dir)/autocoder-work.json"
ENV_LINE=$(head -1 "$STUB_DIR/env.log")
has   "work: AUTOCODER_WORK_JSON is this worktree's plan" "work=$WANT_PLAN " "$ENV_LINE"
lacks "work: AUTOCODER_OWNER_PID is set" "owner= " "$ENV_LINE"
case "$ENV_LINE" in *" next="?*) ok "work: AUTOCODER_NEXT_FIX_FILE is set" ;; *) bad "work: AUTOCODER_NEXT_FIX_FILE is set" "$ENV_LINE" ;; esac
check "work: no sleep after a successful pass" "" "$(cat "$STUB_DIR/sleep.log")"

# ── 3. Gate exit 2 stops the loop with a message ──────────────────────────
# (An invalid `branch` block is a gate exit 2. A missing issue source is not: the
# gate exits 1 on it, so the loop idles and prints the error each tick.)
new_repo config
printf '{"issueSource": "file", "issueDir": "%s/.issues", "branch": 5}\n' "$R" > "$R/.autocoder.json"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 3); RC=$?
check "config error: loop exits 2" 2 "$RC"
has   "config error: says why" "configuration error" "$OUT"
check "config error: no claude call" "" "$(cat "$STUB_DIR/claude.log")"

# ── 4. The stop file ends the loop after the current pass ─────────────────
new_repo stop
add_issue 1 P1
mkdir -p "$R/.autocoder/loops"
touch "$(STATE stop)"   # a stale stop file from an earlier loop is cleared at start
LOOP_ENV=(STUB_TOUCH="$(STATE stop)")
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 5); RC=$?
LOOP_ENV=()
check "stop: loop ends 0" 0 "$RC"
check "stop: exactly one pass ran (stale file cleared, new one honoured)" 1 "$(wc -l < "$STUB_DIR/claude.log" | tr -d ' ')"
has   "stop: says it stopped on the file" "stop file found" "$OUT"
check "stop: the stop file is removed" no "$([ -e "$(STATE stop)" ] && echo yes || echo no)"

# ── 5. The pause file skips ticks: no gate, no claude ─────────────────────
new_repo pause
add_issue 1 P1
mkdir -p "$R/.autocoder/loops"; touch "$(STATE pause)"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 2); RC=$?
check "pause: loop ends 0" 0 "$RC"
check "pause: the gate did not run (issue still open)" yes "$([ -f "$R/.issues/open/001.md" ] && echo yes || echo no)"
check "pause: no claude call" "" "$(cat "$STUB_DIR/claude.log")"
has   "pause: reports the pause" "paused" "$OUT"

# ── 6. A dispatch file bypasses the gate's pick ───────────────────────────
new_repo dispatch
mkdir -p "$R/.autocoder/loops"; echo 7 > "$(STATE dispatch)"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 1); RC=$?
check "dispatch: loop ends 0" 0 "$RC"
check "dispatch: runs the dispatched issue" "-p --permission-mode bypassPermissions /autocoder:fix 7" "$(cat "$STUB_DIR/claude.log")"
check "dispatch: the file is consumed" no "$([ -e "$(STATE dispatch)" ] && echo yes || echo no)"
echo "seven" > "$(STATE dispatch)"; : > "$STUB_DIR/claude.log"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 1)
has   "dispatch: a non-number is reported" "is not an issue number" "$OUT"
check "dispatch: a non-number runs nothing" "" "$(cat "$STUB_DIR/claude.log")"
check "dispatch: a non-number is removed" no "$([ -e "$(STATE dispatch)" ] && echo yes || echo no)"

# A paused loop leaves a dispatch queued and still sleeps between ticks.
new_repo pause-dispatch
mkdir -p "$R/.autocoder/loops"; touch "$(STATE pause)"; echo 7 > "$(STATE dispatch)"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 3); RC=$?
check "pause+dispatch: loop ends 0" 0 "$RC"
check "pause+dispatch: no claude call while paused" "" "$(cat "$STUB_DIR/claude.log")"
check "pause+dispatch: the dispatch waits for the pause to lift" 7 "$(cat "$(STATE dispatch)" 2>/dev/null)"
check "pause+dispatch: one poll sleep per paused tick, no spin" 3 "$(wc -l < "$STUB_DIR/sleep.log" | tr -d ' ')"
rm -f "$(STATE pause)"
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 1)
check "pause lifted: the queued dispatch runs" "-p --permission-mode bypassPermissions /autocoder:fix 7" "$(cat "$STUB_DIR/claude.log")"

# ── 7. A failed pass backs off, doubling, reset by success, never fatal ───
new_repo backoff
add_issue 1 P1
LOOP_ENV=(STUB_FAIL_CALLS="1 2 4")
OUT=$(loop worker-loop.sh --agent claude --sleep 4 --max-iterations 4); RC=$?
LOOP_ENV=()
check "backoff: failed passes do not end the loop" 0 "$RC"
check "backoff: every tick ran a session (claim, then resume)" 4 "$(wc -l < "$STUB_DIR/claude.log" | tr -d ' ')"
BACKOFFS=$(printf '%s\n' "$OUT" | grep -o 'backing off [0-9]*s' | tr '\n' ',')
check "backoff: 60s, doubled to 120s, reset to 60s after a success" "backing off 60s,backing off 120s,backing off 60s," "$BACKOFFS"
new_repo backoff-cap
add_issue 1 P1
LOOP_ENV=(STUB_FAIL_CALLS="1 2 3")
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 3)
LOOP_ENV=()
BACKOFFS=$(printf '%s\n' "$OUT" | grep -o 'backing off [0-9]*s' | tr '\n' ',')
check "backoff: capped at --sleep minutes" "backing off 60s,backing off 60s,backing off 60s," "$BACKOFFS"

# ── 8. Triage goes to the adapter; a handed-back issue runs next ──────────
new_repo triage
add_issue 3
LOOP_ENV=(STUB_HANDOFF=5)
OUT=$(loop worker-loop.sh --agent claude --sleep 1 --max-iterations 2); RC=$?
LOOP_ENV=()
check "triage: loop ends 0" 0 "$RC"
check "triage: a gate session, then the handed-back issue" \
  "$(printf '%s\n' '-p --permission-mode bypassPermissions /autocoder:gate' '-p --permission-mode bypassPermissions /autocoder:fix 5')" \
  "$(cat "$STUB_DIR/claude.log")"

# ── 9. claude-worker-loop.sh keeps its old flags ──────────────────────────
new_repo wrapper
add_issue 1 P1
LOOP_ENV=(AUTOCODER_OWNER_PID=424242)
OUT=$(loop claude-worker-loop.sh --sleep 0 --model claude-haiku-5-5 --max-iterations 1); RC=$?
LOOP_ENV=()
check "wrapper: ends 0" 0 "$RC"
check "wrapper: --model reaches claude" "-p --permission-mode bypassPermissions --model claude-haiku-5-5 /autocoder:fix 1" "$(cat "$STUB_DIR/claude.log")"
lacks "wrapper: the loop sets its own owner pid, never an inherited one" "owner=424242" "$(cat "$STUB_DIR/env.log")"
has   "wrapper: banner names the claude adapter" "Worker loop starting (claude)" "$OUT"

# ── 10. Refusals ──────────────────────────────────────────────────────────
new_repo refuse
OUT=$(loop worker-loop.sh --agent nosuch --max-iterations 1); RC=$?
check "unknown agent: exit 1" 1 "$RC"
has   "unknown agent: names the missing adapter" "no adapter for 'nosuch'" "$OUT"
OUT=$(loop worker-loop.sh --max-iterations 1); RC=$?
check "no --agent: exit 1" 1 "$RC"
OUT=$(bash -c 'source "$1/worker-loop-adapters/claude.sh" 2>/dev/null; PATH=/nonexistent; adapter_check' _ "$SCRIPTS" 2>&1); RC=$?
check "adapter_check: fails without the claude CLI" 1 "$RC"
has   "adapter_check: says why" "not on PATH" "$OUT"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
