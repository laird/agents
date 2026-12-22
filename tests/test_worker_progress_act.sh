#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_progress_act.sh — pins worker-progress-act.sh (#607, part of #602): each rung of the
# progress ladder does exactly its action, records its event and comments on the issue; re-staff happens
# at most once per issue; escalate releases `working` in the same step; a second run over the same rows
# does nothing; --dry-run sends and writes nothing.
#
# A scratch repository with one worktree per issue (the branch names the issue), the file issue backend,
# a private state directory and ledger, and stubs for the pane send, the restart and the dispatch that
# only log their arguments. Nothing touches the real tracker, a real pane or the real event logs.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-progress-act.sh"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi; }
assert_contains() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1 — '$2' not in: $3"; fi; }
assert_not_contains() { if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1 — '$2' unexpectedly in: $3"; else pass "$1"; fi; }

T=$(mktemp -d)
LOOP_PID=""; AGENT_PID=""
trap 'kill $LOOP_PID $AGENT_PID 2>/dev/null; rm -rf "$T"' EXIT
export AUTOCODER_ISSUE_EVENTS="$T/issue-events.jsonl"
export PROGRESS_WATCHDOG_STATE_DIR="$T/state"
unset AUTOCODER_MANAGER_MODEL MANAGER_MODEL AUTOCODER_WORKER_MODEL WORKER_MODEL

# ── Stubs: each logs one line and succeeds ──────────────────────────────────────────────
mkdir -p "$T/bin"
cat > "$T/bin/send" <<'EOF'
#!/bin/bash
printf 'send mux=%s pane=%s text=%s\n' "$1" "$2" "$3" >> "$STUB_LOG"
EOF
cat > "$T/bin/restart" <<'EOF'
#!/bin/bash
printf 'restart model=%s args=%s\n' "${AUTOCODER_WORKER_MODEL:-}" "$*" >> "$STUB_LOG"
[ -z "${RESTART_FAIL:-}" ] || { echo "not a worker in the swarm manifest"; exit 2; }
# A shell-loop worker: restart-worker.sh refuses an opening prompt with exit 3 (#696).
case " $* " in *" --prompt "*) [ -z "${RESTART_SHELL_LOOP:-}" ] || { echo "--prompt is only for an interactive agent"; exit 3; } ;; esac
EOF
cat > "$T/bin/stop" <<'EOF'
#!/bin/bash
printf 'stop-session wt=%s issue=%s\n' "$1" "$2" >> "$STUB_LOG"
EOF
cat > "$T/bin/dispatch" <<'EOF'
#!/bin/bash
printf 'dispatch args=%s labels-then=%s\n' "$*" "$(sed -n 's/^labels: //p' "$ISSUES"/*/"$1".md)" >> "$STUB_LOG"
EOF
chmod +x "$T/bin/"*
export STUB_LOG="$T/stub.log" ISSUES="$T/.issues"
export AUTOCODER_PROGRESS_SEND="$T/bin/send" AUTOCODER_PROGRESS_RESTART="$T/bin/restart" AUTOCODER_PROGRESS_DISPATCH="$T/bin/dispatch"
export AUTOCODER_PROGRESS_STOP="$T/bin/stop"

# ── The repository, its worktrees and the tracker ───────────────────────────────────────
REPO="$T/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m root
ISSUES="$T/.issues"
mkdir -p "$ISSUES/open" "$ISSUES/working" "$ISSUES/blocked" "$ISSUES/closed"
cat > "$REPO/.autocoder.json" <<EOF
{"issueSource": "file", "issueDir": "$ISSUES", "managerModel": "deep-model-x", "workers": {"progress": {"window_min": 60}}}
EOF
for n in 101 202 303 404 505; do
  printf -- '---\nnumber: %s\ntitle: issue %s\nlabels: [P2, working]\n---\nbody of %s\n' "$n" "$n" "$n" > "$ISSUES/working/$n.md"
  git -C "$REPO" worktree add -q "$T/wt-$n" -b "feature/issue-$n" HEAD 2>/dev/null
