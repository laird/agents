#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_launcher_export_quoting.sh: a branch name reaches a worker's pane as data, never
# as shell (#734). Git allows quotes, `;` and `$(...)` in a branch name. Each launcher runs on
# each multiplexer (all faked) in a repo on such a branch; the export lines it sends are then
# run by a real shell, which must set the exact name and run nothing else.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

T=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$T"' EXIT
BRANCH="it's;touch\${IFS}PWNED;\$(touch\${IFS}PWNED2);'x;"
git check-ref-format --branch "$BRANCH" >/dev/null || { echo "FAIL: setup: git refuses the test branch"; exit 1; }

# Fake multiplexers: log each argument on its own line, answer just enough to go on.
mkdir -p "$T/bin"
cat > "$T/bin/tmux" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MUX_LOG"
case "$1" in
  has-session) [ -n "${FAKE_SESSION:-}" ] ;;
  split-window|new-window|new-session|list-panes|display-message) echo "%5" ;;
  *) exit 0 ;;
esac
EOF
cat > "$T/bin/herdr" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MUX_LOG"
case "$1 ${2:-}" in
  "workspace list")   echo '{"result":{"workspaces":[]}}' ;;
  "workspace create") echo '{"result":{"root_pane":{"pane_id":"w9:p1"},"workspace":{"workspace_id":"w9"}}}' ;;
  "agent start")      echo '{"result":{"agent":{"pane_id":"w9:p1"}}}' ;;
  "pane read")        echo "❯ " ;;
  *) exit 0 ;;
esac
EOF
cat > "$T/bin/cmux" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$MUX_LOG"
case "$1" in
  new-workspace) echo "OK workspace:3" ;;
  read-screen)   echo "❯ " ;;
  *) exit 0 ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' | tee "$T/bin/claude" "$T/bin/agy" > "$T/bin/gemini"
chmod +x "$T/bin/"*

# launch <dir> <mux> <script> [args...]: run a launcher in a fresh repo on $BRANCH; sets LOG and OUT.
launch() {
  local d="$T/$1" mux="$2" script="$3"; shift 3
  LOG="$d.log"; : > "$LOG"
  mkdir -p "$d/proj/.autocoder/swarm"
  git -C "$d/proj" init -q -b "$BRANCH"
  git -C "$d/proj" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  git -C "$d/proj" worktree add -q -b wt-1 "$d/proj-wt-1"
  printf '{"issueSource":"file","issueDir":"%s"}' "$d/issues" > "$d/proj/.autocoder.json"
  printf '{"mux":"%s","session":"claude-proj","workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' \
    "$mux" "$d/proj-wt-1" > "$d/proj/.autocoder/swarm/claude-proj.json"
  OUT=$(cd "$d/proj" && env -u HERDR_PANE_ID -u TMUX -u ISSUE_SOURCE -u ISSUE_DIR_PATH PATH="$T/bin:$PATH" MUX_LOG="$LOG" \
    AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_HERDR_PROBE_SECONDS=1 AUTOCODER_MUX_TIMEOUT_SECONDS=3 \
    AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_STRICT_AGENT=1 AUTOCODER_MANAGER_PID_WAIT=0 \
    timeout 60 bash "$script" "$@" 2>&1 </dev/null)
}
# delivered <label> <variable> <expected count>: exactly that many exports of it were sent
# (#738: a loop that exports to worker 1 but not workers 2..N must fail this, not pass on "at
# least one"), and each one sets the branch and nothing more.
delivered() {
  local n=0 line got run="$LOG.run" expect="$3"
  rm -rf "$run"; mkdir "$run"
  while IFS= read -r line; do
    n=$((n + 1))
    got=$(cd "$run" && env -u "$2" bash -c 'eval "$1"; printf %s "${!2-}"' _ "$line" "$2" 2>&1)
    [ "$got" = "$BRANCH" ] || { bad "$1: '$line' set '$got'"; return; }
  done < <(grep "^export $2=" "$LOG")
  [ "$n" -eq "$expect" ] || { bad "$1: expected $expect export(s), got $n: $(tail -4 <<< "$OUT")"; return; }
  [ -z "$(ls -A "$run")" ] || { bad "$1: the branch name ran as shell: $(ls "$run" | tr '\n' ' ')"; return; }
  ok "$1: the branch name arrives intact ($n sent)"
}

