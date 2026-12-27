#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
source "$(dirname "${BASH_SOURCE[0]}")/lib/file-time.sh"  # #694: touch_at / touch_ago, portable file times
# tests/test_idle_sentinel.sh — formal suite for the idle-sentinel feature.
#
# Subject: plugins/autocoder/scripts/idle-sentinel.sh (spec:
# docs/specs/2026-09-16-idle-sentinel-design.md, Implementation plan item 7)
# plus the U2 lib/launcher changes it depends on (swarm-manifest-lib.sh
# identity fields, start-parallel-agents.sh --manager-only).
#
# Isolation rules (hard):
#   - everything runs in scratch dirs under mktemp -d;
#   - tmux uses a PRIVATE server via TMUX_TMPDIR (same pattern as
#     test_start_parallel_base_index.sh) — `tmux kill-server` in the trap
#     touches only that server, never the operator's;
#   - claude/gh are PATH shims; no real agent process is ever spawned;
#   - the sentinel is always run under `env -i` so no ambient AUTOCODER_* /
#     ISSUE_SOURCE / AUTOCODER_MANAGER value can leak in;
#   - --ensure runs ONLY against the temp-file-backed crontab fake in
#     $CRONSHIM (section 10); the default PATH shim for crontab fails loudly
#     so nothing can ever reach the real crontab.
#
# Linux-only paths (/proc scans) are the ones under test; the darwin ps -E
# fallbacks are exercised only by code review, as CI runs ubuntu.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
SENTINEL="$SCRIPTS/idle-sentinel.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# shellcheck source=../plugins/autocoder/scripts/swarm-manifest-lib.sh
source "$SCRIPTS/swarm-manifest-lib.sh"

if [ ! -d /proc/self ]; then
  echo "SKIP: this suite tests the Linux /proc identity paths"
  echo "Results: 0 passed, 0 failed"
  exit 0
fi

# tmux socket paths are capped near 100 chars: keep the root short.
TMP=$(mktemp -d /tmp/idsent.XXXXXX)
export TMUX_TMPDIR="$TMP/s"
FAKEHOME="$TMP/home"
SHIM="$TMP/shim"
mkdir -p "$TMUX_TMPDIR" "$FAKEHOME" "$SHIM"

CLEANUP_PIDS=()
cleanup() {
  tmux kill-server 2>/dev/null
  local p
  for p in "${CLEANUP_PIDS[@]}"; do
    kill "$p" 2>/dev/null
    pkill -P "$p" 2>/dev/null
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

# ── PATH shims ──────────────────────────────────────────────────────────────
CLAUDE_ENV_DIR="$TMP/claude-env"
mkdir -p "$CLAUDE_ENV_DIR"
# claude: enough of an agent for `command -v claude`, and for the real-wake
# test a long-lived process the marker scan can find. Prints nothing that
# matches the consent-dialog pattern. Also records its own AUTOCODER_MANAGER
# (keyed by pid), so a real (non-dry-run) wake can be checked for what the
# pane shell actually set, not just what --dry-run would have printed (#747).
cat > "$SHIM/claude" <<EOF
#!/bin/bash
printf '%s' "\$AUTOCODER_MANAGER" > "$CLAUDE_ENV_DIR/\$\$"
echo "stub claude accepted \${#} args"
sleep 120
EOF
# crontab: nothing in these tests may reach the real crontab; a shim that
# fails loudly turns an accidental --ensure-like call into a test failure.
cat > "$SHIM/crontab" <<'EOF'
#!/bin/bash
echo "TEST VIOLATION: crontab invoked" >&2
exit 97
EOF
# No user manager, no loginctl, no launchd (#275): --ensure now also installs
# the host boot trigger, and must never reach the real ones on this host.
for _b in systemctl loginctl launchctl; do printf '#!/bin/bash\nexit 1\n' > "$SHIM/$_b"; done
chmod +x "$SHIM/claude" "$SHIM/crontab" "$SHIM/systemctl" "$SHIM/loginctl" "$SHIM/launchctl"
BASEPATH="$SHIM:$PATH"

# gh shim, mode A: hard backend failure (issues-gh.sh maps any gh failure to
# its exit-3 backend-error contract).
GHFAIL="$TMP/shim-ghfail"
mkdir -p "$GHFAIL"
printf '#!/bin/bash\nexit 3\n' > "$GHFAIL/gh"
chmod +x "$GHFAIL/gh"

# gh shim, mode B: fixture-driven. Distinguishes the three sentinel probes and
# `gh issue view N --json updatedAt` by argv shape; fixtures live in $GH_FIXTURES.
GHFIX_BIN="$TMP/shim-ghfix"
mkdir -p "$GHFIX_BIN"
cat > "$GHFIX_BIN/gh" <<'EOF'
#!/bin/bash
prev="" mode="open" view_n=""
for a in "$@"; do
  [ "$a" = "view" ] && mode="view"
  [ "$prev" = "view" ] && view_n="$a"
  if [ "$prev" = "--label" ] && [ "$a" = "awaiting-integration" ]; then mode="awaiting"; fi
  case "$a" in *'label:"working"'*) mode="working" ;; esac
  prev="$a"
done
case "$mode" in
  view)     cat "$GH_FIXTURES/updated_$view_n" 2>/dev/null; exit 0 ;;
  awaiting) cat "$GH_FIXTURES/awaiting.json" ;;
  working)  echo '[]' ;;
  open)     echo '[]' ;;
esac
EOF
chmod +x "$GHFIX_BIN/gh"

# ── helpers ─────────────────────────────────────────────────────────────────

# new_project <label> <file|github> → prints the project dir. The random
# mktemp suffix keeps the derived session name (claude-<basename>) unique per
# run, so /proc marker scans can never collide with a parallel run's sleepers.
# The basename must stay DOT-FREE: it becomes a tmux session name, and tmux
# parses "." in a target as the session/window separator.
new_project() {
  local label="$1" src="$2" dir
  dir=$(mktemp -d "$TMP/${label}XXXXXX") || return 1
  git init -q "$dir"
  if [ "$src" = file ]; then
    mkdir -p "$dir/.issues"
    printf '{"issueSource":"file","issueDir":"%s"}\n' "$dir/.issues" > "$dir/.autocoder.json"
  else
    printf '{"issueSource":"github"}\n' > "$dir/.autocoder.json"
  fi
  echo "$dir"
}

# run_sentinel <path-prefix> [VAR=val ...] -- <sentinel args...>
# Hermetic environment: only what is listed here reaches the sentinel.
run_sentinel() {
  local pathpfx="$1"; shift
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift  # the --
  # These tests are about each agent's wake (its launch line, prompt, cleanup),
  # not about which agent a wake picks, and their stub agents never answer an
  # auth probe. AUTOCODER_STRICT_AGENT=1 keeps the agent each test names; the
  # choice itself is tested in test_launch_agent_choice.sh and once below
  # (a test passes AUTOCODER_STRICT_AGENT=0 to exercise it).
  env -i HOME="$FAKEHOME" PATH="$pathpfx" TMUX_TMPDIR="$TMUX_TMPDIR" \
    TERM=xterm AUTOCODER_STRICT_AGENT=1 "${envs[@]}" bash "$SENTINEL" "$@"
}

state_get_t() {  # state_get_t <project> <dotted.key>
  python3 - "$1/.autocoder/sentinel-state.json" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
for part in sys.argv[2].split("."):
    if not isinstance(d, dict) or part not in d:
        sys.exit(0)
    d = d[part]
print(d)
PY
}

sha_hex() { printf '%s' "$1" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }

install_notify_hook() {  # writes notifications to .autocoder/notify.log
  mkdir -p "$1/.autocoder"
  cat > "$1/.autocoder/sentinel-hooks.sh" <<'EOF'
sentinel_notify() { printf '%s\n' "$1" >> "$AC_DIR/notify.log"; }
EOF
}

# start_marker_sleeper <session> <cwd> — background process whose /proc
# environ carries AUTOCODER_MANAGER=<session>. Sets SLEEPER_PID (a global,
# NOT echoed: calling this in a command substitution would hand the pipe to
# the sleeper and block the substitution until the sleeper exits). Stdio is
# detached for the same reason.
start_marker_sleeper() {
  bash -c 'cd "$1" && exec env AUTOCODER_MANAGER="$2" sleep 300' _ "$2" "$1" \
    </dev/null >/dev/null 2>&1 &
  SLEEPER_PID=$!
  CLEANUP_PIDS+=("$SLEEPER_PID")
  # Wait for the exec chain to settle so process_start_time is stable.
  sleep 0.3
}

# write_manager_manifest <project> <session> <pid> <start> [tmuxTarget] [launchMode]
# launchMode defaults to interactive: the heartbeat-wedge detector only
# applies to interactive managers (#29), and the wedge tests below rely on it.
write_manager_manifest() {
  local proj="$1" session="$2" pid="$3" start="$4" ttarget="${5:-}" lmode="${6:-interactive}"
  local mgr mf
  mgr=$(manifest_manager_json "$lmode" false shell ".autocoder/swarm/$session.ready.txt" \
    "$ttarget" "" "" "$pid" "$start" "AUTOCODER_MANAGER=$session")
  mf=$(manifest_path_for_session "$proj" "$session")
  write_swarm_manifest "$mf" "$session" "$proj" "$(basename "$proj")" claude tmux \
    file configured "" task-test main "[]" "$mgr" running
  echo "$mf"
}

NOW_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# seed_state <project> <json> — pre-seed sentinel-state.json.
seed_state() {
  mkdir -p "$1/.autocoder"
  printf '%s\n' "$2" > "$1/.autocoder/sentinel-state.json"
}

# ═════════════════════════════════════════════════════════════════════════════
# 1a. Predicate: quiescent tick (file backend, empty queue)
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project quiesc file)
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
  && ok "empty file queue ticks quiescent" \
  || bad "empty file queue: last_tick_result=$(state_get_t "$P" last_tick_result), wanted quiescent"
[ "$(state_get_t "$P" consecutive_errors)" = "0" ] \
  && ok "quiescent tick resets consecutive_errors to 0" \
  || bad "quiescent tick: consecutive_errors=$(state_get_t "$P" consecutive_errors)"
grep -q "TICK result=quiescent predicate=\[claimable=0" "$P/.autocoder/sentinel.log" \
  && ok "quiescent tick logs its predicate summary" \
  || bad "quiescent tick: no predicate summary in sentinel.log"
# First-ever tick starts the duty clock instead of firing a duty wake.
[ -n "$(state_get_t "$P" last_duty_wake_at)" ] \
  && ok "first tick starts the duty clock" \
  || bad "first tick did not record last_duty_wake_at"