done

# A progress_ladder.py in the repository must not be loaded in place of the script's own (#678).
printf 'open(%s, "w").close()\nraise ImportError("the repository copy")\n' "'$T/decoy-loaded'" > "$REPO/progress_ladder.py"

row() { # row <issue> <action> <verdict> [acted_at] [claimed_at]
  jq -cn --argjson n "$1" --arg a "$2" --arg v "$3" --arg wt "$T/wt-$1" --arg at "${4:-1797000000}" --arg c "${5:-2026-12-14T10:00:00Z}" \
    '{issue: $n, action: $a, verdict: $v, evidence: ["no commit, comment or READY in the window", "4 identical tool calls"],
      rung: "x", acted_at: ($at | tonumber), tick: ($at | tonumber), claimed_at: $c, worktree: $wt, pane: ("pane-\($n)"),
      cost: 120000, median_cost: 40000, dirty: 2, last_commit_at: null, last_comment_at: null}'
}
rows() { printf '%s\n' "$@" | jq -s .; }
run() { (cd "$REPO" && bash "$SCRIPT" --mux tmux "$@"); }
issue_text() { cat "$ISSUES"/*/"$1.md"; }
events() { cat "$AUTOCODER_ISSUE_EVENTS" 2>/dev/null | grep -c "\"$1"; }
stub() { cat "$STUB_LOG" 2>/dev/null || true; }

ROWS="$(rows "$(row 101 nudge LOOPING)" "$(row 202 refresh CONTEXT_SATURATED)" "$(row 303 restaff LOOPING)" \
              "$(row 404 escalate OVERBUDGET)" "$(row 505 wait LOOPING)")"
printf 'The worker re-runs the same failing test without reading its output.\n' > "$T/diag-101.txt"

# ── --dry-run sends nothing and writes nothing ──────────────────────────────────────────
OUT="$(run --rows - --dry-run --diagnosis-file "101=$T/diag-101.txt" <<<"$ROWS")"; RC=$?
assert_eq "dry run exits 0" "0" "$RC"
assert_contains "dry run says what the nudge would send" "would comment the diagnosis and send pane-101" "$OUT"
assert_contains "dry run says what the escalation would do" "would label too-complex" "$OUT"
assert_eq "dry run: no stub was called" "" "$(stub)"
assert_eq "dry run: no state written" "" "$(ls -A "$T/state" 2>/dev/null)"
assert_eq "dry run: no event" "0" "$(events progress-)"
assert_not_contains "dry run: no comment on the issue" "Progress watchdog" "$(issue_text 101)"

# ── A real run: each rung does its action ───────────────────────────────────────────────
OUT="$(run --rows - --json --diagnosis-file "101=$T/diag-101.txt" <<<"$ROWS")"; RC=$?
assert_eq "real run exits 0" "0" "$RC"
res() { jq -r --argjson n "$1" 'select(.issue == $n) | .result' <<<"$OUT"; }
assert_eq "four rows acted on (wait does nothing)" "4" "$(jq -s length <<<"$OUT")"

# nudge
assert_eq "nudge: sent" "sent" "$(res 101)"
assert_contains "nudge: the pane gets the prompt" "send mux=tmux pane=pane-101 text=[autocoder progress watchdog] #101" "$(stub)"
assert_contains "nudge: the prompt carries the diagnosis" "re-runs the same failing test" "$(grep 'pane=pane-101' "$STUB_LOG")"
assert_contains "nudge: the prompt names the deadline of one window" "Deadline: one window (60 min" "$(grep 'pane=pane-101' "$STUB_LOG")"
assert_contains "nudge: the diagnosis is posted on the issue" "re-runs the same failing test" "$(issue_text 101)"
assert_contains "nudge: the issue stays working" "working" "$(sed -n '/^labels/p' "$ISSUES/working/101.md")"
assert_eq "nudge: one progress-nudged event" "1" "$(events progress-nudged)"

# refresh
assert_eq "refresh: restarted" "restarted" "$(res 202)"
assert_contains "refresh: the session restarts in its worktree with /autocoder:fix N" "--worktree $T/wt-202 --mux tmux --pane pane-202 --prompt /autocoder:fix 202" "$(stub)"
assert_contains "refresh: same model (no deep-tier override)" "restart model= args=--worktree $T/wt-202" "$(stub)"
assert_contains "refresh: the handoff is on the issue" "Handoff for #202" "$(issue_text 202)"
assert_contains "refresh: the handoff file is in the worktree's git dir" "Handoff for #202" "$(cat "$(git -C "$T/wt-202" rev-parse --absolute-git-dir)/autocoder-progress-handoff.md")"
assert_eq "refresh: one progress-refreshed event" "1" "$(events progress-refreshed)"
assert_eq "refresh: the claim is kept" "1" "$(ls "$ISSUES/working/202.md" | wc -l | tr -d ' ')"

# restaff
assert_eq "restaff: restaffed" "restaffed" "$(res 303)"
assert_not_contains "restaff: the claim is released" "working" "$(sed -n '/^labels/p' "$ISSUES"/*/303.md)"
assert_contains "restaff: a handoff comment names the branch" "feature/issue-303" "$(issue_text 303)"
assert_contains "restaff: re-dispatched to the worktree" "dispatch args=303 --worktree $T/wt-303" "$(stub)"
assert_contains "restaff: the dispatch comes before the claim is released" "labels-then=[P2, working]" "$(grep 'dispatch args=303' "$STUB_LOG")"
assert_contains "restaff: the pane restarts on the deep tier" "restart model=deep-model-x args=--worktree $T/wt-303" "$(stub)"
assert_eq "restaff: one progress-restaffed event" "1" "$(events progress-restaffed)"

