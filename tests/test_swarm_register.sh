#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_swarm_register.sh — swarm-register.sh adds or updates this
# worktree's worker entry (or the manager's) in the swarm manifest (#215).

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REG="$ROOT/plugins/autocoder/scripts/swarm-register.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
unset AUTOCODER_WORKER AUTOCODER_MANAGER TMUX_PANE HERDR_PANE_ID CMUX_WORKSPACE_ID

P="$TMP/proj"
git init -q "$P"; git -C "$P" config user.email t@example.com; git -C "$P" config user.name T
git -C "$P" commit -q --allow-empty -m init; git -C "$P" branch -M main
git -C "$P" worktree add -q -b main-wt-2 "$P-wt-2"
git -C "$P" worktree add -q -b main-wt-3 "$P-wt-3"
J() { python3 -c "import json,sys; m=json.load(open(sys.argv[1])); print($2)" "$1"; }

# ── no manifest: silent no-op ───────────────────────────────────────────────
OUT=$(cd "$P-wt-2" && bash "$REG" 2>&1); RC=$?
eq "no manifest: exit 0" "0" "$RC"
[ ! -d "$P/.autocoder" ] && ok "no manifest: nothing created" || bad "no manifest: created $P/.autocoder"

# ── first run registers, second updates ─────────────────────────────────────
mkdir -p "$P/.autocoder/swarm"
M="$P/.autocoder/swarm/claude-proj.json"
cat > "$M" <<JSON
{"version": 1, "session": "claude-proj", "projectRoot": "$P", "state": "paused",
 "workers": [{"number": 1, "worktree": "$P", "launchMode": "tmux", "tmuxTarget": "%9", "state": "paused"}],
 "manager": null}
JSON
OUT=$(cd "$P-wt-2" && TMUX_PANE=%4 bash "$REG" --pid $$ 2>&1); RC=$?
eq "first run exits 0" "0" "$RC"
eq "a worker is added" "2" "$(J "$M" 'len(m["workers"])')"
eq "numbered from the -wt-N suffix" "2" "$(J "$M" 'm["workers"][1]["number"]')"
eq "worktree recorded" "$P-wt-2" "$(J "$M" 'm["workers"][1]["worktree"]')"
eq "branch recorded" "main-wt-2" "$(J "$M" 'm["workers"][1]["branch"]')"
eq "tmux pane recorded" "%4" "$(J "$M" 'm["workers"][1]["tmuxTarget"]')"
eq "pid recorded" "$$" "$(J "$M" 'm["workers"][1]["pid"]')"
[ -n "$(J "$M" 'm["workers"][1]["pid_start_time"] or ""')" ] && ok "pid start time recorded" || bad "no pid_start_time"
eq "state started" "started" "$(J "$M" 'm["workers"][1]["state"]')"
eq "worker 1 untouched" "%9 paused" "$(J "$M" 'm["workers"][0]["tmuxTarget"]+" "+m["workers"][0]["state"]')"
eq "registering a worker sets the swarm running (#218)" "running" "$(J "$M" 'm["state"]')"

git -C "$P-wt-2" checkout -q -b feature/issue-7
OUT=$(cd "$P-wt-2" && HERDR_PANE_ID=h-1 bash "$REG" --pid $$ 2>&1); RC=$?
eq "second run exits 0" "0" "$RC"
eq "second run does not duplicate" "2" "$(J "$M" 'len(m["workers"])')"
eq "branch updated" "feature/issue-7" "$(J "$M" 'm["workers"][1]["branch"]')"
eq "herdr pane added" "h-1" "$(J "$M" 'm["workers"][1]["herdrPane"]')"
eq "tmux pane kept when TMUX_PANE is unset" "%4" "$(J "$M" 'm["workers"][1]["tmuxTarget"]')"
echo "$OUT" | grep -q "worker 2 updated" && ok "says updated" || bad "output: $OUT"

# A taken -wt-N number falls through to the next free one; a marker number wins.
OUT=$(cd "$P-wt-3" && AUTOCODER_WORKER=claude-proj:5 bash "$REG" --pid $$ 2>&1)
eq "AUTOCODER_WORKER number used" "5" "$(J "$M" '[w["number"] for w in m["workers"] if w["worktree"].endswith("-wt-3")][0]')"