# ═════════════════════════════════════════════════════════════════════════════
# 1b. Predicate: claimable issue → wake decision (dry-run), zero side effects
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project claim file)
ISSUE_NUM=$(ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "sentinel test issue" --body "b" | python3 -c 'import json,sys; print(json.load(sys.stdin)["number"])')
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux -- --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -q "DRY-RUN wake plan (mux=tmux, session=claude-$(basename "$P"), reason=claimable)" \
  && ok "dry-run: claimable issue produces a tmux wake plan" \
  || bad "dry-run: no claimable wake plan in output: $OUT"
echo "$OUT" | grep -q "export AUTOCODER_MANAGER='claude-$(basename "$P")' AUTOCODER_UNATTENDED=1" \
  && ok "dry-run: spawn env exports marker + unattended policy" \
  || bad "dry-run: marker/unattended export line missing"
echo "$OUT" | grep -qE -- "^  claude .*Run /autocoder:manager-resume" \
  && ! echo "$OUT" | grep -q -- "--dangerously-skip-permissions" \
  && ok "dry-run: claude launches argv-mode with no forced bypass flag (#283)" \
  || bad "dry-run: claude launch line missing or forces --dangerously-skip-permissions: $OUT"
echo "$OUT" | grep -q "manager-resume.*--non-interactive" \
  && ok "dry-run: wake prompt sequences manager-resume --non-interactive" \
  || bad "dry-run: wake prompt lacks manager-resume --non-interactive"
# Argv mode = single launch line; the "then type the prompt" step must be absent.
echo "$OUT" | grep -q "after the TUI settles" \
  && bad "dry-run: claude wake fell back to post-spawn typing (consent-dialog unsafe)" \
  || ok "dry-run: claude wake has no post-spawn prompt typing"
[ ! -e "$P/.autocoder/sentinel-state.json" ] && [ ! -e "$P/.autocoder/sentinel.log" ] \
  && ok "dry-run: no state file and no log were written" \
  || bad "dry-run: side effects found under $P/.autocoder"

# ═════════════════════════════════════════════════════════════════════════════
# 1c. Dry-run spawn plans for the other muxes (forced via AUTOCODER_MUX)
# ═════════════════════════════════════════════════════════════════════════════
for mux in cmux herdr; do
  OUT=$(run_sentinel "$BASEPATH" AUTOCODER_MUX=$mux -- --dry-run --project "$P" 2>&1)
  echo "$OUT" | grep -q "DRY-RUN wake plan (mux=$mux," \
    && ok "dry-run: $mux wake plan renders" \
    || bad "dry-run: $mux wake plan missing: $OUT"
  echo "$OUT" | grep -q -- "--manager-only --mux $mux" \
    && ok "dry-run: $mux bootstrap goes through start-parallel-agents --manager-only" \
    || bad "dry-run: $mux bootstrap line missing"
  echo "$OUT" | grep -q "export AUTOCODER_MANAGER='.*' AUTOCODER_UNATTENDED=1" \
    && ok "dry-run: $mux spawn exports marker + unattended policy" \
    || bad "dry-run: $mux marker/unattended export missing"
done

# ═════════════════════════════════════════════════════════════════════════════
# 1c2. A session name with a space, a quote and `;` must stay inert text in the
#      pane shell, not get interpreted (#747): the spawn-env export is built
#      with pane_export, which single-quotes the value.
# ═════════════════════════════════════════════════════════════════════════════
# The quote sits in its own self-contained pair (around "q"), outside the
# `;touch PWNED;` span, so an UNQUOTED interpolation genuinely runs `touch
# PWNED` as a separate shell command (verified by hand against both the
# fixed and the reverted line) -- unlike a quote that happens to enclose the
# whole `;...;` span and incidentally neutralizes it. Trailing `;x`, not a
# bare trailing `;`: tmux's own session-name parsing (unrelated to this bug)
# rejects a name ending in `;`, which the later real-wake test needs to
# create as an actual tmux session.
WEIRD_SESSION="a 'q' b;touch PWNED;x"
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_SESSION="$WEIRD_SESSION" AUTOCODER_MUX=tmux -- --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -qF "export AUTOCODER_MANAGER='a '\\''q'\\'' b;touch PWNED;x' AUTOCODER_UNATTENDED=1" \
  && ok "dry-run: a session name with a space/quote/; is single-quoted intact" \
  || bad "dry-run: weird session name not quoted safely: $OUT"
[ ! -e "$TMP/PWNED" ] \
  && ok "dry-run: the weird session name never ran as a command" \
  || bad "dry-run: PWNED file was created — session name was interpreted as shell"

# ═════════════════════════════════════════════════════════════════════════════
# 1d. Backend error is NOT quiescence: consecutive_errors climbs, escalation
#     fires at tolerance (default 2). The escalation wake is made harmless by
#     an unresolvable agent (fails before any mux call).
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project gherr github)
install_notify_hook "$P"
run_sentinel "$GHFAIL:$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "error" ] \
  && ok "gh exit-3: tick result is error, not quiescent" \
  || bad "gh exit-3: last_tick_result=$(state_get_t "$P" last_tick_result)"
[ "$(state_get_t "$P" consecutive_errors)" = "1" ] \
  && ok "gh exit-3: consecutive_errors incremented to 1" \
  || bad "gh exit-3: consecutive_errors=$(state_get_t "$P" consecutive_errors)"
run_sentinel "$GHFAIL:$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
  -- --once --project "$P" >/dev/null 2>&1
grep -q "consecutive errored ticks — escalation wake" "$P/.autocoder/notify.log" \
  && ok "error tolerance reached: escalation wake notified" \
  || bad "error tolerance: no escalation notify recorded"
[ "$(state_get_t "$P" last_tick_result)" = "wake-failed:error-escalation" ] \
  && ok "escalation wake attempted (and failed harmlessly on bogus agent)" \
  || bad "escalation: last_tick_result=$(state_get_t "$P" last_tick_result)"
grep -q "result=quiescent" "$P/.autocoder/sentinel.log" \
  && bad "backend errors were misread as quiescence" \
  || ok "no errored tick ever reported quiescent"

# ═════════════════════════════════════════════════════════════════════════════
# 2. flock -n: two concurrent --once ticks → exactly one runs, one skips
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project flock file)
mkdir -p "$P/.autocoder"
cat > "$P/.autocoder/sentinel-hooks.sh" <<'EOF'
sentinel_health_probe() { sleep 3; return 0; }
EOF
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1 &
T1=$!
sleep 0.6
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1 &
T2=$!
wait "$T1" "$T2"
SKIPS=$(grep -c "result=skip (tick lock contended)" "$P/.autocoder/sentinel.log")
TICKS=$(grep -c "TICK result=quiescent" "$P/.autocoder/sentinel.log")
[ "$SKIPS" = "1" ] && [ "$TICKS" = "1" ] \
  && ok "contended tick lock: one tick ran, one logged a skip" \
  || bad "contended tick lock: skips=$SKIPS ticks=$TICKS (wanted 1/1)"
[ -s "$P/.autocoder/sentinel.skips" ] \
  && ok "the skipped tick was recorded toward the error tolerance" \
  || bad "no sentinel.skips entry from the contended tick"

# ═════════════════════════════════════════════════════════════════════════════
# 3a. Two-manager guard: live manifest identity → observe mode, no spawn
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project guard file)
SESSION="claude-$(basename "$P")"
start_marker_sleeper "$SESSION" "$P"; MPID=$SLEEPER_PID
MSTART=$(process_start_time "$MPID")
MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART")
touch "$P/.autocoder/manager-heartbeat"
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "observe" ] \
  && ok "live manager identity: sentinel enters observe mode" \
  || bad "live manager: last_tick_result=$(state_get_t "$P" last_tick_result)"
kill -0 "$MPID" 2>/dev/null \
  && ok "live manager was not touched" \
  || bad "live manager process was killed"
[ "$(manifest_manager_field "$MF" pid)" = "$MPID" ] \
  && ok "manifest manager entry preserved in observe mode" \
  || bad "manifest manager entry changed: pid=$(manifest_manager_field "$MF" pid)"

# ═════════════════════════════════════════════════════════════════════════════
# 3b. Two-manager guard: dead pid → manifest entry cleared under the lock
# ═════════════════════════════════════════════════════════════════════════════
kill "$MPID" 2>/dev/null; wait "$MPID" 2>/dev/null
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ -z "$(manifest_get "$MF" 'm.get("manager")')" ] \
  && ok "dead manager pid: manifest manager entry cleared" \
  || bad "dead manager pid: manifest still has $(manifest_get "$MF" 'm.get("manager")')"
grep -q "MANIFEST cleared manager entry (pid $MPID dead or start-time mismatch)" "$P/.autocoder/sentinel.log" \
  && ok "clearing was logged with the dead identity" \
  || bad "no MANIFEST-cleared log line for pid $MPID"

# ═════════════════════════════════════════════════════════════════════════════
# 4. Backoff/dedup state machinery (#2): same reason with the same issues-hash
#    at the dedup threshold → backoff recorded; expiry PERMITS one probe wake
#    (wakes degrade, they never stop); an unchanged state after that probe
#    re-enters a DOUBLED backoff; a changed hash resets count and clears
#    backoff. (record_wake only counts SUCCESSFUL wakes, so the threshold is
#    seeded.)
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project dedup file)
N=$(ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "dedup issue" --body "b" | python3 -c 'import json,sys; print(json.load(sys.stdin)["number"])')
H=$(sha_hex "claimable:$N")
install_notify_hook "$P"
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\",\"dedup\":{\"claimable\":{\"hash\":\"$H\",\"count\":3}}}"
run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_BACKOFF_BASE=120 -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "backoff:claimable" ] \
  && ok "3x same wake hash: wake suppressed into backoff" \
  || bad "dedup threshold: last_tick_result=$(state_get_t "$P" last_tick_result)"
[ "$(state_get_t "$P" backoff.claimable.seconds)" = "120" ] \
  && ok "first backoff records the base interval" \
  || bad "first backoff seconds=$(state_get_t "$P" backoff.claimable.seconds), wanted 120"
grep -q "fired 3 times with no state change" "$P/.autocoder/notify.log" \
  && ok "backoff entry fired the notify hook" \
  || bad "no backoff notify recorded"
# Expire the backoff without changing the observable state → the next tick
# must PERMIT one probe wake (#2: expiry re-permits; suppressing here forever
# was the bug that killed duty wakes permanently). Bogus agent keeps it
# harmless: the wake attempt fails before any mux call.
python3 - "$P/.autocoder/sentinel-state.json" <<'PY'
import json, sys, time
p = sys.argv[1]
d = json.load(open(p))
d["backoff"]["claimable"]["until_epoch"] = int(time.time()) - 5
json.dump(d, open(p, "w"))
PY
run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_BACKOFF_BASE=120 AUTOCODER_MUX=tmux \
  AUTOCODER_AGENT=bogusagent -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "wake-failed:claimable" ] \
  && ok "expired backoff permits one probe wake (attempted, failed harmlessly)" \
  || bad "post-expiry probe: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wake-failed:claimable"
