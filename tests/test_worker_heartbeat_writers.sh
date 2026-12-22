#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_heartbeat_writers.sh — the scripts that write a worker's heartbeat (#686, part of #651).
#
# fix-loop-gate.sh writes `claiming`, then `working` with the issue or `idle`; start-issue-work.sh writes
# `working`; worker-loop.sh writes around each pass and classes a failed one; compact-request.sh writes
# `compact_requested`. Each case runs in its own private temp repo with `issueSource: file`. A `git` wrapper
# on PATH records every heartbeat state it sees, so the order of states inside one gate run shows.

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
export XDG_STATE_HOME="$TMP/state"

# A copy of the scripts with a stub adapter: it writes STUB_LOG_TEXT to the pass's log and exits
# STUB_EXIT. With STUB_CLASSIFY set, it defines adapter_classify_error to print that.
cp -R "$SCRIPTS" "$TMP/scripts"
cat > "$TMP/scripts/worker-loop-adapters/stub.sh" <<'EOF'
adapter_check() { return 0; }
adapter_run() {
  printf '%s\n' "$1 ${2:-}" >> "$STUB_DIR/runs.log"
  cat "$HB_FILE" >> "$STUB_DIR/during.log" 2>/dev/null
  printf '%b\n' "${STUB_LOG_TEXT:-working}" > "$3"
  return "${STUB_EXIT:-0}"
}
if [ -n "${STUB_CLASSIFY:-}" ]; then
  adapter_classify_error() { printf '%b\n' "$STUB_CLASSIFY"; }
fi
EOF

# The stub claude (for the real claude adapter): note the heartbeat it sees, then succeed.
cat > "$BIN/claude" <<'EOF'
#!/bin/bash
cat "$HB_FILE" >> "$STUB_DIR/during.log" 2>/dev/null
exit 0
EOF
cat > "$BIN/sleep" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB_DIR/sleep.log"
EOF
# git: append the heartbeat's state to the trace whenever it changed, then run the real git.
REAL_GIT="$(command -v git)"
cat > "$BIN/git" <<EOF
#!/bin/bash
if [ -n "\${HB_FILE:-}" ] && [ -f "\$HB_FILE" ]; then
  s=\$(sed -n 's/.*"state":"\\([a-z_]*\\)".*/\\1/p' "\$HB_FILE")
  [ -z "\$s" ] || [ "\$s" = "\$(tail -n 1 "\$STUB_DIR/trace" 2>/dev/null)" ] || echo "\$s" >> "\$STUB_DIR/trace"
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$BIN/claude" "$BIN/sleep" "$BIN/git"
# A second copy where the stub stands in for the claude adapter, so the shared classifier reads the log with
# claude's quota patterns, and whose gate hands the loop a regression plan.
cp -R "$TMP/scripts" "$TMP/scripts-claude"
cp "$TMP/scripts/worker-loop-adapters/stub.sh" "$TMP/scripts-claude/worker-loop-adapters/claude.sh"
cat > "$TMP/scripts-regression.gate" <<'EOF'
#!/bin/bash
printf '{"phase":"regression"}\n' | AUTOCODER_WORK_JSON="$AUTOCODER_WORK_JSON" bash "$(dirname "$0")/work-plan.sh" write
EOF

# new_repo <name>: a private repo with the file backend; sets R, STUB_DIR and HB_FILE.
new_repo() {
  R="$TMP/$1"; STUB_DIR="$TMP/$1.stub"
  mkdir -p "$R/.issues/open" "$R/.issues/working" "$R/.issues/blocked" "$R/.issues/closed" "$STUB_DIR"
  git -C "$R" init -q
  git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource": "file", "issueDir": "%s/.issues"}\n' "$R" > "$R/.autocoder.json"
  HB_FILE=$(cd "$R" && bash -c 'source "$1/worker-heartbeat-lib.sh" && heartbeat_path' _ "$SCRIPTS")
}

