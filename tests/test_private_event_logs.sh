#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_private_event_logs.sh — every test keeps its events out of the real logs (#255).
#
# A test run on its own, outside run-shell-suite.sh, used to append fake claim,
# release and merge events to ~/.local/state/autocoder/*-events.jsonl, which
# /retro reads. tests/lib/private-event-logs.sh points both logs elsewhere; this
# checks that every test sources it and that it does what it says.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRELUDE="$ROOT/tests/lib/private-event-logs.sh"
LIB="$ROOT/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

echo "=== every tests/test_*.sh sources the prelude on line 2 ==="
missing=""
for t in "$ROOT"/tests/test_*.sh; do
  sed -n 2p "$t" | grep -q '^source .*/lib/private-event-logs\.sh"' || missing="$missing $(basename "$t")"
done
if [ -z "$missing" ]; then
  ok "all tests source tests/lib/private-event-logs.sh"
else
  bad "missing the prelude:$missing"
  echo "    add as line 2: source \"\$(dirname \"\${BASH_SOURCE[0]}\")/lib/private-event-logs.sh\""
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAKE_HOME="$TMP/home"
mkdir -p "$FAKE_HOME"

echo "=== a standalone run writes events to private files, not under HOME ==="
out=$(env -u AUTOCODER_ISSUE_EVENTS -u AUTOCODER_MERGE_EVENTS -u XDG_STATE_HOME \
        HOME="$FAKE_HOME" TMPDIR="$TMP" bash -c '
  source "$1"
  source "$2/issue-events-lib.sh"
  issue_event claim 7
  printf "%s\n%s\n" "$AUTOCODER_ISSUE_EVENTS" "$AUTOCODER_MERGE_EVENTS"
' _ "$PRELUDE" "$LIB")
issue_log=$(sed -n 1p <<<"$out"); merge_log=$(sed -n 2p <<<"$out")
case "$issue_log" in "$TMP"/test-issue-events.*) ok "issue log is a private temp file" ;; *) bad "issue log is '$issue_log'" ;; esac
case "$merge_log" in "$TMP"/test-merge-events.*) ok "merge log is a private temp file" ;; *) bad "merge log is '$merge_log'" ;; esac
if grep -q '"claim"' "$issue_log" 2>/dev/null; then ok "the event went to the private log"; else bad "no claim event in '$issue_log'"; fi
if [ -z "$(find "$FAKE_HOME" -name '*events.jsonl' 2>/dev/null)" ]; then
  ok "nothing written under HOME"
else
  bad "event log written under HOME: $(find "$FAKE_HOME" -name '*events.jsonl')"
fi

echo "=== a failed mktemp falls back to /tmp, never an empty path ==="
got=$(env -u AUTOCODER_ISSUE_EVENTS -u AUTOCODER_MERGE_EVENTS TMPDIR="$TMP/no-such-dir" bash -c '
  source "$1"; printf "%s" "$AUTOCODER_ISSUE_EVENTS"' _ "$PRELUDE")
case "$got" in /tmp/test-issue-events.*) ok "fell back to /tmp"; rm -f -- "$got" ;; *) bad "issue log is '$got'" ;; esac

echo "=== a log the caller exported is kept ==="
got=$(AUTOCODER_ISSUE_EVENTS="$TMP/mine.jsonl" AUTOCODER_MERGE_EVENTS="$TMP/m.jsonl" bash -c '
  source "$1"; printf "%s %s" "$AUTOCODER_ISSUE_EVENTS" "$AUTOCODER_MERGE_EVENTS"' _ "$PRELUDE")
[ "$got" = "$TMP/mine.jsonl $TMP/m.jsonl" ] && ok "inherited paths kept" || bad "inherited paths replaced: $got"

echo "=== the user's Claude config is out of reach (#720) ==="
got=$(CLAUDE_CONFIG_DIR="$TMP/real-claude" TMPDIR="$TMP" env -u TEST_REAL_CLAUDE_CONFIG_DIR HOME="$FAKE_HOME" bash -c '
  source "$1"; source "$2/worker-launch-lib.sh"; ensure_statusline --quiet
  printf "%s|%s" "$CLAUDE_CONFIG_DIR" "$TEST_REAL_CLAUDE_CONFIG_DIR"' _ "$PRELUDE" "$LIB")
case "$got" in "$TMP"/test-claude-config.*"|$TMP/real-claude") ok "private config dir set, the inherited one kept by name" ;; *) bad "config dirs are '$got'" ;; esac
[ -f "${got%%|*}/autocoder-statusline.sh" ] && [ ! -e "$TMP/real-claude" ] && [ ! -e "$FAKE_HOME/.claude" ] \
  && ok "a status line install stays in the private dir" || bad "the status line install reached the real config (dirs: $got)"
