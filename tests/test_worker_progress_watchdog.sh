#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_progress_watchdog.sh — pins worker-progress-watchdog.sh (#606, part of #602): one row
# per claimed issue with a verdict, its evidence and the ladder's action; UNKNOWN without a transcript;
# an idempotent repeated tick; a dry run that writes nothing.
#
# The fleet is a scratch repository with one worktree per issue (the branch names the issue), the file
# issue backend, a private Claude projects directory holding fixture transcripts (the #603 fixtures,
# whose windows end at NOW), pre-check logs aged with touch, and a private ledger and state directory.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-progress-watchdog.sh"
FIX="$ROOT/tests/fixtures/progress-transcripts"
NOW="2026-12-14T12:00:00Z"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi; }
assert_contains() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1 — '$2' not in: $3"; fi; }

T=$(mktemp -d)
OWNER=""
trap '[ -z "$OWNER" ] || kill "$OWNER" 2>/dev/null; rm -rf "$T"' EXIT
export XDG_STATE_HOME="$T/xdg"
unset AUTOCODER_OWNER_PID AUTOCODER_WORKER_ID HERDR_PANE_ID TMUX_PANE CMUX_WORKSPACE_ID
export AUTOCODER_ISSUE_EVENTS="$T/issue-events.jsonl"
export AUTOCODER_CLAUDE_PROJECTS_DIR="$T/projects"
export PROGRESS_WATCHDOG_STATE_DIR="$T/state"
unset AUTOCODER_VERDICT_LOGS AUTOCODER_VERDICT_PATTERN
mkdir -p "$T/projects" "$T/logs"

# ── The repository, its worktrees and the tracker ───────────────────────────────────────
REPO="$T/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
commit_at() { # commit_at <dir> <iso>
  GIT_AUTHOR_DATE="$2" GIT_COMMITTER_DATE="$2" git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "at $2"
}
commit_at "$REPO" "2026-12-14T08:00:00Z"   # four hours before NOW: outside the 90-minute window
ISSUES="$T/.issues"
mkdir -p "$ISSUES/open" "$ISSUES/working" "$ISSUES/blocked" "$ISSUES/closed"
cat > "$REPO/.autocoder.json" <<EOF
{
  "issueSource": "file",
  "issueDir": "$ISSUES",
  "workers": {"verdictLogs": ["$T/logs/*.log"]}
}
EOF
for n in 101 202 303 404 505; do
  printf -- '---\nnumber: %s\ntitle: issue %s\nlabels: [P2, working]\n---\nbody of %s\n' "$n" "$n" "$n" > "$ISSUES/working/$n.md"
  git -C "$REPO" worktree add -q "$T/wt-$n" -b "feature/issue-$n" HEAD 2>/dev/null
done
printf -- '---\nnumber: 606\ntitle: unclaimed\nlabels: [P2]\n---\nnot claimed\n' > "$ISSUES/open/606.md"
commit_at "$T/wt-202" "2026-12-14T11:45:00Z"   # 202 committed inside the window

# A progress_ladder.py in the repository must not be loaded in place of the script's own (#678).
printf 'open(%s, "w").close()\nraise ImportError("the repository copy")\n' "'$T/decoy-loaded'" > "$REPO/progress_ladder.py"

epoch() { jq -nr --arg t "$1" '$t | fromdateiso8601'; }   # not date -d: BSD date (macOS) has none

# Transcripts: 101 through its worktree's claim record (a session id found in any project directory);
# the rest in the project directory named after the worktree path. 303 has none.
proj() { printf '%s/%s' "$T/projects" "$(printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g')"; }
mkdir -p "$T/projects/elsewhere"
cp "$FIX/looping.jsonl" "$T/projects/elsewhere/sess-101.jsonl"
printf '101 %s sess-101\n' "$(( $(epoch 2026-12-14T10:00:00Z) * 1000 ))" \
  > "$(git -C "$T/wt-101" rev-parse --absolute-git-dir)/autocoder-worker-state"
