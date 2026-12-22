#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_heartbeat.sh — worker-heartbeat-lib.sh and worker-heartbeat.sh (#685).
#
# Owners are throwaway `sleep` processes named by AUTOCODER_OWNER_PID, so the tests control which process a
# heartbeat belongs to and can end it. State goes to a private XDG_STATE_HOME.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh"
CMD="$ROOT/plugins/autocoder/scripts/worker-heartbeat.sh"
PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d); TMP=$(cd "$TMP" && pwd -P)
PIDS=""
trap 'for p in $PIDS; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
export XDG_STATE_HOME="$TMP/state"
unset TMUX TMUX_PANE TMUX_TMPDIR AUTOCODER_TMUX_SOCKET HERDR_PANE_ID HERDR_ENV CMUX_WORKSPACE_ID AUTOCODER_OWNER_PID AUTOCODER_WORKER_ID CLAIM_OWNER_AGENTS
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com

git init -q "$TMP/proj"; git -C "$TMP/proj" commit -q --allow-empty -m init
git -C "$TMP/proj" worktree add -q "$TMP/proj wt.1" -b wt1 >/dev/null 2>&1
git -C "$TMP/proj" worktree add -q "$TMP/other" -b wt2 >/dev/null 2>&1
WT="$TMP/proj wt.1"; mkdir -p "$WT/sub"
cd "$WT" || exit 1

owner() { sleep 300 & OWNER=$!; PIDS="$PIDS $OWNER"; export AUTOCODER_OWNER_PID="$OWNER"; }
hb() { bash "$CMD" "$@"; }
field() { hb get | jq -r ".$1"; }
rc_of() { "$@" >/dev/null 2>&1; echo $?; }
FILE=$(source "$LIB"; heartbeat_path)
edit() { jq -c "$1" "$FILE" > "$TMP/edited" && cat "$TMP/edited" > "$FILE"; }

# ── path ──
case "$FILE" in
  "$XDG_STATE_HOME/autocoder/workers/proj-"????????"/proj_wt_1-"????????.json) ok "the path is <repo-id>/<sanitized basename>-<8 hex>.json" ;;
  *) bad "unexpected path $FILE" ;;
esac
is "a subdirectory names the same file" "$(cd sub && source "$LIB" && heartbeat_path)" "$FILE"
[ "$(source "$LIB"; heartbeat_path "$TMP/other")" != "$FILE" ] && ok "a sibling worktree has its own file" || bad "worktrees collide"
is "a relative XDG_STATE_HOME is ignored" "$(source "$LIB"; HOME="$TMP/h" XDG_STATE_HOME=rel heartbeat_path)" "$TMP/h/.local/state${FILE#"$XDG_STATE_HOME"}"

# ── nothing written yet ──
is "get before any write is absent (1)" "$(rc_of hb get)" 1
is "list before any write is empty, exit 0" "$(hb list; echo $?)" 0

# ── every field ──
owner; BEFORE_S=$(date +%s)
TMUX_PANE=%7 hb set working agent=codex issue=42 turn_started_at=1700000000 last_exit_code=3 \
  last_error_class=other last_error_text="$(printf 'line\none\t%0400d' 1)"
is "all fields are present" "$(hb get | jq -r 'keys|join(" ")')" \
  "agent issue last_error_class last_error_text last_exit_code mode mux pane pid pid_start_time schema socket state turn_started_at updated_at worktree"
is "the values are recorded" "$(hb get | jq -c '[.schema,.pid,.agent,.mode,.state,.issue,.turn_started_at,.last_exit_code,.last_error_class,.worktree,.mux,.pane]')" \
  "[1,$OWNER,\"codex\",\"headless\",\"working\",42,1700000000,3,\"other\",\"$WT\",\"tmux\",\"%7\"]"
