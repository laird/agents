#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
source "$(dirname "${BASH_SOURCE[0]}")/lib/file-time.sh"  # #694: touch_at / touch_ago, portable file times
# quota-status.sh / `autocoder-ctl quota`: how much each agent provider has left,
# from what each one exposes (Claude's status line snapshot, Codex session logs,
# quota failover's recorded exhaustion), and which provider new work
# should start on. Plus statusline.sh saving Claude's windows.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
command -v jq >/dev/null || { echo "SKIP: jq required"; exit 0; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
NOW=1800000000
BIN="$TMP/bin"; mkdir -p "$BIN"
for a in claude codex; do printf '#!/bin/sh\nexit 0\n' > "$BIN/$a"; chmod +x "$BIN/$a"; done
# grok 1.0: `models` says whether it is logged in; any words that are no command are a
# prompt, and it runs an agent turn on them (#669).
cat > "$BIN/grok" <<EOF
#!/bin/sh
[ "\$*" = models ] || { echo "\$*" >> "$TMP/grok-turns"; echo "I'll check authentication status"; exit 0; }
cat >/dev/null
echo "You are logged in with grok.com."
EOF
chmod +x "$BIN/grok"
REPO="$TMP/repo"; mkdir -p "$REPO"
CODEX="$TMP/codex"; QDIR="$TMP/quota"; FDIR="$TMP/failover"
mkdir -p "$CODEX/sessions/2026/11/28" "$QDIR" "$FDIR"

iso() { jq -rn --argjson t "$1" '$t | todate'; }
codex_log() {  # codex_log <5h used> <7d used> [5h resets_at] [seconds ago, default 60] [log name]
  # Codex stamps carry milliseconds. The log's mtime is the pinned clock's, as if just written.
  local at f="$CODEX/sessions/2026/11/28/rollout-${5:-a}.jsonl"; at=$(iso $((NOW - ${4:-60})))
  printf '{"timestamp":"'"${at%Z}.038Z"'","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":300,"resets_at":%s},"secondary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s},"credits":{"has_credits":false,"unlimited":false,"balance":"0"}}}}\n' \
    "$1" "${3:-$((NOW + 3600))}" "$2" $((NOW + 86400)) > "$f"
  touch_at "$NOW" "$f"
}
claude_snap() {  # claude_snap <5h used> <7d used> [5h resets_at]; seen a minute ago
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}},"observed_at":"2026-11-28T16:00:00Z","last_seen_at":"%s"}' \
    "$1" "${3:-$((NOW + 7200))}" "$2" $((NOW + 500000)) "$(iso $((NOW - 60)))" > "$QDIR/claude.json"
}
run() {  # run [env...] -> JSON
  env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" \
    CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" QUOTA_FAILOVER_STATE_DIR="$FDIR" \
    AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' AUTOCODER_QUOTA_AUTH_CODEX='exit 0' AUTOCODER_QUOTA_AUTH_GROK='exit 1' \
    "$@" bash "$SCRIPTS/quota-status.sh" --json --repo "$REPO"
}
field() { printf '%s' "$1" | jq -r "$2"; }
st() { field "$1" ".providers[] | select(.agent==\"$2\") | .status"; }

echo "── each provider's numbers ──"
codex_log 16 34; claude_snap 41 12
J=$(run)
check "codex 5h window read from its session log" "$(field "$J" '.providers[]|select(.agent=="codex")|.windows[0]|"\(.window) \(.used_percent|floor)"')" "5h 16"
check "codex 7d window read from its session log" "$(field "$J" '.providers[]|select(.agent=="codex")|.windows[1]|"\(.window) \(.used_percent|floor)"')" "7d 34"
check "claude windows read from the status line snapshot" "$(field "$J" '[.providers[]|select(.agent=="claude")|.windows[]|.used_percent|floor|tostring]|join(",")')" "41,12"
check "claude ok" "$(st "$J" claude)" ok
check "codex ok" "$(st "$J" codex)" ok
check "grok: a failed login probe is logged-out" "$(st "$J" grok)" logged-out
J=$(run AUTOCODER_QUOTA_AUTH_GROK=)
check "grok: logged in, with no usage to report" "$(st "$J" grok)" unknown
check "grok: checking it runs no agent turn" "$(cat "$TMP/grok-turns" 2>/dev/null)" ""
check "gemini not installed" "$(st "$J" gemini)" not-installed
check "best is the first in preference order with capacity" "$(field "$J" .best)" claude