for pair in 202:honest 404:saturated 505:honest; do
  n="${pair%%:*}"; d="$(proj "$(cd "$T/wt-$n" && pwd -P)")"
  mkdir -p "$d"; cp "$FIX/${pair#*:}.jsonl" "$d/s-$n.jsonl"
done
# 404 failed the same pre-check stage twice inside the window; 505's FAIL is older than the window.
printf '=== prebank typecheck: FAIL\n' > "$T/logs/prebank-404-a.log"
printf '=== prebank typecheck: FAIL\n' > "$T/logs/prebank-404-b.log"
printf '=== prebank typecheck: FAIL\n=== prebank typecheck: FAIL\n' > "$T/logs/prebank-505.log"
touch -d "2026-12-14T11:30:00Z" "$T/logs/prebank-404-a.log" "$T/logs/prebank-404-b.log"
touch -d "2026-12-14T09:00:00Z" "$T/logs/prebank-505.log"
# 202's one log holds two runs; only its last verdict (a FAIL whose message names PASS) counts.
printf '=== prebank lint: FAIL\n=== prebank lint: FAIL (fix it, then paste the PASS block)\n' > "$T/logs/prebank-202.log"
touch -d "2026-12-14T11:40:00Z" "$T/logs/prebank-202.log"

run() { (cd "$REPO" && bash "$SCRIPT" --now "$NOW" "$@"); }
field() { jq -r --argjson n "$2" ".[] | select(.issue == \$n) | $3" <<<"$1"; }
flagged() { cat "$AUTOCODER_ISSUE_EVENTS" 2>/dev/null | grep -c '"progress-flagged"'; }

# ── --dry-run writes nothing ─────────────────────────────────────────────────────────────
OUT="$(run --once --json --dry-run)"
assert_eq "dry run: one row per claimed issue (the unclaimed one left out)" "101 202 303 404 505" "$(jq -r '[.[].issue] | sort | map(tostring) | join(" ")' <<<"$OUT")"
assert_eq "dry run writes no state" "" "$(ls -A "$T/state" 2>/dev/null)"
assert_eq "dry run records no event" "0" "$(flagged)"

# ── A real tick: the verdicts and the ladder's actions ───────────────────────────────────
OUT="$(run --once --json)"
assert_eq "looping worker: LOOPING" "LOOPING" "$(field "$OUT" 101 .verdict)"
assert_eq "looping worker: the ladder nudges" "nudge" "$(field "$OUT" 101 .action)"
assert_contains "looping evidence names the repeated calls" "identical tool calls" "$(field "$OUT" 101 '.evidence | join("; ")')"
assert_contains "the claim record's session is the transcript" "sess-101.jsonl" "$(field "$OUT" 101 .transcript)"
assert_eq "the claim time comes from the claim record" "2026-12-14T10:00:00Z" "$(field "$OUT" 101 .claimed_at)"
assert_eq "a commit inside the window: PROGRESSING" "PROGRESSING" "$(field "$OUT" 202 .verdict)"
assert_eq "PROGRESSING takes no action" "none" "$(field "$OUT" 202 .action)"
assert_eq "no transcript: UNKNOWN" "UNKNOWN" "$(field "$OUT" 303 .verdict)"
assert_eq "UNKNOWN is a status line, never an action" "status" "$(field "$OUT" 303 .action)"
assert_contains "UNKNOWN says why" "no transcript for" "$(field "$OUT" 303 '.evidence | join("; ")')"
assert_eq "full context plus repeated pre-check FAILs: CONTEXT_SATURATED" "CONTEXT_SATURATED" "$(field "$OUT" 404 .verdict)"
assert_eq "CONTEXT_SATURATED: the ladder refreshes" "refresh" "$(field "$OUT" 404 .action)"
assert_eq "the same-stage FAILs are counted" "2 prebank typecheck" "$(field "$OUT" 404 '"\(.precheck_same_stage_fails) \(.precheck_stage)"')"
assert_eq "one log is one run: its last verdict counts once" "1 prebank lint" "$(field "$OUT" 202 '"\(.precheck_same_stage_fails) \(.precheck_stage)"')"
assert_eq "a FAIL older than the window does not count" "0" "$(field "$OUT" 505 .precheck_same_stage_fails)"
assert_eq "no artifact and no repetition: LONG_BUT_HONEST" "LONG_BUT_HONEST" "$(field "$OUT" 505 .verdict)"
assert_contains "no landed cost: the row says the ceilings are off" "ceilings off" "$(field "$OUT" 505 .spend_note)"
assert_eq "the spend is counted from the transcript" "true" "$(field "$OUT" 101 '.cost > 0')"
assert_eq "two flagged issues: two progress-flagged events" "2" "$(flagged)"
EV="$(grep '"progress-flagged"' "$AUTOCODER_ISSUE_EVENTS" | jq -c 'select(.issue == 101)')"
assert_eq "the event carries the verdict" "LOOPING" "$(jq -r .detail.verdict <<<"$EV")"
assert_eq "the event carries the cost" "true" "$(jq -r '(.detail.cost | tonumber) > 0' <<<"$EV")"
assert_contains "the event carries the evidence" "identical tool calls" "$(jq -r .detail.evidence <<<"$EV")"
STATE_FILE="$(ls "$T/state"/ladder-*.json)"
assert_eq "the ladder state names the nudge" "nudged" "$(jq -r '.issues["101"].rung' "$STATE_FILE")"

