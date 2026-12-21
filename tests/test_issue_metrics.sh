#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_issue_metrics.sh — per-issue token/time/cost attribution.
#
# WHY THIS EXISTS:
#   The numbers this ships end up as a public comment on an issue, so a parsing
#   slip is not a cosmetic bug — it misattributes spend. The cases pinned here
#   are the ones that are wrong in a way that still LOOKS like a valid report:
#
#     * a gate transcript folded into an issue's total (gate work has no single
#       owner; counting it would inflate whichever issue happened to follow it)
#     * an in-flight session read as a finished one (no result event => zeroes,
#       which would publish "$0.00, 0 turns" for a fix that is still running)
#     * the two comment scopes sharing a marker (per-session and aggregate
#       comments must dedupe independently, or posting one suppresses the other)
#
#   No network: the poster is exercised through --dry-run only.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$ROOT/plugins/autocoder/scripts/issue-metrics.py"
POST="$ROOT/plugins/autocoder/scripts/post-issue-metrics.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1${2:+ — $2}"; FAIL=$((FAIL + 1)); }

assert_contains() {
  case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "'$2' not in output: $(printf '%s' "$3" | head -3)" ;; esac
}
assert_not_contains() {
  case "$3" in *"$2"*) bad "$1" "'$2' unexpectedly present" ;; *) ok "$1" ;; esac
}

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not installed"; echo "0 passed / 0 failed / 0 total"; exit 0
fi

LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT

# A transcript is JSONL; only the terminal `result` event carries the totals.
# $1 file  $2 cost  $3 duration_ms  $4 turns  $5 output_tokens
finished() {
  {
    printf '{"type":"system","subtype":"init","model":"claude-sonnet-5"}\n'
    printf '{"type":"assistant","message":{"model":"claude-sonnet-5","usage":{"input_tokens":5,"cache_read_input_tokens":1000}}}\n'
    printf '{"type":"result","is_error":false,"duration_ms":%s,"duration_api_ms":%s,"num_turns":%s,"total_cost_usd":%s,' \
      "$3" "$3" "$4" "$2"
    printf '"usage":{"input_tokens":10,"output_tokens":%s,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300},' "$5"
    printf '"modelUsage":{"claude-sonnet-5":{"provider":"vertex","contextWindow":1000000}}}\n'
  } > "$LOGS/$1"
}

# An in-flight session: real events, no result event. This is what every running
# worker's transcript looks like at the moment the manager reads it.
unfinished() {
  {
    printf '{"type":"system","subtype":"init","model":"claude-sonnet-5"}\n'
    printf '{"type":"assistant","message":{"model":"claude-sonnet-5","usage":{"input_tokens":5,"cache_read_input_tokens":900}}}\n'
  } > "$LOGS/$1"
}

finished  worker-111-fix-900-090000.jsonl 1.50 60000  10 1000
finished  worker-111-fix-900-100000.jsonl 2.50 120000 20 3000
finished  worker-222-fix-901-110000.jsonl 4.00 30000   7  500
unfinished worker-333-fix-902-120000.jsonl
# Gate work: same worker, same directory, deliberately not attributable.
finished  worker-111-gate-085500.jsonl    9.99 600000 99 9999

run_py() { python3 "$PY" --log-dir "$LOGS" "$@" 2>&1; }

# ── Aggregation ───────────────────────────────────────────────────────────
out=$(run_py --json)
cost900=$(printf '%s' "$out" | python3 -c 'import json,sys; print(round(json.load(sys.stdin)["900"]["cost_usd"],2))' 2>/dev/null)
[ "$cost900" = "4.0" ] && ok "two sessions on one issue sum their cost (1.50+2.50)" \
                       || bad "two sessions on one issue sum their cost" "got '$cost900'"

turns900=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["900"]["num_turns"])' 2>/dev/null)
[ "$turns900" = "30" ] && ok "turns sum across sessions" || bad "turns sum across sessions" "got '$turns900'"

sess900=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["900"]["sessions"])' 2>/dev/null)
[ "$sess900" = "2" ] && ok "session count is per-transcript" || bad "session count is per-transcript" "got '$sess900'"