echo "── low, full, rolled over ──"
claude_snap 91 20
J=$(run)
check "a window at 91% is low" "$(st "$J" claude)" low
check "best skips a low provider for one that is ok" "$(field "$J" .best)" codex
claude_snap 100 40
J=$(run)
check "a window at 100% is exhausted" "$(st "$J" claude)" exhausted
check "exhausted_until is that window's reset" "$(field "$J" '.providers[]|select(.agent=="claude")|.exhausted_until')" "$((NOW + 7200))"
claude_snap 100 40 $((NOW - 60))
J=$(run)
check "a full window whose reset has passed shows 0% and ok" "$(st "$J" claude)" ok
check "and says it rolled over" "$(field "$J" '.providers[]|select(.agent=="claude")|.windows[0].reset_since_observed')" true

echo "── a snapshot nobody has rendered lately is stale (#643) ──"
cw() { field "$1" ".providers[]|select(.agent==\"claude\")|$2"; }
stamp() {  # stamp <jq assignments>: rewrite the snapshot's stamps
  jq -c "$1" "$QDIR/claude.json" > "$QDIR/x" && mv "$QDIR/x" "$QDIR/claude.json"
}
claude_snap 41 12   # changed weeks ago, seen a minute ago
J=$(run)
check "an unchanged figure still being rendered is ok" "$(st "$J" claude)" ok
check "and not stale, with its age" "$(cw "$J" '.windows[1]|"\(.stale) \(.age_seconds)"')" "false 60"
stamp ".last_seen_at=\"$(iso $((NOW - 3600)))\""
check "exactly at the limit is still fresh" "$(st "$(run)" claude)" ok
stamp ".last_seen_at=\"$(iso $((NOW - 3601)))\""
check "past the limit it is not" "$(st "$(run)" claude)" unknown
check "AUTOCODER_QUOTA_STALE_MINUTES moves the limit" "$(st "$(run AUTOCODER_QUOTA_STALE_MINUTES=120)" claude)" ok
stamp ".last_seen_at=\"$(iso $((NOW - 518400)))\""
J=$(run)
check "a figure last seen 6 days ago is unknown, not ok" "$(st "$J" claude)" unknown
check "its windows keep the old number, marked stale with the age" "$(cw "$J" '.windows[1]|"\(.used_percent|floor) \(.stale) \(.age_seconds)"')" "12 true 518400"
check "the note says so" "$(cw "$J" .note)" "STALE: usage last seen 6d0h ago"
stamp "del(.last_seen_at) | .observed_at=\"$(iso $((NOW - 518400)))\""
check "a snapshot without last_seen_at is judged by observed_at" "$(st "$(run)" claude)" unknown
stamp '.last_seen_at="garbage"'
J=$(run)
check "an unreadable stamp is stale, of unknown age" "$(st "$J" claude) $(cw "$J" '.windows[0]|"\(.stale) \(.age_seconds)"')" "unknown true null"
stamp ".last_seen_at=\"$(iso $((NOW + 86400)))\""
check "a stamp from the future is stale too" "$(st "$(run)" claude)" unknown
claude_snap 41 91; stamp ".last_seen_at=\"$(iso $((NOW - 90000)))\""
check "a stale window at 91% is still low: usage only rises" "$(st "$(run)" claude)" low
claude_snap 41 100; stamp ".last_seen_at=\"$(iso $((NOW - 90000)))\""
check "a stale window at 100% is still exhausted" "$(st "$(run)" claude)" exhausted
claude_snap 100 40 $((NOW - 60)); stamp ".last_seen_at=\"$(iso $((NOW - 90000)))\""
J=$(run)
check "a stale window past its reset still shows as reset" "$(cw "$J" '.windows[0]|"\(.used_percent) \(.reset_since_observed)"' | sed 's/^0\.0 /0 /')" "0 true"
check "but the provider is not ok on it" "$(st "$J" claude)" unknown