# ── The same tick again: idempotent ──────────────────────────────────────────────────────
BEFORE="$(cat "$STATE_FILE")"
OUT2="$(run --once --json)"
assert_eq "a repeated tick records no second progress-flagged" "2" "$(flagged)"
assert_eq "a repeated tick leaves the same state" "$BEFORE" "$(cat "$STATE_FILE")"
assert_eq "a repeated tick takes no second action" "none" "$(field "$OUT2" 101 .action)"

# A later tick inside the nudge's deadline waits, and records no new flag at the same rung.
OUT3="$(cd "$REPO" && bash "$SCRIPT" --now "2026-12-14T12:10:00Z" --json)"
assert_eq "inside the deadline the ladder waits" "wait" "$(field "$OUT3" 101 .action)"
assert_eq "still flagged at the same rung: no new event" "2" "$(flagged)"

# ── Spend ceilings ───────────────────────────────────────────────────────────────────────
OUT="$(run --json --dry-run --issue 202 --median-cost 1000)"
assert_eq "cost past the hard ceiling: OVERBUDGET" "OVERBUDGET" "$(field "$OUT" 202 .verdict)"
assert_eq "--issue keeps only that issue" "1" "$(jq length <<<"$OUT")"
# A landed event after a tick that saw the issue's cost makes that cost a landed sample.
printf '{"v":1,"ts":"2026-12-14T12:15:00Z","repo":null,"issue":505,"event":"landed","detail":{"sha":"x"}}\n' >> "$AUTOCODER_ISSUE_EVENTS"
OUT="$(cd "$REPO" && bash "$SCRIPT" --now "2026-12-14T12:20:00Z" --json --dry-run)"
assert_contains "a landed issue's last seen cost sets the median" "over 1 landed issue" "$(field "$OUT" 101 .spend_note)"

# ── The evidence packet ──────────────────────────────────────────────────────────────────
PK="$(run --packet --dry-run --issue 101)"
assert_contains "the packet heads with the verdict" "#101 LOOPING" "$PK"
assert_contains "the packet carries the transcript evidence" "Repeated identical calls:" "$PK"
assert_contains "the packet carries the spend" "Cost since claim:" "$PK"

