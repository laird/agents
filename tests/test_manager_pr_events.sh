#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# manager-pr-events.sh (#641): PR events become signals in the manager's inbox.
# Runs in a private temp repo against a stub gh that plays events, exits and refusals; no network.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/manager-pr-events.XXXXXX")
export CTL="$TMP/ctl"; mkdir "$CTL" "$TMP/bin"
unset ISSUE_SOURCE ISSUE_BACKEND AUTOCODER_CONFIG
SRC_PID=""
stop_src() { exec 8>&-; [ -z "$SRC_PID" ] || { kill "$SRC_PID" 2>/dev/null; wait "$SRC_PID" 2>/dev/null; SRC_PID=""; }; }
trap 'stop_src; rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; [ $# -lt 2 ] || printf '    %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
until_() { local i; for i in $(seq 240); do "$@" && return 0; sleep 0.05; done; return 1; }
check() { local n="$1"; shift; if until_ "$@"; then ok "$n"; else bad "$n" "$(tail -n 3 "$INBOX" "$ERR" "$CTL/log" 2>&1)"; fi; }

# The stub. $CTL/prs.json is what `gh pr list` returns; a listener for PR <n> prints and removes
# ev.<n>, exits when die.<n> appears, and is refused while refuse.<n> exists.
cat > "$TMP/bin/gh" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "pr list") echo list >> "$CTL/log"; [ ! -e "$CTL/offline" ] || { echo "no route" >&2; exit 1; }; exec cat "$CTL/prs.json" ;;
  "pr view") cat "$CTL/state.$3" 2>/dev/null || echo OPEN; exit ;;
  "pr checks") echo "checks $3" >> "$CTL/log"     # an explicit checks.<n>, else what the list says
    [ ! -e "$CTL/checks.$3" ] || exec cat "$CTL/checks.$3"
    exec jq -c --argjson n "$3" '[.[] | select(.number == $n) | .statusCheckRollup[] | {name: (.name // .context), workflow: "w", event: "", state: (.conclusion // .state), completedAt: (.completedAt // "0001-01-01T00:00:00Z"),
      bucket: ({SUCCESS: "pass", FAILURE: "fail", CANCELLED: "cancel", SKIPPED: "skipping"}[.conclusion // .state // ""] // "pending")}]' "$CTL/prs.json" ;;
  "event listen") ;;
  *) echo "unexpected: $*" >> "$CTL/log"; exit 9 ;;
esac
[ "$3" != "--help" ] || { [ ! -e "$CTL/no-event" ]; exit; }
n="${4##*/}"
[ ! -e "$CTL/offline" ] || { echo "offline $n" >> "$CTL/log"; echo "no route" >&2; exit 1; }
[ ! -e "$CTL/refuse.$n" ] || { echo "refused $n" >> "$CTL/log"; echo "the subscription limit may have been reached" >&2; exit 1; }
echo "listen $n $$ $7" >> "$CTL/log"
echo "attached" >&2
while :; do
  if [ -e "$CTL/ev.$n" ]; then rm "$CTL/ev.$n"; echo '{"type":"x"}'; fi
  if [ -e "$CTL/die.$n" ]; then rm "$CTL/die.$n"; exit 1; fi
  sleep 0.05
done
STUB
chmod +x "$TMP/bin/gh"; export PATH="$TMP/bin:$PATH"

R="$TMP/repo"; git init -q -b master "$R"
git -C "$R" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
INBOX="$R/.git/autocoder-manager-inbox.jsonl"; ERR="$TMP/err"; touch "$ERR" "$CTL/log"
config() { printf '%s\n' "$1" > "$R/.autocoder.json"; }
ON='{"issueSource": "github", "manager": {"eventWatch": true}}'
# pr <n> <branch> [jq edit]: one PR object. prs <object>...: what the stub lists (replaced in one step).
pr() { jq -nc --arg n "$1" --arg b "$2" '{number: ($n|tonumber), url: "https://github.com/o/r/pull/\($n)", headRefName: $b, headRefOid: "aaa", isDraft: false, mergeable: "MERGEABLE", isCrossRepository: false, statusCheckRollup: []}' | jq -c "${3:-.}"; }
prs() { printf '%s\n' "$@" | jq -sc . > "$CTL/prs.tmp"; mv "$CTL/prs.tmp" "$CTL/prs.json"; }
checks() { echo ".statusCheckRollup = [{name: \"t\", status: \"COMPLETED\", conclusion: \"$1\", completedAt: \"$2\"}]"; }
mkfifo "$TMP/stdin"
start() { : > "$ERR"; : > "$CTL/log"; (cd "$R" && exec bash "$SCRIPTS/manager-pr-events.sh" --backoff 0.1 "$@" < "$TMP/stdin" 2> "$ERR") & SRC_PID=$!; exec 8> "$TMP/stdin"; }
once() { (cd "$R" && timeout 20 bash "$SCRIPTS/manager-pr-events.sh" --backoff 0.05 "$@" < <(sleep 20) 2> "$ERR"); echo "$?"; }
signals() { jq -r '[.source, .subject, .kind, .detail] | join("|")' "$INBOX" 2>/dev/null; }
has() { signals | grep -qxF "$1"; }
listening() { grep -q "^listen $1 " "$CTL/log"; }
starts() { grep -c "^listen $1 " "$CTL/log"; }
starts_ge() { [ "$(starts "$1")" -ge "$2" ]; }
lists() { grep -c '^list$' "$CTL/log"; }
lists_ge() { [ "$(lists)" -ge "$1" ]; }
pid_of() { awk -v n="$1" '$1 == "listen" && $2 == n { p = $3 } END { print p }' "$CTL/log"; }
dead() { ! kill -0 "$1" 2>/dev/null; }
fresh() { stop_src; rm -f "$INBOX"* "$CTL"/refuse.* "$CTL"/state.* "$CTL"/checks.*; }