# case_ <name> <label> <variable> <expected count> <mux> <script> [args...]: one launch and its check.
case_() {
  local name="$1" label="$2" var="$3" expect="$4"; shift 4
  launch "$name" "$@"
  delivered "$label, $1" "$var" "$expect"
}
# Each launch has its own repo, log and scratch dir and mostly waits, so all run at once.
# start-parallel-agents.sh/agy launch 2 workers each, so each export must be sent twice (#738);
# add-worker/restart-worker each add exactly 1.
for mux in tmux cmux herdr; do
  pane=(); [ "$mux" != tmux ] || pane=(--pane %7)
  case_ "start-$mux" start-parallel-agents CLAUDE_CODE_INTEGRATION_BRANCH 2 "$mux" \
    "$SCRIPTS/start-parallel-agents.sh" 2 --mux "$mux" --agent claude --no-worktrees > "$T/out.1-$mux" &
  case_ "agy-$mux" "Antigravity start-parallel-agents" ANTIGRAVITY_INTEGRATION_BRANCH 2 "$mux" \
    "$ROOT/.agent/scripts/start-parallel-agents.sh" 2 --mux "$mux" --no-worktrees > "$T/out.2-$mux" &
  FAKE_SESSION=1 case_ "add-$mux" add-worker CLAUDE_CODE_INTEGRATION_BRANCH 1 "$mux" \
    "$SCRIPTS/add-worker.sh" --mux "$mux" --agent claude --no-worktrees > "$T/out.3-$mux" &
  FAKE_SESSION=1 case_ "restart-$mux" restart-worker CLAUDE_CODE_INTEGRATION_BRANCH 1 "$mux" \
    "$SCRIPTS/restart-worker.sh" --worktree "$T/restart-$mux/proj-wt-1" --mux "$mux" --agent claude "${pane[@]}" > "$T/out.4-$mux" &
done
wait
cat "$T"/out.*
PASS=$(cat "$T"/out.* | grep -c '^PASS: '); FAIL=$(cat "$T"/out.* | grep -c '^FAIL: ')
[ "$((PASS + FAIL))" -eq 12 ] || bad "expected 12 launches to report, got $((PASS + FAIL))"

# The line must not end in `;` or `\;`: tmux send-keys takes that as its own command separator.
source "$SCRIPTS/mux-send-lib.sh"
LINE=$(pane_export V "x;" 2>/dev/null)
[ "$LINE" = "export V='x;'" ] && ok "a trailing ; stays inside the quotes" || bad "pane_export gave: $LINE"
[ "$(pane_export V "" 2>/dev/null)" = "export V=''" ] && ok "an empty value is exported as empty" || bad "empty value"

# #744: a pane's line editor acts on a control character even inside single quotes, so none may be sent.
CTRL=$'a\025touch PWNED #\t\033\003\n;'
LINE=$(pane_export V "$CTRL")
case "$LINE" in
  *[[:cntrl:]]*) bad "a control character is sent to the pane: $(printf '%q' "$LINE")" ;;
  *"\\;") bad "a value with a control character ends in \\;: $LINE" ;;
  *) ok "no control character is sent to the pane" ;;
esac
[ "$(bash -c "$LINE"'; printf %s "$V"')" = "$CTRL" ] && ok "a value with control characters arrives intact" || bad "control characters: $LINE"

# #738: READY_FILE (start-parallel-agents.sh's `cat '$READY_FILE'`) and WORKER_CMD/MANAGER_CMD
# (worker-launch-lib.sh's `bash '$script'`) single-quote a checkout path the same way; a quote
# in the path must not end that quoting early, and a space must not split it into two arguments.
PATH_WITH_QUOTE_SPACE="$T/a dir's name/file.txt"
mkdir -p "$(dirname "$PATH_WITH_QUOTE_SPACE")"
printf 'contents' > "$PATH_WITH_QUOTE_SPACE"
CAT_LINE="cat $(pane_single_quote "$PATH_WITH_QUOTE_SPACE")"
[ "$(bash -c "$CAT_LINE" 2>/dev/null)" = "contents" ] \
  && ok "pane_single_quote: a path with a quote and a space survives as one cat argument" \
  || bad "pane_single_quote gave: $CAT_LINE"

