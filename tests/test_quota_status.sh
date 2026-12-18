#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# quota-status.sh / `autocoder-ctl quota`: how much each agent provider has left,
# from what each one exposes (Claude's status line snapshot, Codex session logs,
# grok's 402, quota failover's recorded exhaustion), and which provider new work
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
# grok: logged out because its balance is spent, the way the real CLI says it.
printf '#!/bin/sh\necho "Error: API error (status 402 Payment Required): Grok Build usage balance exhausted"\nexit 1\n' > "$BIN/grok"
chmod +x "$BIN/grok"
REPO="$TMP/repo"; mkdir -p "$REPO"
CODEX="$TMP/codex"; QDIR="$TMP/quota"; FDIR="$TMP/failover"
mkdir -p "$CODEX/sessions/2026/11/28" "$QDIR" "$FDIR"

codex_log() {  # codex_log <5h used> <7d used> [5h resets_at]
  printf '{"timestamp":"2026-11-28T16:35:16Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":%s,"window_minutes":300,"resets_at":%s},"secondary":{"used_percent":%s,"window_minutes":10080,"resets_at":%s},"credits":{"has_credits":false,"unlimited":false,"balance":"0"}}}}\n' \
    "$1" "${3:-$((NOW + 3600))}" "$2" $((NOW + 86400)) > "$CODEX/sessions/2026/11/28/rollout-a.jsonl"
}
claude_snap() {  # claude_snap <5h used> <7d used> [5h resets_at]
  printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}},"observed_at":"2026-11-28T16:00:00Z"}' \
    "$1" "${3:-$((NOW + 7200))}" "$2" $((NOW + 500000)) > "$QDIR/claude.json"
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
check "grok: a 402 balance error is exhaustion, not a login" "$(st "$J" grok)" exhausted
check "grok says why" "$(field "$J" '.providers[]|select(.agent=="grok")|.note')" "balance exhausted"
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
cp "$BIN/grok" "$TMP/grok.orig"
printf '#!/bin/sh\ncat >/dev/null\necho "Error: usage balance exhausted"\nexit 1\n' > "$BIN/grok"
J=$(run AUTOCODER_AGENT_PREFERENCE=grok,codex)
check "a grok that reads stdin does not swallow the next provider" "$(field "$J" '[.providers[]|select(.agent=="codex")|.logged_in|tostring]|join(",")')" true
check "and its balance note is still read" "$(field "$J" '.providers[]|select(.agent=="grok")|.note')" "balance exhausted"
cp "$TMP/grok.orig" "$BIN/grok"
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
in='{"rate_limits":{"five_hour":{"used_percentage":41.2,"resets_at":1795900000},"seven_day":{"used_percentage":12,"resets_at":1796400000}},"workspace":{"current_dir":"/"}}'
out=$(printf '%s' "$in" | AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh")
case "$out" in *"5h 41%"*"7d 12%"*) ok "status line still renders the windows";; *) bad "status line output: $out";; esac
check "snapshot saved" "$(jq -r '.rate_limits.five_hour.used_percentage' "$SL/claude.json")" 41.2
jq -e '.observed_at' "$SL/claude.json" >/dev/null && ok "snapshot carries observed_at" || bad "no observed_at"
before=$(jq -r .observed_at "$SL/claude.json"); sleep 1
printf '%s' "$in" | AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" >/dev/null
check "an unchanged render does not rewrite it" "$(jq -r .observed_at "$SL/claude.json")" "$before"
rm -f "$SL/claude.json"
printf '{"workspace":{"current_dir":"/"}}' | AUTOCODER_QUOTA_STATE_DIR="$SL" bash "$SCRIPTS/statusline.sh" >/dev/null
[ ! -e "$SL/claude.json" ] && ok "no rate_limits (API key, Vertex): nothing saved" || bad "saved a snapshot with no rate_limits"
printf '%s' "$in" | AUTOCODER_QUOTA_STATE_DIR="/proc/nonexistent/x" bash "$SCRIPTS/statusline.sh" >/dev/null; rc=$?
check "an unwritable state dir never breaks the status line" "$rc" 0

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
