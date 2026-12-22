#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_auth_watchdog.sh — pins worker-auth-watchdog.sh behaviour.
#
# The pane fixtures are the real screens from a 2026-09-27 fleet outage, when
# the host's gcloud ADC expired (invalid_rapt) and every Vertex-backed worker
# stalled: some on a failed turn, some on a failed auto-compaction.
#
# herdr is stubbed: `agent list` returns $HERDR_STUB_AGENTS, `pane read <id>`
# returns $HERDR_STUB_PANES/<id>, and every argv line is recorded so the tests
# can assert exactly what would have been typed into which pane.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-auth-watchdog.sh"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_contains() {
  if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1 — '$2' not in: $3"; fi
}
assert_not_contains() {
  if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1 — unexpected '$2' in: $3"; else pass "$1"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/panes"

cat > "$T/bin/herdr" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$HERDR_ARGV_CAPTURE"
case "$1 $2" in
  "agent list") cat "$HERDR_STUB_AGENTS" ;;
  "pane read")  cat "$HERDR_STUB_PANES/${3//:/_}" ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$T/bin/herdr"

# ── Fixtures ─────────────────────────────────────────────────────────────────
CHROME='
────────────────────────────────────────
❯
────────────────────────────────────────
  ctx 39% of 1M | Sonnet 5 | repo example-repo | wt example-wt-2
  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents'

# Turn failed outright → needs a resume prompt.
cat > "$T/panes/wT_p1" <<EOF
✻ Running scheduled task (Sep 27 8:09pm)

❯ /autocoder:gate

● API Error: Could not load Google Cloud credentials · {"error":"invalid_grant","error_description":"reauth related error (invalid_rapt)"}. Check or refresh your Google Cloud credentials and try again.

✻ Brewed for 1s · done 8:09 PM
$CHROME
EOF

# Auto-compaction failed on the same error → needs /compact.
cat > "$T/panes/w12_p1" <<EOF
❯ /autocoder:gate
  ⎿  Prompt is too long · automatic compaction failed: API Error: Could not load Google Cloud credentials ·
     {"error":"invalid_grant","error_description":"reauth related error (invalid_rapt)"}. · /clear to start fresh
✻ Cooked for 2s · done 8:09 PM
$CHROME
EOF

# Error in an OLDER turn, then a successful turn → must be left alone.
cat > "$T/panes/w11_p1" <<EOF
❯ /autocoder:gate
● API Error: Could not load Google Cloud credentials · invalid_rapt
✻ Brewed for 1s · done 8:09 PM

❯ /autocoder:gate
  Ran 1 shell command
● IDLE_NO_WORK_AVAILABLE
✻ Churned for 9s · done 10:25 PM
$CHROME
EOF

# Healthy finished worker.
cat > "$T/panes/w13_p1" <<EOF
❯ continue
● #3172 landed and closed. This worker is fully retired.
✻ Brewed for 1m 13s · done 4:30 PM
$CHROME
EOF

# Assistant PROSE that quotes the signatures (the manager's own summary of this
# watchdog, which the first release nudged as if it had failed) → left alone.
cat > "$T/panes/wM_p1" <<EOF
❯ great can you automate detecting and recovering that error?
● Done. How it works:
  - Detection: flags a pane whose latest turn ended in a credential error
    (invalid_rapt, "Could not load Google Cloud credentials", and similar).
  - Even a quoted line like API Error: Could not load Google Cloud credentials
    mid-answer is not a failure, because the turn kept going after it.
  - Validation: 32 tests, full suite green.
  - Log: ~/.local/state/autocoder/auth-watchdog/watchdog.log
✻ Worked for 12m 3s · done 10:45 PM
$CHROME
EOF

# A final answer whose FIRST line names the error (wT's real triage summary).
cat > "$T/panes/wP_p1" <<EOF
❯ /autocoder:gate
  Ran 2 shell commands
● Triaged #3184 (P1, root-cause Vertex invalid_rapt credential-rebuild failure) and
  #3183 (P2, the downstream circuit-breaker cascade after "Could not load Google Cloud credentials").
✻ Brewed for 1m 5s · done 8:14 PM
$CHROME
EOF

# A fix-loop worker that must compact before its next issue asked for it (#373).
cat > "$T/panes/wC_p1" <<EOF
❯ /autocoder:gate
  Ran 2 shell commands
● GATE_CLAIM_RELEASED #372 COMPACT_REQUESTED

  Released #372; this worker must compact before it starts a new issue.
✻ Brewed for 40s · done 9:12 AM
$CHROME
EOF

# A later idle tick of the same worker, still waiting.
cat > "$T/panes/wD_p1" <<EOF
❯ /autocoder:gate
● COMPACT_REQUESTED
✻ Brewed for 3s · done 9:16 AM
$CHROME
EOF