echo "── an old Codex reading is stale too (#644) ──"
cx() { field "$1" ".providers[]|select(.agent==\"codex\")|$2"; }
claude_snap 41 12
codex_log 16 34
J=$(run)
check "a fresh codex figure shows its age, read from a millisecond stamp" "$(cx "$J" '"\(.status) \(.note) \(.windows[1].stale) \(.windows[1].age_seconds)"')" "ok usage seen 1m ago false 60"
codex_log 16 34 "" 3600
check "codex exactly at the limit is still ok" "$(st "$(run)" codex)" ok
codex_log 16 34 "" 3601
check "past the limit it is not" "$(st "$(run)" codex)" unknown
check "AUTOCODER_QUOTA_STALE_MINUTES moves codex's limit too" "$(st "$(run AUTOCODER_QUOTA_STALE_MINUTES=120)" codex)" ok
codex_log 16 34 $((NOW - 600000)) 691200
J=$(run AUTOCODER_AGENT_PREFERENCE=codex,claude)
check "an 8-day-old codex figure is unknown, with its age" "$(cx "$J" '"\(.status) \(.note)"')" "unknown STALE: usage last seen 8d0h ago"
check "and keeps the old number" "$(cx "$J" '.windows[1]|"\(.used_percent|floor) \(.stale)"')" "34 true"
check "a stale codex can still be best: idle is not full" "$(field "$J" .best)" codex
codex_log 16 91 "" 90000
check "a stale codex window at 91% is still low" "$(st "$(run)" codex)" low
codex_log 16 100 "" 90000
check "a stale codex window at 100% is still exhausted" "$(st "$(run)" codex)" exhausted
codex_log 20 35 "" 600 b; touch_at "$((NOW - 5))" "$CODEX/sessions/2026/11/28/rollout-b.jsonl"
check "the newest reading wins over the last log touched" "$(cx "$(run)" '.windows[0]|"\(.used_percent|floor) \(.age_seconds)"')" "20 600"
codex_log 100 35 "" 31
printf '{"timestamp":"%s","payload":{"rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}\n{"timestamp":"2026","payload":{"rate_limits"\n' \
  "$(iso $((NOW - 30)))" >> "$CODEX/sessions/2026/11/28/rollout-a.jsonl"
touch_at "$NOW" "$CODEX/sessions/2026/11/28/rollout-a.jsonl"
check "a reading with null windows does not hide the one before it, or let an older log win" "$(cx "$(run)" '"\(.status) \(.windows[0].age_seconds)"')" "exhausted 31"
printf '{"rate_limits":%s' "$(head -c 200000 /dev/zero | tr '\0' '[')" >> "$CODEX/sessions/2026/11/28/rollout-a.jsonl"
touch_at "$NOW" "$CODEX/sessions/2026/11/28/rollout-a.jsonl"
check "nor does a half-written or absurdly nested line" "$(st "$(run)" codex)" exhausted
rm -f "$CODEX/sessions/2026/11/28/rollout-b.jsonl"

echo "── a file of the wrong shape costs only its own provider (#644) ──"
codex_log 16 34
for junk in '[]' '"x"' '7' 'null' '{"rate_limits":"x"}' '{"rate_limits":[1]}' '{"rate_limits":{"five_hour":"x","seven_day":[3]}}' \
    '{"rate_limits":{"five_hour":{"used_percentage":{}}}}' '{"rate_limits":{"five_hour":{"used_percentage":NaN}}}'; do
  printf '%s' "$junk" > "$QDIR/claude.json"
  J=$(run)
  check "claude unknown, codex still read: $junk" "$(st "$J" claude) $(st "$J" codex)" "unknown ok"
