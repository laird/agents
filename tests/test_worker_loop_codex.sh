#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_loop_codex.sh — the codex adapter for worker-loop.sh and its
# codex-fix-loop.sh wrapper (#654).
#
# A stub `codex` on PATH records every call; a stub `sleep` returns at once. Each case
# runs in its own private temp repo with `issueSource: file` and a local bare origin,
# never in this checkout's config.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
LOOP="$SCRIPTS/worker-loop.sh"
WRAPPER="$ROOT/scripts/codex-fix-loop.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$2', got '$3'"; fi; }
has()   { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "no '$2' in: $3" ;; esac; }
lacks() { case "$3" in *"$2"*) bad "$1" "found '$2' in: $3" ;; *) ok "$1" ;; esac; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"; mkdir -p "$BIN"

# Stub codex: one line of flags per call (everything but the prompt), the prompt and
# the branch in their own files. Like the real CLI it echoes the prompt on stderr and
# prints only its final message on stdout.
cat > "$BIN/codex" <<'STUB'
#!/bin/bash
n=$(( $(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_DIR/count"
prompt="${!#}"
printf '%s\n' "${*:1:$#-1}" >> "$STUB_DIR/codex.log"
printf '%s\n' "$prompt" > "$STUB_DIR/prompt.$n"
git branch --show-current >> "$STUB_DIR/branch.log"
[ -t 0 ] || cat > "$STUB_DIR/stdin.$n"
printf 'user\n%s\n' "$prompt" >&2
[ -z "${STUB_TOUCH:-}" ] || touch "$STUB_TOUCH"
case " ${STUB_FAIL_CALLS:-} " in *" $n "*) exit 1 ;; esac
echo "${STUB_SAY:-done}"
STUB
cat > "$BIN/sleep" <<'STUB'
#!/bin/bash
echo "$*" >> "$STUB_DIR/sleep.log"
STUB
chmod +x "$BIN/codex" "$BIN/sleep"

# new_repo <name>: a private repo with the file backend and a bare origin.
new_repo() {
  R="$TMP/$1"; STUB_DIR="$TMP/$1.stub"
  mkdir -p "$R/.issues/open" "$R/.issues/working" "$R/.issues/blocked" "$R/.issues/closed" "$STUB_DIR"
  git -C "$R" init -q -b trunk
  printf '{"issueSource": "file", "issueDir": "%s/.issues"}\n' "$R" > "$R/.autocoder.json"
  printf '.issues/\n.autocoder.json\n' > "$R/.git/info/exclude"
  git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  git init -q --bare "$R.origin"
  git -C "$R" remote add origin "$R.origin"
  git -C "$R" push -q origin trunk
  git -C "$R" remote set-head origin trunk
  : > "$STUB_DIR/codex.log"; : > "$STUB_DIR/sleep.log"
  GD="$(git -C "$R" rev-parse --path-format=absolute --git-common-dir)"
}

add_issue() {  # <n> [priority]
  local p="${2:-}"
  { printf -- '---\nnumber: %s\ntitle: Issue %s\n' "$1" "$1"
    [ -z "$p" ] || printf 'priority: %s\n' "$p"
    printf 'labels: [bug%s]\nstatus: open\n---\nBody.\n' "${p:+, $p}"; } > "$R/.issues/open/$(printf '%03d' "$1").md"
}

LOOP_ENV=()
loop() {  # <script path> [args...]
  local script="$1"; shift
  (cd "$R" && env -u ISSUE_SOURCE -u AUTOCODER_WORK_JSON -u AUTOCODER_LOOP_DIR -u AUTOCODER_NEXT_FIX_FILE \
     -u AUTOCODER_CODEX_FLAGS -u AUTOCODER_WORKER_MODEL -u INTEGRATION_BRANCH -u IDLE_SLEEP_MINUTES \
     PATH="$BIN:$PATH" STUB_DIR="$STUB_DIR" AUTOCODER_LOG_DIR="$STUB_DIR/logs" WORKER_MODEL=sonnet \
     GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@e GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@e \
     ${LOOP_ENV[@]+"${LOOP_ENV[@]}"} \
     timeout 60 bash "$script" "$@" 2>&1)
}
STATE() { echo "$R/.autocoder/loops/codex-fix-loop.$1"; }
calls() { wc -l < "$STUB_DIR/codex.log" | tr -d ' '; }
backoffs() { printf '%s\n' "$1" | grep -o 'backing off [0-9]*s' | tr '\n' ','; }

# ── 1. Idle: codex is never started ───────────────────────────────────────
new_repo idle
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 3); RC=$?
check "idle: loop ends 0" 0 "$RC"
check "idle: no codex call" 0 "$(calls)"
has   "idle: sleeps" "no work; sleeping 1m" "$OUT"
has   "idle: banner shows the flags" "codex --ask-for-approval never exec --sandbox workspace-write" "$OUT"

# ── 2. Gate handoff: the gate's claim reaches one codex exec ──────────────
new_repo work
add_issue 1 P1
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1); RC=$?
check "work: loop ends 0" 0 "$RC"
check "work: one codex exec with the driver's flags" \
  "--ask-for-approval never exec --sandbox workspace-write --add-dir $GD -C $R" "$(cat "$STUB_DIR/codex.log")"