# Prose that names the marker mid-line is not a request.
cat > "$T/panes/wE_p1" <<EOF
❯ what does the gate print now?
● It ends the turn with COMPACT_REQUESTED when the worker needs a compaction.
✻ Brewed for 3s · done 9:20 AM
$CHROME
EOF

# Tool output that quotes the marker on its own line (a cat of this test) is not a request.
cat > "$T/panes/wF_p1" <<EOF
❯ show me the fixture
● Bash(cat tests/test_worker_auth_watchdog.sh)
  ⎿  ● COMPACT_REQUESTED
     COMPACT_REQUESTED
✻ Brewed for 3s · done 9:22 AM
$CHROME
EOF

cp "$T/panes/wT_p1" "$T/panes/wZ_p1"    # same error, but still working
cp "$T/panes/wT_p1" "$T/panes/wW_p1"    # the pane running the watchdog

agents_json() { # agents_json "<pane>:<status>" ...
  local out='{"id":"cli:agent:list","result":{"agents":[' sep='' e
  for e in "$@"; do
    out+="$sep{\"agent\":\"claude\",\"pane_id\":\"${e%:*}\",\"agent_status\":\"${e##*:}\"}"
    sep=','
  done
  echo "$out],\"type\":\"agent_list\"}}"
}
agents_json wT:p1:done w12:p1:idle w11:p1:idle w13:p1:done wZ:p1:working wW:p1:done wM:p1:done wP:p1:done > "$T/agents.json"

run() { # run <probe-exit-code> <mode...>
  local probe="$1"; shift
  : > "$T/argv"
  PATH="$T/bin:$PATH" HERDR_ARGV_CAPTURE="$T/argv" HERDR_STUB_AGENTS="$T/agents.json" \
    HERDR_STUB_PANES="$T/panes" HERDR_PANE_ID="wW:p1" AUTH_WATCHDOG_STATE_DIR="$T/state" \
    AUTH_WATCHDOG_PROBE_CMD="exit $probe" AUTOCODER_MUX_SUBMIT_DELAY=0 \
    bash "$SCRIPT" "$@" 2>&1
}
sends() { grep -E '^pane send-text' "$T/argv" || true; }

# ── Credentials still invalid: notify once, nudge nothing ────────────────────
OUT=$(run 1 --once)
assert_contains "invalid creds: reports the stall" "STALLED 2 worker(s)" "$OUT"
assert_contains "invalid creds: notifies the human" "notification show" "$(cat "$T/argv")"
assert_contains "invalid creds: notification names the reauth command" "gcloud auth application-default login" "$(cat "$T/argv")"
[ -z "$(sends)" ] && pass "invalid creds: zero sends" || fail "invalid creds: zero sends — $(sends)"

OUT=$(run 1 --once)
assert_not_contains "invalid creds: second tick does not re-notify" "notification show" "$(cat "$T/argv")"

# ── Credentials valid: resume + compact the right panes, only them ───────────
OUT=$(run 0 --once)
S=$(sends)
assert_contains "failed turn gets the resume prompt" "pane send-text wT:p1 Your last turn failed" "$S"
assert_contains "failed compaction gets /compact" "pane send-text w12:p1 /compact" "$S"
assert_contains "each send is submitted with a separate enter" "pane send-keys wT:p1 enter" "$(cat "$T/argv")"
assert_not_contains "error in an older turn is ignored" "w11:p1" "$S"
assert_not_contains "healthy worker is ignored" "w13:p1" "$S"
assert_not_contains "prose quoting the error is not a failure" "wM:p1" "$S"
assert_not_contains "an answer that names the error is not a failure" "wP:p1" "$S"
assert_not_contains "working pane is ignored" "wZ:p1" "$S"
assert_not_contains "the watchdog never nudges its own pane" "wW:p1" "$S"
[ ! -f "$T/state/outage" ] && pass "recovery clears the outage flag" || fail "recovery clears the outage flag"

# ── Cooldown: an unchanged stall is not re-nudged ────────────────────────────
OUT=$(run 0 --once)
[ -z "$(sends)" ] && pass "cooldown suppresses a repeat nudge" || fail "cooldown suppresses a repeat nudge — $(sends)"
assert_contains "cooldown skip is logged" "SKIP wT:p1" "$OUT"

OUT=$(AUTH_WATCHDOG_COOLDOWN=0 run 0 --once)
assert_contains "expired cooldown nudges again" "pane send-text wT:p1" "$(sends)"

# ── A fresh outage after recovery notifies again ─────────────────────────────
rm -rf "$T/state"
run 1 --once >/dev/null
run 0 --once >/dev/null
OUT=$(run 1 --once)
assert_contains "a new outage after recovery re-notifies" "notification show" "$(cat "$T/argv")"