# ── The gate transcript must not be attributable to anything ──────────────
assert_not_contains "gate transcript contributes no issue row" '"9.99"' "$out"
has_gate=$(printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print("yes" if any(round(v["cost_usd"],2)==9.99 for v in d.values()) else "no")' 2>/dev/null)
[ "$has_gate" = "no" ] && ok "gate cost never lands on an issue" || bad "gate cost never lands on an issue"

# ── In-flight sessions are held apart from the totals ─────────────────────
fly902=$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin)["902"]; print(d["in_flight"], d["sessions"], round(d["cost_usd"],2))' 2>/dev/null)
[ "$fly902" = "1 0 0.0" ] && ok "in-flight session counted separately, not as \$0 of work" \
                          || bad "in-flight session counted separately" "got '$fly902'"

rc=0; python3 "$PY" --session "$LOGS/worker-333-fix-902-120000.jsonl" --markdown >/dev/null 2>&1 || rc=$?
[ "$rc" = "3" ] && ok "--session on an unfinished transcript exits 3, not 0" \
                || bad "--session on an unfinished transcript exits 3" "got exit $rc"

# ── A finished session with no total_cost_usd has no cost, not $0 (#470) ──
NC="$LOGS/nocost"; mkdir -p "$NC"
finished worker-555-fix-905-090000.jsonl 1.50 60000 10 1000
mv "$LOGS/worker-555-fix-905-090000.jsonl" "$NC/"
{
  printf '{"type":"system","subtype":"init","model":"claude-sonnet-5"}\n'
  printf '{"type":"result","is_error":false,"duration_ms":1000,"num_turns":2,"usage":{"output_tokens":5}}\n'
} > "$NC/worker-555-fix-905-100000.jsonl"
one_nc=$(python3 "$PY" --session "$NC/worker-555-fix-905-100000.jsonl" 2>&1)
nc_cost=$(printf '%s' "$one_nc" | python3 -c 'import json,sys; print(json.load(sys.stdin)["cost_usd"])' 2>/dev/null)
[ "$nc_cost" = "None" ] && ok "read_session reports a missing cost as null, not 0.0" \
                        || bad "read_session reports a missing cost as null" "got '$nc_cost'"
nc=$(python3 "$PY" --log-dir "$NC" --json 2>&1)
nc_agg=$(printf '%s' "$nc" | python3 -c 'import json,sys; d=json.load(sys.stdin)["905"]; print(d["sessions"], d["cost_missing"], round(d["cost_usd"],2))' 2>/dev/null)
[ "$nc_agg" = "2 1 1.5" ] && ok "the unreported session is counted in cost_missing, not summed as \$0" \
                         || bad "the unreported session is counted in cost_missing" "got '$nc_agg'"
assert_contains "aggregate comment says a session reported no cost" \
  '| Cost | $1.50 (1 of 2 sessions reported no cost) |' "$(python3 "$PY" --log-dir "$NC" --markdown 905 2>&1)"
assert_contains "session comment says the cost was not reported" \
  '| Cost | not reported |' "$(python3 "$PY" --session "$NC/worker-555-fix-905-100000.jsonl" --markdown 2>&1)"
NC2="$LOGS/nocost-only"; mkdir -p "$NC2"; cp "$NC/worker-555-fix-905-100000.jsonl" "$NC2/"
assert_contains "table says not reported, not \$0.00, when no session reported a cost" \
  'not rep.*' "$(python3 "$PY" --log-dir "$NC2" 2>&1)"
assert_not_contains "table prints no \$0.00 for an issue with no reported cost" \
  '$    0.00' "$(python3 "$PY" --log-dir "$NC2" 2>&1 | grep '^ *905 ')"
assert_contains "table flags the issue whose total leaves a session out" \
  'reported no cost; the totals leave them out' "$(python3 "$PY" --log-dir "$NC" 2>&1)"

# ── Comment rendering ─────────────────────────────────────────────────────
agg=$(run_py --markdown 900)
assert_contains "aggregate comment carries the aggregate marker" '<!-- autocoder-metrics aggregate -->' "$agg"
assert_contains "aggregate comment reports both sessions"       '| Agent sessions | 2 |' "$agg"
assert_contains "aggregate comment reports summed cost"         '| Cost | $4.00 |' "$agg"
assert_contains "aggregate comment discloses the gate exclusion" 'undercounts total swarm cost' "$agg"
assert_contains "aggregate comment discloses retry inclusion"    'retried and abandoned attempts' "$agg"

one=$(python3 "$PY" --session "$LOGS/worker-111-fix-900-100000.jsonl" --markdown 2>&1)
assert_contains "session comment carries a session-scoped marker" \
  '<!-- autocoder-metrics session=worker-111-fix-900-100000.jsonl -->' "$one"