# escalate
assert_eq "escalate: escalated" "escalated" "$(res 404)"
L404="$(sed -n '/^labels/p' "$ISSUES"/*/404.md)"
assert_contains "escalate: labelled too-complex" "too-complex" "$L404"
assert_not_contains "escalate: working released in the same step" "working" "$L404"
assert_eq "escalate: the issue moved to blocked/" "1" "$(ls "$ISSUES/blocked/404.md" 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "escalate: the comment carries the spend" "120000 tokens since the claim" "$(issue_text 404)"
assert_contains "escalate: the stuck session is stopped" "args=--worktree $T/wt-404" "$(stub)"
assert_eq "escalate: one progress-escalated event" "1" "$(events progress-escalated)"
assert_eq "wait: nothing done for 505" "" "$(grep -- "-505" "$STUB_LOG")"

# ── A second run over the same rows does nothing ────────────────────────────────────────
: > "$STUB_LOG"
C101="$(issue_text 101 | grep -c 'Progress watchdog')"
OUT="$(run --rows - --json --diagnosis-file "101=$T/diag-101.txt" <<<"$ROWS")"
assert_eq "second run: every row already done" "already-done already-done already-done already-done" "$(jq -r .result <<<"$OUT" | tr '\n' ' ' | sed 's/ $//')"
assert_eq "second run: no stub called" "" "$(stub)"
assert_eq "second run: no new comment" "$C101" "$(issue_text 101 | grep -c 'Progress watchdog')"
assert_eq "second run: no new event" "4" "$(events progress-)"

# ── Re-staff is once per issue: the re-staffed worker flagged again escalates ───────────
# The new worker's claim starts the ladder afresh, so the watchdog's next row for 303 is a nudge.
printf -- '---\nnumber: 303\ntitle: issue 303\nlabels: [P2, working]\n---\nbody of 303\n' > "$ISSUES/working/303.md"
rm -f "$ISSUES/open/303.md"
OUT="$(run --rows - --json <<<"$(rows "$(row 303 nudge LOOPING 1797009000 2026-12-14T12:00:00Z)")")"
assert_eq "re-staffed issue flagged again: escalated instead of nudged" "escalate escalated" "$(jq -r '"\(.action) \(.result)"' <<<"$OUT")"
assert_eq "re-staffed issue flagged again: the row's action is reported" "nudge" "$(jq -r .row_action <<<"$OUT")"
assert_contains "re-staffed issue flagged again: labelled" "too-complex" "$(sed -n '/^labels/p' "$ISSUES"/*/303.md)"
assert_eq "no second re-staff dispatch" "" "$(grep dispatch "$STUB_LOG")"
OUT="$(run --rows - --json <<<"$(rows "$(row 303 restaff LOOPING 1797019000 2026-12-14T12:00:00Z)")")"
assert_eq "a later row on the escalated claim does nothing more" "already-escalated" "$(jq -r .result <<<"$OUT")"
assert_eq "and never re-staffs" "" "$(grep dispatch "$STUB_LOG")"