# ── Dry run: reports, but writes and sends nothing ───────────────────────────
rm -rf "$T/state"
OUT=$(run 0 --dry-run)
assert_contains "dry-run reports the resume it would send" "DRY-RUN would send wT:p1" "$OUT"
assert_contains "dry-run reports the compact it would send" "DRY-RUN would send w12:p1: /compact" "$OUT"
[ -z "$(sends)" ] && pass "dry-run sends nothing" || fail "dry-run sends nothing — $(sends)"
[ ! -e "$T/state" ] && pass "dry-run writes no state" || fail "dry-run writes no state"

# ── No stall: quiet OK, probe never needed ───────────────────────────────────
agents_json w11:p1:idle w13:p1:done > "$T/agents.json"
OUT=$(run 1 --once)
assert_contains "no stall reports OK" "OK no worker stalled" "$OUT"
assert_not_contains "no stall never notifies, even with bad creds" "notification show" "$(cat "$T/argv")"

# ── A worker that asked for /compact gets it, whatever the credentials say (#373) ──
rm -rf "$T/state"
agents_json wC:p1:idle wD:p1:done wE:p1:idle wF:p1:idle w13:p1:done > "$T/agents.json"
OUT=$(run 1 --once)
S=$(sends)
assert_contains "a released claim with COMPACT_REQUESTED gets /compact" "pane send-text wC:p1 /compact" "$S"
assert_contains "a bare COMPACT_REQUESTED tick gets /compact" "pane send-text wD:p1 /compact" "$S"
assert_contains "the send is submitted" "pane send-keys wC:p1 enter" "$(cat "$T/argv")"
assert_not_contains "prose naming the marker is not a request" "wE:p1" "$S"
assert_not_contains "tool output quoting the marker is not a request" "wF:p1" "$S"
assert_not_contains "a requested compact needs no credential alarm" "notification show" "$(cat "$T/argv")"
assert_contains "the send is logged" "COMPACTED wC:p1" "$OUT"
OUT=$(run 1 --once)
[ -z "$(sends)" ] && pass "a requested compact honours the cooldown" || fail "a requested compact honours the cooldown — $(sends)"
rm -rf "$T/state"
OUT=$(run 1 --dry-run)
assert_contains "dry-run reports the requested compact" "DRY-RUN would send wC:p1: /compact" "$OUT"
[ -z "$(sends)" ] && pass "dry-run sends no requested compact" || fail "dry-run sends no requested compact — $(sends)"

# ── herdr unreachable fails loudly ───────────────────────────────────────────
rm -f "$T/agents.json"
if OUT=$(run 0 --once); then fail "unreachable herdr exits non-zero"; else pass "unreachable herdr exits non-zero"; fi
assert_contains "unreachable herdr is named" "herdr unreachable" "$OUT"

# ── Worker heartbeats (#687) ─────────────────────────────────────────────────
# Written through the library, owned by a throwaway sleep. AUTOCODER_OWNER_PID makes a heartbeat headless; an
# interactive one is the same file with its mode rewritten.
LIB="$ROOT/plugins/autocoder/scripts/worker-heartbeat-lib.sh"
sleep 300 & OWNER=$!
trap 'kill "$OWNER" 2>/dev/null; rm -rf "$T"' EXIT
beat() { # beat <dir> <mode> <herdr pane or -> <state> [key=value ...]
  local dir="$1" mode="$2" pane="$3" f; shift 3
  local at=(HERDR_PANE_ID=)
  [ "$pane" = - ] || at=(HERDR_PANE_ID="$pane")
  mkdir -p "$dir"
  ( cd "$dir" && env -u TMUX_PANE -u CMUX_WORKSPACE_ID "${at[@]}" AUTOCODER_OWNER_PID="$OWNER" \
      bash -c 'source "$1"; shift; heartbeat_write "$@"' _ "$LIB" "$@" )
  [ "$mode" = interactive ] || return 0
  f=$(cd "$dir" && bash -c 'source "$1"; heartbeat_path' _ "$LIB")
  python3 -I -c 'import json, sys; h = json.load(open(sys.argv[1])); h["mode"] = "interactive"
json.dump(h, open(sys.argv[1], "w"))' "$f"
}

unbeat() { # unbeat <dir>: drop its heartbeat file, then the directory
  rm -f "$(cd "$1" && bash -c 'source "$1"; heartbeat_path' _ "$LIB")"; rm -rf "$1"
}

rm -rf "$T/state"
beat "$T/wt-headless" headless - auth_error issue=42
OUT=$(run 1 --once); RC=$?
[ "$RC" -eq 0 ] && pass "herdr down: a tick with a headless heartbeat completes" || fail "herdr down: tick exit $RC — $OUT"
assert_contains "herdr down: the headless auth_error is reported" "HEADLESS $T/wt-headless (#42) in auth_error" "$OUT"
assert_contains "herdr down: it counts as a stalled worker" "STALLED 1 worker(s)" "$OUT"
assert_contains "herdr down: the human is notified" "notification show" "$(cat "$T/argv")"