is "error text is one line of at most 300 characters" "$(hb get | jq -c '[(.last_error_text|length),(.last_error_text|startswith("line one 0"))]')" "[300,true]"
is "updated_at and pid_start_time are current" "$(hb get | jq --argjson t "$BEFORE_S" '(.updated_at >= $t) and ((.pid_start_time - $t) | fabs) <= 5')" true
perm() { python3 -I -c 'import os,sys; print(" ".join(oct(os.stat(p).st_mode & 0o777)[2:] for p in sys.argv[1:]))' "$@"; }
is "the file is 0600 in 0700 directories" "$(perm "$FILE" "$(dirname "$FILE")" "$XDG_STATE_HOME/autocoder/workers")" "600 700 700"
is "nothing is written inside the repository" "$(git status --porcelain; git -C "$TMP/proj" status --porcelain)" ""

# ── transitions, carry-over, reset ──
for s in claiming working testing idle auth_error quota_exhausted compact_requested; do
  hb set "$s"; is "state becomes $s and the other fields carry over" "$(hb get | jq -c '[.state,.issue,.agent,.last_exit_code]')" "[\"$s\",42,\"codex\",3]"
done
hb set idle issue= last_error_class= ; is "an empty value sets null" "$(hb get | jq -c '[.issue,.last_error_class,.turn_started_at]')" "[null,null,1700000000]"
START=$(field pid_start_time); sleep 1.2; hb set working; is "pid_start_time does not drift between writes" "$(field pid_start_time)" "$START"
hb set working issue=42; owner; hb set claiming
is "a new owner starts from empty fields" "$(hb get | jq -c '[.pid,.state,.issue,.last_exit_code,.agent]')" "[$OWNER,\"claiming\",null,null,\"unknown\"]"

# ── mode and agent detection ──
mkdir "$TMP/bin"; printf '#!/bin/bash\nbash "%s" set working issue=9\nbash "%s" get\n' "$CMD" "$CMD" > "$TMP/bin/codex"; chmod +x "$TMP/bin/codex"
is "inside an agent CLI the heartbeat is interactive and names it" "$(env -u AUTOCODER_OWNER_PID "$TMP/bin/codex" | jq -c '[.mode,.agent,.issue]')" '["interactive","codex",9]'
is "once that CLI has ended it is stale (2)" "$(rc_of hb get)" 2

# ── stale and corrupt ──
owner; hb set working issue=5; is "a live owner reads 0" "$(rc_of hb get)" 0
# 1 s, not the full 2 s allowance: etime's rounding can move a reading by one more second.
edit '.pid_start_time -= 1'; is "a 1 s start difference is still live" "$(rc_of hb get)" 0
edit '.pid_start_time -= 60'; is "a reused pid with another start time is stale (2)" "$(rc_of hb get)" 2
is "a stale heartbeat prints nothing" "$(hb get)" ""
is "list leaves a stale heartbeat out" "$(hb list)" ""
hb set working; is "a write over a stale heartbeat does not inherit its issue" "$(field issue)" null
kill "$OWNER"; wait "$OWNER" 2>/dev/null
is "a dead pid is stale (2)" "$(rc_of hb get)" 2
python3 -I -c 'import subprocess,sys,time; p=subprocess.Popen(["true"]); print(p.pid, flush=True); time.sleep(60)' > "$TMP/zpid" & PIDS="$PIDS $!"
until [ -s "$TMP/zpid" ]; do sleep 0.05; done; sleep 0.2
edit ".pid = $(cat "$TMP/zpid") | .pid_start_time = null"; is "a zombie owner is stale (2)" "$(rc_of hb get)" 2
owner; hb set working
for junk in '{"schema":1,"pid":' '[]' '' '{"schema":2}' '{"schema":1,"pid":"x","state":"idle"}' '{"schema":1,"pid":true,"state":"idle"}'; do
  printf '%s' "$junk" > "$FILE"; is "unparsable content is absent (1): ${junk:-empty}" "$(rc_of hb get)" 1
done
is "a corrupt file does not break list" "$(hb list; echo $?)" 0
hb set idle; is "a write repairs a corrupt file" "$(field state)" idle