grep -q "BACKOFF expired for reason=claimable — permitting one probe wake" "$P/.autocoder/sentinel.log" \
  && ok "the probe-wake permit was logged" \
  || bad "no probe-wake permit log line"
[ "$(state_get_t "$P" backoff.claimable.until_epoch)" = "0" ] \
  && ok "probe wake cleared the expired backoff window (seconds retained)" \
  || bad "until_epoch=$(state_get_t "$P" backoff.claimable.until_epoch), wanted 0"
# Still no state change after the probe → the NEXT same-hash tick re-enters a
# DOUBLED backoff.
run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_BACKOFF_BASE=120 -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" backoff.claimable.seconds)" = "240" ] \
  && ok "unchanged state after the probe wake: backoff re-enters doubled" \
  || bad "backoff doubling: seconds=$(state_get_t "$P" backoff.claimable.seconds), wanted 240"
[ "$(state_get_t "$P" last_tick_result)" = "backoff:claimable" ] \
  && ok "the doubled backoff suppresses again until its own expiry" \
  || bad "post-double: last_tick_result=$(state_get_t "$P" last_tick_result)"
# Observable state change (second issue) → dedup + backoff reset, wake goes
# (harmlessly failed on a bogus agent — no mux is ever touched).
N2=$(ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "second issue" --body "b" | python3 -c 'import json,sys; print(json.load(sys.stdin)["number"])')
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
  -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" dedup.claimable.count)" = "0" ] \
  && [ "$(state_get_t "$P" dedup.claimable.hash)" = "$(sha_hex "claimable:$N,$N2")" ] \
  && [ "$(state_get_t "$P" backoff.claimable.until_epoch)" = "0" ] \
  && ok "changed issues-hash resets dedup count and clears the backoff" \
  || bad "hash change: count=$(state_get_t "$P" dedup.claimable.count) until=$(state_get_t "$P" backoff.claimable.until_epoch)"

# ═════════════════════════════════════════════════════════════════════════════
# 4b. Constant-hash reasons are dedup-EXEMPT (#2): duty must fire even with a
#     poisoned dedup count AND an active backoff window in state — dedup can
#     only ever mis-fire for reasons whose hash cannot change.
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project dutyex file)
FUTURE=$(( $(date +%s) + 3600 ))
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"2020-01-01T00:00:00Z\",\"dedup\":{\"duty\":{\"hash\":\"$(sha_hex 'duty:')\",\"count\":99}},\"backoff\":{\"duty\":{\"until_epoch\":$FUTURE,\"seconds\":1800}}}"
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
  -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "wake-failed:duty" ] \
  && ok "duty wake is dedup-exempt: attempted despite count=99 + active backoff" \
  || bad "duty exemption: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wake-failed:duty"

# ═════════════════════════════════════════════════════════════════════════════
# 4c. Operator wake file falls through a backed-off higher reason (#9): while
#     "claimable" sits in a backoff window, touch .autocoder/wake must still
#     produce a wake attempt this tick — the escape hatch can never go dead.
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project wakefile file)
N=$(ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "backed off issue" --body "b" | python3 -c 'import json,sys; print(json.load(sys.stdin)["number"])')
FUTURE=$(( $(date +%s) + 3600 ))
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\",\"dedup\":{\"claimable\":{\"hash\":\"$(sha_hex "claimable:$N")\",\"count\":3}},\"backoff\":{\"claimable\":{\"until_epoch\":$FUTURE,\"seconds\":1800}}}"
touch "$P/.autocoder/wake"
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
  -- --once --project "$P" >/dev/null 2>&1
grep -q "BACKOFF suppressed wake reason=claimable" "$P/.autocoder/sentinel.log" \
  && ok "higher reason (claimable) was suppressed by its backoff window" \
  || bad "expected claimable suppression log line"
grep -q "WAKE-FILE fall-through past suppressed reason=claimable" "$P/.autocoder/sentinel.log" \
  && ok "wake file fell through the suppressed reason (#9)" \
  || bad "no wake-file fall-through log line"
[ "$(state_get_t "$P" last_tick_result)" = "wake-failed:wake-file" ] \
  && ok "the fall-through produced a wake attempt with reason wake-file" \
  || bad "fall-through: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wake-failed:wake-file"

# ═════════════════════════════════════════════════════════════════════════════
# 4d. Failed wakes count toward backoff (#28): a persistently failing spawn
#     (bogus agent) backs off after DEDUP_N failures instead of retrying —
#     and notifying — every tick forever.
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project wfail file)
install_notify_hook "$P"
ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "spawn will fail" --body "b" >/dev/null
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\"}"
for i in 1 2 3; do
  run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
    AUTOCODER_SENTINEL_BACKOFF_BASE=120 -- --once --project "$P" >/dev/null 2>&1
done
[ "$(state_get_t "$P" dedup.wake-failed.count)" = "3" ] \
  && ok "three failed wakes recorded under the wake-failed reason" \
  || bad "wake-failed count=$(state_get_t "$P" dedup.wake-failed.count), wanted 3"
[ "$(state_get_t "$P" backoff.wake-failed.seconds)" = "120" ] \
  && ok "failure threshold entered the wake-failed backoff" \
  || bad "wake-failed backoff seconds=$(state_get_t "$P" backoff.wake-failed.seconds), wanted 120"
grep -q "consecutive failed wakes" "$P/.autocoder/notify.log" \
  && ok "failure backoff fired the notify hook" \
  || bad "no failed-wake backoff notify"
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent \
  AUTOCODER_SENTINEL_BACKOFF_BASE=120 -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "backoff:wake-failed" ] \
  && ok "fourth tick suppressed by the wake-failure backoff (no retry storm)" \
  || bad "wake-failed gating: last_tick_result=$(state_get_t "$P" last_tick_result), wanted backoff:wake-failed"

# ═════════════════════════════════════════════════════════════════════════════
# 5a. Heartbeat wedge: stale heartbeat + in-flight gate from this checkout →
#     the manager is NOT killed
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project wedge file)
SESSION="claude-$(basename "$P")"
start_marker_sleeper "$SESSION" "$P"; MPID=$SLEEPER_PID
MSTART=$(process_start_time "$MPID")
MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART")
mkdir -p "$P/.autocoder"
touch_ago 1800 "$P/.autocoder/manager-heartbeat"
printf '#!/bin/bash\nsleep 60\n' > "$P/merge-to-integration.sh"
chmod +x "$P/merge-to-integration.sh"
bash -c 'cd "$1" && exec bash "$1/merge-to-integration.sh"' _ "$P" &
GPID=$!
CLEANUP_PIDS+=("$GPID")
sleep 0.3
run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_INTERVAL=60 -- --once --project "$P" >/dev/null 2>&1
grep -q "HEARTBEAT stale .* gate/deploy in flight — not touching the manager" "$P/.autocoder/sentinel.log" \
  && ok "stale heartbeat + in-flight gate: kill was withheld and logged" \
  || bad "in-flight gating: expected HEARTBEAT-stale/in-flight log line"
kill -0 "$MPID" 2>/dev/null \
  && ok "manager survived the in-flight-gated tick" \
  || bad "manager was killed despite an in-flight gate"
pkill -P "$GPID" 2>/dev/null; kill "$GPID" 2>/dev/null; wait "$GPID" 2>/dev/null

# ═════════════════════════════════════════════════════════════════════════════
# 5b. Heartbeat wedge evidence rules: no pane target → NO kill (#20: the old
#     CPU-delta fallback misread I/O-blocked managers as wedged); shell-mode
#     manifest → NO wedge check at all (#29: shell loops write no heartbeat).
# ═════════════════════════════════════════════════════════════════════════════
# No pane target (manifest has none), interactive mode: the kill must be
# SKIPPED with the limitation logged — not decided on a CPU-time delta.
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_INTERVAL=60 AUTOCODER_MUX=tmux \
  -- --once --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -q "no readable pane target" \
  && ok "no pane target: wedge kill skipped with the limitation logged (#20)" \
  || bad "expected the no-pane-target skip message: $OUT"
echo "$OUT" | grep -q "DRY-RUN would kill wedged manager" \
  && bad "no pane target: kill was decided on non-evidence (#20 regression)" \
  || ok "no pane target: no kill decision was reached"
# Shell-loop manifest: the heartbeat contract does not apply (#29).
MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART" "" shell)
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_INTERVAL=60 AUTOCODER_MUX=tmux \
  -- --once --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -Eq "would kill wedged manager|no readable pane target" \
  && bad "shell-mode manager entered the wedge path (#29 regression): $OUT" \
  || ok "shell-mode manifest skips heartbeat wedge detection entirely (#29)"
kill -0 "$MPID" 2>/dev/null \
  && ok "dry-run wedge ticks did not actually kill the manager" \
  || bad "dry-run killed the manager"

# ═════════════════════════════════════════════════════════════════════════════
# 5c. Heartbeat wedge with REAL pane evidence (private tmux server): static
#     pane → kill decision in dry-run; live tick kills, clears the manifest,
#     and does NOT respawn (#21 — the next tick's predicate decides).
# ═════════════════════════════════════════════════════════════════════════════
if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not available for the wedge-kill pane-evidence checks"
else
  # A login shell's prompt can arrive during the sentinel's 8s capture pair
  # and look like activity, so CI skips the kill. sleep paints nothing.
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux new-session -d -s "$SESSION" -n mgr -x 80 -y 24 "exec sleep 600"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux set-option -t "$SESSION" status off
  TT=$(env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux list-panes -t "$SESSION" -F '#{pane_id}' | head -1)
  MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART" "$TT")
  OUT=$(run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_INTERVAL=60 AUTOCODER_MUX=tmux \
    -- --once --dry-run --project "$P" 2>&1)
  echo "$OUT" | grep -q "DRY-RUN would kill wedged manager pid=$MPID" \
    && ok "stale heartbeat + static pane: kill decision reached" \
    || bad "wedge kill decision missing from dry-run output: $OUT"
  kill -0 "$MPID" 2>/dev/null \
    && ok "dry-run wedge tick did not actually kill the manager" \
    || bad "dry-run killed the manager"
  # Live tick: kill happens, manifest cleared, NO respawn attempt (#21).
  run_sentinel "$BASEPATH" AUTOCODER_SENTINEL_INTERVAL=60 AUTOCODER_MUX=tmux \
    -- --once --project "$P" >/dev/null 2>&1
  kill -0 "$MPID" 2>/dev/null \
    && bad "wedged manager survived the live wedge tick" \
    || ok "live wedge tick killed the wedged manager"
  [ "$(state_get_t "$P" last_tick_result)" = "wedge-killed" ] \
    && ok "wedge kill recorded as wedge-killed (no respawn this tick)" \
    || bad "wedge tick: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wedge-killed"
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && ok "wedge kill cleared the manifest manager entry" \
    || bad "manifest still records pid=$(manifest_manager_field "$MF" pid) after wedge kill"
  grep -q "WAKE dispatching manager (reason=heartbeat-respawn" "$P/.autocoder/sentinel.log" \
    && bad "wedge kill respawned unconditionally (#21 regression)" \
    || ok "no unconditional heartbeat-respawn dispatch (#21)"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$SESSION" 2>/dev/null