check "work: codex starts on the issue branch" "feature/issue-1" "$(cat "$STUB_DIR/branch.log")"
check "work: the issue stays claimed" yes "$([ -f "$R/.issues/working/001.md" ] && echo yes || echo no)"
P=$(cat "$STUB_DIR/prompt.1")
has   "work: the prompt names the issue" "Work issue #1 specifically." "$P"
has   "work: the prompt lands on the real integration branch" "--feature 'feature/issue-1' --issue 1 --integration 'trunk'" "$P"
SPEC=$(printf '%s\n' "$P" | sed -n "s/.*comments are in the file '\([^']*\)'.*/\1/p")
has   "work: the prompt names a file with the issue's title and body" "Issue #1: Issue 1

" "$(cat "$SPEC" 2>/dev/null)"
has   "work: ... body included" "Body." "$(cat "$SPEC" 2>/dev/null)"
lacks "work: the prompt does not send codex to claim again" "start-issue-work.sh" "$P"
for f in $(printf '%s\n' "$P" | grep -o "bash '[^']*'" | cut -d"'" -f2); do
  check "work: the prompt's ${f##*/} exists" yes "$([ -f "$f" ] && echo yes || echo no)"
done
check "work: codex gets an empty stdin" "" "$(cat "$STUB_DIR/stdin.1")"
check "work: a success is not a failed pass, though the prompt names the idle sentinel" "" "$(backoffs "$OUT")"
has   "work: the transcript is in the pass's log" "Work issue #1 specifically." "$(cat "$STUB_DIR"/logs/worker-*-fix-1-*.jsonl)"

# The next loop resumes the same claim, also from another branch.
git -C "$R" switch -q trunk
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1)
check "resume: codex runs again on the issue branch" "feature/issue-1" "$(tail -1 "$STUB_DIR/branch.log")"
has   "resume: the prompt says it may be resumed work" "may be resumed work" "$(cat "$STUB_DIR/prompt.2" 2>/dev/null)"

# A linked worktree also gets its own git dir (#661).
new_repo linked
add_issue 1 P1
MAIN="$R"; R="$TMP/linked-wt"; git -C "$MAIN" worktree add -q -b wt "$R"
cp "$MAIN/.autocoder.json" "$R/"
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1)
# With the file backend the main checkout's issue directory is granted too (#652).
check "linked worktree: both git dirs and the issue dir are granted" \
  "--ask-for-approval never exec --sandbox workspace-write --add-dir $GD --add-dir $GD/worktrees/linked-wt --add-dir $MAIN/.issues -C $R" "$(cat "$STUB_DIR/codex.log")"

# ── 3. Flags and model ────────────────────────────────────────────────────
new_repo flags
add_issue 1 P1
LOOP_ENV=(AUTOCODER_CODEX_FLAGS="")
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1)
LOOP_ENV=()
check "flags: an empty override leaves it to config.toml" "exec -C $R" "$(cat "$STUB_DIR/codex.log")"
: > "$STUB_DIR/codex.log"
LOOP_ENV=(AUTOCODER_CODEX_FLAGS="-s danger-full-access")
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1 --model gpt-x)
LOOP_ENV=()
check "flags: an override and --model reach codex" "exec -s danger-full-access --model gpt-x -C $R" "$(cat "$STUB_DIR/codex.log")"

# ── 4. Stop, pause, dispatch ──────────────────────────────────────────────
new_repo stop
add_issue 1 P1
mkdir -p "$R/.autocoder/loops"
LOOP_ENV=(STUB_TOUCH="$(STATE stop)")
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 5); RC=$?
LOOP_ENV=()
check "stop: loop ends 0" 0 "$RC"
check "stop: ends after the current pass" 1 "$(calls)"
has   "stop: says so" "stop file found" "$OUT"