# ── readers never see part of a file ──
python3 -I - "$FILE" "$TMP/stop" > "$TMP/reads" <<'PY' &
import json, os, sys
n = bad = 0
while not os.path.exists(sys.argv[2]):
    n += 1
    try:
        json.load(open(sys.argv[1]))
    except (OSError, ValueError):
        bad += 1
print(n, bad)
PY
READER=$!
LONG=$(printf '%0290d' 7)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if [ $((i % 2)) = 0 ]; then hb set working last_error_text="$LONG"; else hb set working last_error_text=; fi
done
touch "$TMP/stop"; wait "$READER"; read -r N BADN < "$TMP/reads"
[ "${N:-0}" -gt 100 ] && ok "the reader polled during the writes ($N reads)" || bad "the reader barely ran (${N:-0})"
is "no read saw a missing or partial file" "${BADN:-none}" 0
is "no temp file is left behind" "$(find "$(dirname "$FILE")" -name '.heartbeat-*')" ""

# ── by pane, and the host list ──
pane() { ( source "$LIB"; heartbeat_for_pane "$@" ); }
HERDR_PANE_ID=w1:p2 TMUX_PANE=%7 hb set working issue=11
(cd "$TMP/other" && CMUX_WORKSPACE_ID=ws:3 hb set idle)
is "a pane finds its heartbeat; herdr is named before tmux" "$(pane herdr w1:p2 | jq .issue)" 11
is "cmux panes are found" "$(pane cmux ws:3 | jq -r .state)" idle
is "an unknown pane is absent (1)" "$(rc_of pane tmux %7)" 1
is "an empty pane id matches nothing" "$(rc_of pane tmux "")" 1
is "list prints one line per live worker" "$(hb list | jq -r .worktree | sort)" "$(printf '%s\n' "$TMP/other" "$WT" | sort)"
edit '.pid_start_time -= 60'; is "a pane whose only heartbeat is stale is 2" "$(rc_of pane herdr w1:p2)" 2

# ── tmux panes name their server (#704) ──
hb set working; is "a non-tmux heartbeat records no socket" "$(field socket)" null
TMUX="$TMP/srvA,111,0" TMUX_PANE=%3 hb set working issue=21
is "a tmux heartbeat records its server's socket" "$(field socket)" "$TMP/srvA"
(cd "$TMP/other" && TMUX="$TMP/srvB,222,0" TMUX_PANE=%3 hb set working issue=22)
is "the caller's server picks its own %3" "$(TMUX="$TMP/srvA,9,0" pane tmux %3 | jq .issue)" 21
is "another server's caller gets its own %3" "$(TMUX="$TMP/srvB,9,0" pane tmux %3 | jq .issue)" 22
is "a server with no %3 heartbeat finds none (1)" "$(TMUX="$TMP/srvC,9,0" rc_of pane tmux %3)" 1
is "AUTOCODER_TMUX_SOCKET as a path wins over \$TMUX" "$(AUTOCODER_TMUX_SOCKET="$TMP/srvB" TMUX="$TMP/srvA,9,0" pane tmux %3 | jq .issue)" 22
mkdir -p "$TMP/tt/tmux-$(id -u)"
(cd "$TMP/other" && TMUX="$TMP/tt/tmux-$(id -u)/named,333,0" TMUX_PANE=%3 hb set working issue=23)
is "AUTOCODER_TMUX_SOCKET as a -L name is found under TMUX_TMPDIR" "$(TMUX_TMPDIR="$TMP/tt" AUTOCODER_TMUX_SOCKET=named pane tmux %3 | jq .issue)" 23
is "a -L name of another server does not match" "$(TMUX_TMPDIR="$TMP/tt" AUTOCODER_TMUX_SOCKET=elsewhere rc_of pane tmux %3)" 1
is "with no server known the pane id alone decides (the newest %3)" "$(pane tmux %3 | jq .issue)" 23
TMUX_PANE=%9 hb set working issue=24
is "a tmux heartbeat without a socket still matches by pane id" "$(TMUX="$TMP/srvA,9,0" pane tmux %9 | jq .issue)" 24
is "a herdr lookup ignores the tmux server" "$(HERDR_PANE_ID=w9:p1 hb set idle; TMUX="$TMP/srvA,9,0" pane herdr w9:p1 | jq -r .state)" idle

