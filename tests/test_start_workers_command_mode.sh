#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# A paused Codex worker's pane is set up as an agent or as a shell when the swarm is created;
# start-workers.sh must not send it the other kind of command when the goals flag changed (#668).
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
chmod +x "$TMP/bin/codex" "$TMP/bin/tmux"

# run MODE GOALS: a paused worker recorded with MODE, started while codex reports GOALS.
run() {
  rm -rf "$TMP/repo"; mkdir -p "$TMP/repo/.autocoder/swarm"
  git -C "$TMP/repo" init -q
  echo '{"issueSource":"file","issueDir":".issues"}' > "$TMP/repo/.autocoder.json"
  MF="$TMP/repo/.autocoder/swarm/s1.json"
  jq -n --arg wt "$TMP/repo" --arg mode "$1" '{version:1, session:"s1", state:"paused", agent:"codex", mux:"tmux",
    issueSource:"file", issueDir:($wt+"/.issues"), workers:[{number:1, worktree:$wt, launchMode:"interactive",
    commandMode:$mode, agentLaunched:true, tmuxTarget:"s1:1.1", state:"paused", stateUpdatedAt:"2026-01-01T00:00:00Z"}]}' > "$MF"
  printf '%s' "$2" > "$TMP/goals"
  : > "$TMP/tmux.log"
  ( cd "$TMP/repo" && bash "$SCRIPTS/start-workers.sh" --session s1 ) > "$TMP/out" 2>&1
  echo $? > "$TMP/rc"
}
state() { jq -r '.workers[0].state' "$MF"; }
sent() { grep -E '^(send-keys|set-buffer|load-buffer|paste-buffer)' "$TMP/tmux.log" | grep -cE "$1"; }

for case in "agent-input false shell" "shell true agent-input"; do
  read -r mode goals now <<<"$case"
  run "$mode" "$goals"
  check "$mode pane, agent now $now: exits non-zero" "$([ "$(cat "$TMP/rc")" -ne 0 ] && echo yes)" yes
  check "$mode pane, agent now $now: nothing typed" "$(sent .)" 0
  check "$mode pane, agent now $now: marked failed" "$(state)" failed
  check "$mode pane, agent now $now: names the relaunch command" \
    "$(grep -c "restart-worker.sh --worktree $TMP/repo --session s1 --agent codex --mux tmux" "$TMP/out")" 1
done

run agent-input true
check "agent pane, goals on: started" "$(cat "$TMP/rc") $(state)" "0 started"
check "agent pane, goals on: got the /goal" "$([ "$(sent '/goal ')" -gt 0 ] && echo yes)" yes
run shell false
check "shell pane, goals off: started" "$(cat "$TMP/rc") $(state)" "0 started"
check "shell pane, goals off: got the shell loop" "$([ "$(sent 'codex-fix-loop.sh')" -gt 0 ] && echo yes)" yes

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
