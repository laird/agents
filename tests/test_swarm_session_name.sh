#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_swarm_session_name.sh — pins #750: a checkout whose directory name
# ends in ; must be able to start, grow, join and stop a tmux swarm. tmux reads a
# trailing ; as its own command separator, so `new-session -s 'gemini-proj;'`
# failed with "unknown command: -n" and no agent started.
# Also pins #752: tmux 3.8 reads a . or : in `-t gemini-site.js` as a pane or window
# separator, so a launch from site.js stopped before the manager window.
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
is "a ; inside the name is unchanged" "$(swarm_session_name claude 'a;b c')"   "claude-a;b c"
is "each . and : becomes _ (#752)"    "$(swarm_session_name claude 'a.b:c.')"  "claude-a_b_c_"
is "a typed name gets the same rule"  "$(swarm_session_safe 'gemini-proj;')"   "gemini-proj_"

# A cmux or herdr swarm an older version recorded as claude-site.js keeps that name;
# a tmux one, or a newer manifest under the safe name, does not (#752).
R=$(mktemp -d /tmp/ssn.XXXXXX); mkdir -p "$R/$SWARM_STATE_DIR"
OLD="$R/$SWARM_STATE_DIR/claude-site.js.json"
is "no old manifest: the safe name"     "$(swarm_session_name claude site.js "$R")" "claude-site_js"
for m in herdr cmux; do
  printf '{"mux":"%s"}' "$m" > "$OLD"
  is "an old $m manifest keeps its name" "$(swarm_session_name claude site.js "$R")" "claude-site.js"
done
is "without a root: the safe name"      "$(swarm_session_name claude site.js)"      "claude-site_js"
printf '{"mux":"tmux"}' > "$OLD"
is "an old tmux manifest: the safe name" "$(swarm_session_name claude site.js "$R")" "claude-site_js"
printf '{"mux":"herdr"}' > "$OLD"; : > "$R/$SWARM_STATE_DIR/claude-site_js.json"
is "a new manifest wins over an old one" "$(swarm_session_name claude site.js "$R")" "claude-site_js"
rm -rf "$R"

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

P="$T/proj;"; A="$T/agy;"; D="$T/site.js"
project "$P"; project "$A"; project "$D"
in_dir "$P" "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini --no-worktrees --no-attach > "$T/start.out" &
in_dir "$A" "$AGENT_SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --no-worktrees > "$T/agy.out" &
{ in_dir "$D" "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini --no-worktrees --no-attach
  echo "rc=$?"; } > "$T/dot.out" &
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

# The same life cycle from a dotted directory (#752).
is "a launch from site.js finishes" "$(tail -1 "$T/dot.out")" "rc=0"
is "with its worker and manager windows" \
  "$(tmux list-windows -t '=gemini-site_js' -F '#{window_name}' 2>&1 | sort | paste -sd' ' -)" "agents review"
[ -f "$D/.autocoder/swarm/gemini-site_js.json" ] && ok "its manifest has the session's name" \
  || bad "dotted manifest name: $(ls "$D/.autocoder/swarm" 2>&1)"
BEFORE=$(panes 'gemini-site_js')
in_dir "$D" "$SCRIPTS/add-worker.sh" --mux tmux --agent gemini --no-worktrees > "$T/dotadd.out"
is "add-worker finds the site.js swarm" "$(panes 'gemini-site_js')" "$((BEFORE + 1))"
for typed in "" 'gemini-site.js'; do
  OUT=$(in_dir "$D" "$SCRIPTS/join-parallel-agents.sh" --mux tmux ${typed:+"$typed"})
  case "$OUT" in
    *"not found"*) bad "join ${typed:-(auto-detect)}: $OUT" ;;
    *gemini-site_js*) ok "join finds the site.js session (${typed:-auto-detect})" ;;
    *) bad "join ${typed:-(auto-detect)}: unexpected output: $OUT" ;;
  esac
done
in_dir "$D" "$SCRIPTS/stop-parallel-agents.sh" --mux tmux > "$T/dotstop.out"
grep -q 'Killing tmux session: gemini-site_js' "$T/dotstop.out" && ! session 'gemini-site_js' \
  && ok "stop-parallel-agents stops the site.js swarm" || bad "stop from site.js: $(cat "$T/dotstop.out")"

# Upgrades: a session and manifest an earlier version left under the dotted name.
SWD="$D/.autocoder/swarm"; rm -f "$SWD"/*.json
old_session() { tmux new-session -d -s "$1" -n review; }
old_manifest() { printf '{"session":"gemini-site.js","agent":"gemini","mux":"tmux","workers":[],"manager":null}' > "$SWD/gemini-site.js.json"; }
sentinel() { in_dir "$D" "$SCRIPTS/idle-sentinel.sh" --dry-run --project "$D"; }
tick_result() { sed -n "s/.*TICK result=\([^ ]*\).*/\1/p" <<<"$1"; }
sentinel_session() { sentinel | sed -n "s/.*export AUTOCODER_MANAGER='\([^']*\)'.*/\1/p"; }  # the planned manager's
# The sentinel plans a wake only for claimable work.
export AUTOCODER_MUX=tmux AUTOCODER_AGENT=gemini
mkdir -p "$T/issues"
( cd "$D" && source "$SCRIPTS/issue-fns.sh" && issue_create --title t --body b --label P2 ) >/dev/null 2>&1