# ── testing -- ──
hb set working issue=12
is "testing is recorded while the command runs" "$(hb testing -- bash "$CMD" get | jq -c '[.state,.issue]')" '["testing",12]'
is "the earlier state is back afterwards" "$(field state)" working
is "the command's exit code is returned" "$(rc_of hb testing -- bash -c 'exit 7')" 7
is "the earlier state is back after a failure" "$(field state)" working
is "arguments and stdin reach the command" "$(echo in | hb testing -- bash -c 'cat; printf "[%s]" "$@"' x 'a b' '')" "in
[a b][]"
hb testing -- bash "$CMD" set compact_requested; is "a state the command set itself is kept" "$(field state)" compact_requested
hb set working
bash "$CMD" testing -- bash -c 'echo $$ > "$1"; exec sleep 30' _ "$TMP/child" & W=$!
until [ -s "$TMP/child" ]; do sleep 0.05; done; PIDS="$PIDS $(cat "$TMP/child")"
T0=$SECONDS; kill -TERM "$W"; wait "$W"; is "TERM is reported" "$?" 143
[ $((SECONDS - T0)) -lt 15 ] && ok "TERM does not wait for the command to end" || bad "TERM waited $((SECONDS - T0)) s for the command"
is "the earlier state is back after TERM" "$(field state)" working
mkdir "$TMP/nojq"; printf '#!/bin/sh\nexit 127\n' > "$TMP/nojq/jq"; chmod +x "$TMP/nojq/jq"
PATH="$TMP/nojq:$PATH" hb testing -- true; is "the earlier state is back without jq" "$(field state)" working
hb set working last_error_text='{"state":"idle"}'; hb testing -- true; is "error text naming a state is not read as the state" "$(field state)" working
rm -f "$FILE"; hb testing -- true; is "with no earlier heartbeat none is left" "$(rc_of hb get)" 1

# ── a write never fails its caller ──
twice() { bash -c 'set -eu; source "$1"; heartbeat_write working; heartbeat_write idle; echo done' _ "$LIB" 2>&1; }
check_warns() { # check_warns <label> <text the warning must hold>
  local out; out=$(twice)
  is "$1: the caller goes on" "$(printf '%s\n' "$out" | tail -1)" "done"
  is "$1: two writes give one warning" "$(printf '%s\n' "$out" | grep -c "^worker-heartbeat: .*$2")" 1
}
export XDG_STATE_HOME="$TMP/blocked"; : > "$TMP/blocked"; check_warns "unusable state directory" "cannot create"
export XDG_STATE_HOME="$TMP/linked"; mkdir -p "$TMP/linked/autocoder" "$TMP/elsewhere"; ln -s "$TMP/elsewhere" "$TMP/linked/autocoder/workers"
check_warns "symlinked state directory" "symlink"
is "nothing is written through the symlink" "$(ls -A "$TMP/elsewhere")" ""
is "set exits 0 when it cannot write" "$(rc_of hb set working)" 0
is "testing still returns the command's code when it cannot write" "$(rc_of hb testing -- bash -c 'exit 4')" 4
export XDG_STATE_HOME="$TMP/state"
is "a bad field is a warning, not a failure" "$(hb set working nonsense=1 2>&1; echo $?)" "worker-heartbeat: unknown field 'nonsense=1' (continuing without a heartbeat)
0"

# ── usage errors ──
is "an unknown state is a usage error" "$(rc_of hb set dancing)" 64
is "testing without a command is a usage error" "$(rc_of hb testing --)" 64
is "no command is a usage error" "$(rc_of hb)" 64
hb --help | grep -q 'testing -- <command' && hb --help | grep -q 'usage error is exit 64' && ok "--help shows the whole usage" || bad "--help is cut short"

echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
