#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_codex_issue_dir_launch.sh — a configured `issueDir` in `.autocoder.json` lets the
# manager and the workers write that directory (#652). The manager's launch line used to be built
# before the issue source was known, so its sandbox refused every comment and label.
#
# Not --paused: that never starts the manager. Runs the real launcher against a private tmux server with a stub codex that records its argv.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
command -v tmux >/dev/null 2>&1 || { echo "SKIP: tmux not available"; exit 0; }

# Private tmux server, never the developer's: unset TMUX, kill only our socket.
T=$(cd "$(mktemp -d /tmp/cidl.XXXXXX)" && pwd -P)
export TMUX_TMPDIR="$T/s"
unset TMUX ISSUE_SOURCE ISSUE_DIR_PATH AUTOCODER_CODEX_ISSUE_DIR
mkdir -p "$TMUX_TMPDIR" "$T/bin" "$T/calls" "$T/shared issues"
cleanup() {
  case "$(tmux display-message -p '#{socket_path}' 2>/dev/null)" in "$T"/*) tmux kill-server 2>/dev/null ;; esac
  rm -rf "$T" "/tmp/codex-goals-probe-codex-cli-stub.$$"   # the probe caches per version
}
trap cleanup EXIT
cat > "$T/bin/codex" <<STUB
#!/bin/bash
case "\$*" in
  --version) echo "codex-cli stub.$$"; exit 0 ;;
  "features list") [ -e "$T/nogoals" ] && echo "goals  stable  false" || echo "goals  stable  true"; exit 0 ;;
esac
f=\$(mktemp "$T/calls/tmp.XXXXXX"); { pwd; printf '[%s]' "\$@"; } > "\$f"; mv "\$f" "$T/calls/call.\$\$"
exec sleep 600
STUB
chmod +x "$T/bin/codex"
# The operator's own consent (#727): naming a directory in .autocoder.json only clears the
# launch's planted-link safety check now, never the Codex sandbox grant by itself — that
# still needs AUTOCODER_CODEX_ISSUE_DIR, exactly as it did before --issue-dir existed.
export AUTOCODER_CODEX_ISSUE_DIR="$T/shared issues"
export AUTOCODER_QUOTA_AUTH_CODEX='exit 0' XDG_CACHE_HOME="$T/cache"
# The panes must find the stub, never an installed codex: PATH is set before the server
# starts, and the pane shell reads no startup file that could change it.
export PATH="$T/bin:$PATH"
printf 'set -g default-command "exec bash --noprofile --norc"\n' > "$T/tmux.conf"
tmux -f "$T/tmux.conf" new-session -d -s keepalive

start() {  # start <name> [agent] [issue dir]: a one-worker swarm in $T/<name>; its output in $OUT, its status in $RC
  local p="$T/$1"
  mkdir -p "$p"; git -C "$p" init -q -b main . && git -C "$p" commit -q --allow-empty -m init
  # A local origin: the shell loop's claim fetches it before it starts codex (#654).
  git init -q --bare "$p.git" && git -C "$p" remote add origin "$p.git" && git -C "$p" push -q origin main
  # issueDir in .autocoder.json is the only route to a custom file-backend directory (#718/#727):
  # no --issue-source/--issue-dir CLI flags.
  printf '{"issueSource":"file","issueDir":"%s"}' "${3:-$T/shared issues}" > "$p/.autocoder.json"
  OUT=$(cd "$p" && AUTOCODER_MANAGER_PID_WAIT=1 bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent "${2:-codex}" \
    2>&1 </dev/null) && RC=0 || RC=$?
}

argv_in() {  # argv_in <dir>: the argv of the codex started there, once there is one
  local n=0 f
  while [ "$n" -le 40 ]; do
    for f in "$T"/calls/call.*; do
      [ -f "$f" ] && [ "$(head -1 "$f")" = "$1" ] && { sed -n 2p "$f"; return 0; }
    done
    n=$((n + 1)); sleep 0.25
  done
}
check() {  # check <who> <dir>
  local got; got=$(argv_in "$2")
  case "$got" in
    *"[--add-dir][$T/shared issues]"*) ok "$1 may write the configured issueDir directory" ;;
    *) bad "$1 was started with '${got:-nothing}': $(tail -5 <<< "$OUT")" ;;
  esac
}

echo "with /goal: interactive sessions"
start goal
check "the manager" "$T/goal"
check "the worker" "$T/goal-wt-1"
case "$OUT" in *"Not granting"*) bad "the launch warned about a directory it then granted" ;; *) ok "no refusal warning at launch" ;; esac
# AUTOCODER_CODEX_ISSUE_DIR naming the configured directory records it (#727 follow-up):
# the launch itself, not just agent_issue_dir() at flag-build time, calls agent_issue_dir_allow.
grep -qxF -- "$(cd "$T/goal" && pwd -P)"$'\t'"$T/shared issues" "$XDG_STATE_HOME/autocoder/codex-issue-dirs" \
  && ok "the variable naming the configured directory records it" \
  || bad "nothing recorded for $T/goal: $(cat "$XDG_STATE_HOME/autocoder/codex-issue-dirs" 2>/dev/null)"
rm -f "$T"/calls/*
OUT=$(cd "$T/goal" && bash "$SCRIPTS/restart-worker.sh" --worktree "$T/goal-wt-1" --mux tmux --agent codex 2>&1 </dev/null) || true
check "a restarted worker" "$T/goal-wt-1"
rm -f "$T"/calls/*
# A later launch without the variable in its own environment still finds the record (#727 follow-up).
OUT=$(cd "$T/goal" && env -u AUTOCODER_CODEX_ISSUE_DIR bash "$SCRIPTS/restart-worker.sh" --worktree "$T/goal-wt-1" --mux tmux --agent codex 2>&1 </dev/null) || true
check "a restarted worker with no AUTOCODER_CODEX_ISSUE_DIR in its own environment" "$T/goal-wt-1"

echo "a swarm that moves to Codex later, as quota failover does"
printf '#!/bin/bash\nexec sleep 600\n' > "$T/bin/gemini"; chmod +x "$T/bin/gemini"
export AUTOCODER_QUOTA_AUTH_GEMINI='exit 0'
start moved gemini
OUT=$(cd "$T/moved" && bash "$SCRIPTS/restart-worker.sh" --worktree "$T/moved-wt-1" --mux tmux --agent codex 2>&1 </dev/null) || true
check "a worker moved to Codex" "$T/moved-wt-1"

echo "without /goal: shell loops, which work out the flags in their panes"
touch "$T/nogoals"; rm -f "$T"/calls/* "/tmp/codex-goals-probe-codex-cli-stub.$$"
# The shared worker loop (#654) starts codex only for work the gate hands it, so give it one issue.
ISSUE_DIR_PATH="$T/shared issues" python3 -I "$SCRIPTS/issues-file.py" create --title "a fixture issue" --body "fixture" --priority P2 >/dev/null \
  || bad "could not create the fixture issue"
start loop
check "the worker loop" "$T/loop-wt-1"

echo "a configured issueDir without the variable records nothing (#727 follow-up)"
mkdir -p "$T/noconsent"; git -C "$T/noconsent" init -q -b main . && git -C "$T/noconsent" commit -q --allow-empty -m init
git init -q --bare "$T/noconsent.git" && git -C "$T/noconsent" remote add origin "$T/noconsent.git" && git -C "$T/noconsent" push -q origin main
printf '{"issueSource":"file","issueDir":"%s"}' "$T/noconsent-issues" > "$T/noconsent/.autocoder.json"
rm -f "$T"/calls/*
OUT=$(cd "$T/noconsent" && env -u AUTOCODER_CODEX_ISSUE_DIR AUTOCODER_MANAGER_PID_WAIT=1 \
  bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent codex 2>&1 </dev/null) || true
got=$(argv_in "$T/noconsent")
if [ -z "$got" ]; then
  bad "the manager never started: $(tail -5 <<< "$OUT")"
elif [[ "$got" == *"[--add-dir][$T/noconsent-issues]"* ]]; then
  bad "the manager was granted the configured directory with no AUTOCODER_CODEX_ISSUE_DIR: $got"
else
  ok "a configured issueDir with no AUTOCODER_CODEX_ISSUE_DIR is not granted"
fi
grep -qxF -- "$(cd "$T/noconsent" && pwd -P)"$'\t'"$T/noconsent-issues" "$XDG_STATE_HOME/autocoder/codex-issue-dirs" 2>/dev/null \
  && bad "the directory was recorded without the operator's consent" \
  || ok "and nothing is recorded"

echo "a configured issueDir through a link planted in the checkout (#715)"
# The approval is refused, and it is checked before anything is created: the link's target
# must not get the directory made in it on the way to the refusal.
mkdir -p "$T/planted" "$T/elsewhere"; ln -s "$T/elsewhere" "$T/planted/link"
start planted codex "$T/planted/link/issues"
case "$OUT" in *"inside a checkout"*) ok "the launch refuses the planted link" ;; *) bad "no refusal: $(tail -5 <<< "$OUT")" ;; esac
[ ! -e "$T/elsewhere/issues" ] && ok "and creates nothing at its target" || bad "the launch created $T/elsewhere/issues through the planted link"

echo "and the launch stops, for every agent (#716)"
# Every agent, and issues-file.py on its first write, would read and write through the link,
# so the refusal is not only Codex's: the launch exits before any worktree or manifest.
for a in codex gemini; do
  mkdir -p "$T/planted-$a" "$T/elsewhere-$a"; ln -s "$T/elsewhere-$a" "$T/planted-$a/link"
  start "planted-$a" "$a" "$T/planted-$a/link/issues"
  [ "$RC" -ne 0 ] && ok "$a: the launch exits non-zero" || bad "$a: the launch went ahead: $(tail -5 <<< "$OUT")"
  case "$OUT" in *"Not launching"*) ok "$a: and says why" ;; *) bad "$a: no reason given: $(tail -5 <<< "$OUT")" ;; esac
  [ ! -e "$T/planted-$a-wt-1" ] && ok "$a: and makes no worktree" || bad "$a: a worktree was made for a refused issueDir"
  [ ! -e "$T/planted-$a/.autocoder/swarm" ] && ok "$a: and records no swarm" || bad "$a: a swarm manifest was written for a refused issueDir"
  [ ! -e "$T/elsewhere-$a/issues" ] && ok "$a: and creates nothing at its target" || bad "$a: the launch created $T/elsewhere-$a/issues through the planted link"
done

echo "every other route to the issue dir is checked the same way (#717)"
launch() {  # launch <name>: start-parallel in $T/<name> with no issue flags; env from the caller
  local p="$T/$1"
  OUT=$(cd "$p" && AUTOCODER_MANAGER_PID_WAIT=1 bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini \
    2>&1 </dev/null) && RC=0 || RC=$?
}
refused() {  # refused <who> <name>: the launch in $T/<name> stopped before any worktree or swarm
  [ "$RC" -ne 0 ] && ok "$1: the launch exits non-zero" || bad "$1: the launch went ahead: $(tail -5 <<< "$OUT")"
  case "$OUT" in *"Not launching"*"$1"*) ok "$1: and names the route" ;; *) bad "$1: no reason given: $(tail -5 <<< "$OUT")" ;; esac
  [ ! -e "$T/$2-wt-1" ] && ok "$1: and makes no worktree" || bad "$1: a worktree was made"
  [ ! -e "$T/$2/.autocoder/swarm" ] && ok "$1: and records no swarm" || bad "$1: a swarm manifest was written"
}
repo() {  # repo <name>: a checkout in $T/<name> with a planted link, $T/<name>/link -> $T/<name>-elsewhere
  local p="$T/$1"
  mkdir -p "$p" "$p-elsewhere"; git -C "$p" init -q -b main . && git -C "$p" commit -q --allow-empty -m init
  git init -q --bare "$p.git" && git -C "$p" remote add origin "$p.git" && git -C "$p" push -q origin main
  ln -s "$p-elsewhere" "$p/link"
}
repo cfg; printf '{"issueSource":"file","issueDir":"link/issues"}' > "$T/cfg/.autocoder.json"
launch cfg; refused "configured issue source" cfg
OUT=$(cd "$T/cfg" && bash "$SCRIPTS/add-worker.sh" 1 --mux tmux --agent gemini --no-attach 2>&1 </dev/null) && RC=0 || RC=$?
[ "$RC" -ne 0 ] && ok "add-worker with no manifest refuses the configured link" || bad "add-worker launched through it: $(tail -5 <<< "$OUT")"
case "$OUT" in *"Not launching"*"configured issue source"*) ok "and names the route" ;; *) bad "no reason given: $(tail -5 <<< "$OUT")" ;; esac
[ ! -e "$T/cfg-wt-1" ] && ok "and makes no worktree" || bad "add-worker made $T/cfg-wt-1"
repo dflt; mv "$T/dflt/link" "$T/dflt/.issues"   # the default issue dir is itself a planted link
printf '{"issueSource":"file"}' > "$T/dflt/.autocoder.json"
launch dflt; refused "configured issue source" dflt
[ -z "$(ls -A "$T/dflt-elsewhere")" ] && ok "a symlinked default .issues gets nothing written through it" || bad "the launch wrote through $T/dflt/.issues"
repo loopy; ln -s "$T/loop-b" "$T/loop-a"; ln -s "$T/loop-a" "$T/loop-b"
printf '{"issueSource":"file","issueDir":"%s"}' "$T/loop-a/issues" > "$T/loopy/.autocoder.json"
launch loopy
[ "$RC" -ne 0 ] && ok "a link walk that cannot finish stops the launch (fail closed)" || bad "a looping issue dir was launched: $(tail -5 <<< "$OUT")"
case "$OUT" in *"cannot resolve"*) ok "and says it could not check it" ;; *) bad "no reason given: $(tail -5 <<< "$OUT")" ;; esac

echo "the swarm manifest's issueDir no longer matters; .autocoder.json is checked on every read (#717, #728)"
MAN=$(ls "$T/goal/.autocoder/swarm/"*.json | head -1)
mkdir -p "$T/goal-elsewhere"; ln -s "$T/goal-elsewhere" "$T/goal/link"
# Editing the manifest's issueDir alone has no effect now: restart-worker, start-workers
# and add-worker all resolve the issue directory fresh from .autocoder.json, not from the
# manifest (#728) — a manifest an agent in the main checkout could edit is no longer a
# route to anything these three scripts act on.
python3 -I - "$MAN" "$T/goal/link/issues" <<'PY2'
import json, sys
m = json.load(open(sys.argv[1])); m["issueDir"] = sys.argv[2]; json.dump(m, open(sys.argv[1], "w"))
PY2
OUT=$(cd "$T/goal" && bash "$SCRIPTS/restart-worker.sh" --worktree "$T/goal-wt-1" --mux tmux --agent codex 2>&1 </dev/null) && RC=0 || RC=$?
[ "$RC" -eq 0 ] && ok "restart-worker ignores the manifest's issueDir" || bad "restart-worker refused a safe launch: $(tail -5 <<< "$OUT")"
[ -z "$(ls -A "$T/goal-elsewhere")" ] && ok "and writes nothing through the manifest's planted link" || bad "something was written in $T/goal-elsewhere"

# .autocoder.json is the real route (#718): point it at the same planted link and confirm
# each of the three scripts refuses it, the same way start-parallel-agents.sh already does.
printf '{"issueSource":"file","issueDir":"%s"}' "$T/goal/link/issues" > "$T/goal/.autocoder.json"
OUT=$(cd "$T/goal" && bash "$SCRIPTS/restart-worker.sh" --worktree "$T/goal-wt-1" --mux tmux --agent codex 2>&1 </dev/null) && RC=0 || RC=$?
[ "$RC" -ne 0 ] && ok "restart-worker refuses a configured issueDir through the link" || bad "restart-worker launched through it: $(tail -5 <<< "$OUT")"
case "$OUT" in *"Not launching"*"configured issue source"*) ok "and names the route" ;; *) bad "no reason given: $(tail -5 <<< "$OUT")" ;; esac
STATE_BEFORE=$(python3 -I -c 'import json,sys; print([w.get("state") for w in json.load(open(sys.argv[1]))["workers"]])' "$MAN")
OUT=$(cd "$T/goal" && bash "$SCRIPTS/start-workers.sh" 1 --mux tmux --agent codex 2>&1 </dev/null) && RC=0 || RC=$?
[ "$RC" -ne 0 ] && ok "start-workers refuses it" || bad "start-workers launched through it: $(tail -5 <<< "$OUT")"
case "$OUT" in *"Not launching"*"configured issue source"*) ok "and says why" ;; *) bad "no reason given: $(tail -5 <<< "$OUT")" ;; esac
STATE_AFTER=$(python3 -I -c 'import json,sys; print([w.get("state") for w in json.load(open(sys.argv[1]))["workers"]])' "$MAN")
[ "$STATE_BEFORE" = "$STATE_AFTER" ] && ok "and marks no worker starting" || bad "worker states changed: $STATE_BEFORE -> $STATE_AFTER"
OUT=$(cd "$T/goal" && bash "$SCRIPTS/add-worker.sh" 1 --mux tmux --agent codex --no-attach 2>&1 </dev/null) && RC=0 || RC=$?
[ "$RC" -ne 0 ] && ok "add-worker refuses it" || bad "add-worker launched through it: $(tail -5 <<< "$OUT")"
case "$OUT" in *"Not launching"*"configured issue source"*) ok "and says why" ;; *) bad "no reason given: $(tail -5 <<< "$OUT")" ;; esac
[ ! -e "$T/goal-wt-2" ] && ok "and makes no worktree" || bad "add-worker made $T/goal-wt-2"
[ -z "$(ls -A "$T/goal-elsewhere")" ] && ok "nothing is written through the configured link" || bad "something was written in $T/goal-elsewhere"

echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