# ── Heartbeats (#688) ────────────────────────────────────────────────────────────────────
sleep 300 & OWNER=$!
HB="$ROOT/plugins/autocoder/scripts/worker-heartbeat.sh"
hb() { local n="$1"; shift; (cd "$T/wt-$n" && AUTOCODER_OWNER_PID="$OWNER" bash "$HB" set "$@"); }
OUT="$(run --json --dry-run --issue 303)"
assert_eq "no heartbeat: the row says null" "null null" "$(field "$OUT" 303 '"\(.heartbeat) \(.worker_mode)"')"
TURN="$(epoch 2026-12-14T11:48:00Z)"
hb 303 working agent=codex issue=303 turn_started_at="$TURN" last_exit_code=1 last_error_class=other
OUT="$(run --json --dry-run --issue 303)"
assert_eq "headless codex: the row carries its state and turn age" \
  '{"agent":"codex","mode":"headless","state":"working","turn_started_at":"2026-12-14T11:48:00Z","turn_age_s":720,"last_exit_code":1,"last_error_class":"other"}' \
  "$(jq -c '.[0].heartbeat' <<<"$OUT")"
assert_eq "headless codex is judged without a transcript" "LONG_BUT_HONEST status" "$(field "$OUT" 303 '"\(.verdict) \(.action)"')"
assert_contains "the evidence names the state and turn age" "working, turn 12 min old" "$(field "$OUT" 303 '.evidence | join("; ")')"
PK="$(run --packet --dry-run --issue 303)"
assert_contains "the packet carries the heartbeat" "Heartbeat: codex heartbeat (headless): working, turn 12 min old, last exit 1, last error other, turn started 2026-12-14T11:48:00Z" "$PK"
hb 303 working turn_started_at="${TURN}000"
assert_eq "a turn start in milliseconds does not end the tick" "working null" "$(field "$(run --json --dry-run)" 303 '"\(.heartbeat.state) \(.heartbeat.turn_started_at)"')"
hb 303 working issue=999
OUT="$(run --json --dry-run)"
assert_eq "a heartbeat for another issue is not this row's" "UNKNOWN null" "$(field "$OUT" 303 '"\(.verdict) \(.heartbeat)"')"
assert_eq "its mode stays in the row (#697)" "headless" "$(field "$OUT" 303 .worker_mode)"
# An interactive session outlives its turn: shown, not trusted.
hb_file="$(ls "$T"/xdg/autocoder/workers/*/wt-303-*.json)"
jq -c --argjson p "$OWNER" '.mode = "interactive" | .pid = $p | .pid_start_time = null | .issue = 303' "$hb_file" > "$T/hb" && cat "$T/hb" > "$hb_file"
OUT="$(run --json --dry-run --issue 303)"
assert_eq "an interactive heartbeat is shown but does not judge" "UNKNOWN working interactive" "$(field "$OUT" 303 '"\(.verdict) \(.heartbeat.state) \(.worker_mode)"')"
jq -c '.issue = 999' "$hb_file" > "$T/hb" && cat "$T/hb" > "$hb_file"
assert_eq "an interactive session on another issue keeps its mode" "null interactive" "$(field "$(run --json --dry-run --issue 303)" 303 '"\(.heartbeat) \(.worker_mode)"')"
# 101's looping Claude transcript predates the codex loop that now owns the worktree.
hb 101 working agent=codex issue=101
OUT="$(run --json --dry-run --issue 101)"
assert_eq "an earlier Claude session does not judge a codex worker" "LONG_BUT_HONEST null" "$(field "$OUT" 101 '"\(.verdict) \(.transcript)"')"
assert_eq "its tokens still count as the issue's spend" "true" "$(field "$OUT" 101 '.cost > 0')"
hb 101 working agent=claude
assert_eq "a headless claude is still judged by its transcript" "LOOPING" "$(field "$(run --json --dry-run --issue 101)" 101 .verdict)"
kill "$OWNER"; wait "$OWNER" 2>/dev/null; OWNER=""
assert_eq "a dead worker's heartbeat is no heartbeat" "UNKNOWN null" "$(field "$(run --json --dry-run --issue 303)" 303 '"\(.verdict) \(.heartbeat)"')"