new_repo pause
add_issue 1 P1; add_issue 2 P1
mkdir -p "$R/.autocoder/loops"; touch "$(STATE pause)"; echo 2 > "$(STATE dispatch)"
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 2)
check "pause: no codex call" 0 "$(calls)"
check "pause: the gate did not claim" yes "$([ -f "$R/.issues/open/001.md" ] && echo yes || echo no)"
rm -f "$(STATE pause)"
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1)
check "dispatch: the dispatched issue is claimed and run" "feature/issue-2" "$(cat "$STUB_DIR/branch.log" 2>/dev/null)"

# ── 5. Failed passes back off ─────────────────────────────────────────────
new_repo backoff
add_issue 1 P1
LOOP_ENV=(STUB_FAIL_CALLS="1 2 4")
OUT=$(loop "$LOOP" --agent codex --sleep 4 --max-iterations 4); RC=$?
LOOP_ENV=()
check "backoff: failures do not end the loop" 0 "$RC"
check "backoff: every tick ran codex" 4 "$(calls)"
check "backoff: doubles, and a success resets it" "backing off 60s,backing off 120s,backing off 60s," "$(backoffs "$OUT")"

new_repo noprogress
add_issue 1 P1
LOOP_ENV=(STUB_SAY=IDLE_NO_WORK_AVAILABLE)
OUT=$(loop "$LOOP" --agent codex --sleep 4 --max-iterations 1)
LOOP_ENV=()
check "no progress: codex's idle answer backs off instead of spinning" "backing off 60s," "$(backoffs "$OUT")"

new_repo noprogress_ws
add_issue 1 P1
LOOP_ENV=(STUB_SAY="  IDLE_NO_WORK_AVAILABLE "$'\r')
OUT=$(loop "$LOOP" --agent codex --sleep 4 --max-iterations 1)
LOOP_ENV=()
check "no progress: the idle answer counts with white space and a CR around it" "backing off 60s," "$(backoffs "$OUT")"

new_repo quoted_sentinel
add_issue 1 P1
LOOP_ENV=(STUB_SAY="The prompt said to print"$'\n'"IDLE_NO_WORK_AVAILABLE"$'\n'"if stuck, but the fix is committed.")
OUT=$(loop "$LOOP" --agent codex --sleep 4 --max-iterations 1)
LOOP_ENV=()
check "work: the sentinel on an earlier line is not an idle answer" "" "$(backoffs "$OUT")"

new_repo refused
OUT=$(loop "$LOOP" --agent codex --sleep 4 --max-iterations 1 --issue 99); RC=$?
check "refused claim: codex is not started" 0 "$(calls)"
check "refused claim: counts as a failed pass" "backing off 60s," "$(backoffs "$OUT")"

# ── 6. Triage goes to codex with the plan's issues ────────────────────────
new_repo triage
add_issue 3
OUT=$(loop "$LOOP" --agent codex --sleep 1 --max-iterations 1); RC=$?
check "triage: loop ends 0" 0 "$RC"
has   "triage: a triage-only prompt naming the plan" "'$GD/autocoder-work.json'. Do not fix or claim" "$(cat "$STUB_DIR/prompt.1" 2>/dev/null)"
check "triage: no issue branch is made" "trunk" "$(cat "$STUB_DIR/branch.log" 2>/dev/null)"

# ── 7. codex-fix-loop.sh, also through install-codex.sh's symlink ─────────
new_repo wrapper
add_issue 1 P1; add_issue 2 P1
mkdir -p "$R/scripts"; ln -s "$WRAPPER" "$R/scripts/codex-fix-loop.sh"
OUT=$(loop "$R/scripts/codex-fix-loop.sh" --issue 2 --sleep 1); RC=$?
check "wrapper: ends 0" 0 "$RC"
has   "wrapper: runs the codex adapter" "Worker loop starting (codex)" "$OUT"
check "wrapper: --issue runs that issue once, then stops" "feature/issue-2" "$(cat "$STUB_DIR/branch.log" 2>/dev/null)"
OUT=$(loop "$WRAPPER" --help); RC=$?
check "wrapper: --help exits 0" 0 "$RC"
has   "wrapper: --help notes the moved state files" "They replace .codex/loops/fix-loop." "$OUT"

# ── 8. adapter_check ──────────────────────────────────────────────────────
OUT=$(bash -c 'source "$1/worker-loop-adapters/codex.sh"; PATH=/nonexistent; adapter_check' _ "$SCRIPTS" 2>&1); RC=$?
check "adapter_check: fails without the codex CLI" 1 "$RC"
has   "adapter_check: says why" "not on PATH" "$OUT"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