unbeat "$T/wt-headless"
beat "$T/wt-headless" headless - working issue=42
OUT=$(run 1 --once); RC=$?
[ "$RC" -eq 0 ] && pass "herdr down: a headless working heartbeat still completes a tick" || fail "herdr down, headless working: exit $RC — $OUT"
assert_contains "herdr down: the tick says no pane was scraped" "no pane was scraped" "$OUT"
unbeat "$T/wt-headless"
beat "$T/wt-interactive" interactive - working issue=43
if OUT=$(run 0 --once); then fail "herdr down with only an interactive heartbeat still fails — $OUT"; else pass "herdr down with only an interactive heartbeat still fails"; fi
assert_contains "and names herdr" "herdr unreachable" "$OUT"
unbeat "$T/wt-interactive"

rm -rf "$T/state"
agents_json wT:p1:done w13:p1:done > "$T/agents.json"
beat "$T/wt-headless" headless wT:p1 auth_error issue=42
OUT=$(run 1 --once)
assert_contains "headless auth_error on a stalled pane counts once" "STALLED 1 worker(s)" "$OUT"
assert_contains "headless auth_error raises the outage notification" "notification show" "$(cat "$T/argv")"
OUT=$(run 1 --once)
assert_not_contains "headless auth_error notifies once per outage" "notification show" "$(cat "$T/argv")"
OUT=$(run 0 --once)
[ -z "$(sends)" ] && pass "a headless worker's pane is never typed at" || fail "a headless worker's pane is never typed at — $(sends)"
assert_contains "valid credentials: the headless worker is left to its loop" "its worker loop retries on its own" "$OUT"

beat "$T/wt-headless" headless wT:p1 working issue=42
OUT=$(run 0 --once)
[ -z "$(sends)" ] && pass "a headless working pane is not scraped" || fail "a headless working pane is not scraped — $(sends)"
assert_contains "a headless working pane is not a stall" "OK no worker stalled" "$OUT"

rm -rf "$T/state"; unbeat "$T/wt-headless"
beat "$T/wt-interactive" interactive wT:p1 working issue=43
OUT=$(run 0 --once)
assert_contains "an interactive pane saying working is still scraped and nudged" "pane send-text wT:p1 Your last turn failed" "$(sends)"
rm -rf "$T/state"; unbeat "$T/wt-interactive"

# ── --ensure installs one cron entry, idempotently ───────────────────────────
mkdir -p "$T/home"
# A cron daemon is "running", so --ensure picks crontab even when this host's
# systemd user manager would otherwise win.
cat > "$T/bin/pgrep" <<'STUB'
#!/bin/bash
if [ "${1:-}" = -x ] && { [ "${2:-}" = cron ] || [ "${2:-}" = crond ]; }; then exit 0; fi
exit 1
STUB
chmod +x "$T/bin/pgrep"
export HOME="$T/home"
cat > "$T/bin/crontab" <<'STUB'
#!/bin/bash
if [ "${1:-}" = "-l" ]; then cat "$CRONTAB_FILE" 2>/dev/null || exit 1
elif [ "${1:-}" = "-" ]; then cat > "$CRONTAB_FILE.new" && mv "$CRONTAB_FILE.new" "$CRONTAB_FILE"; fi
STUB
chmod +x "$T/bin/crontab"
export CRONTAB_FILE="$T/crontab"
echo "0 3 * * * existing-job" > "$CRONTAB_FILE"
OUT=$(run 0 --ensure)
assert_contains "ensure installs the entry" "installed cron entry" "$OUT"
OUT=$(run 0 --ensure)
assert_contains "ensure is idempotent" "already installed" "$OUT"
[ "$(grep -c 'autocoder-worker-auth-watchdog' "$CRONTAB_FILE")" = 1 ] \
  && pass "exactly one watchdog cron line" || fail "exactly one watchdog cron line — $(cat "$CRONTAB_FILE")"
assert_contains "existing cron jobs are preserved" "existing-job" "$(cat "$CRONTAB_FILE")"
assert_contains "cron line runs --once" "--once" "$(cat "$CRONTAB_FILE")"

# ── Usage errors ─────────────────────────────────────────────────────────────
if bash "$SCRIPT" --bogus >/dev/null 2>&1; then fail "unknown flag exits non-zero"; else pass "unknown flag exits non-zero"; fi
if bash "$SCRIPT" >/dev/null 2>&1; then fail "no mode exits non-zero"; else pass "no mode exits non-zero"; fi

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