# Re-registering keeps a state it was not asked to change.
python3 - "$M" <<'PY2'
import json, sys
p = sys.argv[1]; m = json.load(open(p))
[w for w in m["workers"] if w["number"] == 2][0]["state"] = "paused"
json.dump(m, open(p, "w"))
PY2
python3 - "$M" <<'PY2'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["state"] = "paused"
json.dump(m, open(p, "w"))
PY2
(cd "$P-wt-2" && bash "$REG" --pid $$ >/dev/null 2>&1)
eq "state kept without --state" "paused" "$(J "$M" '[w["state"] for w in m["workers"] if w["number"] == 2][0]')"
eq "re-registering a worker sets a paused swarm running (#218)" "running" "$(J "$M" 'm["state"]')"
(cd "$P-wt-2" && bash "$REG" --pid $$ --state started >/dev/null 2>&1)
eq "--state sets it" "started" "$(J "$M" '[w["state"] for w in m["workers"] if w["number"] == 2][0]')"

# The main checkout is the manager's: not registered as a worker unless listed
# or named. (Worker 1 is listed at $P here, so use a manifest without it.)
python3 - "$M" "$P" <<'PY2'
import json, sys
p, root = sys.argv[1:]; m = json.load(open(p))
m["workers"] = [w for w in m["workers"] if w["worktree"] != root]
json.dump(m, open(p, "w"))
PY2
OUT=$(cd "$P" && bash "$REG" --pid $$ 2>&1); RC=$?
eq "main checkout, unlisted: exit 0" "0" "$RC"
eq "main checkout, unlisted: not registered" "2" "$(J "$M" 'len(m["workers"])')"
(cd "$P" && bash "$REG" --session claude-proj --pid $$ >/dev/null 2>&1)
eq "main checkout with --session: registered" "3" "$(J "$M" 'len(m["workers"])')"
python3 - "$M" "$P" <<'PY2'
import json, sys
p, root = sys.argv[1:]; m = json.load(open(p))
m["workers"] = [w for w in m["workers"] if w["worktree"] != root]
json.dump(m, open(p, "w"))
PY2
(cd "$P" && bash "$REG" --session ../../x --pid $$ >/dev/null 2>&1); eq "session with a path: exit 1" "1" "$?"

# ── --manager ───────────────────────────────────────────────────────────────
python3 - "$M" <<'PY2'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["state"] = "paused"
json.dump(m, open(p, "w"))
PY2
OUT=$(cd "$P" && HERDR_PANE_ID=h-mgr bash "$REG" --manager --pid $$ 2>&1); RC=$?
eq "--manager exits 0" "0" "$RC"
eq "registering the manager sets the swarm running (#218)" "running" "$(J "$M" 'm["state"]')"
eq "manager pid set" "$$" "$(J "$M" 'm["manager"]["pid"]')"
eq "manager pane set" "h-mgr" "$(J "$M" 'm["manager"]["herdrPane"]')"
eq "--manager adds no worker" "2" "$(J "$M" 'len(m["workers"])')"
OUT=$(cd "$P" && TMUX_PANE=%1 bash "$REG" --manager --pid $$ 2>&1)
eq "manager update keeps the herdr pane" "h-mgr %1" "$(J "$M" 'm["manager"]["herdrPane"]+" "+m["manager"]["tmuxTarget"]')"