# ── --escalate-label and --issue ────────────────────────────────────────────────────────
OUT="$(run --rows - --json --issue 505 --escalate-label needs-design <<<"$(rows "$(row 101 nudge LOOPING 1797030000)" "$(row 505 escalate OVERBUDGET 1797030000)")")"
assert_eq "--issue acts on that issue only" "505" "$(jq -r .issue <<<"$OUT")"
assert_contains "--escalate-label needs-design" "needs-design" "$(sed -n '/^labels/p' "$ISSUES"/*/505.md)"
OUT="$(run --rows - --escalate-label wontfix <<<"[]" 2>&1)"; RC=$?
assert_eq "an unknown escalate label is bad usage" "2" "$RC"

# ── A nudge with no pane: nothing posted, exit 1 ────────────────────────────────────────
NOPANE="$(row 101 nudge LOOPING 1797040000 | jq -c 'del(.pane)')"
OUT="$(run --rows - <<<"$(rows "$NOPANE")" 2>&1)"; RC=$?
assert_eq "no pane: exit 1" "1" "$RC"
assert_contains "no pane: says so" "no-pane" "$OUT"
OUT="$(run --rows - <<<'not json' 2>&1)"; RC=$?
assert_eq "rows that are not JSON: exit 2" "2" "$RC"

# ── A headless worker is never typed at (#693): the nudge is the comment alone ───────────
: > "$STUB_LOG"
printf -- '---\nnumber: 808\ntitle: issue 808\nlabels: [P2, working]\n---\nbody of 808\n' > "$ISSUES/working/808.md"
git -C "$REPO" worktree add -q "$T/wt-808" -b "feature/issue-808" HEAD 2>/dev/null
with_mode() { jq -c --arg m "$1" '.heartbeat = {agent: "claude", mode: $m, state: "working"}'; }
R808="$(rows "$(row 808 nudge LOOPING 1797045000 | with_mode headless)")"
OUT="$(run --rows - --dry-run <<<"$R808")"
assert_contains "headless dry run: comment only" "would comment the diagnosis only" "$OUT"
assert_not_contains "headless dry run: nothing posted" "Progress watchdog" "$(issue_text 808)"
NUDGED="$(events progress-nudged)"
OUT="$(run --rows - --json <<<"$R808")"; RC=$?
assert_eq "headless nudge: commented, exit 0" "0 commented" "$RC $(jq -r .result <<<"$OUT")"
assert_eq "headless nudge: nothing is typed at the pane" "" "$(stub)"
assert_contains "headless nudge: the diagnosis is on the issue" "Progress watchdog: nudge" "$(issue_text 808)"
assert_contains "headless nudge: the comment names the next step" "try a different approach, decompose" "$(issue_text 808)"
assert_eq "headless nudge: one more progress-nudged event" "$((NUDGED + 1))" "$(events progress-nudged)"
OUT="$(run --rows - --json <<<"$R808")"
assert_eq "headless nudge: a rerun does nothing" "already-done 1" "$(jq -r .result <<<"$OUT") $(issue_text 808 | grep -c 'Progress watchdog: nudge')"
OUT="$(run --rows - --json <<<"$(rows "$(row 808 nudge LOOPING 1797046000 | with_mode headless | jq -c 'del(.pane)')")")"; RC=$?
assert_eq "headless nudge with no pane: still commented" "0 commented" "$RC $(jq -r .result <<<"$OUT")"
OUT="$(run --rows - --json <<<"$(rows "$(row 808 nudge LOOPING 1797047000 | with_mode interactive)")")"
assert_eq "interactive heartbeat: sent to the pane as before" "sent 1" "$(jq -r .result <<<"$OUT") $(grep -c 'pane=pane-808' "$STUB_LOG")"
OUT="$(run --rows - --json <<<"$(rows "$(row 808 nudge LOOPING 1797048000 | jq -c '.heartbeat = null')")")"
assert_eq "no live heartbeat: sent to the pane as before" "sent 2" "$(jq -r .result <<<"$OUT") $(grep -c 'pane=pane-808' "$STUB_LOG")"