echo "── nothing to do"
prs "$(pr 12 feature/issue-7)"
for c in '{"issueSource": "file", "manager": {"eventWatch": true}}' '{"manager": {"eventWatch": true}}' '{"issueSource": "github"}' \
         '{"issueSource": "github", "manager": {"eventWatch": true, "events": []}}'; do
  config "$c"; eq "exits 0: $c" "$(once):$(wc -l < "$CTL/log" | tr -d ' ')" "0:0"
done
config "$ON"; touch "$CTL/no-event"
eq "a gh without event listen: exit 0, said once" "$(once):$(grep -c '^manager-pr-events: ' "$ERR"):$(starts 12)" "0:1:0"
rm "$CTL/no-event"; once --poll 0 >/dev/null; eq "a bad --poll is refused" "$(once --poll 0)" 2

echo "── which PRs"
prs "$(pr 12 feature/issue-7)" "$(pr 13 docs/typo)" "$(pr 14 feature/issue-8 '.isCrossRepository = true')" "$(pr 15 hotfix/9-x)"
start --poll 0.3
check "a worker's PR is followed" listening 12
check "so is a hotfix lane's" listening 15
prs "$(pr 12 feature/issue-7)" "$(pr 13 docs/typo)" "$(pr 14 feature/issue-8 '.isCrossRepository = true')" "$(pr 16 feature/issue-10)"
echo MERGED > "$CTL/state.15"
check "a PR opened later is picked up" listening 16
check "a merged one is signalled" has "github|pr-15|state-changed|merged (issue #9)"
check "and dropped" dead "$(pid_of 15)"
eq "a PR that names no issue, and a fork's, are not followed" "$(starts 13):$(starts 14)" "0:0"
eq "the four event types by default" "$(awk '$2 == 12 { print $4; exit }' "$CTL/log" | tr ',' '\n' | sed 's/com.github.pull_request//' | paste -sd' ' -)" \
  ".check_suite.status.changed.v1 .head.changed.v1 .merge_conflict.v1 .state.changed.v1"
eq "a PR seen for the first time with nothing to report is quiet" "$(signals | grep -vc pr-15)" 0

echo "── an event prompts a read"
fresh; prs "$(pr 12 feature/issue-7)"; start --poll 3600
until_ listening 12; until_ lists_ge 2     # the read at the start, and the one after attaching
prs "$(pr 12 feature/issue-7 "$(checks SUCCESS 2026-01-01T00:00:01Z) | .headRefOid = \"bbb\" | .mergeable = \"CONFLICTING\" | .isDraft = true")"
touch "$CTL/ev.12"
check "finished checks" has "github|pr-12|checks|success (issue #7)"
eq "with every other change of that read" "$(signals | sort | paste -sd' ' -)" \
  "github|pr-12|checks|success (issue #7) github|pr-12|head-changed|bbb (issue #7) github|pr-12|merge-conflict|conflicts with its base (issue #7) github|pr-12|state-changed|draft (issue #7)"

