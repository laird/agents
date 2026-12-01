#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_security_tick.sh — security-tick.sh (#488, #482).
#
# The tick runs scan → currency → file at most once per interval per repository,
# never fails or blocks, and is started detached by fix-loop-gate.sh. Here the three
# sub-scripts are stubs that record each call, so no scanner, `gh` or tracker is touched.

PASS=0; FAIL=0
REAL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/../plugins/autocoder/scripts" && pwd)"

ok()    { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()   { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }

export AUTOCODER_SECURITY_TICK=1   # the prelude turns it off for every other test
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# A script dir holding the real tick and repo-id-fns.sh beside stub sub-scripts.
# STUB_MODE (ok | fail | hang | slow) picks how the scan behaves.
make_scripts() {
  local d="$1"; mkdir -p "$d"
  cp "$REAL_DIR/security-tick.sh" "$REAL_DIR/repo-id-fns.sh" "$d/"
  cat > "$d/security-scan.sh" <<'EOF'
#!/bin/bash
echo "scan $*" >> "$CALLS"
case "${STUB_MODE:-ok}" in
  fail) echo "scanner broke" >&2; exit 3 ;;
  hang) sleep 60 ;;
  slow) sleep 2 ;;
esac
echo '{"key":"osv:npm:x:1","kind":"security"}'
EOF
  cat > "$d/dependency-currency.sh" <<'EOF'
#!/bin/bash
echo "currency $*" >> "$CALLS"
echo '{"key":"outdated:npm:minor-patch","kind":"dependency"}'
EOF
  cat > "$d/security-file-findings.sh" <<'EOF'
#!/bin/bash
echo "file $(grep -c . "$1")" >> "$CALLS"
EOF
}

new_repo() {   # new_repo <dir> [config-json]
  mkdir -p "$1"; git -C "$1" init -q
  [ -n "${2:-}" ] && printf '%s\n' "$2" > "$1/.autocoder.json"
  return 0
}
runs() { grep -c '^scan ' "$CALLS" 2>/dev/null || echo 0; }
stamp_file() { ls "$XDG_STATE_HOME"/autocoder/security-tick-*.stamp 2>/dev/null | head -1; }

S="$TMP/scripts"; make_scripts "$S"
TICK="$S/security-tick.sh"

# ── 1. Runs once, then not again within the interval; again after it ──────
export XDG_STATE_HOME="$TMP/state1"; export CALLS="$TMP/calls1"
R="$TMP/repo1"; new_repo "$R"
bash "$TICK" --repo "$R" 2>/dev/null; check "first tick runs" "$(runs)" "1"
check "the run files what scan and currency printed" "$(grep '^file ' "$CALLS")" "file 2"
check "currency is pointed at the repo" "$(grep '^currency ' "$CALLS")" "currency --dir $R"
bash "$TICK" --repo "$R" 2>/dev/null; check "second tick within the interval is a no-op" "$(runs)" "1"
echo $(( $(date +%s) - 86400 - 5 )) > "$(stamp_file)"
bash "$TICK" --repo "$R" 2>/dev/null; check "after the default 24h interval it runs again" "$(runs)" "2"

# intervalHours from .autocoder.json
export XDG_STATE_HOME="$TMP/state1b"; export CALLS="$TMP/calls1b"
R="$TMP/repo1b"; new_repo "$R" '{"issueSource":"file","security":{"intervalHours":1}}'
bash "$TICK" --repo "$R" 2>/dev/null
echo $(( $(date +%s) - 3600 - 5 )) > "$(stamp_file)"
bash "$TICK" --repo "$R" 2>/dev/null; check "intervalHours: 1 runs again after an hour" "$(runs)" "2"
echo $(( $(date +%s) - 1800 )) > "$(stamp_file)"
bash "$TICK" --repo "$R" 2>/dev/null; check "intervalHours: 1 does not run after half an hour" "$(runs)" "2"

# ── 2. enabled: false never runs, and the env switch turns it off ───────────
export XDG_STATE_HOME="$TMP/state2"; export CALLS="$TMP/calls2"
R="$TMP/repo2"; new_repo "$R" '{"issueSource":"file","security":{"enabled":false}}'
bash "$TICK" --repo "$R" 2>/dev/null; bash "$TICK" --repo "$R" 2>/dev/null
check "enabled: false never runs" "$(runs)" "0"
check "enabled: false writes no stamp" "$(stamp_file)" ""
R="$TMP/repo2b"; new_repo "$R"
AUTOCODER_SECURITY_TICK=0 bash "$TICK" --repo "$R" 2>/dev/null
check "AUTOCODER_SECURITY_TICK=0 never runs" "$(runs)" "0"
R="$TMP/repo2c"; new_repo "$R" '{ not json'
bash "$TICK" --repo "$R" 2>/dev/null; check "an unreadable .autocoder.json falls back to the defaults" "$(runs)" "1"

# ── 3. A failing or hanging sub-script neither fails nor blocks the tick ────
export XDG_STATE_HOME="$TMP/state3"; export CALLS="$TMP/calls3"
R="$TMP/repo3"; new_repo "$R"
STUB_MODE=fail bash "$TICK" --repo "$R" 2>/dev/null; rc=$?
check "a failing scan still exits 0" "$rc" "0"
check "a failing scan still runs currency and the filer" "$(grep -c '^currency \|^file ' "$CALLS")" "2"
grep -q "scan: exited 3" "$XDG_STATE_HOME"/autocoder/security-tick-*.log && ok "the failure is logged" || bad "the failure is logged"

