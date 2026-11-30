#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_autocoder_ctl_resume.sh — autocoder-ctl resume (#457): stop-swarm marks the
# manifest stopped and keeps its topology; resume starts the manager and each worker
# slot again in its own worktree, from that manifest.
#
# Hermetic: the swarm uses herdr, so no tmux is touched. restart-worker.sh,
# idle-sentinel.sh, worktree-issue.sh, dispatch-issue.sh and stop-parallel-agents.sh
# are stubs passed through their AUTOCODER_CTL_* hooks. A started worker is a real
# process named `claude` (a python3 sleeper, see fake_proc) running in its worktree, and a started
# manager a process carrying AUTOCODER_MANAGER=<session>, so resume's liveness checks
# run for real. Nothing here reads or writes an issue tracker.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTL="$ROOT/plugins/autocoder/scripts/autocoder-ctl.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
STUB="$TMP/stub"; mkdir -p "$STUB/bin"
LOG="$STUB/calls.log"
SESSION="claude-resumetest$$"
cleanup() {
  # Only the processes this test started: their pids are in $STUB/pids.
  [ -f "$STUB/pids" ] && while read -r p; do kill "$p" 2>/dev/null; done < "$STUB/pids"
  rm -rf "$TMP"
}
trap cleanup EXIT

# fake_proc <name>: $STUB/bin/<name>, one process that ps shows as <name> and that
# sleeps until killed. Not a copy of sleep: where sleep is a multi-call binary
# (uutils coreutils on Ubuntu 26.04, busybox), a copy named claude exits at once
# as an unknown utility (#480). The interpreter path is absolute because env would
# exec it again and ps would then show python3.
fake_proc() {
  printf '#!%s\nimport time\ntime.sleep(600)\n' "$(command -v python3)" > "$STUB/bin/$1"
  chmod +x "$STUB/bin/$1"
}
# A worker agent.
fake_proc claude
# herdr: `pane read <pane>` prints $STUB/screen-<pane>; nothing else is expected.
cat > "$STUB/bin/herdr" <<'SH'
#!/bin/bash
printf 'herdr %s\n' "$(IFS='|'; echo "$*")" >> "$AUTOCODER_TEST_STUB/calls.log"
[ "$1 $2" = "pane read" ] && [ -f "$AUTOCODER_TEST_STUB/screen-$3" ] && cat "$AUTOCODER_TEST_STUB/screen-$3"
exit 0
SH
# restart-worker.sh: fails while $STUB/restart-fail-<worktree basename> exists, else
# starts an agent in the worktree and reports its pane the way the real one does.
cat > "$STUB/restart" <<'SH'
#!/bin/bash
printf 'restart %s cwd=%s\n' "$(IFS='|'; echo "$*")" "$(pwd -P)" >> "$AUTOCODER_TEST_STUB/calls.log"
wt=$2
[ -f "$AUTOCODER_TEST_STUB/restart-fail-$(basename "$wt")" ] && { echo "❌ Could not create herdr workspace" >&2; exit 1; }
(cd "$wt" || exit 1; nohup claude 600 >/dev/null 2>&1 & echo $! >> "$AUTOCODER_TEST_STUB/pids")
echo "✅ Worker restarted in herdr pane p-$(basename "$wt") (worktree: $wt)"
SH
# idle-sentinel.sh --once: starts a manager unless $STUB/sentinel-fail exists.
cat > "$STUB/sentinel" <<'SH'
#!/bin/bash
printf 'sentinel %s session=%s agent=%s mux=%s recover=%s wake=%s\n' "$(IFS='|'; echo "$*")" "$AUTOCODER_SESSION" \
  "$AUTOCODER_AGENT" "${AUTOCODER_MUX:-}" "${AUTOCODER_REBOOT_RECOVER:-}" "$([ -e .autocoder/wake ] && echo present || echo absent)" \
  >> "$AUTOCODER_TEST_STUB/calls.log"