# ── A failed step is retried by the next run; the steps that succeeded are not repeated ─
: > "$STUB_LOG"
printf -- '---\nnumber: 606\ntitle: issue 606\nlabels: [P2, working]\n---\nbody of 606\n' > "$ISSUES/working/606.md"
git -C "$REPO" worktree add -q "$T/wt-606" -b "feature/issue-606" HEAD 2>/dev/null
R606="$(rows "$(row 606 refresh CONTEXT_SATURATED 1797050000)")"
OUT="$(RESTART_FAIL=1 run --rows - --json <<<"$R606" 2>/dev/null)"; RC=$?
assert_eq "restart fails: exit 1" "1" "$RC"
assert_eq "restart fails: the row is partial" "partial" "$(jq -r .result <<<"$OUT")"
assert_contains "restart fails: the reason is reported" "not a worker in the swarm manifest" "$(jq -r .detail <<<"$OUT")"
assert_eq "restart fails: no progress-refreshed event for it (only #202's)" "1" "$(events progress-refreshed)"
OUT="$(run --rows - --json <<<"$R606")"; RC=$?
assert_eq "rerun: the restart is retried and the refresh completes" "0 restarted" "$RC $(jq -r .result <<<"$OUT")"
assert_eq "rerun: the handoff comment is not posted twice" "1" "$(issue_text 606 | grep -c 'Progress watchdog: refresh')"
assert_eq "rerun: two restart attempts in all" "2" "$(grep -c 'wt-606' "$STUB_LOG")"
assert_eq "rerun: the progress-refreshed event is recorded once it completes" "2" "$(events progress-refreshed)"

# ── A shell-loop worker refuses an opening prompt: refresh restarts it without one (#696) ─
: > "$STUB_LOG"
printf -- '---\nnumber: 808\ntitle: issue 808\nlabels: [P2, working]\n---\nbody of 808\n' > "$ISSUES/working/808.md"
git -C "$REPO" worktree add -q "$T/wt-808" -b "feature/issue-808" HEAD 2>/dev/null
R808="$(rows "$(row 808 refresh CONTEXT_SATURATED 1797055000)")"
OUT="$(RESTART_SHELL_LOOP=1 run --rows - --json <<<"$R808")"; RC=$?
assert_eq "shell loop: the refresh completes" "0 restarted" "$RC $(jq -r .result <<<"$OUT")"
assert_eq "shell loop: two restart calls, the second without a prompt" \
  "restart model= args=--worktree $T/wt-808 --mux tmux --pane pane-808 --prompt /autocoder:fix 808
restart model= args=--worktree $T/wt-808 --mux tmux --pane pane-808" "$(grep 'wt-808' "$STUB_LOG")"
assert_eq "shell loop: the progress-refreshed event is recorded" "3" "$(events progress-refreshed)"
assert_eq "shell loop: the claim is kept" "1" "$(ls "$ISSUES/working/808.md" | wc -l | tr -d ' ')"
OUT="$(RESTART_SHELL_LOOP=1 run --rows - --json <<<"$R808")"
assert_eq "shell loop: a rerun of the same row restarts nothing" "2" "$(grep -c 'wt-808' "$STUB_LOG")"