# #746: a directory whose name ends in `;`. tmux reads a `;` that ends an argument as its own
# command separator and drops the backslash of a trailing `\;`, so replay each typed line as
# tmux would pass it on. The fake tmux lets a launch run from such a directory.
as_typed() {
  case "$1" in *"\\;") printf '%s;' "${1%??}" ;; *";") printf '%s' "${1%?}" ;; *) printf '%s' "$1" ;; esac
}
[ "$(as_typed 'a\;')|$(as_typed 'a;')|$(as_typed "'a;'")" = "a;|a|'a;'" ] || bad "setup: as_typed"
# semi <name> <label> <expected cd lines> <script> [args...]
semi() {
  local name="$1" label="$2" expect="$3" script="$4" d="$T/$1" p="$T/$1/my proj;" log="$T/$1.log" n=0 line got want; shift 4
  mkdir -p "$p/.autocoder/swarm" "$d/my issues;"
  git -C "$p" init -q -b main; git -C "$p" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource":"file","issueDir":"%s"}' "$d/my issues;" > "$p/.autocoder.json"
  git -C "$p" worktree add -q -b wt "$d/my wt;"
  printf '{"mux":"tmux","session":"claude-my proj;","workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' \
    "$d/my wt;" > "$p/.autocoder/swarm/claude-my proj;.json"
  : > "$log"; want="$p"; [ "$name" != semi-restart ] || want="$d/my wt;"
  got=$(cd "$p" && env -u HERDR_PANE_ID -u TMUX -u ISSUE_SOURCE -u ISSUE_DIR_PATH PATH="$T/bin:$PATH" MUX_LOG="$log" \
    AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_MUX_TIMEOUT_SECONDS=3 AUTOCODER_AGENT_READY_TIMEOUT=1 \
    AUTOCODER_STRICT_AGENT=1 AUTOCODER_MANAGER_PID_WAIT=0 timeout 180 bash "$script" "$@" 2>&1 </dev/null)
  local out="$got"
  while IFS= read -r line; do
    n=$((n + 1))
    got=$(cd / && bash -c 'eval "$1" && pwd' _ "$(as_typed "$line")" 2>&1)
    [ "$got" = "$want" ] || { bad "$label: '$line' went to '$got'"; return; }
  done < <(grep "^cd " "$log")
  [ "$n" -eq "$expect" ] || { bad "$label: expected $expect cd line(s), got $n: $(tail -4 <<< "$out")"; return; }
  ok "$label: every pane starts in a directory ending in ; ($n sent)"
  n=0
  while IFS= read -r line; do
    n=$((n + 1))
    got=$(env -u ISSUE_DIR_PATH bash -c 'eval "$1"; printf %s "$ISSUE_DIR_PATH"' _ "$(as_typed "$line")" 2>&1)
    [ "$got" = "$d/my issues;" ] || { bad "$label: '$line' set '$got'"; return; }
  done < <(grep "^export ISSUE_DIR_PATH=" "$log")
  [ "$n" -gt 0 ] && ok "$label: an issue directory ending in ; arrives intact ($n sent)" || bad "$label: no ISSUE_DIR_PATH export"
}
semi semi-start start-parallel-agents 3 "$SCRIPTS/start-parallel-agents.sh" 2 --mux tmux --agent claude --no-worktrees > "$T/semi.1" &
semi semi-mgr "start-parallel-agents --manager-only" 1 "$SCRIPTS/start-parallel-agents.sh" --manager-only --mux tmux --agent claude > "$T/semi.2" &
semi semi-agy "Antigravity start-parallel-agents" 3 "$ROOT/.agent/scripts/start-parallel-agents.sh" 2 --mux tmux --no-worktrees > "$T/semi.3" &
FAKE_SESSION=1 semi semi-add add-worker 1 "$SCRIPTS/add-worker.sh" --mux tmux --agent claude --no-worktrees > "$T/semi.4" &
FAKE_SESSION=1 semi semi-restart restart-worker 1 "$SCRIPTS/restart-worker.sh" --worktree "$T/semi-restart/my wt;" --mux tmux --agent claude --pane %7 > "$T/semi.5" &
wait
cat "$T"/semi.[1-5]
P=$(cat "$T"/semi.[1-5] | grep -c '^PASS: '); F=$(cat "$T"/semi.[1-5] | grep -c '^FAIL: ')
PASS=$((PASS + P)); FAIL=$((FAIL + F))
[ "$P" -eq 10 ] || [ "$F" -gt 0 ] || bad "expected 10 checks from the launches, got $P"