# A live manager recorded under another pid is not displaced (#217); a dead
# one is, and so is a recycled pid, a pane shell whose agent has exited, and a
# recorded pid that is this process's ancestor. "Live" means an agent CLI runs
# at or under the recorded pid, so the stand-in agent is a copy of bash named
# claude (blocked in a builtin read: one process, so killing it leaves nothing holding the output pipe).
mkdir -p "$TMP/bin"
cp "$(command -v bash)" "$TMP/bin/claude"; mkfifo "$TMP/hold"  # a copy of sleep is a multicall-binary applet name on some hosts; bash blocking in `read` is one process on any
stop_tree() { pkill -P "$1" 2>/dev/null; kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
MREG() { (cd "$P" && bash "$REG" --manager "$@" 2>&1); }

"$TMP/bin/claude" -c 'read -t 300 <&3' 3<>"$TMP/hold" >/dev/null 2>&1 & LIVE=$!
MREG --pid $LIVE >/dev/null
OUT=$(TMUX_PANE=%8 MREG --pid $$); RC=$?
eq "live manager kept: exit 0" "0" "$RC"
eq "live manager kept: pid" "$LIVE" "$(J "$M" 'm["manager"]["pid"]')"
eq "live manager kept: pane" "%1" "$(J "$M" 'm["manager"]["tmuxTarget"]')"
echo "$OUT" | grep -q "live manager pid $LIVE" && ok "says why it kept the manager" || bad "output: $OUT"
# Same pid, recorded start token wrong: the pid was recycled.
python3 - "$M" <<'PY2'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["manager"]["pid_start_time"] = "1"; json.dump(m, open(p, "w"))
PY2
TMUX_PANE=%8 MREG --pid $$ >/dev/null
eq "recycled pid replaced" "$$" "$(J "$M" 'm["manager"]["pid"]')"
stop_tree $LIVE

bash -c '"$0" -c "read -t 300 <&3" 3<>"$1"; true' "$TMP/bin/claude" "$TMP/hold" >/dev/null 2>&1 & SHELL_PID=$!
sleep 0.3
MREG --pid $SHELL_PID >/dev/null
TMUX_PANE=%8 MREG --pid $$ >/dev/null
eq "pane shell running an agent kept" "$SHELL_PID" "$(J "$M" 'm["manager"]["pid"]')"
pkill -P $SHELL_PID 2>/dev/null; sleep 0.3
bash -c 'sleep 300; true' >/dev/null 2>&1 & STALE=$!
MREG --pid $STALE >/dev/null
TMUX_PANE=%8 MREG --pid $$ >/dev/null
eq "pane shell with no agent under it replaced" "$$" "$(J "$M" 'm["manager"]["pid"]')"
stop_tree $SHELL_PID; stop_tree $STALE

"$TMP/bin/claude" -c 'read -t 300 <&3' 3<>"$TMP/hold" >/dev/null 2>&1 & LIVE=$!
MREG --pid $LIVE >/dev/null; stop_tree $LIVE
TMUX_PANE=%8 MREG --pid $$ >/dev/null
eq "dead manager replaced" "$$ %8" "$(J "$M" 'str(m["manager"]["pid"])+" "+m["manager"]["tmuxTarget"]')"
# The recorded pid ($$) is live (an agent runs under it) and is an ancestor of
# the registering helper: the same manager re-registering, so it is replaced.
"$TMP/bin/claude" -c 'read -t 300 <&3' 3<>"$TMP/hold" >/dev/null 2>&1 & UNDER=$!
"$TMP/bin/claude" -c 'read -t 300 <&3' 3<>"$TMP/hold" >/dev/null 2>&1 & OTHER=$!
MREG --pid $OTHER >/dev/null
eq "recorded live ancestor pid is replaced" "$OTHER" "$(J "$M" 'm["manager"]["pid"]')"
stop_tree $OTHER; stop_tree $UNDER
TMUX_PANE=%1 MREG --pid $$ >/dev/null

# ── an agent daemon that inherited the manager marker (#534) ────────────────
# A Codex app-server started from the manager pane carries AUTOCODER_MANAGER and
# outlives the manager. Stand-ins: copies of bash named codex/claude, blocked in read.
cp "$(command -v bash)" "$TMP/bin/codex"
LIB="$ROOT/plugins/autocoder/scripts/swarm-manifest-lib.sh"
AUTOCODER_MANAGER=claude-proj "$TMP/bin/codex" -c 'read -t 300 <&3' app-server --managed-daemon 3<>"$TMP/hold" >/dev/null 2>&1 & DAEMON=$!
sleep 0.3
AUTOCODER_MANAGER=claude-proj "$TMP/bin/claude" -c 'read -t 300 <&3' 3<>"$TMP/hold" >/dev/null 2>&1 & REAL=$!
sleep 0.3
eq "the daemon stand-in reads as a daemon" "yes" "$(bash -c 'source "$1"; pid_is_agent_daemon "$2" && echo yes || echo no' _ "$LIB" "$DAEMON")"
eq "the agent stand-in does not" "no" "$(bash -c 'source "$1"; pid_is_agent_daemon "$2" && echo yes || echo no' _ "$LIB" "$REAL")"
eq "the marker scan skips the older daemon and finds the manager" "$REAL" "$(bash -c 'source "$1"; manager_pid_by_marker claude-proj' _ "$LIB")"
# Registering from inside the manager agent records that agent, not any marker holder.
OUT=$(cd "$P" && AUTOCODER_MANAGER=claude-proj TMUX_PANE=%3 "$TMP/bin/claude" -c 'echo "$$" > "$1"; bash "$2" --manager; true' _ "$TMP/caller.pid" "$REG" 2>&1)
eq "--manager inside an agent records the caller's own agent" "$(cat "$TMP/caller.pid")" "$(J "$M" 'm["manager"]["pid"]')"
# A daemon recorded as the manager is not a live manager: the real one replaces it.
MREG --pid $DAEMON >/dev/null
eq "setup: the daemon is recorded" "$DAEMON" "$(J "$M" 'm["manager"]["pid"]')"
OUT=$(TMUX_PANE=%3 MREG --pid $REAL); RC=$?
eq "a recorded daemon is replaced: exit 0" "0" "$RC"
eq "a recorded daemon is replaced by the real manager" "$REAL" "$(J "$M" 'm["manager"]["pid"]')"
stop_tree $DAEMON; stop_tree $REAL
# With no manager left, the daemon's children (marker inherited, parent a marker
# holder) must not stand in for one through the degrade fallback.
AUTOCODER_MANAGER=claude-proj "$TMP/bin/codex" -c 'sleep 300 & sleep 300 & read -t 300 <&3; kill %1 %2' app-server --managed-daemon 3<>"$TMP/hold" >/dev/null 2>&1 & DAEMON=$!
sleep 0.5
eq "a daemon and its children alone: no manager found" "none" "$(bash -c 'source "$1"; manager_pid_by_marker claude-proj || echo none' _ "$LIB")"
stop_tree $DAEMON
# A prompt argument that mentions app-server is not a daemon.
"$TMP/bin/claude" -c 'read -t 300 <&3' "fix the app-server crash" 3<>"$TMP/hold" >/dev/null 2>&1 & PROMPTED=$!
sleep 0.3
eq "an agent whose prompt mentions app-server is not a daemon" "no" "$(bash -c 'source "$1"; pid_is_agent_daemon "$2" && echo yes || echo no' _ "$LIB" "$PROMPTED")"
stop_tree $PROMPTED
TMUX_PANE=%1 MREG --pid $$ >/dev/null

# ── pid 1 is never recorded (#577) ──────────────────────────────────────────
# A Codex sandbox hides the parent chain, so the PPID fallback can be 1 (init).
cp "$M" "$TMP/m577.json"
OUT=$(MREG --pid 1 2>&1); RC=$?
eq "a pid of 1 registers without failing (#577)" "0" "$RC"
eq "a pid of 1 is recorded as unknown, not as 1 (#577)" "None None" "$(J "$M" 'str(m["manager"]["pid"])+" "+str(m["manager"]["pid_start_time"])')"
# A recorded pid 1 is not a live manager that blocks the real one: init has
# every agent under it, so it must not count as one.
python3 - "$M" "$(awk '{ sub(/.*\) /, ""); print $20 }' /proc/1/stat)" <<'PY2'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["manager"]["pid"] = 1; m["manager"]["pid_start_time"] = sys.argv[2]
json.dump(m, open(p, "w"))
PY2
OUT=$(MREG --pid $$ 2>&1); RC=$?
eq "a recorded pid 1 is replaced by the real manager (#577)" "0 $$" "$RC $(J "$M" 'm["manager"]["pid"]')"
cp "$TMP/m577.json" "$M"

# ── session selection ───────────────────────────────────────────────────────
cp "$M" "$P/.autocoder/swarm/other.json"
python3 - "$P/.autocoder/swarm/other.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["session"] = "other"; m["workers"] = []
json.dump(m, open(p, "w"))
PY
OUT=$(cd "$P-wt-2" && bash "$REG" --pid $$ 2>&1); RC=$?
eq "two manifests: the one listing this worktree is used" "0 2 0" "$RC $(J "$M" 'len(m["workers"])') $(J "$P/.autocoder/swarm/other.json" 'len(m["workers"])')"
git -C "$P" worktree add -q -b main-wt-4 "$P-wt-4"
OUT=$(cd "$P-wt-4" && bash "$REG" --pid $$ 2>&1); RC=$?
eq "ambiguous: exit 0" "0" "$RC"
echo "$OUT" | grep -q "pass --session" && ok "ambiguous: asks for --session" || bad "ambiguous output: $OUT"
OUT=$(cd "$P-wt-4" && bash "$REG" --session other --pid $$ 2>&1)
eq "--session picks the manifest" "1" "$(J "$P/.autocoder/swarm/other.json" 'len(m["workers"])')"
OUT=$(cd "$P-wt-4" && bash "$REG" --session nosuch 2>&1); RC=$?
eq "unknown session: no-op exit 0" "0" "$RC"
bash "$REG" --bogus >/dev/null 2>&1; eq "unknown flag exits 1" "1" "$?"

[ -z "$(find "$P/.autocoder/swarm" -name '.manifest.*')" ] && ok "no temp files left" || bad "temp files left"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