done
printf '{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":Infinity}},"last_seen_at":[]}' > "$QDIR/claude.json"
J=$(run)
check "a bad reset time or stamp does not crash it" "$(st "$J" claude) $(st "$J" codex)" "unknown ok"
claude_snap 41 12
L="$CODEX/sessions/2026/11/28/rollout-a.jsonl"
for junk in '["rate_limits"]' '{"payload":["rate_limits"]}' '{"payload":{"rate_limits":"x"}}' '{"payload":{"rate_limits":{"primary":"x"}}}' \
    '{"payload":{"rate_limits":{"primary":{"used_percent":[1],"window_minutes":[]}}}}'; do
  printf '%s\n' "$junk" > "$L"
  J=$(run)
  check "codex unknown, claude still read: $junk" "$(st "$J" claude) $(st "$J" codex)" "ok unknown"
done
printf '{"timestamp":"%s","payload":{"rate_limits":{"primary":{"used_percent":5,"window_minutes":"x"},"credits":"x"}}}\n' "$(iso $((NOW - 60)))" > "$L"
T=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" \
  QUOTA_FAILOVER_STATE_DIR="$FDIR" AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' AUTOCODER_QUOTA_AUTH_CODEX='exit 0' \
  bash "$SCRIPTS/quota-status.sh" --repo "$REPO" 2>&1)
case "$T" in *"primary 5%"*"New work should start on: claude"*) ok "bad credits and window length still print the table";; *) bad "table: $T";; esac
codex_log 16 34
printf '{"current":["x"]}' > "$FDIR/bad-1.json"; printf '{"current":{"manager":["x"]}}' > "$FDIR/bad-2.json"
check "a failover state file of the wrong shape is skipped" "$(st "$(run)" claude)" ok
rm -f "$FDIR"/bad-*.json

echo "── recorded exhaustion, logins, unknowns ──"
claude_snap 10 10
printf '{"exhausted":{"codex":{"until":%s}},"current":{"manager":"codex","/w/wt-1":"claude","/w/wt-2":"claude"}}' $((NOW + 900)) > "$FDIR/other-1.json"
J=$(run)
check "exhaustion quota failover recorded in another repo counts" "$(st "$J" codex)" exhausted
check "panes recorded per agent across repos" "$(field "$J" '.providers[]|select(.agent=="claude")|.panes_recorded')" 2
rm -f "$FDIR/other-1.json"
J=$(run AUTOCODER_QUOTA_AUTH_CODEX='exit 1')
check "codex not logged in" "$(st "$J" codex)" logged-out
rm -f "$QDIR/claude.json"
J=$(run)
check "claude with no snapshot yet is unknown" "$(st "$J" claude)" unknown
check "unknown still counts as usable for best" "$(field "$J" .best)" claude
J=$(run AUTOCODER_AGENT_PREFERENCE=codex,claude)
check "agentPreference decides best" "$(field "$J" .best)" codex
J=$(run AUTOCODER_QUOTA_AUTH_CLAUDE='exit 1' AUTOCODER_QUOTA_AUTH_CODEX='exit 1')
check "nothing usable: best is null" "$(field "$J" .best)" null
# #630: the probe loop reads the provider list on stdin, so a grok that reads
# stdin must be given none, or it swallows every provider after it.
J=$(run AUTOCODER_AGENT_PREFERENCE=grok,codex AUTOCODER_QUOTA_AUTH_GROK=)
check "a grok that reads stdin does not swallow the next provider" "$(field "$J" '[.providers[]|select(.agent=="codex")|.logged_in|tostring]|join(",")')" true
J=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" QUOTA_FAILOVER_STATE_DIR="$FDIR" \
  bash "$SCRIPTS/quota-status.sh" --json --no-probe --repo "$REPO")
check "--no-probe leaves logged_in null" "$(field "$J" '.providers[]|select(.agent=="codex")|.logged_in')" null

echo "── the table ──"
codex_log 16 34; claude_snap 41 12
T=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" \
  QUOTA_FAILOVER_STATE_DIR="$FDIR" AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' AUTOCODER_QUOTA_AUTH_CODEX='exit 0' \
  bash "$SCRIPTS/quota-status.sh" --repo "$REPO")
case "$T" in *"codex"*"5h 16%"*"7d 34%"*) ok "table shows codex's windows";; *) bad "table: $T";; esac
case "$T" in *"New work should start on: claude"*) ok "table names where new work goes";; *) bad "table lacks the best line";; esac