fi
kill "$MPID" 2>/dev/null; wait "$MPID" 2>/dev/null

# ═════════════════════════════════════════════════════════════════════════════
# 6. Orphan sweep: a marker-bearing process that is not the manifest manager
#    is killed; the manifest manager survives
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project orphan file)
SESSION="claude-$(basename "$P")"
start_marker_sleeper "$SESSION" "$P"; MPID=$SLEEPER_PID
MSTART=$(process_start_time "$MPID")
MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART")
touch "$P/.autocoder/manager-heartbeat"
start_marker_sleeper "$SESSION" "$P"; OPID=$SLEEPER_PID
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
sleep 0.5
kill -0 "$OPID" 2>/dev/null \
  && bad "orphan marker process survived the sweep" \
  || ok "orphan marker process was killed"
kill -0 "$MPID" 2>/dev/null \
  && ok "manifest manager survived the orphan sweep" \
  || bad "orphan sweep killed the manifest manager"
grep -q "ORPHAN killing marker-bearing pid $OPID" "$P/.autocoder/sentinel.log" \
  && ok "orphan kill was logged with its pid" \
  || bad "no ORPHAN log line for pid $OPID"
kill "$MPID" 2>/dev/null; wait "$MPID" 2>/dev/null

# ═════════════════════════════════════════════════════════════════════════════
# 6b. Orphan sweep spares the live manager's DESCENDANTS (#3): the manager
#     pane exports the marker before the agent launches, so everything the
#     manager spawns (gates, builds, git) inherits it — those are workloads,
#     not orphans, and the sweep must never kill them.
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project orphtree file)
SESSION="claude-$(basename "$P")"
CHILD_PID_FILE="$P/.child_pid"
env AUTOCODER_MANAGER="$SESSION" bash -c 'cd "$1" || exit 1; sleep 300 & echo $! > "$2"; wait' \
  _ "$P" "$CHILD_PID_FILE" </dev/null >/dev/null 2>&1 &
ROOT_PID=$!
CLEANUP_PIDS+=("$ROOT_PID")
sleep 0.5
CPID=$(cat "$CHILD_PID_FILE" 2>/dev/null)
[ -n "$CPID" ] && CLEANUP_PIDS+=("$CPID")
MSTART=$(process_start_time "$ROOT_PID")
MF=$(write_manager_manifest "$P" "$SESSION" "$ROOT_PID" "$MSTART")
touch "$P/.autocoder/manager-heartbeat"
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
sleep 0.5
kill -0 "$ROOT_PID" 2>/dev/null \
  && ok "manifest manager (marker tree root) survived the sweep" \
  || bad "sweep killed the manifest manager root"
kill -0 "$CPID" 2>/dev/null \
  && ok "marker-bearing CHILD of the live manager survived the sweep (#3)" \
  || bad "sweep killed the live manager's child pid $CPID (#3 regression)"
kill "$CPID" "$ROOT_PID" 2>/dev/null; wait "$ROOT_PID" 2>/dev/null

# ═════════════════════════════════════════════════════════════════════════════
# 6c. Stepped-down marker (#15): a lingering manager TUI that wrote
#     .autocoder/stepped-down is retired on sight — killed, manifest cleared,
#     marker consumed, predicate mode resumed THIS tick (no wedge wait).
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project stepdown file)
SESSION="claude-$(basename "$P")"
start_marker_sleeper "$SESSION" "$P"; MPID=$SLEEPER_PID
MSTART=$(process_start_time "$MPID")
MF=$(write_manager_manifest "$P" "$SESSION" "$MPID" "$MSTART")
touch "$P/.autocoder/manager-heartbeat"
date -u +%Y-%m-%dT%H:%M:%SZ > "$P/.autocoder/stepped-down"
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
kill -0 "$MPID" 2>/dev/null \
  && bad "stepped-down manager still alive after the tick (#15)" \
  || ok "stepped-down lingering manager was killed"
[ -z "$(manifest_manager_field "$MF" pid)" ] \
  && ok "stepped-down retirement cleared the manifest manager entry" \
  || bad "manifest still records pid=$(manifest_manager_field "$MF" pid)"
[ ! -e "$P/.autocoder/stepped-down" ] \
  && ok "stepped-down marker was consumed" \
  || bad "stepped-down marker survived the tick"
[ "$(manifest_get "$MF" 'm.get("state")')" = "paused" ] \
  && ok "step-down marked the swarm paused (#218)" \
  || bad "after step-down: state=$(manifest_get "$MF" 'm.get("state")'), wanted paused"
[ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
  && ok "the same tick fell through to predicate mode (quiescent)" \
  || bad "post-stepdown: last_tick_result=$(state_get_t "$P" last_tick_result), wanted quiescent"
grep -q "STEPDOWN marker present — retiring lingering manager pid=$MPID" "$P/.autocoder/sentinel.log" \
  && ok "the retirement was logged with the pid" \
  || bad "no STEPDOWN retirement log line"

# 6d. #218: a manager that stepped down and EXITED (the normal path) also
#     pauses the swarm; a manager that merely died, with no marker, does not.
P=$(new_project stepdown-exited file)
SESSION="claude-$(basename "$P")"
bash -c 'exit 0' & DEADPID=$!; wait "$DEADPID"
MF=$(write_manager_manifest "$P" "$SESSION" "$DEADPID" "1")
date -u +%Y-%m-%dT%H:%M:%SZ > "$P/.autocoder/stepped-down"
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ "$(manifest_get "$MF" 'm.get("state")')" = "paused" ] \
  && ok "an exited stepped-down manager leaves the swarm paused (#218)" \
  || bad "exited step-down: state=$(manifest_get "$MF" 'm.get("state")'), wanted paused"
P=$(new_project dead-no-stepdown file)
SESSION="claude-$(basename "$P")"
MF=$(write_manager_manifest "$P" "$SESSION" "$DEADPID" "1")
run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
[ -z "$(manifest_manager_field "$MF" pid)" ] \
  && [ "$(manifest_get "$MF" 'm.get("state")')" = "running" ] \
  && ok "a dead manager without a step-down is cleared but does not pause the swarm (#218)" \
  || bad "dead manager, no marker: pid=$(manifest_manager_field "$MF" pid) state=$(manifest_get "$MF" 'm.get("state")'), wanted cleared + running"

# 6e. #457: a swarm stopped on purpose (autocoder-ctl stop-swarm) stays stopped:
#     neither claimable work nor the wake file spawns a manager.
P=$(new_project stopped file)
SESSION="claude-$(basename "$P")"
ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create --title "work" --body "b" >/dev/null
MF=$(write_manager_manifest "$P" "$SESSION" "$DEADPID" "1")
manifest_set_state "$MF" stopped
touch "$P/.autocoder/wake"
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "stopped" ] && [ -e "$P/.autocoder/wake" ] \
  && [ "$(manifest_get "$MF" 'm.get("state")')" = "stopped" ] \
  && ok "a stopped swarm gets no wake, for work or the wake file (#457)" \
  || bad "stopped swarm: last_tick_result=$(state_get_t "$P" last_tick_result) state=$(manifest_get "$MF" 'm.get("state")'), wanted stopped"
manifest_set_state "$MF" resuming
run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent -- --once --project "$P" >/dev/null 2>&1
case "$(state_get_t "$P" last_tick_result)" in
  wake-failed:*) ok "a resuming swarm is woken again (#457)" ;;
  *) bad "resuming swarm: last_tick_result=$(state_get_t "$P" last_tick_result), wanted a wake attempt" ;;
esac