got=$(env -u CLAUDE_CONFIG_DIR -u TEST_REAL_CLAUDE_CONFIG_DIR TMPDIR="$TMP" bash -c '
  source "$1"; bash -c '\''source "$1"; printf "%s" "[$TEST_REAL_CLAUDE_CONFIG_DIR]"'\'' _ "$1"' _ "$PRELUDE")
[ "$got" = "[]" ] && ok "a nested test does not take the outer private dir for the real one" || bad "nested real config is '$got'"

echo "=== the merge job's context variables are dropped (#327) ==="
JOB_VARS="AUTOCODER_GATE_RETEST_FILES AUTOCODER_GATE_RETEST_DIR AUTOCODER_LANDING_REPO AUTOCODER_LANDING_BATCH AUTOCODER_LANDING_MEMBERS AUTOCODER_STAGE_TIMINGS_FILE AUTOCODER_SCRIPTS_DIR AUTOCODER_MERGE_ATTEMPT AUTOCODER_LANDING_LEASE_HELD"
got=$(env $(for v in $JOB_VARS; do printf '%s=leak ' "$v"; done) TMPDIR="$TMP" bash -c '
  source "$1"; for v in $2; do [ -z "${!v+set}" ] || printf "%s " "$v"; done' _ "$PRELUDE" "$JOB_VARS")
[ -z "$got" ] && ok "the prelude drops every merge-job variable" || bad "still set after the prelude: $got"
got=$(env $(for v in $JOB_VARS; do printf '%s=leak ' "$v"; done) bash -c '
  source "$1"; for v in $2; do [ -z "${!v+set}" ] || printf "%s " "$v"; done' _ "$ROOT/tests/lib/merge-job-env.sh" "$JOB_VARS")
[ -z "$got" ] && ok "merge-job-env.sh drops every merge-job variable" || bad "merge-job-env.sh left: $got"
grep -q '^source "$ROOT/tests/lib/merge-job-env.sh"' "$ROOT/tests/run-shell-suite.sh" \
  && ok "run-shell-suite.sh drops them for the whole suite (pytest files too)" || bad "run-shell-suite.sh does not source merge-job-env.sh"

echo "=== the developer's herdr session is unreachable (#461) ==="
HERDR_VARS="HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_BIN_PATH"
for lib in "$PRELUDE" "$ROOT/tests/lib/no-real-herdr.sh"; do
  got=$(env HERDR_ENV=1 HERDR_PANE_ID=w1:p1 HERDR_TAB_ID=w1:t1 HERDR_WORKSPACE_ID=w1 HERDR_BIN_PATH=/x/herdr \
        HERDR_SOCKET_PATH="$HOME/.config/herdr/herdr.sock" TMPDIR="$TMP" bash -c '
    source "$1"; for v in $2; do [ -z "${!v+set}" ] || printf "%s " "$v"; done
    printf "|%s" "$HERDR_SOCKET_PATH"' _ "$lib" "$HERDR_VARS")
  left=${got%%|*}; sock=${got#*|}
  [ -z "$left" ] && ok "$(basename "$lib") drops the herdr pane variables" || bad "$(basename "$lib") left: $left"
  case "$sock" in
    "$TMP"/test-no-herdr.*/herdr.sock) [ ! -e "$sock" ] && [ "$(stat -c %a "$(dirname "$sock")")" = 700 ] \
        && ok "$(basename "$lib") points HERDR_SOCKET_PATH at a dead socket in a private dir" \
        || bad "$(basename "$lib"): socket '$sock' exists or its dir is not 0700" ;;
    *) bad "$(basename "$lib") left HERDR_SOCKET_PATH at '$sock'" ;;
  esac
done
grep -q '^source "$ROOT/tests/lib/no-real-herdr.sh"' "$ROOT/tests/run-shell-suite.sh" \
  && ok "run-shell-suite.sh cuts off herdr for the whole suite (pytest files too)" || bad "run-shell-suite.sh does not source no-real-herdr.sh"
# The live check: when herdr answers on its default socket (a developer's session,
# real HOME), the prelude must make it unreachable. This file's own prelude already
# moved HERDR_SOCKET_PATH, so probe the default with the variable dropped.
if command -v herdr >/dev/null 2>&1 && env -u HERDR_SOCKET_PATH timeout 5 herdr workspace list >/dev/null 2>&1; then
  if bash -c 'source "$1"; timeout 5 herdr workspace list' _ "$PRELUDE" >/dev/null 2>&1; then
    bad "a test still reaches the running herdr server after the prelude"
  else
    ok "the running herdr server is unreachable after the prelude"
  fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