assert_contains "session comment reports only that session"       '| Cost | $2.50 |' "$one"
assert_not_contains "session comment omits the sessions row"      '| Agent sessions |' "$one"

# The two scopes must not dedupe against each other: post-issue-metrics.sh skips
# on an exact marker match, so a shared marker would mean posting the aggregate
# suppressed every future per-session comment.
m1=$(printf '%s' "$agg" | head -1); m2=$(printf '%s' "$one" | head -1)
[ "$m1" != "$m2" ] && ok "session and aggregate markers differ" || bad "session and aggregate markers differ"

# ── Pre-landing review outcomes (#249), from fixture close comments ───────
# Offline: --comments-dir stands in for the issue backend, so nothing reads the
# real tracker.
CM="$LOGS/comments"; mkdir -p "$CM"
REC900='✅ **Issue Resolved**

## Root Cause
x

## Review
Rounds: 3 · Reviewer: subagents · Security review: not needed

| # | Tag | Finding | Resolution |
|---|---|---|---|
| 1 | Important | a.sh:1 — `x | y` unquoted | Fixed in abc123 |
| 2 | Important | b.sh:2 — wrong default | Answered: intentional, see #12 |
| 3 | Pre-existing | c.sh:3 — old bug | Filed as #77 |
| 4 | Nit | naming | Left: cosmetic |
| 5 | Nit | typo | Fixed |

Reviewed-HEAD: 0123456789abcdef0123456789abcdef01234567
Verdict: pass

| 9 | Important | text the merge job wrote after the record | Fixed |'
SKIP901='## Review
Skipped: `.autocoder.json` review=off (merge mode merge).

Reviewed-HEAD: 0123456789abcdef0123456789abcdef01234567
Verdict: pass'
OLD902='## Review
Rounds: 1

| # | Tag | Finding | Resolution |
|---|---|---|---|
| 1 | Important | first attempt | Fixed |

Reviewed-HEAD: 1111111
Verdict: pass'
NEW902='## Review
Rounds: 2

| # | Tag | Finding | Resolution |
|---|---|---|---|
| 1 | Nit | second landing | Left: fine |

Reviewed-HEAD: 2222222
Verdict: pass'
jq -n --arg a 'claim' --arg b "$REC900" '{body: "issue body", comments: [{body: $a}, {body: $b}]}' > "$CM/900.json"
jq -n --arg b "$SKIP901" '{body: "", comments: [{body: $b}]}' > "$CM/901.json"
jq -n --arg a "$OLD902" --arg b "$NEW902" '{body: "", comments: [{body: $a}, {body: "reopened"}, {body: $b}]}' > "$CM/902.json"
# A summary that has a "## Review" section of its own but no record in it.
jq -n '{body: "## Review\nLooks good to me.\n\n| 1 | Important | not a record | Fixed |", comments: []}' > "$CM/903.json"
# An issue body quoting the gate's template: no reviewed sha, so not a record.
jq -n '{body: "## Review\nRounds: <n>\n\n| 1 | Important | <file:line> | Fixed in <sha> |\n\nReviewed-HEAD: %s\nVerdict: pass", comments: [{body: "no review here"}]}' > "$CM/906.json"
echo '{not json' > "$CM/904.json"
finished worker-444-fix-903-130000.jsonl 0.10 1000 1 10
finished worker-444-fix-904-130000.jsonl 0.10 1000 1 10

rv=$(run_py --comments-dir "$CM" --json 900 901 902 903 904 905 906)
rvq() { printf '%s' "$rv" | jq -c "$1" 2>/dev/null; }
[ "$(rvq '."900".review | [.status, .rounds, .verdict, .total]')" = '["reviewed",3,"pass",5]' ] \
  && ok "a close comment's record gives rounds, verdict and the finding count" || bad "record 900" "$(rvq '."900".review')"
[ "$(rvq '."900".review.findings')" = '{"important":2,"nit":2,"pre-existing":1,"other":0}' ] \
  && ok "findings are counted by tag" || bad "tags" "$(rvq '."900".review.findings')"
[ "$(rvq '."900".review.resolutions')" = '{"fixed":2,"answered":1,"filed":1,"left":1,"other":0}' ] \
  && ok "findings are counted by resolution, and a | inside a finding is not a column" || bad "resolutions" "$(rvq '."900".review.resolutions')"