# 6f. #577: a manager the multiplexer restored after a restart runs in the
#     manifest's recorded pane but lacks AUTOCODER_MANAGER. The sentinel adopts
#     it (records its real pid) instead of erasing and replacing it. A recorded
#     pid 1 is never taken for a manager.
# start_pane_agent <cwd> <herdr pane id> [name] — an "agent CLI" in a pane,
# without the manager marker. Sets PANE_AGENT_PID. A script rather than a link
# to sleep: on Ubuntu 26.04 sleep is the uutils multicall binary and exits at
# once unless its own filename is sleep (CI's ubuntu-latest). The kernel names
# the script process after the script, which is the comm the sentinel checks.
start_pane_agent() {
  local name="${3:-claude}"
  mkdir -p "$TMP/agentbin"
  cat > "$TMP/agentbin/$name" << 'EOF'
#!/bin/sh
sleep "${1:-300}"
EOF
  chmod +x "$TMP/agentbin/$name"
  bash -c 'cd "$1" && exec env -u AUTOCODER_MANAGER HERDR_PANE_ID="$2" "$3" 300' _ "$1" "$2" "$TMP/agentbin/$name" \
    </dev/null >/dev/null 2>&1 &
  PANE_AGENT_PID=$!
  CLEANUP_PIDS+=("$PANE_AGENT_PID")
  sleep 0.3
}
# write_pane_manifest <project> <session> <pid> <start> <herdrPane>
write_pane_manifest() {
  local mgr mf
  mgr=$(manifest_manager_json interactive true shell "" "" "" "$5" "$3" "$4" "AUTOCODER_MANAGER=$2")
  mf=$(manifest_path_for_session "$1" "$2")
  write_swarm_manifest "$mf" "$2" "$1" "$(basename "$1")" claude herdr \
    file configured "" task-test main "[]" "$mgr" running
  echo "$mf"
}
if [ -d /proc/self ]; then
  P=$(new_project restored file)
  SESSION="claude-$(basename "$P")"
  PANE="t577-$$:p1"
  start_pane_agent "$P" "$PANE"; APID=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "$PANE")
  # The heartbeat is as old as the restart outage.
  mkdir -p "$P/.autocoder"; touch_ago 7200 "$P/.autocoder/manager-heartbeat"
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ "$(manifest_manager_field "$MF" pid)" = "$APID" ] \
    && [ "$(manifest_manager_field "$MF" pid_start_time)" = "$(process_start_time "$APID")" ] \
    && ok "a restored manager in the recorded pane is adopted with its real pid (#577)" \
    || bad "restored manager: manifest pid=$(manifest_manager_field "$MF" pid), wanted $APID"
  kill -0 "$APID" 2>/dev/null \
    && ok "the adopted manager was not killed (#577)" \
    || bad "the restored manager was killed"
  grep -q "ADOPT manager pid=$APID in its recorded pane (HERDR_PANE_ID=$PANE)" "$P/.autocoder/sentinel.log" \
    && ok "the adoption was logged" || bad "no ADOPT log line"
  [ $(( $(date +%s) - $(stat -c %Y "$P/.autocoder/manager-heartbeat") )) -lt 60 ] \
    && ok "adoption restarts the heartbeat clock, so the wedge check does not kill the adopted manager" \
    || bad "the stale heartbeat was left stale at adoption"
  # Next tick: the adopted pid still lacks the marker, and stays adopted without a rewrite.
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ "$(manifest_manager_field "$MF" pid)" = "$APID" ] \
    && [ "$(grep -c "ADOPT manager pid=$APID" "$P/.autocoder/sentinel.log")" = 1 ] \
    && ok "a second tick keeps the adopted manager without re-adopting it" \
    || bad "second tick: pid=$(manifest_manager_field "$MF" pid), ADOPT lines=$(grep -c ADOPT "$P/.autocoder/sentinel.log")"

  # #709, the sentinel's side of a restart; test_manager_guard.sh covers the
  # monitor loop's. herdr restores the manager in its recorded pane without the
  # marker, and two more agent panes in the same root (a person's session, a
  # leftover manager). With claimable work queued, the sentinel adopts the
  # manager in the recorded pane, starts no second manager, and leaves the extra
  # panes alone.
  kill "$APID" 2>/dev/null; wait "$APID" 2>/dev/null
  P=$(new_project restart709 file)
  SESSION="claude-$(basename "$P")"
  ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create --title "queued work" --body "b" >/dev/null
  start_pane_agent "$P" "t709-$$:p1"; APID=$PANE_AGENT_PID
  start_pane_agent "$P" "t709-$$:p2"; X1=$PANE_AGENT_PID
  start_pane_agent "$P" "t709-$$:p3" codex; X2=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "t709-$$:p1")
  mkdir -p "$P/.autocoder"; touch_ago 7200 "$P/.autocoder/manager-heartbeat"
  run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent -- --once --project "$P" >/dev/null 2>&1
  [ "$(manifest_manager_field "$MF" pid)" = "$APID" ] \
    && ok "restart (#709): the manager in the recorded pane is adopted" \
    || bad "restart (#709): manifest pid=$(manifest_manager_field "$MF" pid), wanted $APID"
  [ "$(state_get_t "$P" last_tick_result)" = "observe" ] \
    && [ "$(grep -c "ADOPT manager pid=$APID in its recorded pane (HERDR_PANE_ID=t709-$$:p1)" "$P/.autocoder/sentinel.log")" = 1 ] \
    && ok "restart (#709): the tick observes the adopted manager and starts no second one for the queued work" \
    || bad "restart (#709): last_tick_result=$(state_get_t "$P" last_tick_result), wanted observe after one ADOPT of $APID"
  kill -0 "$APID" 2>/dev/null && kill -0 "$X1" 2>/dev/null && kill -0 "$X2" 2>/dev/null \
    && ok "restart (#709): the manager and both extra panes' agents are left running" \
    || bad "restart (#709): a restored agent was killed"
  kill "$X1" "$X2" 2>/dev/null

  # An agent in some other pane is not the manager.
  P=$(new_project otherpane file)
  SESSION="claude-$(basename "$P")"
  start_pane_agent "$P" "t577-$$:p9"; OAPID=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "t577-$$:p2")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && ok "an agent in another pane is not adopted; the dead entry is cleared" \
    || bad "other pane: manifest pid=$(manifest_manager_field "$MF" pid), wanted cleared"
  kill "$OAPID" 2>/dev/null

  # A bare node process in the pane (a dev server) is not an agent; and two
  # agents in the pane are ambiguous, so neither is adopted.
  P=$(new_project nodepane file)
  SESSION="claude-$(basename "$P")"
  start_pane_agent "$P" "t577-$$:p3" node; NPID=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "t577-$$:p3")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && ok "a node process that runs no agent CLI is not adopted (#577)" \
    || bad "node in the pane was adopted: pid=$(manifest_manager_field "$MF" pid)"
  start_pane_agent "$P" "t577-$$:p3"; A1=$PANE_AGENT_PID
  start_pane_agent "$P" "t577-$$:p3" codex; A2=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "t577-$$:p3")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && grep -q "ADOPT skipped: 2 agents in the manager's pane" "$P/.autocoder/sentinel.log" \
    && ok "two agents in the manager's pane are ambiguous: neither is adopted" \
    || bad "two agents: pid=$(manifest_manager_field "$MF" pid)"
  # A pane id that is not one token is never matched.
  MF=$(write_pane_manifest "$P" "$SESSION" "$DEADPID" "1" "t577-$$:p3
X=1")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && ok "a pane id with a newline in it is not matched" \
    || bad "multi-line pane id matched: pid=$(manifest_manager_field "$MF" pid)"
  kill "$NPID" "$A1" "$A2" 2>/dev/null

  # A recorded pid 1 is not a live manager: with an agent in the pane it is
  # replaced by that agent's pid, and with none it is cleared.
  kill "$APID" 2>/dev/null; wait "$APID" 2>/dev/null
  P=$(new_project pidone file)
  SESSION="claude-$(basename "$P")"
  start_pane_agent "$P" "$PANE"; APID=$PANE_AGENT_PID
  MF=$(write_pane_manifest "$P" "$SESSION" 1 "$(process_start_time 1)" "$PANE")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ "$(manifest_manager_field "$MF" pid)" = "$APID" ] \
    && ok "a recorded pid 1 is replaced by the agent in the manager's pane (#577)" \
    || bad "pid 1 with a pane agent: manifest pid=$(manifest_manager_field "$MF" pid), wanted $APID"
  kill "$APID" 2>/dev/null; wait "$APID" 2>/dev/null
  P=$(new_project pidone-none file)
  SESSION="claude-$(basename "$P")"
  MF=$(write_pane_manifest "$P" "$SESSION" 1 "$(process_start_time 1)" "")
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1
  [ -z "$(manifest_manager_field "$MF" pid)" ] \
    && ok "a recorded pid 1 with no manager to find is cleared (#577)" \
    || bad "pid 1, no agent: manifest pid=$(manifest_manager_field "$MF" pid), wanted cleared"
fi
# ═════════════════════════════════════════════════════════════════════════════
# 7+8(duty). Real wake on a PRIVATE tmux server: stale-counter reset, duty
#    wake expiring ALL standing conditions, manifest identity recording, and
#    spawn-verification against the stub agent.
# ═════════════════════════════════════════════════════════════════════════════
if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not available for the live wake and --manager-only checks"
else
  P=$(new_project wake file)
  SESSION="claude-$(basename "$P")"
  mkdir -p "$P/.autocoder"
  printf '2\n' > "$P/.autocoder/quiescent-iterations"
  cat > "$P/MANAGER-STATE.md" <<'EOF'