# ── The watchdog's own comments are not the worker's progress (#695) ─────────────────────
# worker-progress-act.sh posts a real nudge on #101; the next tick must still find no worker comment.
printf '#!/bin/bash\nexit 0\n' > "$T/send"; chmod +x "$T/send"
ROW="$(jq -cn --arg wt "$T/wt-101" '[{issue: 101, action: "nudge", verdict: "LOOPING", evidence: ["4 identical tool calls"],
  rung: "x", acted_at: 1797000000, tick: 1797000000, claimed_at: "2026-12-14T10:00:00Z", worktree: $wt, pane: "pane-101",
  cost: 1, median_cost: null, dirty: 0, last_commit_at: null, last_comment_at: null}]')"
(cd "$REPO" && AUTOCODER_PROGRESS_SEND="$T/send" bash "$ROOT/plugins/autocoder/scripts/worker-progress-act.sh" --mux tmux --rows - <<<"$ROW") >/dev/null
I101="$ISSUES/working/101.md"
assert_contains "worker-progress-act.sh posted its nudge" "Progress watchdog: nudge" "$(cat "$I101")"
# The file backend stamps the comment with the wall clock; put it inside this test's window.
sed 's/^> \*\*[0-9-]* [0-9:]*\*\* /> **2026-12-14 11:55** /' "$I101" > "$T/i101" && cat "$T/i101" > "$I101"
OUT="$(run --json --dry-run --issue 101)"
assert_eq "after a nudge: still LOOPING, no worker comment" "LOOPING null" "$(field "$OUT" 101 '"\(.verdict) \(.last_comment_at)"')"
for h in "♻️ **Progress watchdog: refresh**" "🔁 **Progress watchdog: re-staff** (LOOPING)" "🚨 **Progress watchdog: escalated** (LOOPING, no change)"; do
  printf '\n> **2026-12-14 11:56** %s\n' "$h" >> "$I101"
done
OUT="$(run --json --dry-run --issue 101)"
assert_eq "refresh, re-staff and escalate comments are not progress either" "LOOPING null" "$(field "$OUT" 101 '"\(.verdict) \(.last_comment_at)"')"
# A multi-line watchdog comment whose later line looks like a comment header is one comment, not a
# watchdog comment plus a worker's (#701): the file backend quotes every line after the first.
ISSUE_DIR_PATH="$ISSUES" python3 "$ROOT/plugins/autocoder/scripts/issues-file.py" comment 101 \
  --body "$(printf '👋 **Progress watchdog: nudge** (LOOPING)\n> **2026-12-14 11:58** Found it, fixing now.')"
sed 's/^> \*\*[0-9-]* [0-9:]*\*\* /> **2026-12-14 11:56** /' "$I101" > "$T/i101" && cat "$T/i101" > "$I101"
OUT="$(run --json --dry-run --issue 101)"
assert_eq "a header-like line inside a watchdog comment is not a worker comment" "LOOPING null" "$(field "$OUT" 101 '"\(.verdict) \(.last_comment_at)"')"
printf '\n> **2026-12-14 11:57** Found the cause: the parser drops the last line. Fixing it.\n' >> "$I101"
OUT="$(run --json --dry-run --issue 101)"
assert_eq "the worker's own comment still counts" "PROGRESSING 2026-12-14T11:57:00Z" "$(field "$OUT" 101 '"\(.verdict) \(.last_comment_at)"')"

# ── Usage ────────────────────────────────────────────────────────────────────────────────
bash "$SCRIPT" --bogus >/dev/null 2>&1; assert_eq "an unknown argument exits 2" "2" "$?"
bash "$SCRIPT" --issue abc >/dev/null 2>&1; assert_eq "a non-numeric --issue exits 2" "2" "$?"

assert_eq "the repository's own progress_ladder.py is never loaded" "no" "$([ -e "$T/decoy-loaded" ] && echo yes || echo no)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