export XDG_STATE_HOME="$TMP/state3b"; export CALLS="$TMP/calls3b"
R="$TMP/repo3b"; new_repo "$R"
start=$(date +%s)
STUB_MODE=hang AUTOCODER_SECURITY_TICK_TIMEOUT=2 bash "$TICK" --repo "$R" 2>/dev/null; rc=$?
took=$(( $(date +%s) - start ))
check "a hanging scan still exits 0" "$rc" "0"
[ "$took" -lt 30 ] && ok "a hanging scan is cut off by the step timeout (${took}s)" || bad "a hanging scan took ${took}s"
grep -q "scan: timed out" "$XDG_STATE_HOME"/autocoder/security-tick-*.log && ok "the timeout is logged" || bad "the timeout is logged"
check "after a timed-out scan the filer still runs" "$(grep -c '^file ' "$CALLS")" "1"

# --detach returns at once, even with a hanging scan, and the work happens behind it.
export XDG_STATE_HOME="$TMP/state3c"; export CALLS="$TMP/calls3c"
R="$TMP/repo3c"; new_repo "$R"
start=$(date +%s)
STUB_MODE=hang AUTOCODER_SECURITY_TICK_TIMEOUT=3 bash "$TICK" --repo "$R" --detach; rc=$?
took=$(( $(date +%s) - start ))
check "--detach exits 0" "$rc" "0"
[ "$took" -lt 2 ] && ok "--detach returns at once (${took}s) with a hanging scan" || bad "--detach took ${took}s"
for _ in $(seq 1 60); do grep -q '^file ' "$CALLS" 2>/dev/null && break; sleep 0.25; done
check "the detached run finishes in the background" "$(grep -c '^file ' "$CALLS" 2>/dev/null)" "1"

# ── 4. Two workers on one repo run it at most once per interval ─────────────
export XDG_STATE_HOME="$TMP/state4"; export CALLS="$TMP/calls4"
R="$TMP/repo4"; new_repo "$R"
git -C "$R" commit -q --allow-empty -m init
git -C "$R" worktree add -q "$TMP/repo4-wt" 2>/dev/null
STUB_MODE=slow bash "$TICK" --repo "$R" 2>/dev/null &
p1=$!
STUB_MODE=slow bash "$TICK" --repo "$TMP/repo4-wt" 2>/dev/null &
p2=$!
STUB_MODE=slow bash "$TICK" --repo "$R" 2>/dev/null &
p3=$!
wait "$p1" "$p2" "$p3"
check "three concurrent ticks from two worktrees run it once" "$(runs)" "1"
bash "$TICK" --repo "$TMP/repo4-wt" 2>/dev/null
check "the other worktree's next tick sees the shared stamp" "$(runs)" "1"

# ── 4b. Without flock: the mkdir lock, and a stale one left by a killed run ──
export XDG_STATE_HOME="$TMP/state4b"; export CALLS="$TMP/calls4b"
R="$TMP/repo4b"; new_repo "$R"
export AUTOCODER_SECURITY_TICK_NO_FLOCK=1
STUB_MODE=slow bash "$TICK" --repo "$R" 2>/dev/null & p1=$!
STUB_MODE=slow bash "$TICK" --repo "$R" 2>/dev/null & p2=$!
wait "$p1" "$p2"
check "without flock, two concurrent ticks run it once" "$(runs)" "1"
LOCKD="$(ls -d "$XDG_STATE_HOME"/autocoder/security-tick-*.lock.d 2>/dev/null)"
check "the mkdir lock is removed after the run" "$LOCKD" ""
BASE="$(stamp_file)"; BASE="${BASE%.stamp}"
rm -f "$BASE.stamp"
sleep 30 & live=$!
mkdir "$BASE.lock.d"; echo "$live" > "$BASE.lock.d/pid"
bash "$TICK" --repo "$R" 2>/dev/null
check "a lock held by a live process is respected" "$(runs)" "1"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
bash "$TICK" --repo "$R" 2>/dev/null
check "a lock left by a dead process is taken over" "$(runs)" "2"
unset AUTOCODER_SECURITY_TICK_NO_FLOCK

# A bare --repo neither loops nor fails.
timeout 5 bash "$TICK" --repo 2>/dev/null; check "a bare --repo exits 0 at once" "$?" "0"

# ── 5. The gate starts it, detached, before the pick ────────────────────────
GATE="$REAL_DIR/fix-loop-gate.sh"
hook=$(grep -n 'security-tick.sh" --detach' "$GATE" | head -1 | cut -d: -f1)
resume=$(grep -n '^# ── 0\. Resume' "$GATE" | head -1 | cut -d: -f1)
[ -n "$hook" ] && [ -n "$resume" ] && [ "$hook" -lt "$resume" ] \
  && ok "fix-loop-gate.sh starts the tick detached before the resume step and the pick" \
  || bad "fix-loop-gate.sh does not start security-tick.sh --detach before the pick (hook=$hook resume=$resume)"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