# The worktree launches type a different path; no launcher may go back to `cd %q`,
# in either spelling: "$(printf 'cd %q' "$d")" or "cd $(printf '%q' "$d")".
HITS=$(grep -nE "cd (%q|\\\$\(printf)" "$SCRIPTS"/*.sh "$ROOT"/.agent/scripts/*.sh)
[ -z "$HITS" ] && ok "no script types cd %q into a pane" || bad "cd %q remains: $HITS"

# pane_quote writes what %q does, except for a value ending in `;`.
[ "$(pane_quote 'a b')|$(pane_quote 'a b;')" = "a\ b|'a b;'" ] && ok "pane_quote" || bad "pane_quote: $(pane_quote 'a b')|$(pane_quote 'a b;')"

# The Codex launch line ends in an --add-dir path: the issue directory, or without one the git dir.
CX="$T/codex"; mkdir -p "$CX/proj" "$CX/iss ues;"
git -C "$CX/proj" init -q -b main; git -C "$CX/proj" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
git -C "$CX/proj" worktree add -q -b wt "$CX/wt;"
OWN=$(git -C "$CX/wt;" rev-parse --absolute-git-dir)
codex_last() { # the last word the pane's shell would see
  local line; line=$(cd "$CX/proj" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH AUTOCODER_CODEX_ISSUE_DIR="$CX/iss ues;" bash -c 'source "$1/worker-launch-lib.sh"; codex_launch_cmd "$2"' _ "$SCRIPTS" "$CX/wt;" 2>/dev/null)
  bash -c 'eval "set -- $1"; printf %s "${!#}"' _ "$(as_typed "$line")"
}
printf '{"issueSource":"file","issueDir":"%s"}' "$CX/iss ues;" > "$CX/proj/.autocoder.json"
cp "$CX/proj/.autocoder.json" "$CX/wt;/"
[ "$(codex_last)" = "$CX/iss ues;" ] && ok "codex: an issue directory ending in ; arrives intact" || bad "codex issue dir: $(codex_last)"
printf '{"issueSource":"github"}' | tee "$CX/proj/.autocoder.json" > "$CX/wt;/.autocoder.json"
[ "$(codex_last)" = "$OWN" ] && ok "codex: a worktree's git dir arrives intact ($(basename "$OWN"))" || bad "codex git dir: $(codex_last), want $OWN"

# #738: the Antigravity manager marker (.agent/scripts/start-parallel-agents.sh) builds
# SESSION_NAME from the checkout directory's own basename, so a directory with a quote
# and a space must reach the manager pane intact through a real launch, not just through
# pane_single_quote in isolation.
MGR_D="$T/mgr-quote-space"
MGR_PROJ_NAME="a dir's name"
mkdir -p "$MGR_D/$MGR_PROJ_NAME/.autocoder/swarm"
git -C "$MGR_D/$MGR_PROJ_NAME" init -q -b main
git -C "$MGR_D/$MGR_PROJ_NAME" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
printf '{"issueSource":"file","issueDir":"%s"}' "$MGR_D/issues" > "$MGR_D/$MGR_PROJ_NAME/.autocoder.json"
MGR_LOG="$MGR_D.log"; : > "$MGR_LOG"
MGR_OUT=$(cd "$MGR_D/$MGR_PROJ_NAME" && env -u HERDR_PANE_ID -u TMUX -u ISSUE_SOURCE -u ISSUE_DIR_PATH PATH="$T/bin:$PATH" MUX_LOG="$MGR_LOG" \
  AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_HERDR_PROBE_SECONDS=1 AUTOCODER_MUX_TIMEOUT_SECONDS=3 \
  AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_STRICT_AGENT=1 AUTOCODER_MANAGER_PID_WAIT=0 \
  timeout 60 bash "$ROOT/.agent/scripts/start-parallel-agents.sh" 2 --mux tmux --no-worktrees 2>&1 </dev/null)
MGR_LINE=$(grep '^export AUTOCODER_MANAGER=' "$MGR_LOG" | head -1)
MGR_RUN="$MGR_LOG.run"; rm -rf "$MGR_RUN"; mkdir "$MGR_RUN"
MGR_GOT=$(cd "$MGR_RUN" && env -u AUTOCODER_MANAGER bash -c 'eval "$1"; printf %s "$AUTOCODER_MANAGER"' _ "$MGR_LINE" 2>&1)
MGR_EXPECT="claude-${MGR_PROJ_NAME}"
if [ "$MGR_GOT" = "$MGR_EXPECT" ] && [ -z "$(ls -A "$MGR_RUN")" ]; then
  ok "Antigravity manager marker: a checkout dir with a quote and a space arrives intact"
else
  bad "Antigravity manager marker: '$MGR_LINE' -> got '$MGR_GOT', want '$MGR_EXPECT': $(tail -4 <<< "$MGR_OUT")"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