add_issue() {
  printf -- '---\nnumber: %s\ntitle: Issue %s\npriority: P1\nlabels: [bug, P1]\nstatus: open\n---\nBody.\n' \
    "$1" "$1" > "$R/.issues/open/$(printf '%03d' "$1").md"
}

# run <scripts dir> <script> [args...]: run a script in $R with the stubs first on PATH and none of the
# caller's own worker environment. Extra environment goes in RUN_ENV (an array of NAME=value).
RUN_ENV=()
run() {
  local dir="$1" script="$2"; shift 2
  (cd "$R" && env -u ISSUE_SOURCE -u AUTOCODER_WORK_JSON -u AUTOCODER_LOOP_DIR -u AUTOCODER_NEXT_FIX_FILE \
     -u AUTOCODER_OWNER_PID -u CLAUDE_CODE_SESSION_ID -u TMUX_PANE -u HERDR_PANE_ID -u CMUX_WORKSPACE_ID \
     PATH="$BIN:$PATH" STUB_DIR="$STUB_DIR" HB_FILE="$HB_FILE" AUTOCODER_STREAM=0 AUTOCODER_METRICS=0 \
     AUTOCODER_LOG_DIR="$STUB_DIR/logs" AUTOCODER_LOOP_POLL_S=5 \
     ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
     timeout 60 bash "$dir/$script" "$@")
}

# field <name> [file]: one field of the heartbeat, "null" for null, "" when there is no file.
field() {
  python3 -I - "${2:-$HB_FILE}" "$1" <<'PY'
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except (OSError, ValueError):
    sys.exit(0)
print("null" if v is None else v)
PY
}
# trace: the states the git wrapper saw, then the final one when the last write came after the last git call.
trace() {
  local last; last=$(field state)
  { cat "$STUB_DIR/trace" 2>/dev/null; [ "$last" = "$(tail -n 1 "$STUB_DIR/trace" 2>/dev/null)" ] || echo "$last"; } \
    | tr '\n' ' ' | sed 's/ $//'
}

# ── 1. A headless loop goes claiming, working, idle ──────────────────────
new_repo loop
add_issue 1
OUT=$(run "$SCRIPTS" worker-loop.sh --agent claude --sleep 1 --max-iterations 1 2>&1); RC=$?
check "loop: ends 0" 0 "$RC"
check "loop: the gate claimed #1" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
check "loop: states in order" "claiming working idle" "$(trace)"
DURING="$STUB_DIR/during.log"
check "loop: the session sees state working" working "$(field state "$DURING")"
check "loop: ... with the claimed issue" 1 "$(field issue "$DURING")"
check "loop: ... and the agent" claude "$(field agent "$DURING")"
TS=$(field turn_started_at "$DURING")
case "$TS" in [1-9]*[0-9]) ok "loop: ... and turn_started_at" ;; *) bad "loop: ... and turn_started_at" "got '$TS'" ;; esac
check "loop: mode is headless under worker-loop.sh" headless "$(field mode)"
check "loop: ends idle" idle "$(field state)"
check "loop: ... still naming the issue it holds" 1 "$(field issue)"
check "loop: last_exit_code is the pass's" 0 "$(field last_exit_code)"
check "loop: no error class after a clean pass" null "$(field last_error_class)"

new_repo loopidle
OUT=$(run "$SCRIPTS" worker-loop.sh --agent claude --sleep 1 --max-iterations 1 2>&1); RC=$?
check "idle tick: ends 0" 0 "$RC"
check "idle tick: claiming, then idle" "claiming idle" "$(trace)"
check "idle tick: no issue" null "$(field issue)"
check "idle tick: headless" headless "$(field mode)"