# ── A headless worker's pane is never restarted (#702): restart-worker.sh would make it interactive ─
: > "$STUB_LOG"
for n in 901 902 903; do
  printf -- '---\nnumber: %s\ntitle: issue %s\nlabels: [P2, working]\n---\nbody of %s\n' "$n" "$n" "$n" > "$ISSUES/working/$n.md"
  git -C "$REPO" worktree add -q "$T/wt-$n" -b "feature/issue-$n" HEAD 2>/dev/null
done
RH="$(rows "$(row 901 refresh CONTEXT_SATURATED 1797058000 | with_mode headless)" \
           "$(row 902 restaff LOOPING 1797058000 | with_mode headless)" \
           "$(row 903 escalate OVERBUDGET 1797058000 | with_mode headless)")"
OUT="$(run --rows - --dry-run <<<"$RH")"
assert_contains "headless dry run: refresh stops the session only" "would post the handoff and stop the headless loop's session in $T/wt-901" "$OUT"
assert_contains "headless dry run: restaff does not restart the pane" "stop the headless loop's session and post a handoff (its pane is not restarted)" "$OUT"
assert_contains "headless dry run: escalate stops the session" "stop the headless loop's session in $T/wt-903" "$OUT"
assert_eq "headless dry run: nothing stopped" "" "$(stub)"
OUT="$(run --rows - --json <<<"$RH")"; RC=$?
hres() { jq -r --argjson n "$1" 'select(.issue == $n) | .result' <<<"$OUT"; }
assert_eq "headless: exit 0" "0" "$RC"
assert_eq "headless: no pane is restarted" "" "$(grep '^restart' "$STUB_LOG")"
assert_eq "headless: each loop's session is stopped, once per issue" \
  "stop-session wt=$T/wt-901 issue=901
stop-session wt=$T/wt-902 issue=902
stop-session wt=$T/wt-903 issue=903" "$(grep '^stop-session' "$STUB_LOG")"
assert_eq "headless refresh: restarted (the session only)" "restarted" "$(hres 901)"
assert_contains "headless refresh: the handoff is on the issue" "Handoff for #901" "$(issue_text 901)"
assert_eq "headless refresh: the claim is kept" "1" "$(ls "$ISSUES/working/901.md" | wc -l | tr -d ' ')"
assert_eq "headless restaff: restaffed" "restaffed" "$(hres 902)"
assert_contains "headless restaff: still dispatched to the worktree" "dispatch args=902 --worktree $T/wt-902" "$(stub)"
assert_not_contains "headless restaff: the claim is released" "working" "$(sed -n '/^labels/p' "$ISSUES"/*/902.md)"
assert_contains "headless restaff: the comment says the loop takes it" "headless loop, whose next session takes it" "$(issue_text 902)"
assert_not_contains "headless restaff: the comment does not claim a deep-tier restart" "deep tier" "$(issue_text 902)"
assert_eq "headless escalate: escalated" "escalated" "$(hres 903)"
assert_contains "headless escalate: labelled" "too-complex" "$(sed -n '/^labels/p' "$ISSUES"/*/903.md)"
assert_contains "headless escalate: the report says only the session stopped" "the headless loop's session stopped" "$(jq -r 'select(.issue == 903) | .detail' <<<"$OUT")"
OUT="$(run --rows - --json <<<"$RH")"
assert_eq "headless: a rerun stops nothing more" "3" "$(grep -c '^stop-session' "$STUB_LOG")"

# ── A restart keeps the worker on its swarm's agent (#702) ──────────────────────────────
: > "$STUB_LOG"
mkdir -p "$REPO/.autocoder/swarm"
for n in 911 912; do
  printf -- '---\nnumber: %s\ntitle: issue %s\nlabels: [P2, working]\n---\nbody of %s\n' "$n" "$n" "$n" > "$ISSUES/working/$n.md"
  git -C "$REPO" worktree add -q "$T/wt-$n" -b "feature/issue-$n" HEAD 2>/dev/null