# Manager state
```sentinel-standing
SENTINEL-STANDING: 42 2026-09-10T00:00:00Z waiting on human
SENTINEL-STANDING: 43 2026-09-11T00:00:00Z cross-repo PR
```
Priorities text that must survive.
EOF
  seed_state "$P" '{"version":1,"last_duty_wake_at":"2020-01-01T00:00:00Z"}'
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux new-session -d -s "$SESSION" -n review -x 200 -y 50
  run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=25 \
    -- --once --project "$P" >/dev/null 2>&1
  [ "$(state_get_t "$P" last_tick_result)" = "wake:duty" ] \
    && ok "duty wake spawned and verified a manager (stub) end-to-end" \
    || bad "real wake: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wake:duty"
  [ -f "$P/.autocoder/quiescent-iterations" ] && [ ! -s "$P/.autocoder/quiescent-iterations" ] \
    && ok "pre-seeded quiescent-iterations counter was truncated by the wake" \
    || bad "quiescent-iterations not truncated: '$(cat "$P/.autocoder/quiescent-iterations" 2>/dev/null)'"
  grep -q "SENTINEL-STANDING:" "$P/MANAGER-STATE.md" \
    && bad "duty wake left standing conditions behind" \
    || ok "duty wake expired ALL standing conditions"
  grep -q "Priorities text that must survive." "$P/MANAGER-STATE.md" \
    && ok "MANAGER-STATE.md content outside the fence untouched" \
    || bad "MANAGER-STATE.md lost non-fence content"
  MF=$(manifest_path_for_session "$P" "$SESSION")
  WPID=$(manifest_manager_field "$MF" pid)
  if [ -n "$WPID" ] && kill -0 "$WPID" 2>/dev/null; then
    ok "manifest records the spawned manager pid ($WPID, alive)"
    CLEANUP_PIDS+=("$WPID")
  else
    bad "manifest manager pid missing or dead after wake: '$WPID'"
  fi
  [ "$(manifest_manager_field "$MF" marker)" = "AUTOCODER_MANAGER=$SESSION" ] \
    && [ -n "$(manifest_manager_field "$MF" pid_start_time)" ] \
    && ok "manifest manager identity fields (marker, pid_start_time) recorded" \
    || bad "manifest identity fields incomplete after wake"
  [ "$(state_get_t "$P" dedup.duty.count)" = "1" ] \
    && ok "successful wake recorded in dedup state" \
    || bad "dedup.duty.count=$(state_get_t "$P" dedup.duty.count), wanted 1"
  [ "$(state_get_t "$P" last_duty_wake_at)" != "2020-01-01T00:00:00Z" ] \
    && ok "duty clock advanced after the duty wake" \
    || bad "last_duty_wake_at was not updated"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$SESSION" 2>/dev/null

  # ═══════════════════════════════════════════════════════════════════════
  # 7+8b. Real (non-dry-run) wake with a session name holding a space, a
  #    quote and `;` (#747): the --dry-run assertions above exercise only
  #    the inert echo branch of dispatch_manager, which would still pass
  #    even if the real `send_shell_line` call were reverted to the old
  #    unquoted `export $MANAGER_MARKER ...`. This drives the live path: a
  #    real tmux pane, a real stub claude process, and the real exported
  #    AUTOCODER_MANAGER it inherited.
  # ═══════════════════════════════════════════════════════════════════════
  P2=$(new_project wakeweird file)
  mkdir -p "$P2/.autocoder"
  printf '2\n' > "$P2/.autocoder/quiescent-iterations"
  seed_state "$P2" '{"version":1,"last_duty_wake_at":"2020-01-01T00:00:00Z"}'
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux new-session -d -s "$WEIRD_SESSION" -n review -c "$P2" -x 200 -y 50
  run_sentinel "$BASEPATH" AUTOCODER_SESSION="$WEIRD_SESSION" AUTOCODER_MUX=tmux \
    AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=25 -- --once --project "$P2" >/dev/null 2>&1
  [ "$(state_get_t "$P2" last_tick_result)" = "wake:duty" ] \
    && ok "real wake: a weird session name still reaches wake:duty" \
    || bad "real wake: last_tick_result=$(state_get_t "$P2" last_tick_result), wanted wake:duty"
  MF2=$(manifest_path_for_session "$P2" "$WEIRD_SESSION")
  WPID2=$(manifest_manager_field "$MF2" pid)
  if [ -n "$WPID2" ] && [ -f "$CLAUDE_ENV_DIR/$WPID2" ]; then
    CLEANUP_PIDS+=("$WPID2")
    CAPTURED=$(cat "$CLAUDE_ENV_DIR/$WPID2")
    [ "$CAPTURED" = "$WEIRD_SESSION" ] \
      && ok "real wake: the pane's actual AUTOCODER_MANAGER round-trips the weird session name intact" \
      || bad "real wake: captured AUTOCODER_MANAGER='$CAPTURED', wanted '$WEIRD_SESSION'"
  else
    bad "real wake: no manifest pid or no captured env for the spawned manager (pid='$WPID2')"
  fi
  [ ! -e "$P2/PWNED" ] \
    && ok "real wake: the weird session name never ran as a shell command" \
    || bad "real wake: PWNED file was created in $P2 — session name was interpreted as shell"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$WEIRD_SESSION" 2>/dev/null

  # #256: the consent check must tell claude's bypass-mode footer, shown the
  # whole time an accepted --dangerously-skip-permissions manager runs, from
  # the consent dialog itself. Each wake uses a stub claude that prints one.
  consent_wake() {  # consent_wake <label> <screen text> [delay s] → last_tick_result
    local bin="$TMP/shim-$1" p sess
    mkdir -p "$bin"
    printf '#!/bin/bash\nsleep %s\nprintf "%%s\\n" %q\nsleep 120\n' "${3:-0}" "$2" > "$bin/claude"
    cp "$SHIM/crontab" "$bin/crontab"; chmod +x "$bin/claude"
    p=$(new_project "$1" file); sess="claude-$(basename "$p")"
    seed_state "$p" '{"version":1,"last_duty_wake_at":"2020-01-01T00:00:00Z"}'
    env -i HOME="$FAKEHOME" PATH="$bin:$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
      tmux new-session -d -s "$sess" -n review -x 200 -y 50
    run_sentinel "$bin:$PATH" AUTOCODER_MUX=tmux AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=25 \
      -- --once --project "$p" >/dev/null 2>&1
    state_get_t "$p" last_tick_result
    WPID=$(manifest_manager_field "$(manifest_path_for_session "$p" "$sess")" pid)
    [ -n "$WPID" ] && CLEANUP_PIDS+=("$WPID")
    env -i HOME="$FAKEHOME" PATH="$bin:$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
      tmux kill-session -t "$sess" 2>/dev/null
  }
  R=$(consent_wake footer '⏵⏵ bypass permissions on (shift+tab to cycle)')
  [ "$R" = "wake:duty" ] \
    && ok "a manager showing the 'bypass permissions on' footer counts as started (#256)" \
    || bad "footer wake: last_tick_result=$R, wanted wake:duty (#256)"
  R=$(consent_wake dialog 'WARNING: Claude Code running in Bypass Permissions mode')
  [ "$R" = "wake-failed:consent-dialog" ] \
    && ok "the consent dialog's 'Bypass Permissions' title is detected on its own (#256)" \
    || bad "dialog title wake: last_tick_result=$R, wanted wake-failed:consent-dialog"
  R=$(consent_wake choice '❯ 1. No, exit')
  [ "$R" = "wake-failed:consent-dialog" ] \
    && ok "the consent dialog's 'No, exit' choice is detected on its own (#256)" \
    || bad "dialog choice wake: last_tick_result=$R, wanted wake-failed:consent-dialog"
  # #258: a healthy manager whose output quotes the dialog higher up the screen
  # (a transcript, a doc) is not stuck on it. Only the bottom lines count.
  QUOTED=$'Notes on the consent dialog:\n  WARNING: Claude Code running in Bypass Permissions mode\n  ❯ 1. No, exit'
  for i in 1 2 3 4 5 6 7 8 9 10; do QUOTED+=$'\n'"working on step $i"; done
  QUOTED+=$'\n⏵⏵ bypass permissions on (shift+tab to cycle)'
  R=$(consent_wake quoted "$QUOTED")
  [ "$R" = "wake:duty" ] \
    && ok "dialog text quoted above a running manager's last lines is not a consent dialog (#258)" \
    || bad "quoted-dialog wake: last_tick_result=$R, wanted wake:duty (#258)"
  R=$(consent_wake fulldialog "$(cat <<'DIALOG'
╭────────────────────────────────────────────────────────────╮
│ WARNING: Claude Code running in Bypass Permissions mode    │
│                                                            │
│ In Bypass Permissions mode, Claude Code will not ask for   │
│ your approval before running potentially dangerous         │
│ commands.                                                  │
│                                                            │
│ By proceeding, you accept all responsibility for actions   │
│ taken while running in Bypass Permissions mode.            │
│                                                            │
│ ❯ 1. No, exit                                              │
│   2. Yes, I accept                                         │
╰────────────────────────────────────────────────────────────╯
   Enter to confirm · Esc to exit
DIALOG
)")
  [ "$R" = "wake-failed:consent-dialog" ] \
    && ok "a full-size consent dialog at the bottom of the pane is still detected (#258)" \
    || bad "full dialog wake: last_tick_result=$R, wanted wake-failed:consent-dialog (#258)"
  # #261: a dialog that draws seconds after the pid appears (a slow start)
  # is still caught; one look 3s in used to miss it and record a started wake.
  R=$(consent_wake late '❯ 1. No, exit' 6)
  [ "$R" = "wake-failed:consent-dialog" ] \
    && ok "a consent dialog drawn 6s after the manager starts is detected (#261)" \
    || bad "late dialog wake: last_tick_result=$R, wanted wake-failed:consent-dialog (#261)"

  # #746 (#748): the session is alive but its manager pane is gone, so the sentinel opens a
  # window and types `cd <project>` there. A project path ending in `;` must survive tmux,
  # which drops the backslash of a trailing `\;`. tmux opens the
  # window in the sentinel's own directory, so a cd that fails goes unnoticed; a sibling
  # directory without the `;` is where the damaged cd would put the manager.
  P="$(new_project semi file)"; mv "$P" "$P;"; mkdir "$P"; P="$P;"
  printf '{"issueSource":"file","issueDir":"%s"}\n' "$P/.issues" > "$P/.autocoder.json"
  SBIN="$TMP/shim-semi"; mkdir -p "$SBIN"; cp "$SHIM/crontab" "$SBIN/crontab"
  printf '#!/bin/bash\npwd > %q\nsleep 120\n' "$TMP/semi-cwd" > "$SBIN/claude"; chmod +x "$SBIN/claude"
  SESSION="claude-semi-$$"
  seed_state "$P" '{"version":1,"last_duty_wake_at":"2020-01-01T00:00:00Z"}'
  env -i HOME="$FAKEHOME" PATH="$SBIN:$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux new-session -d -s "$SESSION" -n review -c "$TMP" -x 200 -y 50
  run_sentinel "$SBIN:$PATH" AUTOCODER_SESSION="$SESSION" AUTOCODER_MUX=tmux \
    AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=25 -- --once --project "$P" >/dev/null 2>&1
  [ "$(cat "$TMP/semi-cwd" 2>/dev/null)" = "$P" ] \
    && ok "a new manager window starts in a project path ending in ; (#746)" \
    || bad "new manager window: started in '$(cat "$TMP/semi-cwd" 2>/dev/null)', wanted '$P' (last tick: $(state_get_t "$P" last_tick_result))"
  WPID=$(manifest_manager_field "$(manifest_path_for_session "$P" "$SESSION")" pid)
  [ -n "$WPID" ] && CLEANUP_PIDS+=("$WPID")
  env -i HOME="$FAKEHOME" PATH="$SBIN:$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$SESSION" 2>/dev/null

  # ═══════════════════════════════════════════════════════════════════════════
  # 9. start-parallel-agents.sh --manager-only (U2): manifest shape
  # ═══════════════════════════════════════════════════════════════════════════
  P=$(new_project mgronly file)
  SESSION="claude-$(basename "$P")"
  # Strict: the launcher would otherwise probe other agents' logins, and on a
  # host with mise those probes run real CLIs (and let mise install them) under
  # the fake HOME; a later section's pane would then start a real claude.
  # new_project already wrote .autocoder.json with issueSource file and issueDir "$P/.issues" (#727).
  ( cd "$P" && env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
      AUTOCODER_STRICT_AGENT=1 \
      bash "$SCRIPTS/start-parallel-agents.sh" --manager-only --mux tmux --agent claude </dev/null ) >/dev/null 2>&1
  MF=$(manifest_path_for_session "$P" "$SESSION")
  if [ -f "$MF" ]; then
    ok "--manager-only wrote the swarm manifest"
    [ "$(manifest_get "$MF" 'len(m.get("workers", []))')" = "0" ] \
      && ok "--manager-only manifest has zero workers" \
      || bad "--manager-only workers: $(manifest_get "$MF" 'm.get("workers")')"
    [ "$(manifest_manager_field "$MF" marker)" = "AUTOCODER_MANAGER=$SESSION" ] \
      && ok "--manager-only manager entry carries the identity marker" \
      || bad "--manager-only marker: '$(manifest_manager_field "$MF" marker)'"
    [ -n "$(manifest_manager_field "$MF" tmuxTarget)" ] \
      && [ -n "$(manifest_manager_field "$MF" spawned_at)" ] \
      && ok "--manager-only manager entry has tmuxTarget and spawned_at" \
      || bad "--manager-only manager entry incomplete"
    [ -z "$(manifest_manager_field "$MF" pid)" ] \
      && ok "--manager-only records pid null (nothing dispatched)" \
      || bad "--manager-only recorded a pid: $(manifest_manager_field "$MF" pid)"
    [ "$(manifest_get "$MF" 'm.get("state")')" = "paused" ] \
      && ok "--manager-only swarm state is paused" \
      || bad "--manager-only state: $(manifest_get "$MF" 'm.get("state")')"
  else
    bad "--manager-only did not write a manifest at $MF"
  fi
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$SESSION" 2>/dev/null
fi

# ═════════════════════════════════════════════════════════════════════════════
# 8. Standing conditions: unchanged updatedAt is honoured (subtracted from the
#    banked predicate); a changed updatedAt drops the condition and wakes
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project stand github)
GH_FIXTURES="$TMP/ghfix-$(basename "$P")"
mkdir -p "$GH_FIXTURES"
echo '[{"number":42,"title":"t","body":"b","state":"OPEN","labels":[{"name":"awaiting-integration"}],"comments":[]}]' \
  > "$GH_FIXTURES/awaiting.json"
