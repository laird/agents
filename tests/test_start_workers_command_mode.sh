#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# A paused Codex worker's pane is set up as an agent or as a shell when it is launched;
# start-workers.sh sends that kind of command even when the goals flag has changed (#668).
set -uo pipefail

SCRIPTS="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home"
export HOME="$TMP/home" PATH="$TMP/bin:$PATH" AUTOCODER_CONSENT_WAIT=0

PASS=0; FAIL=0
check() {
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS: $1"
  else FAIL=$((FAIL + 1)); echo "FAIL: $1 (expected '$3', got '$2')"; fi
}

cat > "$TMP/bin/codex" <<SH
#!/bin/bash
case "\$1" in
  --version) echo "codex-cli 0.0.0-test" ;;
  features) echo "goals    stable    \$(cat "$TMP/goals")" ;;
esac
SH
cat > "$TMP/bin/tmux" <<SH
#!/bin/bash
printf '%s\n' "\$*" >> "$TMP/tmux.log"
case "\$1" in
  display-message) echo "%1" ;;
  list-panes) echo "%1" ;;
  capture-pane) echo "ready" ;;
esac
exit 0
SH
printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/grok"
chmod +x "$TMP/bin/"*

MF="$TMP/repo/.autocoder/swarm/s1.json"
# setup MODE [AGENT]: a paused worker recorded with MODE.
setup() {
  rm -rf "$TMP/repo"; mkdir -p "$TMP/repo/.autocoder/swarm"
  git -C "$TMP/repo" init -q
  git -C "$TMP/repo" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  echo '{"issueSource":"file","issueDir":".issues"}' > "$TMP/repo/.autocoder.json"
  jq -n --arg wt "$TMP/repo" --arg mode "$1" --arg agent "${2:-codex}" '{version:1, session:"s1", state:"paused", agent:$agent, mux:"tmux",
    issueSource:"file", issueDir:($wt+"/.issues"), workers:[{number:1, worktree:$wt, launchMode:"interactive",
    commandMode:$mode, agentLaunched:true, tmuxTarget:"s1:1.1", state:"paused", stateUpdatedAt:"2026-01-01T00:00:00Z"}]}' > "$MF"
}
goals() { printf '%s' "$1" > "$TMP/goals"; }
start() {
  : > "$TMP/tmux.log"
  ( cd "$TMP/repo" && bash "$SCRIPTS/start-workers.sh" --session s1 "$@" ) > "$TMP/out" 2>&1
  echo "$? $(jq -r '.workers[0].state' "$MF")"
}
# sent: which command was typed into the pane.
sent() {
  local keys; keys=$(grep -E '^(send-keys|set-buffer|load-buffer|paste-buffer)' "$TMP/tmux.log")
  case "$keys" in *"/goal "*codex-fix-loop.sh*|*codex-fix-loop.sh*"/goal "*) echo both ;;
    *"/goal "*) echo goal ;; *codex-fix-loop.sh*) echo shell-loop ;; *"/fix-loop"*) echo fix-loop ;; *) echo none ;; esac
}

for flag in true false; do
  goals "$flag"
  setup agent-input
  check "agent pane, goals $flag: started" "$(start)" "0 started"
  check "agent pane, goals $flag: gets the /goal" "$(sent)" goal
  setup shell
  check "shell pane, goals $flag: started" "$(start)" "0 started"
  check "shell pane, goals $flag: gets the shell loop" "$(sent)" shell-loop
done

# A restart relaunches the pane for the flag as it is now, and records that kind.
restart() {  # restart <agent> [args]: prints the exit code
  local agent="$1"; shift
  ( cd "$TMP/repo" && AUTOCODER_AGENT_READY_TIMEOUT=1 bash "$SCRIPTS/restart-worker.sh" --worktree "$TMP/repo" \
      --session s1 --agent "$agent" --mux tmux --pane s1:1.1 "$@" ) > "$TMP/out" 2>&1
  echo $?
}
setup shell; goals true
check "restart: succeeds" "$(restart codex)" 0
check "restart: records the new kind" "$(jq -r '.workers[0].commandMode' "$MF")" agent-input
goals false
check "started after a restart and a second flag change" "$(start)" "0 started"
check "...gets the command for the pane as restarted" "$(sent)" goal

# A quota failover relaunches under another agent; the mode belongs to the swarm's own agent.
setup shell claude
check "failover to another agent: succeeds" "$(restart grok --prompt "/fix 12")" 0
check "failover to another agent: mode left alone" "$(jq -r '.workers[0].commandMode' "$MF")" shell

# A hand-started worker (swarm-register.sh records commandMode fix-loop) is still resent its command.
setup fix-loop grok
check "hand-started worker: started" "$(start)" "0 started"
check "hand-started worker: gets /fix-loop" "$(sent)" fix-loop
setup fix-loop codex; goals true
check "hand-started codex worker: started" "$(start)" "0 started"
check "hand-started codex worker: the goals flag decides" "$(sent)" goal

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