done
jq -n --arg wt "$T/wt-911" '{agent: "codex", workers: [{number: 1, worktree: $wt, tmuxTarget: "pane-911"}]}' > "$REPO/.autocoder/swarm/codex-repo.json"
jq -n --arg wt "$T/wt-911" '{agent: "gemini", workers: [{number: 1, worktree: $wt}]}' > "$REPO/.autocoder/swarm/b-other.json"
jq -n --arg wt "$T/wt-912" '{agent: "not-an-agent", workers: [{number: 2, worktree: $wt}]}' > "$REPO/.autocoder/swarm/bad.json"
OUT="$(run --rows - --json --session codex-repo <<<"$(rows "$(row 911 refresh CONTEXT_SATURATED 1797059000)")")"
assert_eq "agent: the refresh completes" "restarted" "$(jq -r .result <<<"$OUT")"
assert_contains "agent: --session's manifest names the agent" "args=--worktree $T/wt-911 --mux tmux --pane pane-911 --session codex-repo --agent codex --prompt /autocoder:fix 911" "$(stub)"
: > "$STUB_LOG"
OUT="$(run --rows - --json <<<"$(rows "$(row 911 refresh CONTEXT_SATURATED 1797059100 2026-12-14T13:00:00Z)")")"
assert_contains "agent: without --session, the first manifest that lists the worktree" "--agent gemini" "$(stub)"
OUT="$(run --rows - --json <<<"$(rows "$(row 912 refresh CONTEXT_SATURATED 1797059000)")")"
assert_eq "agent: an unknown agent still restarts" "restarted 1" "$(jq -r .result <<<"$OUT") $(grep -c '^restart.*wt-912' "$STUB_LOG")"
assert_not_contains "agent: a manifest whose agent is unknown passes none" "--agent" "$(grep 'wt-912' "$STUB_LOG")"
rm -rf "$REPO/.autocoder"

# ── stop_session for real: the loop's agent process is stopped, the loop is not (#702) ──
: > "$STUB_LOG"
printf -- '---\nnumber: 921\ntitle: issue 921\nlabels: [P2, working]\n---\nbody of 921\n' > "$ISSUES/working/921.md"
git -C "$REPO" worktree add -q "$T/wt-921" -b "feature/issue-921" HEAD 2>/dev/null
mkdir -p "$T/fakebin"
# Short sleeps in loops, so nothing outlives the test by more than a second.
printf '#!/bin/bash\nwhile :; do sleep 1; done\n' > "$T/fakebin/claude"
chmod +x "$T/fakebin/claude"
PATH="$T/fakebin:$PATH" bash -c 'claude & echo $! > "$1"; while :; do sleep 1; done' _ "$T/agent.pid" >/dev/null 2>&1 &
LOOP_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/agent.pid" ] && break; sleep 0.2; done
AGENT_PID="$(cat "$T/agent.pid")"
(cd "$T/wt-921" && source "$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh" \
  && AUTOCODER_OWNER_PID="$LOOP_PID" heartbeat_write working issue=921)