echo "── a listener that ends"
OLD=$(pid_of 12); prs "$(pr 12 feature/issue-7 "$(checks FAILURE 2026-01-01T00:00:02Z) | .headRefOid = \"bbb\" | .mergeable = \"UNKNOWN\" | .isDraft = true")"
touch "$CTL/die.12"
check "is started again" starts_ge 12 2
check "and what changed meanwhile is signalled" has "github|pr-12|checks|failure (issue #7)"
dead "$OLD" && ok "the old one is gone" || bad "the old one is gone"
check "the state is saved" grep -q '"told": true' "$INBOX.prs"     # stopped between a signal and this, it would repeat it
N=$(signals | wc -l); stop_src; start --poll 0.2; until_ lists_ge 4
eq "a restart of the script repeats nothing" "$(signals | wc -l)" "$N"
prs "$(pr 12 feature/issue-7 "$(checks FAILURE 2026-01-01T00:00:03Z) | .headRefOid = \"bbb\" | .statusCheckRollup += [{context: \"c\", state: \"PENDING\"}]")"
check "a re-run that fails again is signalled again" eval '[ "$(signals | grep -c "checks|failure")" = 2 ]'
N=$(lists); prs "$(pr 12 feature/issue-7 "$(checks SUCCESS 2026-01-01T00:00:04Z) | .headRefOid = \"bbb\" | .statusCheckRollup += [{context: \"c\", state: \"PENDING\"}]")"
until_ lists_ge $((N + 3)); eq "unfinished checks are not a success" "$(signals | grep -c 'checks|success')" 1
touch "$CTL/offline"; N=$(lists); until_ lists_ge $((N + 4)); rm "$CTL/offline"
eq "a failing gh pr list is said once, and drops no PR" "$(grep -c 'cannot list the open PRs' "$ERR"):$(starts 12)" "1:1"
stop_src; echo CLOSED > "$CTL/state.12"; prs; start --poll 0.3
check "a PR closed while nothing ran is signalled" has "github|pr-12|state-changed|closed (issue #7)"

echo "── refused"
fresh; touch "$CTL/refuse.12"; prs "$(pr 12 feature/issue-7)"
: > "$CTL/log"; eq "every PR refused: exit 0" "$(once --poll 0.2)" 0
eq "after a few tries, said once, with gh's reason" "$(grep -c '^refused' "$CTL/log"):$(grep -c 'is refused for pr-12 (the subscription limit may have been reached)' "$ERR")" "6:1"
prs "$(pr 12 feature/issue-7)" "$(pr 16 feature/issue-10)"; start --poll 0.2
until_ grep -q 'is refused for pr-12' "$ERR"; N=$(lists); until_ lists_ge $((N + 5))
eq "one refused: not retried while the other is followed" "$(grep -c '^refused' "$CTL/log"):$(starts 16)" "6:1"
rm "$CTL/refuse.12"; echo CLOSED > "$CTL/state.16"; prs "$(pr 12 feature/issue-7)"
check "tried again when another PR closes" listening 12

fresh; prs "$(pr 12 feature/issue-7)"; start --poll 0.2 --backoff 0.01; until_ listening 12
touch "$CTL/offline" "$CTL/die.12"; until_ eval '[ "$(grep -c "^offline 12" "$CTL/log")" -ge 12 ]'; rm "$CTL/offline"
check "an outage is not a refusal: the listener comes back" starts_ge 12 2
eq "and nothing was said about a refusal" "$(grep -c 'is refused' "$ERR")" 0