[ "$(rvq '."901".review.status')" = '"skipped"' ] && ok "a Skipped: record is reported as skipped" || bad "skipped" "$(rvq '."901".review')"
[ "$(rvq '."902".review | [.rounds, .findings.nit, .findings.important]')" = '[2,1,0]' ] \
  && ok "the latest record on the issue wins" || bad "latest" "$(rvq '."902".review')"
[ "$(rvq '."903".review.status')" = '"no record"' ] \
  && ok "a ## Review section without Rounds/Verdict is not a record" || bad "no record 903" "$(rvq '."903".review')"
[ "$(rvq '."904".review.status')" = '"unavailable"' ] \
  && ok "unreadable comments are unavailable, not no record" || bad "unavailable" "$(rvq '."904".review')"
[ "$(rvq '."905" | [.review.status, .sessions]')" = '["no record",0]' ] \
  && ok "a named issue with no transcript and no comments is reported as no record" || bad "905" "$(rvq '."905"')"

[ "$(rvq '."906".review.status')" = '"no record"' ] \
  && ok "a quoted record template is not a record" || bad "template 906" "$(rvq '."906".review')"
rc=0; run_py --comments-dir "$LOGS/nope" 900 >/dev/null || rc=$?
[ "$rc" = "2" ] && ok "a missing --comments-dir is an error, not 'no record' for all" || bad "missing comments dir" "exit $rc"

tbl=$(run_py --comments-dir "$CM" 900 901 905)
assert_contains "the table shows the review outcome" \
  '3 round(s); 2 Important, 2 Nit, 1 Pre-existing; 2 fixed, 1 answered, 1 filed, 1 left' "$tbl"
assert_contains "the table shows a missing record as 'no record'" 'no record' "$tbl"
md=$(run_py --comments-dir "$CM" --markdown 901)
assert_contains "the comment body carries the review row" '| Pre-landing review | skipped |' "$md"
plain=$(run_py --json 900)
assert_not_contains "without --reviews nothing reads comments or adds a review" '"review"' "$plain"

# ── Poster: renders without touching a backend ────────────────────────────
if [ -x "$POST" ]; then
  dry=$(AUTOCODER_LOG_DIR="$LOGS" "$POST" 900 --dry-run 2>&1)
  assert_contains "--dry-run prints the body and posts nothing" '<!-- autocoder-metrics aggregate -->' "$dry"

  off=$(AUTOCODER_METRICS=0 AUTOCODER_LOG_DIR="$LOGS" "$POST" 900 2>&1)
  assert_contains "AUTOCODER_METRICS=0 disables posting" 'disabled' "$off"

  none=$(AUTOCODER_LOG_DIR="$LOGS" "$POST" 99999 --dry-run 2>&1); rc=$?
  [ "$rc" = "0" ] && ok "an issue with no transcript exits 0 (fail-soft)" \
                  || bad "an issue with no transcript exits 0" "got exit $rc"
else
  bad "post-issue-metrics.sh is executable"
fi

# ── Worker-loop wiring ────────────────────────────────────────────────────
# A metrics call that runs before the fix, or without `|| true`, is the failure
# mode that matters: `set -e` is on in that loop, so a non-zero metrics exit
# would end the worker.
LOOP="$ROOT/plugins/autocoder/scripts/worker-loop-adapters/claude.sh"
loop_src=$(cat "$LOOP" 2>/dev/null)
assert_contains "worker loop posts metrics after a fix session" 'post-issue-metrics.sh' "$loop_src"
assert_contains "worker loop passes the session transcript"     '--session "$CLAUDE_TRANSCRIPT"' "$loop_src"
assert_contains "metrics failure cannot end the worker loop"    'CLAUDE_TRANSCRIPT" || true' "$loop_src"

fix_line=$(grep -n '_claude_session "\$log" "/autocoder:fix \$issue"' "$LOOP" | head -1 | cut -d: -f1)
post_line=$(grep -n 'CLAUDE_POST_METRICS" "\$issue"' "$LOOP" | head -1 | cut -d: -f1)
if [ -n "$fix_line" ] && [ -n "$post_line" ] && [ "$post_line" -gt "$fix_line" ]; then
  ok "metrics post runs after the fix session, not before"
else
  bad "metrics post runs after the fix session" "fix@$fix_line post@$post_line"
fi

if bash -n "$LOOP" && bash -n "$POST"; then
  ok "worker loop and poster parse as bash"
else
  bad "worker loop and poster parse as bash"
fi

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