# ── 2. A failed pass is classed from its log; the backoff is unchanged ───
fail_pass() {   # fail_pass <name> <log text> [classify]
  new_repo "$1"
  add_issue 1
  RUN_ENV=(STUB_EXIT=3 "STUB_LOG_TEXT=$2" "STUB_CLASSIFY=${3:-}")
  OUT=$(run "$TMP/scripts" worker-loop.sh --agent stub --sleep 1 --max-iterations 1 2>&1); RC=$?
  RUN_ENV=()
}
fail_pass auth 'Working on it\n{"type":"result","is_error":true,"result":"Invalid API key · Please run /login"}'
check "auth: loop ends 0" 0 "$RC"
check "auth: state auth_error" auth_error "$(field state)"
check "auth: last_error_class auth_error" auth_error "$(field last_error_class)"
check "auth: last_exit_code" 3 "$(field last_exit_code)"
has   "auth: the matched line is kept" "Invalid API key" "$(field last_error_text)"
has   "auth: still backs off" "backing off 60s" "$OUT"

# The adapter's own verdict (adapter_classify_error) wins.
fail_pass quota "Working\nYou've hit your weekly limit · resets Nov 27, 12am (America/New_York)" \
  'quota_exhausted\tYou'"'"'ve hit your weekly limit · resets Nov 27, 12am (America/New_York)'
check "quota (adapter hook): state quota_exhausted" quota_exhausted "$(field state)"
check "quota (adapter hook): last_error_class" quota_exhausted "$(field last_error_class)"
has   "quota (adapter hook): the reset time is kept" "resets Nov 27, 12am" "$(field last_error_text)"
has   "quota (adapter hook): still backs off" "backing off 60s" "$OUT"

# The shared classifier, end to end: --agent claude (the stub, standing in for it) and claude's real banner.
new_repo quotashared
add_issue 1
RUN_ENV=(STUB_EXIT=1 "STUB_LOG_TEXT=Working\nYou've hit your weekly limit · resets Nov 27, 12am (America/New_York)")
OUT=$(run "$TMP/scripts-claude" worker-loop.sh --agent claude --sleep 1 --max-iterations 1 2>&1); RC=$?
RUN_ENV=()
check "quota (shared classifier): state quota_exhausted" quota_exhausted "$(field state)"
check "quota (shared classifier): last_error_class" quota_exhausted "$(field last_error_class)"
has   "quota (shared classifier): the banner is kept" "You've hit your weekly limit" "$(field last_error_text)"
check "quota (shared classifier): last_exit_code" 1 "$(field last_exit_code)"
has   "quota (shared classifier): still backs off" "backing off 60s" "$OUT"

fail_pass other "Working\nsomething else went wrong"
check "other: state idle" idle "$(field state)"
check "other: last_error_class other" other "$(field last_error_class)"
check "other: no error text" null "$(field last_error_text)"
check "other: last_exit_code" 3 "$(field last_exit_code)"
has   "other: still backs off" "backing off 60s" "$OUT"

fail_pass hookjunk "Invalid API key" "not-a-class"
check "an adapter hook printing no known class falls back to the shared classifier" auth_error "$(field last_error_class)"

# A regression pass records `testing`.
new_repo regression
cp "$TMP/scripts-regression.gate" "$TMP/scripts-claude/fix-loop-gate.sh"
OUT=$(run "$TMP/scripts-claude" worker-loop.sh --agent claude --sleep 1 --max-iterations 1 2>&1); RC=$?
check "regression: one regression pass" "regression " "$(cat "$STUB_DIR/runs.log")"
check "regression: the session sees state testing" testing "$(field state "$STUB_DIR/during.log")"
check "regression: no issue" null "$(field issue "$STUB_DIR/during.log")"
check "regression: idle after it" idle "$(field state)"

# ── 3. The shared classifier ─────────────────────────────────────────────
classify() {   # classify <agent> <log text>
  printf '%b\n' "$2" > "$TMP/class.log"
  bash -c 'source "$1/worker-error-class.sh" && worker_error_class "$2" "$3"' _ "$SCRIPTS" "$1" "$TMP/class.log"
}
TAB=$'\t'
check "classifier: claude quota banner" "quota_exhausted${TAB}You've hit your weekly limit · resets Nov 27, 12am (America/New_York)" \
  "$(classify claude "x\nYou've hit your weekly limit · resets Nov 27, 12am (America/New_York)")"