echo "── which checks count"
one() { jq -nc --arg n "$1" --arg b "$2" --arg t "$3" '{name: $n, workflow: "w", event: "push", bucket: $b, state: "X", completedAt: $t}'; }
# Sets what `gh pr checks` says, then changes the list so that it is asked again.
T=0; say() { T=$((T + 1)); printf '%s\n' "$@" | jq -sc . > "$CTL/checks.tmp"; mv "$CTL/checks.tmp" "$CTL/checks.12"; prs "$(pr 12 feature/issue-7 "$(checks FAILURE "$T")")"; }
asked() { [ "$(grep -c '^checks 12' "$CTL/log")" -ge "$1" ]; }
said() { signals | awk -F'|' '$3 == "checks" { print $4 }' | sed 's/ .*//' | paste -sd' ' -; }
fresh; say "$(one a pass 1)"; start --poll 0.2; until_ asked 1; until_ eval '[ -n "$(said)" ]'
eq "gh pr checks decides, not a superseded run in the list" "$(said)" success
say "$(one a fail 2)" "$(one b pending "")"; check "the first failure is signalled" eval '[ "$(said)" = "success failure" ]'
say "$(one a fail 2)" "$(one b fail 3)"; until_ asked 3; say "$(one a fail 2)" "$(one b fail 3)" "$(one c cancel 4)"; until_ asked 4; N=$(lists); until_ lists_ge $((N + 2))
eq "more failures in the same run are not" "$(said)" "success failure"
say "$(one a pending "")" "$(one b fail 3)"; until_ asked 5; say "$(one a fail 5)" "$(one b fail 3)"
check "a check that fails again is" eval '[ "$(said)" = "success failure failure" ]'
# settle <n>: the list was read twice after `gh pr checks` had been asked n times.
settle() { until_ asked "$1"; local n; n=$(lists); until_ lists_ge $((n + 2)); }
say "$(one a pass 6)" "$(one b fail 7)"; check "so is another check's failure in a re-run nobody saw pending" eval '[ "$(said)" = "success failure failure failure" ]'
say "$(one a pass 6)" "$(one b fail 7)" "$(one lint fail 7)"; settle "$T"
say "$(one a pending "")" "$(one b pending "")" "$(one lint fail 7)"; settle "$T"; N=$(said)
for x in "pending,,fail,8" "fail,9,fail,8"; do IFS=, read -r a at b bt <<< "$x"; say "$(one a "$a" "$at")" "$(one b "$b" "$bt")" "$(one lint fail 7)"; settle "$T"; done
eq "a re-run whose checks fail one by one, beside one that stayed failed, is one more" "$(said)" "$N failure"
say "$(one a pass 10)" "$(one b pass 10 | jq -c '.bucket = "pending" | .state = "STARTUP_FAILURE"')"; check "a startup failure is final" eval '[ "$(said)" = "$N failure failure" ]'
fresh; status() { prs "$(pr 12 feature/issue-7 ".statusCheckRollup = [{context: \"jenkins\", state: \"$1\", startedAt: \"$2\"}]")"; }
status FAILURE 1; start --poll 0.2; until_ eval '[ "$(said)" = failure ]'; status FAILURE 2
check "a commit status that fails again is signalled, though it has no completion time" eval '[ "$(said)" = "failure failure" ]'
prs "$(pr 12 feature/issue-7 '.statusCheckRollup = [range(100) | {name: "t\(.)", status: "COMPLETED", conclusion: "SUCCESS"}]')"
N=$(grep -c '^checks 12' "$CTL/log"); until_ asked $((N + 4)) && ok "a list that may be cut is never trusted to be unchanged" || bad "a list that may be cut is never trusted"

echo "── settings"
fresh; config '{"issueSource": "github", "manager": {"eventWatch": true, "events": ["com.github.pull_request.head.changed.v1", "nope", 3]}}'
start --poll 0.2; check "manager.events selects the types" grep -q "^listen 12 [0-9]* com.github.pull_request.head.changed.v1$" "$CTL/log"
eq "an unknown one is noted" "$(grep -c 'manager.events: ignored nope, 3;' "$ERR")" 1
prs "$(pr 12 feature/issue-7 "$(checks SUCCESS 2026-01-01T00:00:01Z) | .headRefOid = \"ccc\"")"
check "a selected change is signalled" has "github|pr-12|head-changed|ccc (issue #7)"
eq "and no other" "$(signals | wc -l | tr -d ' ')" 1
for bad in '[[[' '{"12": {"head": "aaa", "checks": "failure x"}}' '{"12": {"head": "aaa", "checks": {"runs": {"a": 1}}}}'; do
  stop_src; echo "$bad" > "$INBOX.prs"; start --poll 0.2; check "a bad state file does not stop it: $bad" listening 12
done

echo "── no listener outlives the script"
config "$ON"
for how in "stdin closing" TERM KILL; do
  stop_src; start --poll 0.3; until_ listening 12; L=$(pid_of 12)
  case "$how" in "stdin closing") exec 8>&- ;; *) kill -"$how" "$SRC_PID" ;; esac
  check "$how ends the script" dead "$SRC_PID"
  check "$how ends its listener" dead "$L"
  wait "$SRC_PID" 2>/dev/null; SRC_PID=""
done

echo "── under the real watch"
fresh; prs "$(pr 12 feature/issue-7 "$(checks SUCCESS 2026-01-01T00:00:01Z)")"; : > "$CTL/log"
(cd "$R" && exec bash "$SCRIPTS/manager-watch.sh" --poll 0.05 > "$TMP/out" 2> "$ERR") & SRC_PID=$!
check "a PR event reaches the manager as a wake" grep -q "^MANAGER_WAKE pr-12 checks success (issue #7)$" "$TMP/out"
until_ listening 12; L=$(pid_of 12); kill -9 "$SRC_PID"; wait "$SRC_PID" 2>/dev/null; SRC_PID=""
check "a watch killed outright leaves no listener" dead "$L"
eq "the stub saw no other gh call" "$(grep -c '^unexpected' "$CTL/log")" 0

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