echo '2026-09-10T00:00:00Z' > "$GH_FIXTURES/updated_42"
cat > "$P/MANAGER-STATE.md" <<'EOF'
```sentinel-standing
SENTINEL-STANDING: 42 2026-09-10T00:00:00Z waiting on human
```
EOF
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\"}"
run_sentinel "$GHFIX_BIN:$BASEPATH" GH_FIXTURES="$GH_FIXTURES" -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
  && ok "standing condition subtracts its issue from the banked predicate" \
  || bad "standing kept: last_tick_result=$(state_get_t "$P" last_tick_result), wanted quiescent"
grep -q "SENTINEL-STANDING: 42" "$P/MANAGER-STATE.md" \
  && ok "unchanged updatedAt keeps the standing condition" \
  || bad "standing condition was dropped despite an unchanged updatedAt"
echo '2026-09-15T09:00:00Z' > "$GH_FIXTURES/updated_42"
run_sentinel "$GHFIX_BIN:$BASEPATH" GH_FIXTURES="$GH_FIXTURES" \
  AUTOCODER_MUX=tmux AUTOCODER_AGENT=bogusagent -- --once --project "$P" >/dev/null 2>&1
grep -q "SENTINEL-STANDING: 42" "$P/MANAGER-STATE.md" \
  && bad "changed updatedAt did not drop the standing condition" \
  || ok "changed updatedAt drops the standing condition from MANAGER-STATE.md"
grep -q "STANDING drop #42" "$P/.autocoder/sentinel.log" \
  && ok "the drop was logged with old→new updatedAt" \
  || bad "no STANDING drop log line"
[ "$(state_get_t "$P" last_tick_result)" = "wake-failed:banked" ] \
  && ok "the freed issue re-armed the banked wake predicate" \
  || bad "after drop: last_tick_result=$(state_get_t "$P" last_tick_result), wanted wake-failed:banked"

# 8k. A landing kept open by keepOpenOnLandLabels (#532) waits on a person: it is
#     not banked work, so it does not wake the swarm.
P=$(new_project keep github)
printf '{"issueSource":"github","keepOpenOnLandLabels":["needs-azure"]}\n' > "$P/.autocoder.json"
GH_FIXTURES="$TMP/ghfix-$(basename "$P")"
mkdir -p "$GH_FIXTURES"
echo '[{"number":43,"title":"t","body":"b","state":"OPEN","labels":[{"name":"awaiting-integration"},{"name":"needs-azure"}],"comments":[]}]' \
  > "$GH_FIXTURES/awaiting.json"
seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\"}"
run_sentinel "$GHFIX_BIN:$BASEPATH" GH_FIXTURES="$GH_FIXTURES" -- --once --project "$P" >/dev/null 2>&1
[ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
  && ok "a kept-open landing is not banked work" \
  || bad "kept-open landing woke the swarm: last_tick_result=$(state_get_t "$P" last_tick_result), wanted quiescent"

# ═════════════════════════════════════════════════════════════════════════════
# 10. Contended-lock escalation (#17/#30): while the tick lock is HELD, skips
#     self-escalate (notify + stalled:lock-held) instead of reading green; a
#     resumed tick reports the freeze before returning to quiescent.
# ═════════════════════════════════════════════════════════════════════════════
if ! command -v flock >/dev/null 2>&1; then
  echo "SKIP: flock not available for the lock-held escalation checks"
else
  P=$(new_project lockheld file)
  install_notify_hook "$P"
  mkdir -p "$P/.autocoder"
  seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\",\"last_tick_result\":\"quiescent\"}"
  # Hold well past the three skip ticks; released by kill below, so a slow
  # host can never race the holder's own exit.
  flock "$P/.autocoder/sentinel.tick.lock" -c 'sleep 60' &
  LOCKPID=$!
  CLEANUP_PIDS+=("$LOCKPID")
  sleep 0.3
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1   # skip 1
  [ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
    && ok "one skip below tolerance: state untouched" \
    || bad "first skip already rewrote state: $(state_get_t "$P" last_tick_result)"
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1   # skip 2 → tolerance
  [ "$(state_get_t "$P" last_tick_result)" = "stalled:lock-held" ] \
    && ok "skips at tolerance: state shows stalled:lock-held, not green (#17)" \
    || bad "held lock still reads $(state_get_t "$P" last_tick_result), wanted stalled:lock-held"
  grep -q "consecutive ticks skipped — tick lock held" "$P/.autocoder/notify.log" \
    && ok "the skip escalation fired the notify hook" \
    || bad "no lock-held escalation notify"
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1   # skip 3: one-shot
  [ "$(grep -c "consecutive ticks skipped" "$P/.autocoder/notify.log")" = "1" ] \
    && ok "the escalation notifies once, not on every later skip" \
    || bad "lock-held notify repeated: $(grep -c 'consecutive ticks skipped' "$P/.autocoder/notify.log") times"
  pkill -P "$LOCKPID" 2>/dev/null   # the sleep holds the inherited lock fd
  kill "$LOCKPID" 2>/dev/null
  wait "$LOCKPID" 2>/dev/null
  sleep 0.3
  run_sentinel "$BASEPATH" -- --once --project "$P" >/dev/null 2>&1   # clean resume
  grep -q "recovered after 3 skipped/errored ticks" "$P/.autocoder/notify.log" \
    && ok "the resuming tick reported the freeze before zeroing the debt (#30)" \
    || bad "no recovery notify after the lock freed"
  [ "$(state_get_t "$P" last_tick_result)" = "quiescent" ] \
    && [ "$(state_get_t "$P" consecutive_errors)" = "0" ] \
    && ok "after reporting, the sentinel returned to green" \
    || bad "post-recovery state: result=$(state_get_t "$P" last_tick_result) consec=$(state_get_t "$P" consecutive_errors)"
fi

# ═════════════════════════════════════════════════════════════════════════════
# 10b. A woken manager starts on an agent that can run: the swarm's agent
#      (gemini, not installed here) cannot, so the wake plans claude instead
#      and says why (quota_manager_agent).
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project wakeswitch file)
ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "switch wake" --body "b" >/dev/null
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=gemini AUTOCODER_STRICT_AGENT=0 \
  AUTOCODER_QUOTA_AUTH_CLAUDE='exit 0' \
  AUTOCODER_AGENT_PREFERENCE=claude,gemini \
  -- --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -q "gemini is not installed; starting on claude instead" \
  && ok "a wake whose agent cannot run says why it starts another" \
  || bad "no reason for the agent switch: $OUT"
echo "$OUT" | grep -q "Run /autocoder:manager-resume" \
  && ok "the switched wake prompts in claude's syntax" \
  || bad "switched wake prompt is not claude's: $OUT"

# ═════════════════════════════════════════════════════════════════════════════
# 11. Non-argv dispatch sends the wake prompt (#27): a gemini (agent-input)
#     wake types the SAME resume-then-loop prompt the argv path carries — with
#     bare command names (the autocoder: namespace is claude-only, #36 seam).
# ═════════════════════════════════════════════════════════════════════════════
P=$(new_project nonargv file)
ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "gemini wake" --body "b" >/dev/null
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=gemini \
  -- --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -q "after the TUI settles" \
  && ok "gemini wake plan uses the non-argv launch-then-type path" \
  || bad "gemini dry-run lacks the settle-then-type step: $OUT"
echo "$OUT" | grep -q "<send prompt> Run /manager-resume --non-interactive" \
  && ok "non-argv dispatch types the built wake prompt, bare-named (#27)" \
  || bad "non-argv prompt wrong or missing: $OUT"
echo "$OUT" | grep -q "autocoder:manager-resume" \
  && bad "gemini prompt uses the claude-only autocoder: namespace" \
  || ok "gemini prompt avoids the claude-only autocoder: namespace"

# Grok is the same non-argv shape: bare /manager-resume --non-interactive, then /monitor-loop.
P=$(new_project grokwake file)
ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
  --title "grok wake" --body "b" >/dev/null
OUT=$(run_sentinel "$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=grok \
  -- --dry-run --project "$P" 2>&1)
echo "$OUT" | grep -q "grok --trust --always-approve" \
  && ok "grok wake launches grok --trust --always-approve" \
  || bad "grok dry-run did not launch grok --trust --always-approve: $OUT"
echo "$OUT" | grep -q "<send prompt> Run /manager-resume --non-interactive" \
  && ok "grok wake types bare /manager-resume --non-interactive" \
  || bad "grok wake prompt wrong or missing: $OUT"
echo "$OUT" | grep -q "Then run /monitor-loop" \
  && ok "grok wake continues with bare /monitor-loop" \
  || bad "grok wake prompt lacks /monitor-loop: $OUT"
echo "$OUT" | grep -q "autocoder:" \
  && bad "grok prompt uses the claude-only autocoder: namespace" \
  || ok "grok prompt avoids the claude-only autocoder: namespace"
echo "$OUT" | grep -Eq -- '--yolo|dangerously-skip-permissions' \
  && bad "grok wake passes --yolo or dangerously-skip-permissions" \
  || ok "grok wake auto-approves with --always-approve only"

# ═════════════════════════════════════════════════════════════════════════════
# 12. Failed-wake pane cleanup (#28): when the sentinel created the manager
#     window this tick and the spawn dies, the failure path removes that
#     window — no window factory across ticks.
# ═════════════════════════════════════════════════════════════════════════════
if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not available for the failed-wake pane-cleanup check"
else
  CLAUDEDIE="$TMP/shim-claudedie"
  mkdir -p "$CLAUDEDIE"
  printf '#!/bin/bash\nexit 0\n' > "$CLAUDEDIE/claude"
  chmod +x "$CLAUDEDIE/claude"
  P=$(new_project wclean file)
  SESSION="claude-$(basename "$P")"
  ISSUE_DIR_PATH="$P/.issues" python3 "$SCRIPTS/issues-file.py" create \
    --title "doomed wake" --body "b" >/dev/null
  seed_state "$P" "{\"version\":1,\"last_duty_wake_at\":\"$NOW_ISO\"}"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux new-session -d -s "$SESSION" -n review -x 200 -y 50
  run_sentinel "$CLAUDEDIE:$BASEPATH" AUTOCODER_MUX=tmux \
    AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=2 -- --once --project "$P" >/dev/null 2>&1
  [ "$(state_get_t "$P" last_tick_result)" = "wake-failed:claimable" ] \
    && ok "instantly-dying agent produced a failed wake" \
    || bad "pane cleanup setup: last_tick_result=$(state_get_t "$P" last_tick_result)"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux list-windows -t "$SESSION" -F '#{window_name}' | grep -qx manager \
    && bad "failed wake leaked the manager window it created (#28)" \
    || ok "failed wake removed the window the sentinel created (#28)"
  grep -q "WAKE cleanup removed the tmux pane/workspace created this tick" "$P/.autocoder/sentinel.log" \
    && ok "the pane cleanup was logged" \
    || bad "no pane-cleanup log line"
  [ "$(state_get_t "$P" dedup.wake-failed.count)" = "1" ] \
    && ok "the failed wake counted toward the wake-failed backoff" \
    || bad "wake-failed count=$(state_get_t "$P" dedup.wake-failed.count), wanted 1"
  env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
    tmux kill-session -t "$SESSION" 2>/dev/null

  # #731: a wake with no manifest writes one. In a repository with no commits (as
  # new_project makes) its branch is one name, not git's "HEAD" plus the fallback.
  # A gemini manager: the .agent tree has no claude-worker-loop.sh to launch claude with.
  cp "$CLAUDEDIE/claude" "$CLAUDEDIE/gemini"
  for sentinel in "$SENTINEL" "$ROOT/.agent/scripts/idle-sentinel.sh"; do
    label=${sentinel#"$ROOT"/}
    P=$(new_project unborn file)
    SESSION="gemini-$(basename "$P")"
    seed_state "$P" '{"version":1,"last_duty_wake_at":"2020-01-01T00:00:00Z"}'
    env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
      tmux new-session -d -s "$SESSION" -n review -x 200 -y 50
    SENTINEL="$sentinel" run_sentinel "$CLAUDEDIE:$BASEPATH" AUTOCODER_MUX=tmux AUTOCODER_AGENT=gemini \
      AUTOCODER_SENTINEL_ACTIVITY_TIMEOUT=2 -- --once --project "$P" >/dev/null 2>&1
    GOT=$(jq -c .integrationBranch "$(manifest_path_for_session "$P" "$SESSION")" 2>&1)
    [ "$GOT" = '"main"' ] \
      && ok "$label: no commits: the manifest's branch is one name (#731)" \
      || bad "$label: no commits: integrationBranch=$GOT, wanted \"main\" (#731)"
    env -i HOME="$FAKEHOME" PATH="$BASEPATH" TMUX_TMPDIR="$TMUX_TMPDIR" TERM=xterm \
      tmux kill-session -t "$SESSION" 2>/dev/null
  done
fi

# ═════════════════════════════════════════════════════════════════════════════
# 13. --ensure against a temp-file-backed crontab fake (#10): idempotent
#     install, correct entry shape, loop detection, and exact-project
#     anchoring against sibling-prefix checkouts (#18). The default PATH shim
#     still guarantees nothing here can reach the real crontab.
# ═════════════════════════════════════════════════════════════════════════════
CRONSHIM="$TMP/shim-cronfake"
mkdir -p "$CRONSHIM"
cat > "$CRONSHIM/crontab" <<'EOF'
#!/bin/bash
# temp-file-backed crontab fake: -l prints, - replaces from stdin, -r clears.
# The replace path buffers stdin and renames atomically: in the sentinel's
# `( crontab -l; echo line ) | crontab -` pipeline both sides run
# concurrently, and truncating the store before -l reads it would lose
# entries the real crontab (read-all-then-replace) keeps.
STORE="${CRONTAB_STORE:?CRONTAB_STORE not set}"
case "${1:-}" in
  -l) [ -f "$STORE" ] && cat "$STORE"; exit 0 ;;
  -r) rm -f "$STORE"; exit 0 ;;
  -|"") tmp="$STORE.tmp.$$"; cat > "$tmp"; mv "$tmp" "$STORE"; exit 0 ;;
  *)  cat "$1" > "$STORE"; exit 0 ;;
