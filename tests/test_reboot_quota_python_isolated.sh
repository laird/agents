#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_reboot_quota_python_isolated.sh — the reboot, quota and restart
# scripts run their inline Python with `python3 -I` (#677, sub-task of #670).
#
# `python3 -c` and `python3 -` put the working directory first on the import path,
# so a json.py in the repository being worked on would run in place of the standard
# library one. Everything here runs from a directory holding such stand-ins; one that
# is imported leaves a line in $LOADED and fails the import.
#
# Scripts that act on the host when run are not run: fn() takes one function out of
# the script, so the shipped text is what executes. Not covered here: the programs in
# quota-failover.sh and restart-worker.sh that need a live pane (their own tests run them).

set -uo pipefail

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" TMPDIR="$TMP" XDG_STATE_HOME="$TMP/state"
unset XDG_CONFIG_HOME CODEX_HOME CLAUDE_CONFIG_DIR AUTOCODER_AGENT_PREFERENCE PI_CODING_AGENT_DIR
mkdir -p "$HOME" "$TMP/repo"
LOADED="$TMP/loaded"
: > "$LOADED"

assert_eq() {
  if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS + 1))
  else echo "FAIL: $1 — want '$2', got '$3'"; FAIL=$((FAIL + 1)); fi
}
fn() {  # fn <script> <function>: the function's text, or a failing stub when it is gone
  local text
  text=$(sed -n "/^$2() {/,/^}/p" "$SCRIPT_DIR/$1")
  if [ -n "$text" ]; then printf '%s\n' "$text"; else echo "$2() { echo 'no $2 in $1'; return 99; }"; fi
}

cd "$TMP/repo" || exit 1
git init -q
echo '{"agentPreference": ["codex", "claude"]}' > .autocoder.json
for m in json socket glob calendar datetime zoneinfo tempfile subprocess shutil signal hashlib re; do
  printf 'open("%s", "a").write("%s\\n")\nraise ImportError("stand-in %s.py was imported")\n' \
    "$LOADED" "$m" "$m" > "$m.py"
done

# The stand-ins do shadow the standard library without -I; otherwise nothing below means anything.
python3 -c 'import json' 2>/dev/null
assert_eq "control: plain python3 -c imports the stand-in" "1" "$(grep -cx json "$LOADED")"
: > "$LOADED"

# ── quota-failover-lib.sh, quota-failover.sh, quota-status.sh ───────────────
export QUOTA_FAILOVER_STATE_DIR="$TMP/quota"
quota() { ( source "$SCRIPT_DIR/quota-failover-lib.sh"; QUOTA_REPO="$TMP/repo"; "$@" ) 2>/dev/null; }
assert_eq "quota_preference" "codex claude" "$(quota quota_preference | xargs)"
until=$(( $(date +%s) + 3600 ))
quota quota_state_set exhausted claude "$until" "resets soon"
assert_eq "quota_state_set, then quota_state_get" "$until" "$(quota quota_state_get until claude)"
assert_eq "quota_exhausted_on_host" "claude $until" "$(quota quota_exhausted_on_host)"
assert_eq "quota_probe_run" "hello" "$(quota quota_probe_run 10 echo hello)"
quota quota_py exhausted claude 'Usage limit reached · limit resets Nov 27, 12am (America/New_York)'
assert_eq "quota_py knows a quota banner" "0" "$?"
mkdir -p .pi; echo '{"defaultProvider": "acme"}' > .pi/settings.json
assert_eq "quota_pi_auth_target" "--provider acme" "$(quota quota_pi_auth_target | xargs)"
assert_eq "quota-status.sh --json" "object" \
  "$(bash "$SCRIPT_DIR/quota-status.sh" --json --no-probe --repo "$TMP/repo" 2>/dev/null | jq -r type 2>/dev/null)"

assert_eq "load_herdr_map" "w1:p1 claude idle" "$(
  AUTOCODER_MUX_TIMEOUT_SECONDS=5; herdr() { :; }
  run_with_timeout() { echo '{"result":{"agents":[{"pane_id":"w1:p1","agent":"claude","agent_status":"idle"}]}}'; }
  eval "$(fn quota-failover.sh load_herdr_map)"
  load_herdr_map 2>/dev/null; echo "$HERDR_MAP" | xargs)"