case "$T" in *"claude "*"usage seen 1m ago"*"codex "*"usage seen 1m ago"*) ok "table shows each figure's age";; *) bad "table lacks the age: $T";; esac
stamp ".last_seen_at=\"$(iso $((NOW - 518400)))\""
T=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" \
  QUOTA_FAILOVER_STATE_DIR="$FDIR" AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' AUTOCODER_QUOTA_AUTH_CODEX='exit 0' \
  bash "$SCRIPTS/quota-status.sh" --repo "$REPO")
case "$T" in *"claude "*"unknown "*"STALE: usage last seen 6d0h ago"*) ok "table marks a stale figure";; *) bad "table hides staleness: $T";; esac
claude_snap 41 12

echo "── autocoder-ctl quota ──"
R=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" QUOTA_NOW_EPOCH="$NOW" CODEX_HOME="$CODEX" AUTOCODER_QUOTA_STATE_DIR="$QDIR" \
  QUOTA_FAILOVER_STATE_DIR="$FDIR" AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' AUTOCODER_QUOTA_AUTH_CODEX='exit 0' AUTOCODER_ISSUE_EVENTS="$TMP/events.jsonl" \
  bash "$SCRIPTS/autocoder-ctl.sh" quota --repo "$REPO")
check "ctl result is ok" "$(field "$R" .ok)" true
check "ctl action is quota" "$(field "$R" .action)" quota
check "ctl detail carries the providers" "$(field "$R" '.detail.best')" claude
[ ! -s "$TMP/events.jsonl" ] && ok "quota is read-only: no lifecycle event" || bad "quota wrote a lifecycle event"
R=$(env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" bash "$SCRIPTS/autocoder-ctl.sh" quota --bogus); rc=$?
check "an unknown argument is a usage error (exit 2)" "$rc" 2
bash "$SCRIPTS/autocoder-ctl.sh" help x | jq -e '.detail.verbs | index("quota")' >/dev/null \
  && ok "help lists the quota verb" || bad "help does not list quota"

echo "── statusline.sh saves Claude's windows ──"
SL="$TMP/sl"; mkdir -p "$SL"
export QUOTA_NOW_EPOCH=$NOW
in='{"rate_limits":{"five_hour":{"used_percentage":41.2,"resets_at":1800007200},"seven_day":{"used_percentage":12,"resets_at":1800500000}},"workspace":{"current_dir":"/"}}'
out=$(printf '%s' "$in" | AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh")
case "$out" in *"5h 41%"*"7d 12%"*) ok "status line still renders the windows";; *) bad "status line output: $out";; esac
check "snapshot saved" "$(jq -r '.rate_limits.five_hour.used_percentage' "$SL/claude.json")" 41.2
jq -e '.observed_at' "$SL/claude.json" >/dev/null && ok "snapshot carries observed_at" || bad "no observed_at"
rm -f "$SL/claude.json"
R5=$((NOW + 7200)); R7=$((NOW + 500000))
sl() {  # sl <seconds after NOW> <5h used> <5h resets_at> <7d used> [7d resets_at]: render, then show the snapshot
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}},"workspace":{"current_dir":"/"}}' \
    "$2" "$3" "$4" "${5:-$R7}" | QUOTA_NOW_EPOCH=$((NOW + $1)) AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" >/dev/null
  jq -r --argjson n "$NOW" '"\(.rate_limits.five_hour.used_percentage)/\(.rate_limits.seven_day.used_percentage) changed \((.observed_at|fromdate)-$n) seen \((.last_seen_at|fromdate)-$n)"' "$SL/claude.json"
}
check "a first render stamps both times" "$(sl 0 41 $R5 12)" "41/12 changed 0 seen 0"
check "an unchanged render within a minute writes nothing" "$(sl 59 41 $R5 12)" "41/12 changed 0 seen 0"
check "after a minute it refreshes only last_seen_at" "$(sl 60 41 $R5 12)" "41/12 changed 0 seen 60"
check "a higher figure replaces it" "$(sl 70 45 $R5 13)" "45/13 changed 70 seen 70"
check "a lower figure for the same window is an old reading: ignored, not a sighting" "$(sl 200 41 $R5 12)" "45/13 changed 70 seen 70"
check "so is one that is lower only in the 7d window" "$(sl 200 45 $R5 12)" "45/13 changed 70 seen 70"
check "a reset time seconds off is the same window" "$(sl 200 41 $((R5 + 5)) 12)" "45/13 changed 70 seen 70"
check "a reading from an earlier window is ignored, however full" "$(sl 200 99 $((R5 - 18000)) 12)" "45/13 changed 70 seen 70"
check "a new window replaces it, though lower" "$(sl 8000 2 $((R5 + 18000)) 14)" "2/14 changed 8000 seen 8000"
rm -f "$SL/claude.json"; sl 0 null null 14 >/dev/null   # an account that reports only the 7d window
check "just under a day unseen, an older reading is still ignored" "$(sl 86399 null null 5)" "null/14 changed 0 seen 0"
check "after a day unseen any reading is taken" "$(sl 86400 null null 5)" "null/5 changed 86400 seen 86400"
rm -f "$SL/claude.json"; sl 0 41 $R5 12 >/dev/null
check "identical JSON redrawn after its 5h window reset is not a sighting" "$(sl 490000 41 $R5 12)" "41/12 changed 0 seen 0"
rm -f "$SL/claude.json"; sl 0 41 $R5 12 >/dev/null
check "the same figure with a reset time seconds off only refreshes last_seen_at" "$(sl 90 41 $((R5 + 5)) 12)" "41/12 changed 0 seen 90"
one() {  # one <seconds after NOW>: render a reading with no 7d window
  printf '{"rate_limits":{"five_hour":{"used_percentage":41,"resets_at":%s}},"workspace":{"current_dir":"/"}}' "$R5" \
    | QUOTA_NOW_EPOCH=$((NOW + $1)) AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" >/dev/null
}
one 200
check "a reading that lacks a window still running does not drop it" "$(jq -r .rate_limits.seven_day.used_percentage "$SL/claude.json")" 12
rm -f "$SL/claude.json"
QUOTA_NOW_EPOCH=$((R5 + 1)) AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" <<<"$in" >/dev/null
[ ! -e "$SL/claude.json" ] && ok "with nothing saved, a reading past its reset is not saved as current" || bad "saved an expired reading"
for junk in '{"rate_limits":{"five_hour":"x"}}' '[]' '{"rate_limits":"x"}'; do
  printf '%s' "$junk" > "$SL/claude.json"
  check "a snapshot of the wrong shape is replaced: $junk" "$(sl 0 41 $R5 12)" "41/12 changed 0 seen 0"