old_session 'gemini-site.js'; old_manifest
is "the sentinel keeps the old name while that session runs" "$(sentinel_session)" "gemini-site.js"
for s in "$SCRIPTS" "$AGENT_SCRIPTS"; do
  a=(--agent gemini); [ "$s" = "$AGENT_SCRIPTS" ] && { a=(); old_session 'claude-site.js'; }
  OUT=$(in_dir "$D" "$s/start-parallel-agents.sh" 1 --mux tmux ${a[@]+"${a[@]}"} --no-worktrees); RC=$?
  [ "$RC" -eq 1 ] && grep -q 'earlier version is still running' <<<"$OUT" && ! session 'gemini-site_js' && ! session 'claude-site_js' \
    && ok "start refuses beside the old session (${s#"$ROOT"/})" || bad "start beside an old session: rc=$RC $OUT"
done
in_dir "$D" "$SCRIPTS/end-parallel-agents.sh" 'claude-site.js' --keep-worktrees > "$T/dotend.out"
session 'claude-site.js' && bad "end left the old session: $(cat "$T/dotend.out")" || ok "end-parallel-agents ends the old session"
in_dir "$D" "$SCRIPTS/stop-parallel-agents.sh" --mux tmux > "$T/dotstop2.out"
session 'gemini-site.js' && bad "stop left the old session: $(cat "$T/dotstop2.out")" || ok "stop-parallel-agents stops the old session"
old_manifest
is "with it gone, the sentinel uses the new name" "$(sentinel_session)" "gemini-site_js"
# A running cmux would win the auto-detection.
mkdir -p "$T/cm"; printf '#!/bin/bash\nexit 0\n' > "$T/cm/cmux"; chmod +x "$T/cm/cmux"
OUT=$(PATH="$T/cm:$PATH" AUTOCODER_MUX='' sentinel)
grep -q 'wake plan (mux=tmux' <<<"$OUT" && ok "the old manifest still decides the multiplexer" || bad "mux: $OUT"
echo '{}' > "$SWD/codex-other.json"
manifest_set_state "$SWD/gemini-site.js.json" stopped
OUT=$(sentinel)
is "a swarm stopped under the old name stays stopped" "$(tick_result "$OUT")" "stopped"
rm -f "$SWD/codex-other.json"
# A live manager recorded there is seen even with no session listed.
( cd "$D" && AUTOCODER_MANAGER=gemini-site.js exec sleep 300 ) & MGR=$!
sleep 0.3
old_manifest
manifest_set_manager "$SWD/gemini-site.js.json" "{\"pid\":$MGR,\"pid_start_time\":\"$(process_start_time "$MGR")\"}"
OUT=$(sentinel); kill "$MGR"; wait "$MGR" 2>/dev/null
is "a live manager under the old name is not replaced" "$(tick_result "$OUT")" "observe"
# A hung tmux server costs a timeout, not the tick.
mkdir -p "$T/hung"; printf '#!/bin/bash\nexec sleep 30\n' > "$T/hung/tmux"; chmod +x "$T/hung/tmux"
START=$SECONDS
( source "$SCRIPTS/mux-send-lib.sh"; PATH="$T/hung:$PATH" AUTOCODER_MUX_TIMEOUT_SECONDS=1 swarm_old_session_id gemini-site.js )
[ $((SECONDS - START)) -lt 15 ] && ok "a hung tmux does not hang the lookup" || bad "lookup took $((SECONDS - START))s"
old_manifest
in_dir "$D" "$SCRIPTS/start-parallel-agents.sh" --manager-only --mux tmux --agent gemini > "$T/dotmgr.out"
manifest_set_state "$SWD/gemini-site_js.json" stopped
OUT=$(AUTOCODER_SESSION=gemini-site.js sentinel)
is "a pinned old name reads the new manifest" "$(tick_result "$OUT")" "stopped"
M="$T/moved.json"; old_manifest; swarm_move_manifest "$SWD/gemini-site.js.json" "$M" gemini-site_js
is "a moved manifest carries the new session name" "$(manifest_get "$M" 'm.get("session")') $(ls "$SWD" | grep -c 'site\.js\.json')" "gemini-site_js 0"
is "a new launch replaces the old manifest" "$(ls "$SWD" | grep json | paste -sd' ' -)" "gemini-site_js.json"
in_dir "$D" "$SCRIPTS/stop-parallel-agents.sh" --mux tmux >/dev/null
unset AUTOCODER_MUX AUTOCODER_AGENT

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