# ── reboot-recover.sh, reboot-lib.sh ────────────────────────────────────────
mkdir -p .autocoder/swarm
echo '{"agent":"codex","state":"paused","manager":{"herdrPane":"w3:p1"}}' > .autocoder/swarm/s.json
recover() {
  ( for f in swarm_paused manifest_agent manifest_manager_workspaces; do eval "$(fn reboot-recover.sh "$f")"; done
    "$@" ) 2>/dev/null
}
recover swarm_paused "$PWD"; assert_eq "swarm_paused" "0" "$?"
assert_eq "manifest_agent" "codex" "$(recover manifest_agent "$PWD")"
assert_eq "manifest_manager_workspaces" "w3" "$(recover manifest_manager_workspaces "$PWD")"

T="$TMP"   # where fake-herdr-socket.sh puts its socket
source "$SCRIPT_DIR/../../../tests/lib/fake-herdr-socket.sh"
trap 'herdr_socket_stop; rm -rf "$TMP"' EXIT
# The listener is itself Python, so it starts outside the directory of stand-ins.
cd "$TMP" && herdr_socket_start; cd "$TMP/repo" || exit 1
assert_eq "herdr_socket finds the listener" "$HERDR_SOCKET_PATH" "$(
  eval "$(fn reboot-lib.sh herdr_socket_candidates; fn reboot-lib.sh herdr_socket)"
  herdr_socket 2>/dev/null)"

# ── idle-sentinel.sh ────────────────────────────────────────────────────────
# .agent/scripts/idle-sentinel.sh is synced by hand, not by the packager, so it is checked too.
sentinel() {  # sentinel <script> <function> [args...]
  ( DRY_RUN=false AC_DIR="$TMP/ac" STATE_FILE="$TMP/ac/state.json" src="$1"; shift
    for f in state_get state_merge sha256_of json_issue_numbers iso_to_epoch; do eval "$(fn "$src" "$f")"; done
    "$@" ) 2>/dev/null
}
for s in idle-sentinel.sh ../../../.agent/scripts/idle-sentinel.sh; do
  rm -rf "$TMP/ac"
  sentinel "$s" state_merge '{"a": {"b": 5}}'
  assert_eq "$s: state_merge, then state_get" "5" "$(sentinel "$s" state_get a.b)"
  assert_eq "$s: sha256_of" "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" "$(sentinel "$s" sha256_of abc)"
  assert_eq "$s: json_issue_numbers" "7" "$(echo '[{"number":7,"state":"open","labels":[]}]' | sentinel "$s" json_issue_numbers '' | xargs)"
  assert_eq "$s: iso_to_epoch" "0" "$(sentinel "$s" iso_to_epoch 1970-01-01T00:00:00Z)"
done

# ── worker-auth-watchdog.sh ─────────────────────────────────────────────────
assert_eq "list_agent_panes" "w1:p1 idle" "$(
  AUTOCODER_MUX_TIMEOUT_SECONDS=5
  run_with_timeout() { echo '{"result":{"agents":[{"pane_id":"w1:p1","agent_status":"idle"}]}}'; }
  eval "$(fn worker-auth-watchdog.sh list_agent_panes)"
  list_agent_panes 2>/dev/null)"

# ── ctl-resume.sh ───────────────────────────────────────────────────────────
echo '{"workers":[{"number":1,"worktree":"/w"}]}' > "$TMP/manifest.json"
( now_utc_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
  eval "$(fn ctl-resume.sh _ctlr_set_worker_unlocked)"
  _ctlr_set_worker_unlocked "$TMP/manifest.json" 1 pane_id w1:p9 ) >/dev/null 2>&1
assert_eq "ctl-resume records a worker's pane" "w1:p9" "$(jq -r '.workers[0].pane_id' "$TMP/manifest.json")"

# ── compact-request.sh ──────────────────────────────────────────────────────
export CLAUDE_CODE_SESSION_ID=sess-a AUTOCODER_CLAUDE_PROJECTS_DIR="$TMP/projects"
mkdir -p "$TMP/projects/p"
bash "$SCRIPT_DIR/compact-request.sh" request why >/dev/null
echo '{"subtype":"compact_boundary","timestamp":"2099-01-01T00:00:00Z"}' > "$TMP/projects/p/sess-a.jsonl"
bash "$SCRIPT_DIR/compact-request.sh" pending >/dev/null 2>&1
assert_eq "compact-request.sh sees the compaction" "1" "$?"

assert_eq "no stand-in was imported" "" "$(sort -u "$LOADED" | xargs)"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