assert_eq "real stop: the heartbeat is headless" "headless" "$(cd "$T/wt-921" && source "$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh" && heartbeat_read "$T/wt-921" | jq -r .mode)"
OUT="$(AUTOCODER_PROGRESS_STOP= run --rows - --json <<<"$(rows "$(row 921 escalate OVERBUDGET 1797059500 | with_mode headless)")")"; RC=$?
assert_eq "real stop: escalated, exit 0" "0 escalated" "$RC $(jq -r .result <<<"$OUT")"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$AGENT_PID" 2>/dev/null || break; sleep 0.2; done
assert_eq "real stop: the agent process is gone" "gone" "$(kill -0 "$AGENT_PID" 2>/dev/null && echo alive || echo gone)"
assert_eq "real stop: the loop keeps running" "alive" "$(kill -0 "$LOOP_PID" 2>/dev/null && echo alive || echo gone)"
assert_eq "real stop: no pane restarted" "" "$(grep '^restart' "$STUB_LOG")"
# A heartbeat that names no issue counts as this issue (as the watchdog reads it); one on another issue does not.
start_fake_loop() {
  rm -f "$T/agent.pid"
  PATH="$T/fakebin:$PATH" bash -c 'claude & echo $! > "$1"; while :; do sleep 1; done' _ "$T/agent.pid" >/dev/null 2>&1 &
  LOOP_PID=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/agent.pid" ] && break; sleep 0.2; done
  AGENT_PID="$(cat "$T/agent.pid")"
}
kill "$LOOP_PID" "$AGENT_PID" 2>/dev/null; wait "$LOOP_PID" 2>/dev/null
for case in "null:issue=:gone" "other:issue=999:alive"; do
  IFS=: read -r label kv want <<<"$case"
  start_fake_loop
  (cd "$T/wt-921" && source "$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh" \
    && AUTOCODER_OWNER_PID="$LOOP_PID" heartbeat_write working "$kv")
  printf -- '---\nnumber: 921\ntitle: issue 921\nlabels: [P2, working]\n---\nbody of 921\n' > "$ISSUES/working/921.md"; rm -f "$ISSUES/blocked/921.md"
  OUT="$(AUTOCODER_PROGRESS_STOP= run --rows - --json <<<"$(rows "$(row 921 refresh CONTEXT_SATURATED "17970600${#label}0" "2026-12-14T14:0${#label}:00Z" | with_mode headless)")")"
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$AGENT_PID" 2>/dev/null || break; sleep 0.2; done
  assert_eq "real stop, heartbeat issue $label: the agent is $want" "$want" "$(kill -0 "$AGENT_PID" 2>/dev/null && echo alive || echo gone)"
  kill "$LOOP_PID" "$AGENT_PID" 2>/dev/null; wait "$LOOP_PID" 2>/dev/null
done
LOOP_PID=""; AGENT_PID=""

# A comment that cannot be posted (the issue is missing from the tracker) fails the run; the pane prompt
# already sent is not sent again when the rerun posts it.
: > "$STUB_LOG"
git -C "$REPO" worktree add -q "$T/wt-707" -b "feature/issue-707" HEAD 2>/dev/null
R707="$(rows "$(row 707 nudge LOOPING 1797060000)")"
OUT="$(run --rows - --json <<<"$R707" 2>/dev/null)"; RC=$?
assert_eq "comment fails: exit 1 and partial" "1 partial" "$RC $(jq -r .result <<<"$OUT")"
printf -- '---\nnumber: 707\ntitle: issue 707\nlabels: [P2, working]\n---\nbody of 707\n' > "$ISSUES/working/707.md"
OUT="$(run --rows - --json <<<"$R707")"; RC=$?
assert_eq "rerun: the comment is posted and the nudge completes" "0 sent" "$RC $(jq -r .result <<<"$OUT")"
assert_eq "rerun: the pane prompt was sent once" "1" "$(grep -c 'pane=pane-707' "$STUB_LOG")"
assert_contains "rerun: the diagnosis is on the issue" "Progress watchdog: nudge" "$(issue_text 707)"

# ── A corrupt record is refused, never reset (it holds which issues were re-staffed) ─────
ACTED_FILE="$(ls "$T/state"/acted-*.json)"
cp "$ACTED_FILE" "$T/acted.bak"; echo 'garbage' > "$ACTED_FILE"
OUT="$(run --rows - <<<"$R707" 2>&1)"; RC=$?
assert_eq "corrupt record: exit 2" "2" "$RC"
assert_eq "corrupt record: left as it was" "garbage" "$(cat "$ACTED_FILE")"
cp "$T/acted.bak" "$ACTED_FILE"

# ── One run at a time ───────────────────────────────────────────────────────────────────
mkdir "$ACTED_FILE.lock"
OUT="$(run --rows - <<<"$R707" 2>&1)"; RC=$?
assert_eq "a held lock: exit 1" "1" "$RC"
assert_contains "a held lock: says so" "another run holds" "$OUT"
rmdir "$ACTED_FILE.lock"

assert_eq "the repository's own progress_ladder.py is never loaded" "no" "$([ -e "$T/decoy-loaded" ] && echo yes || echo no)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