check "classifier: codex quota banner" "quota_exhausted${TAB}You've hit your usage limit." "$(classify codex "x\nYou've hit your usage limit.")"
check "classifier: auth beats quota" auth_error "$(classify claude "You've hit your weekly limit\nOAuth token has expired" | cut -f1)"
check "classifier: a GitHub rate limit is not a quota hit" other "$(classify codex "gh: API rate limit exceeded for user" | cut -f1)"
check "classifier: auth text far above the tail is not read" other \
  "$(classify claude "Invalid API key$(printf '\\nline %s' $(seq 1 20))" | cut -f1)"
# A stream-json log: only its error events count, never a tool result or assistant text quoting the patterns.
check "classifier: a tool result quoting the auth patterns, then max-turns, is other" other \
  "$(classify claude '{"type":"user","message":{"content":[{"type":"tool_result","content":"Please run /login|Invalid API key"}]}}\n{"type":"result","subtype":"error_max_turns","is_error":true,"result":""}' | cut -f1)"
check "classifier: assistant text quoting a quota banner is other" other \
  "$(classify claude '{"type":"assistant","message":{"content":[{"type":"text","text":"You'"'"'ve hit your weekly limit"}]}}\n{"type":"result","subtype":"error_during_execution","is_error":true}' | cut -f1)"
check "classifier: a stream-json error result with the auth error" "auth_error${TAB}Invalid API key · Please run /login" \
  "$(classify claude '{"type":"assistant","message":{}}\n{"type":"result","is_error":true,"result":"Invalid API key · Please run /login"}')"
check "classifier: a stream-json error result with the quota banner" quota_exhausted \
  "$(classify claude '{"type":"result","is_error":true,"result":"You'"'"'ve hit your weekly limit · resets 3pm"}' | cut -f1)"
check "classifier: a successful result quoting a banner is other" other \
  "$(classify claude '{"type":"result","subtype":"success","is_error":false,"result":"You'"'"'ve hit your weekly limit"}' | cut -f1)"
check "classifier: an errors array on a result" auth_error \
  "$(classify claude '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["OAuth token has expired"]}' | cut -f1)"
check "classifier: a deeply nested JSON line does not stop the rest being read" auth_error \
  "$(classify claude "$(printf '%*s' 5000 '' | tr ' ' '[')\nInvalid API key" | cut -f1)"
check "classifier: a top-level error object" auth_error \
  "$(classify claude '{"type":"system","error":{"type":"authentication_error","message":"OAuth token has expired"}}' | cut -f1)"
check "classifier: no log" "other${TAB}" "$(bash -c 'source "$1/worker-error-class.sh" && worker_error_class claude /nonexistent' _ "$SCRIPTS")"
WATCHDOG_RE=$(sed -n 's/^ERROR_RE="\${AUTH_WATCHDOG_ERROR_RE:-\(.*\)}"$/\1/p' "$SCRIPTS/worker-auth-watchdog.sh")
CLASS_RE=$(bash -c 'source "$1/worker-error-class.sh" && printf %s "$WORKER_AUTH_ERROR_RE"' _ "$SCRIPTS")
check "classifier: auth patterns equal worker-auth-watchdog.sh's" "$WATCHDOG_RE" "$CLASS_RE"

# ── 4. Interactive: the gate, start-issue-work.sh and compact-request.sh ──
new_repo interactive
add_issue 1
add_issue 2
OUT=$(run "$SCRIPTS" fix-loop-gate.sh 2>&1); RC=$?
check "gate: claims (exit 0)" 0 "$RC"
check "gate: claiming while it picks" claiming "$(trace | cut -d' ' -f1)"
check "gate: working with the claimed issue" "working 1" "$(field state) $(field issue)"
check "gate: mode is interactive outside worker-loop.sh" interactive "$(field mode)"

OUT=$(run "$SCRIPTS" start-issue-work.sh 2 2>&1); RC=$?
check "start-issue-work: exit 0" 0 "$RC"
check "start-issue-work: working with its issue" "working 2" "$(field state) $(field issue)"