done
head -c 300000 /dev/zero | tr '\0' x > "$SL/claude.json"
check "so is a huge one" "$(sl 0 41 $R5 12)" "41/12 changed 0 seen 0"
# jq 1.6 rejects a keyword as a variable name, and the error would be silent.
if grep -nE '\$(or|and|not|if|then|else|end|as|def|reduce|foreach|try|catch|import|include|label)\b' "$SCRIPTS/statusline.sh"; then
  bad "statusline.sh names a jq variable after a keyword"
else ok "no jq variable is named after a keyword"; fi
echo 'not json' > "$SL/claude.json"
check "a corrupt snapshot is replaced" "$(sl 0 41 $R5 12)" "41/12 changed 0 seen 0"
jq -c 'del(.last_seen_at)' "$SL/claude.json" > "$SL/x" && mv "$SL/x" "$SL/claude.json"
check "a snapshot from before last_seen_at gains it" "$(sl 100 41 $R5 12)" "41/12 changed 0 seen 100"
rm -f "$SL/claude.json"
printf '{"workspace":{"current_dir":"/"}}' | AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" >/dev/null
[ ! -e "$SL/claude.json" ] && ok "no rate_limits (API key, Vertex): nothing saved" || bad "saved a snapshot with no rate_limits"
printf '%s' "$in" | AUTOCODER_QUOTA_STATE_DIR="/proc/nonexistent/x" bash "$SCRIPTS/statusline.sh" >/dev/null; rc=$?
check "an unwritable state dir never breaks the status line" "$rc" 0

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
