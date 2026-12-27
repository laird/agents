#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_swarm_session_name.sh — pins #750: a checkout whose directory name
# ends in ; must be able to start, grow, join and stop a tmux swarm. tmux reads a
# trailing ; as its own command separator, so `new-session -s 'gemini-proj;'`
# failed with "unknown command: -n" and no agent started.
#
# The launches run on a private tmux server with a stub agent.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
AGENT_SCRIPTS="$ROOT/.agent/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: expected '$3', got '$2'"; }
finish() { echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"; [ "$FAIL" -eq 0 ]; exit; }

# ── the helper ──────────────────────────────────────────────────────────────
source "$SCRIPTS/swarm-manifest-lib.sh"
is "a plain name is unchanged"        "$(swarm_session_name claude proj)"      "claude-proj"
is "a trailing ; becomes _"           "$(swarm_session_name claude 'proj;')"   "claude-proj_"
is "each trailing ; becomes _"        "$(swarm_session_name claude 'proj;;')"  "claude-proj__"
is "a ; inside the name is unchanged" "$(swarm_session_name claude 'a;b c.d')" "claude-a;b c.d"
is "a typed name gets the same rule"  "$(swarm_session_safe 'gemini-proj;')"   "gemini-proj_"

# ── every script uses it ────────────────────────────────────────────────────
# (wt<N>-<project> is a cmux/herdr label, not a session. The shell aliases pass a
# typed name to join-parallel-agents.sh, which applies the rule itself.)
HITS=$(grep -nE '(\$\{?(AGENT|AGENT_NAME|agent|PREFIX)\}?|claude|gemini|codex|droid|pi|grok)-(\$\{?PROJECT_NAME|\$\(basename)' \
  "$SCRIPTS"/*.sh "$AGENT_SCRIPTS"/*.sh | grep -v 'shell-aliases\.sh:')
[ -z "$HITS" ] && ok "no script builds the session name by hand" \
  || bad "session name built without swarm_session_name: $HITS"

if ! command -v tmux >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
  echo "SKIP: tmux/git not available for the launch checks"; finish
fi

# ── real launches ───────────────────────────────────────────────────────────
# Private tmux server, never the developer's: unset TMUX, kill only our socket.
T=$(mktemp -d /tmp/ssn.XXXXXX)
export TMUX_TMPDIR="$T/s"
unset TMUX HERDR_PANE_ID ISSUE_SOURCE ISSUE_DIR_PATH
mkdir -p "$TMUX_TMPDIR" "$T/bin" "$T/ran"
cleanup() {
  local sock
  sock=$(tmux display-message -p '#{socket_path}' 2>/dev/null || true)
  case "$sock" in
    "$T"/*) tmux kill-server 2>/dev/null ;;
    "")     : ;;
    *)      echo "WARNING: refusing 'tmux kill-server' — socket '$sock' is outside $T" >&2 ;;
  esac
  rm -rf "$T"
}
trap cleanup EXIT
cat > "$T/bin/gemini" <<STUB
#!/bin/bash
printf '%s\n' "\$PWD" > "$T/ran/\$\$"
exec sleep 600
STUB
chmod +x "$T/bin/gemini"
# The Antigravity launcher picks its own agent: stub them all, so a real one
# never starts here.
for a in claude codex droid pi grok; do cp "$T/bin/gemini" "$T/bin/$a"; done
export PATH="$T/bin:$PATH" AUTOCODER_QUOTA_AUTH_GEMINI='exit 0'
export AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_MANAGER_PID_WAIT=0
tmux new-session -d -s keepalive

project() {  # project <dir>: a file-backend repo there
  mkdir -p "$1"
  git -C "$1" init -q -b main
  git -C "$1" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource":"file","issueDir":"%s"}' "$T/issues" > "$1/.autocoder.json"
}
session() { tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -qxF -- "$1"; }
panes() { tmux list-panes -s -t "$1" -F x 2>/dev/null | wc -l | tr -d ' '; }
agent_in() {  # agent_in <dir> -> 0 once a stub agent has recorded it
  local n=0
  while [ "$n" -le 60 ]; do
    grep -qxF -- "$1" "$T"/ran/* 2>/dev/null && return 0
    n=$((n + 1)); sleep 0.25
  done
  return 1
}
in_dir() { ( cd "$1" && shift && timeout 120 bash "$@" </dev/null 2>&1 ); }

P="$T/proj;"; A="$T/agy;"
project "$P"; project "$A"
in_dir "$P" "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini --no-worktrees --no-attach > "$T/start.out" &
in_dir "$A" "$AGENT_SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --no-worktrees > "$T/agy.out" &
wait

session 'gemini-proj_' && ok "start-parallel-agents starts a swarm from 'proj;'" \
  || bad "start-parallel-agents: no session gemini-proj_: $(tail -5 "$T/start.out")"
session 'claude-agy_' && ok "the Antigravity launcher starts a swarm from 'agy;'" \
  || bad "Antigravity launcher: no session claude-agy_: $(tail -5 "$T/agy.out")"
agent_in "$A" && ok "its agent runs in 'agy;'" || bad "no agent started in $A"
agent_in "$P" && ok "the agent runs in 'proj;'" || bad "no agent started in $P: $(cat "$T"/ran/* 2>/dev/null)"
[ -f "$P/.autocoder/swarm/gemini-proj_.json" ] && ok "the manifest has the session's name" \
  || bad "manifest name: $(ls "$P/.autocoder/swarm" 2>&1)"

BEFORE=$(panes 'gemini-proj_')
in_dir "$P" "$SCRIPTS/add-worker.sh" --mux tmux --agent gemini --no-worktrees > "$T/add.out"
is "add-worker adds a pane to that session" "$(panes 'gemini-proj_')" "$((BEFORE + 1))"

# join attaches, which needs a terminal: it must get past the session lookup.
for typed in "" 'gemini-proj;'; do
  OUT=$(in_dir "$P" "$SCRIPTS/join-parallel-agents.sh" --mux tmux ${typed:+"$typed"})
  case "$OUT" in
    *"not found"*) bad "join ${typed:-(auto-detect)}: $OUT" ;;
    *gemini-proj_*) ok "join finds the session (${typed:-auto-detect})" ;;
    *) bad "join ${typed:-(auto-detect)}: unexpected output: $OUT" ;;
  esac
done

in_dir "$P" "$SCRIPTS/stop-parallel-agents.sh" --mux tmux > "$T/stop.out"
session 'gemini-proj_' && bad "stop-parallel-agents left the session: $(cat "$T/stop.out")" \
  || { grep -q 'Killing tmux session: gemini-proj_' "$T/stop.out" && ok "stop-parallel-agents stops it" \
       || bad "stop-parallel-agents: $(cat "$T/stop.out")"; }
in_dir "$A" "$SCRIPTS/end-parallel-agents.sh" 'claude-agy;' --keep-worktrees > "$T/end.out"
session 'claude-agy_' && bad "end-parallel-agents left the session: $(cat "$T/end.out")" \
  || { grep -q 'Tmux session terminated' "$T/end.out" && ok "end-parallel-agents ends it by the typed name" \
       || bad "end-parallel-agents: $(cat "$T/end.out")"; }
session keepalive && ok "other sessions are untouched" || bad "the keepalive session is gone"
finish