[ -f "$AUTOCODER_TEST_STUB/sentinel-fail" ] && { echo "wake-failed:wake-file"; exit 0; }
rm -f .autocoder/wake
nohup env AUTOCODER_MANAGER="$AUTOCODER_SESSION" sleep 600 >/dev/null 2>&1 &
echo $! >> "$AUTOCODER_TEST_STUB/pids"
SH
# worktree-issue.sh: the rows in $STUB/issues.
cat > "$STUB/issues" <<'SH'
#!/bin/bash
printf 'issues %s agent=%s\n' "$(IFS='|'; echo "$*")" "$AUTOCODER_AGENT" >> "$AUTOCODER_TEST_STUB/calls.log"
cat "$AUTOCODER_TEST_STUB/issue-rows"
SH
cat > "$STUB/dispatch" <<'SH'
#!/bin/bash
printf 'dispatch %s\n' "$(IFS='|'; echo "$*")" >> "$AUTOCODER_TEST_STUB/calls.log"
SH
cat > "$STUB/stop" <<'SH'
#!/bin/bash
printf 'stop %s\n' "$(IFS='|'; echo "$*")" >> "$AUTOCODER_TEST_STUB/calls.log"
echo "✅ Closed 3 workspace(s)"
SH
chmod +x "$STUB"/bin/* "$STUB"/restart "$STUB"/sentinel "$STUB"/issues "$STUB"/dispatch "$STUB"/stop

export PATH="$STUB/bin:$PATH" AUTOCODER_TEST_STUB="$STUB"
export AUTOCODER_CTL_RESTART_CMD="$STUB/restart" AUTOCODER_CTL_RESUME_SENTINEL_CMD="$STUB/sentinel" \
       AUTOCODER_CTL_RESUME_ISSUES_CMD="$STUB/issues" AUTOCODER_CTL_RESUME_DISPATCH_CMD="$STUB/dispatch" \
       AUTOCODER_CTL_STOP_SWARM_CMD="$STUB/stop" AUTOCODER_CTL_PROMPT_WAIT=0

# The repo and two worker slots, 1 and 3: slot 2 was removed, and must stay gone.
REPO="$TMP/repo"
git init -q -b main "$REPO"
git -C "$REPO" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m base
git -C "$REPO" worktree add -q -b feature/issue-12 "$TMP/repo-wt-1"
git -C "$REPO" worktree add -q -b feature/issue-15 "$TMP/repo-wt-3"
SW="$REPO/.autocoder/swarm"; mkdir -p "$SW"
MF="$SW/$SESSION.json"
manifest() {  # [state]
  jq -n --arg s "$SESSION" --arg root "$REPO" --arg w1 "$TMP/repo-wt-1" --arg w3 "$TMP/repo-wt-3" --arg state "${1:-running}" \
    '{version: 1, session: $s, projectRoot: $root, agent: "claude", mux: "herdr", state: $state,
      workers: [{number: 1, worktree: $w1, herdrPane: "old-1", state: "started"},
                {number: 3, worktree: $w3, herdrPane: "old-3", state: "started"}],
      manager: {herdrPane: "old-m", pid: 999999, pid_start_time: "1"}}' > "$MF"
}
rows() {  # <state of wt-1> <state of wt-3>
  local c1="/autocoder:fix-loop" c3="/autocoder:fix-loop"
  case "$1" in open|unknown) c1="/autocoder:fix 12" ;; esac
  case "$2" in open|unknown) c3="/autocoder:fix 15" ;; esac
  printf '%s\tfeature/issue-12\t12\t%s\t%s\n%s\tfeature/issue-15\t15\t%s\t%s\n' \
    "$TMP/repo-wt-1" "$1" "$c1" "$TMP/repo-wt-3" "$2" "$c3" > "$STUB/issue-rows"
}
kill_all() { [ -f "$STUB/pids" ] && while read -r p; do kill "$p" 2>/dev/null; done < "$STUB/pids"; : > "$STUB/pids"; sleep 0.2; }

OUT="" RC=0
run() {  # <expected exit> <expected ok> <label> -- <ctl args...>
  local want_rc="$1" want_ok="$2" label="$3"; shift 4
  : > "$LOG"
  # A child left holding the result pipe would hang the caller: fail instead.
  OUT=$(timeout 60 "$CTL" "$@" 2>"$STUB/stderr"); RC=$?
  if [ "$RC" -eq "$want_rc" ] && [ "$(jq -r .ok <<<"$OUT" 2>/dev/null)" = "$want_ok" ]; then ok "$label"
  else bad "$label (exit $RC, want $want_rc): $OUT"; fi
}
detail() { jq -e "$2" <<<"$OUT" >/dev/null 2>&1 && ok "$1" || bad "$1: $OUT"; }
has()    { grep -Fq -- "$2" "$LOG" && ok "$1" || bad "$1: no '$2' in $(cat "$LOG")"; }
hasnt()  { grep -Fq -- "$2" "$LOG" && bad "$1: '$2' in $(cat "$LOG")" || ok "$1"; }
mf()     { jq -e "$2" "$MF" >/dev/null 2>&1 && ok "$1" || bad "$1: $(cat "$MF")"; }

# ── the verb is registered ────────────────────────────────────────────────────
run 0 true "help lists resume"                      -- help
detail "resume is a verb" '.detail.verbs | index("resume")'
run 2 false "resume with a stray argument"          -- resume now
run 2 false "resume with a bad --prompt-wait"       -- resume --prompt-wait soon
run 1 false "resume with no manifest"               -- resume --repo "$REPO"
detail "it says to start one first" '.detail | test("no swarm")'

# ── an invalid manifest is refused and left alone ─────────────────────────────
jq -n '{agent: "claude", state: "stopped", workers: [{number: 1}, {number: 1, worktree: "/x"}, {number: 0, worktree: "/y"}]}' > "$MF"
run 1 false "a manifest missing mux and worktrees"  -- resume --repo "$REPO"
detail "each problem is named" '(.detail.problems | length) >= 4 and (.detail.problems | any(test("mux")))
  and (.detail.problems | any(test("absolute worktree"))) and (.detail.problems | any(test("listed twice")))'
mf "the manifest is unchanged" '.state == "stopped"'
hasnt "nothing was started" "restart"
echo '[1, 2' > "$MF"
run 1 false "an unreadable manifest"                -- resume --repo "$REPO"

# ── stop-swarm keeps the topology and marks the manifest stopped ──────────────
manifest running
run 0 true "stop-swarm"                             -- stop-swarm --repo "$REPO"
jq -e --arg s "$SESSION" '.detail.manifests_stopped == [$s]' <<<"$OUT" >/dev/null && ok "manifests_stopped names the session" || bad "manifests_stopped: $OUT"
mf "the manifest says stopped" '.state == "stopped"'
mf "its worker slots and agent are kept" '[.workers[].number] == [1,3] and .agent == "claude" and .mux == "herdr"'

# ── stop → resume ─────────────────────────────────────────────────────────────
rows claimed open
run 0 true "resume a stopped swarm"                 -- resume --repo "$REPO"
detail "both slots and the manager start"  '.detail.started == [1,3] and .detail.manager.status == "started" and .detail.resumed'
detail "the previous state is reported"    '.detail.previous_state == "stopped" and .detail.state == "running"'
has    "a claimed worktree gets its issue back as a dispatch" "dispatch 12|--worktree|$TMP/repo-wt-1"
has    "its worker runs the plain loop, in its worktree" "restart --worktree|$TMP/repo-wt-1|--mux|herdr|--agent|claude|--session|$SESSION cwd=$TMP/repo-wt-1"
has    "an open issue gets /fix for that issue only" "restart --worktree|$TMP/repo-wt-3|--mux|herdr|--agent|claude|--session|$SESSION|--prompt|/autocoder:fix 15"
hasnt  "an open issue is not dispatched" "dispatch 15"
has    "the manager comes from the sentinel, for this session" "sentinel --once|--project|$REPO session=$SESSION agent=claude mux=herdr recover=1 wake=present"
hasnt  "no slot 2 is started" "repo-wt-2"
[ ! -e "$TMP/repo-wt-2" ] && ok "no worktree is created for the empty slot" || bad "repo-wt-2 was created"
mf "new panes are recorded" '[.workers[] | .herdrPane] == ["p-repo-wt-1", "p-repo-wt-3"] and all(.workers[]; .state == "started")'
mf "the manifest says running" '.state == "running"'
[ -z "$(git -C "$TMP/repo-wt-1" status --porcelain)" ] && ok "the worktree is untouched" || bad "wt-1 changed"
git -C "$TMP/repo-wt-3" rev-parse --abbrev-ref HEAD | grep -qx feature/issue-15 && ok "the branch is kept" || bad "wt-3 branch changed"

# ── already running: nothing is started twice ─────────────────────────────────
run 0 true "resume a running swarm"                 -- resume --repo "$REPO"
detail "everything is already running"     '.detail.already_running == [1,3] and .detail.started == [] and .detail.manager.status == "already_running"'
hasnt  "no worker is restarted" "restart"
hasnt  "the sentinel is not asked for a manager" "sentinel"

# ── an unanswered tracker never leads to a fresh claim ────────────────────────
kill_all; manifest stopped
rows unknown none
sed -i "\|$TMP/repo-wt-3|d" "$STUB/issue-rows"
run 1 false "resume with an unknown claim and an unlisted worktree" -- resume --repo "$REPO"
has    "unknown resumes that issue, not the loop" "--prompt|/autocoder:fix 12"
detail "an unlisted worktree is not started" '.detail.failed == [3] and (.detail.workers[] | select(.number == 3) | .reason | test("cannot be checked"))'
hasnt  "so it gets no loop either" "restart --worktree|$TMP/repo-wt-3"

# ── partial failure, then a safe retry ────────────────────────────────────────
kill_all; manifest stopped; rows claimed claimed
touch "$STUB/restart-fail-repo-wt-3"
run 1 false "resume with one worker failing"        -- resume --repo "$REPO"
detail "what started and what failed is reported" '.detail.started == [1] and .detail.failed == [3] and .detail.manager.status == "started"
  and .detail.retry_safe and (.detail.resumed | not) and (.detail.workers[] | select(.number == 3) | .reason | test("exited 1"))'
mf "the manifest says partial" '.state == "partial"'
rm -f "$STUB/restart-fail-repo-wt-3"
run 0 true "retry after the failure"                -- resume --repo "$REPO"
detail "only the missing worker starts" '.detail.started == [3] and .detail.already_running == [1] and .detail.manager.status == "already_running"'
hasnt  "worker 1 is not restarted" "restart --worktree|$TMP/repo-wt-1"
mf "the manifest says running" '.state == "running"'

# ── the manager failing to start is a failure too ─────────────────────────────
kill_all; manifest stopped; touch "$STUB/sentinel-fail"
run 1 false "resume when no manager starts"         -- resume --repo "$REPO"
detail "the manager failure is reported" '.detail.manager.status == "failed" and (.detail.manager.reason | test("no manager"))'
rm -f "$STUB/sentinel-fail"

# ── a paused slot stays paused; a missing worktree is not recreated ───────────
kill_all; manifest stopped
jq --arg gone "$TMP/repo-wt-9" '.workers[0].state = "paused" | .workers += [{number: 9, worktree: $gone, state: "started"}]' "$MF" > "$MF.tmp" && mv "$MF.tmp" "$MF"
run 1 false "resume with a paused slot and a gone worktree" -- resume --repo "$REPO"
detail "paused is skipped, gone fails, the rest starts" '.detail.skipped == [1] and .detail.failed == [9] and .detail.started == [3]'
[ ! -e "$TMP/repo-wt-9" ] && ok "the gone worktree is not recreated" || bad "repo-wt-9 recreated"

# ── concurrent resumes do not race ────────────────────────────────────────────
kill_all; manifest stopped
( flock -x 9; sleep 3 ) 9>"${MF%.json}.resume.lock" &
holder=$!
sleep 0.5
run 1 false "a second resume while one runs"        -- resume --repo "$REPO"
detail "it says another resume is in progress" '.detail.reason | test("another resume")'
hasnt  "it starts nothing" "restart"
mf "it leaves the state alone" '.state == "stopped"'
wait "$holder"

# ── trust and consent prompts are reported, never answered ────────────────────
kill_all; manifest stopped
echo "Do you trust the files in this folder?" > "$STUB/screen-p-repo-wt-3"
run 0 true "resume with a trust prompt on worker 3" -- resume --repo "$REPO"
detail "the prompt is reported" '.detail.prompts_pending and .detail.prompts[0].worker == 3 and .detail.prompts[0].kind == "trust"'
hasnt  "nothing is typed into the pane" "send"

# ── a worker hosted by an interpreter, or a shell loop, counts as running ─────
kill_all; manifest stopped; rm -f "$STUB/screen-p-repo-wt-3"
printf '#!/usr/bin/env python3\nimport time\ntime.sleep(600)\n' > "$STUB/gemini"; chmod +x "$STUB/gemini"
printf 'while :; do sleep 1; done\n' > "$STUB/codex-fix-loop.sh"
(cd "$TMP/repo-wt-1" || exit 1; nohup bash -c 'exec -a node python3 "$1"' _ "$STUB/gemini" >/dev/null 2>&1 & echo $! >> "$STUB/pids")
(cd "$TMP/repo-wt-3" || exit 1; nohup bash "$STUB/codex-fix-loop.sh" >/dev/null 2>&1 & echo $! >> "$STUB/pids")
sleep 0.3
run 0 true "resume with a node-hosted agent and a shell loop running" -- resume --repo "$REPO"
detail "both count as already running" '.detail.already_running == [1,3] and .detail.started == []'
hasnt  "neither is restarted" "restart"

# An editor on a loop script is not a running loop.
kill_all; manifest stopped; rows claimed open
fake_proc vim
(cd "$TMP/repo-wt-3" || exit 1; nohup vim codex-fix-loop.sh >/dev/null 2>&1 & echo $! >> "$STUB/pids")
(cd "$TMP/repo-wt-3" || exit 1; nohup bash -c 'exec -a "vim codex-fix-loop.sh" python3 -c "import time; time.sleep(600)"' >/dev/null 2>&1 & echo $! >> "$STUB/pids")
sleep 0.3
# Both must be alive, or "still started" below holds for the wrong reason (#480).
alive=0; while read -r p; do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done < "$STUB/pids"
[ "$alive" -eq 2 ] && ok "the editor processes are running" || bad "only $alive of 2 editor processes are running"
run 0 true "resume with an editor open on a loop script" -- resume --repo "$REPO"
detail "the slot is still started" '.detail.started == [1,3]'

# ── a shell-loop worker gets its open issue as a dispatch, not a typed prompt ──
kill_all; manifest stopped; rows claimed open
jq '.agent = "codex" | .workers[1].commandMode = "shell"' "$MF" > "$MF.tmp" && mv "$MF.tmp" "$MF"
run 0 true "resume a shell-loop worker on an open issue" -- resume --repo "$REPO"
has    "its issue is dispatched" "dispatch 15|--worktree|$TMP/repo-wt-3"
hasnt  "it is not sent a prompt" "--prompt"
detail "the dispatch is reported" '(.detail.workers[] | select(.number == 3) | .dispatched)'

# ── tmux: the session is reopened, and each worker gets a pane of its own ────
# tmux stub: has-session fails until new-session ran; list-panes shows a person's
# pane in the worktree in ANOTHER session, which resume must not take.
cat > "$STUB/bin/tmux" <<'SH'
#!/bin/bash
printf 'tmux %s\n' "$(IFS='|'; echo "$*")" >> "$AUTOCODER_TEST_STUB/calls.log"
case "$1" in
  has-session) [ -f "$AUTOCODER_TEST_STUB/tmux-up" ] ;;
  new-session) touch "$AUTOCODER_TEST_STUB/tmux-up" ;;
  list-panes)  case " $* " in *" -a "*) printf '%s|mine:0.0\n' "$AUTOCODER_TEST_WT3" ;; esac ;;
  new-window)  n=$(cat "$AUTOCODER_TEST_STUB/tmux-n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$AUTOCODER_TEST_STUB/tmux-n"; echo "%$n" ;;
  list-windows) printf 'resume\nwt1\nwt3\n' ;;
esac
SH
chmod +x "$STUB/bin/tmux"
export AUTOCODER_TEST_WT3="$TMP/repo-wt-3"
kill_all; manifest stopped; rows claimed open; rm -f "$STUB/tmux-up" "$STUB/tmux-n"
jq '.mux = "tmux" | del(.workers[].herdrPane)' "$MF" > "$MF.tmp" && mv "$MF.tmp" "$MF"
sed -i 's/herdr pane p-/tmux pane %/' "$STUB/restart"
run 0 true "resume a tmux swarm"                     -- resume --repo "$REPO"
has    "the session is reopened under its own name" "tmux new-session|-d|-s|$SESSION|-n|resume|-c|$REPO"
has    "worker 3 gets a new window in the swarm session" "tmux new-window|-d|-P|-F|#{pane_id}|-t|=$SESSION:|-n|wt3|-c|$TMP/repo-wt-3"
has    "restart-worker is given that exact pane" "--mux|tmux|--agent|claude|--session|$SESSION|--pane|%2|--prompt|/autocoder:fix 15"
hasnt  "the person's pane in another session is not used" "mine:0.0"
has    "the placeholder window is closed" "tmux kill-window|-t|=$SESSION:resume"
has    "the sentinel is told the swarm's mux" "mux=tmux recover=1"
mf "tmux panes are recorded" '[.workers[].tmuxTarget] == ["%repo-wt-1", "%repo-wt-3"]'

echo ""
echo "autocoder-ctl resume: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