esac
EOF
chmod +x "$CRONSHIM/crontab"

P=$(new_project ensure file)
STORE="$TMP/cronstore-main"
run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE" -- --ensure --project "$P" >/dev/null 2>&1
ENTRIES=$(grep -c -- "# autocoder-idle-sentinel:$P\$" "$STORE" 2>/dev/null)
[ "$ENTRIES" = "1" ] \
  && ok "--ensure installed exactly one cron entry" \
  || bad "--ensure entries=$ENTRIES, wanted 1: $(cat "$STORE" 2>/dev/null)"
LINE=$(grep -- "# autocoder-idle-sentinel:$P\$" "$STORE")
case "$LINE" in
  "*/15 * * * * "*) ok "cron entry uses the default 15m schedule" ;;
  *) bad "cron schedule wrong: $LINE" ;;
esac
echo "$LINE" | grep -q -- "--once" \
  && echo "$LINE" | grep -q "idle-sentinel.sh" \
  && echo "$LINE" | grep -qF "cd '$P'" \
  && ok "cron entry carries --once, the script path, and the project cd" \
  || bad "cron entry incomplete: $LINE"
[ "$(state_get_t "$P" scheduler_mode)" = "cron" ] \
  && ok "--ensure recorded scheduler_mode=cron" \
  || bad "scheduler_mode=$(state_get_t "$P" scheduler_mode), wanted cron"
OUT=$(run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE" -- --ensure --project "$P" 2>&1)
echo "$OUT" | grep -q "already scheduled via cron" \
  && ok "second --ensure detects the existing entry (idempotent)" \
  || bad "second --ensure did not detect the entry: $OUT"
[ "$(grep -c -- "# autocoder-idle-sentinel:$P\$" "$STORE")" = "1" ] \
  && ok "second --ensure did not double-install" \
  || bad "double-install: $(cat "$STORE")"

# Sibling-prefix anchoring (#18): an entry for <base>/proj-tui must not make
# --ensure for <base>/proj report "already scheduled".
BASE=$(mktemp -d "$TMP/prefixXXXXXX")
for d in proj proj-tui; do
  git init -q "$BASE/$d"
  mkdir -p "$BASE/$d/.issues"
  printf '{"issueSource":"file","issueDir":"%s"}\n' "$BASE/$d/.issues" > "$BASE/$d/.autocoder.json"
done
STORE2="$TMP/cronstore-prefix"
run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE2" -- --ensure --project "$BASE/proj-tui" >/dev/null 2>&1
OUT=$(run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE2" -- --ensure --project "$BASE/proj" 2>&1)
echo "$OUT" | grep -q "already scheduled" \
  && bad "sibling-prefix entry (proj-tui) satisfied --ensure for proj (#18)" \
  || ok "sibling-prefix cron entry does not mask this project (#18)"
[ "$(grep -c -- "# autocoder-idle-sentinel:$BASE/proj\$" "$STORE2")" = "1" ] \
  && [ "$(grep -c -- "# autocoder-idle-sentinel:$BASE/proj-tui\$" "$STORE2")" = "1" ] \
  && ok "both sibling projects hold exactly one entry each" \
  || bad "sibling entries wrong: $(cat "$STORE2")"

# A ' or % in the project path (#235): the cron line must still be one valid /bin/sh
# command (POSIX '\'' quoting, not bash %q) and cron-escaped (\% — cron turns a bare %
# into a newline), and a second --ensure must still find the entry by its mark.
QDIR="$TMP/it's 100% proj"
git init -q "$QDIR"; mkdir -p "$QDIR/.issues"
python3 -c 'import json,sys; json.dump({"issueSource":"file","issueDir":sys.argv[1]}, open(sys.argv[2],"w"))' "$QDIR/.issues" "$QDIR/.autocoder.json"
STORE4="$TMP/cronstore-quote"
run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE4" -- --ensure --project "$QDIR" >/dev/null 2>&1
QLINE=$(head -1 "$STORE4" 2>/dev/null)
# What cron hands to /bin/sh: fields 6+ with \% turned back into %.
QCMD=$(printf '%s\n' "$QLINE" | cut -d' ' -f6- | sed 's/\\%/%/g')
sh -n -c "$QCMD" 2>/dev/null && ok "quoted cron line parses under /bin/sh" || bad "cron line does not parse: $QLINE"
GOT=$(sh -c "${QCMD%% && *} && pwd" 2>/dev/null)
[ "$GOT" = "$QDIR" ] && ok "its cd lands in the project dir with ' and % in the path" \
  || bad "cd went to '$GOT', wanted '$QDIR' (line: $QLINE)"
printf '%s' "$QLINE" | grep -q '100\\%' && ok "the % is cron-escaped" || bad "unescaped % in: $QLINE"
OUT=$(run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE4" -- --ensure --project "$QDIR" 2>&1)
echo "$OUT" | grep -q "already scheduled via cron" && [ "$(grep -c autocoder-idle-sentinel "$STORE4")" -eq 1 ] \
  && ok "second --ensure finds the escaped entry (no double install)" \
  || bad "quoted-path entry not detected: $OUT / $(cat "$STORE4")"

# A newline in the path cannot be escaped in a crontab line (it would start a second
# cron job): --ensure must refuse and install nothing (#235).
NLDIR="$TMP/nl"$'\n''* * * * * touch /tmp/should-not-exist'
git init -q "$NLDIR"; mkdir -p "$NLDIR/.issues"
python3 -c 'import json,sys; json.dump({"issueSource":"file","issueDir":sys.argv[1]}, open(sys.argv[2],"w"))' "$NLDIR/.issues" "$NLDIR/.autocoder.json"
STORE5="$TMP/cronstore-newline"
OUT=$(run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE5" -- --ensure --project "$NLDIR" 2>&1)
[ ! -s "$STORE5" ] && ok "newline in the path: no cron entry installed" || bad "cron entry installed for a newline path: $(cat "$STORE5")"
echo "$OUT" | grep -q "Refusing to install a cron entry" && ok "newline in the path: --ensure says why" || bad "no refusal message: $OUT"

# Loop detection: a running --loop for THIS project blocks a cron install.
P=$(new_project ensloop file)
STORE3="$TMP/cronstore-loop"
run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE3" AUTOCODER_SENTINEL_INTERVAL=120 \
  -- --loop --project "$P" >/dev/null 2>&1 &
LOOPPID=$!
CLEANUP_PIDS+=("$LOOPPID")
sleep 1.5
OUT=$(run_sentinel "$CRONSHIM:$BASEPATH" CRONTAB_STORE="$STORE3" -- --ensure --project "$P" 2>&1)
echo "$OUT" | grep -q "already scheduled via loop" \
  && ok "--ensure detects a running --loop for this project" \
  || bad "--ensure missed the running loop: $OUT"
grep -q -- "# autocoder-idle-sentinel:$P\$" "$STORE3" 2>/dev/null \
  && bad "--ensure installed a cron entry despite the running loop" \
  || ok "--ensure did not double-install over the loop"
pkill -P "$LOOPPID" 2>/dev/null
kill "$LOOPPID" 2>/dev/null
wait "$LOOPPID" 2>/dev/null

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