OUT=$(run "$SCRIPTS" compact-request.sh request "testing" 2>&1); RC=$?
check "compact-request: exit 0" 0 "$RC"
check "compact-request: compact_requested" compact_requested "$(field state)"
# The gate resumes a held claim before it looks at a pending compaction, so ask in a worktree holding none.
new_repo compact
add_issue 1
OUT=$(run "$SCRIPTS" compact-request.sh request "testing" 2>&1)
OUT=$(run "$SCRIPTS" fix-loop-gate.sh 2>&1); RC=$?
check "gate: a pending compaction is still exit 1" 1 "$RC"
check "gate: and leaves compact_requested" compact_requested "$(field state)"

# ── 5. An unwritable state directory changes no exit code and no output ──
new_repo ro
add_issue 1
GOOD_OUT=$(run "$SCRIPTS" fix-loop-gate.sh 2>/dev/null); GOOD_RC=$?
new_repo ro2
add_issue 1
: > "$TMP/notadir"
RUN_ENV=(XDG_STATE_HOME="$TMP/notadir/state")
BAD_OUT=$(run "$SCRIPTS" fix-loop-gate.sh 2>"$STUB_DIR/err"); BAD_RC=$?
check "unwritable: gate exit code unchanged" "$GOOD_RC" "$BAD_RC"
check "unwritable: gate stdout unchanged" "$GOOD_OUT" "$BAD_OUT"
check "unwritable: one warning on stderr" 1 "$(grep -c '^worker-heartbeat:' "$STUB_DIR/err")"
check "unwritable: the gate still claimed" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
new_repo ro3
OUT=$(run "$SCRIPTS" fix-loop-gate.sh 2>/dev/null); RC=$?
check "unwritable: an idle gate still exits 1" 1 "$RC"
# The loop's stdout, less what differs between any two runs: clock times, its pid and the temp paths.
mask() { sed -e 's/[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/T/g' -e 's/PID: *[0-9]*/PID/' -e "s#$TMP/[a-z0-9]*#DIR#g"; }
BAD_OUT=$(run "$TMP/scripts" worker-loop.sh --agent stub --sleep 1 --max-iterations 1 2>/dev/null | mask; exit "${PIPESTATUS[0]}"); BAD_RC=$?
check "unwritable: an idle loop still ends 0" 0 "$BAD_RC"
has   "unwritable: ... and still idles" "IDLE_NO_WORK_AVAILABLE" "$BAD_OUT"
SAVED_ENV=("${RUN_ENV[@]}"); RUN_ENV=()
new_repo rw3
GOOD_OUT=$(run "$TMP/scripts" worker-loop.sh --agent stub --sleep 1 --max-iterations 1 2>/dev/null | mask)
RUN_ENV=("${SAVED_ENV[@]}")
check "unwritable: an idle loop's stdout is unchanged" "$GOOD_OUT" "$BAD_OUT"
new_repo ro4
add_issue 1
RUN_ENV=(XDG_STATE_HOME="$TMP/notadir/state" STUB_EXIT=3 "STUB_LOG_TEXT=Invalid API key")
BAD_OUT=$(run "$TMP/scripts" worker-loop.sh --agent stub --sleep 1 --max-iterations 1 2>/dev/null | mask; exit "${PIPESTATUS[0]}"); BAD_RC=$?
RUN_ENV=(STUB_EXIT=3 "STUB_LOG_TEXT=Invalid API key")
new_repo rw4
add_issue 1
GOOD_OUT=$(run "$TMP/scripts" worker-loop.sh --agent stub --sleep 1 --max-iterations 1 2>/dev/null | mask)
RUN_ENV=()
check "unwritable: a failing loop still ends 0" 0 "$BAD_RC"
has   "unwritable: ... and still backs off" "backing off 60s" "$BAD_OUT"
check "unwritable: a failing loop's stdout is unchanged" "$GOOD_OUT" "$BAD_OUT"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
