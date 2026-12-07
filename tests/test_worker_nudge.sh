#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_nudge.sh — pins worker-nudge.sh (#563): one line of text to the idle pane of the
# worker that holds an issue, found through the swarm manifest, with a `hold-nudged` event on a send.
# A busy pane, a missing worktree or pane, a refused send, and --dry-run never send.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-nudge.sh"
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_contains() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1 — '$2' not in: $3"; fi; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

REPO="$T/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
ISSUES="$T/.issues"
mkdir -p "$ISSUES/open" "$ISSUES/working" "$ISSUES/blocked" "$ISSUES/closed"
printf '{"issueSource": "file", "issueDir": "%s"}\n' "$ISSUES" > "$REPO/.autocoder.json"
for n in 101 202 303; do printf -- '---\ntitle: issue %s\nlabels: [P2, working]\n---\nbody\n' "$n" > "$ISSUES/working/$n.md"; done
git -C "$REPO" worktree add -q "$T/wt-101" -b feature/issue-101 HEAD
git -C "$REPO" worktree add -q "$T/wt-202" -b feature/issue-202 HEAD
write_manifest() {
  mkdir -p "$REPO/.autocoder/swarm"
  python3 - "$REPO/.autocoder/swarm/s.json" "$T" <<'PY'
import json, sys
path, t = sys.argv[1:]
json.dump({"session": "s", "workers": [
  {"number": 1, "worktree": f"{t}/wt-101", "tmuxTarget": "%101", "state": "running"},
  {"number": 2, "worktree": f"{t}/wt-202", "tmuxTarget": "%202", "state": "running"}]}, open(path, "w"))
PY
}

cat > "$T/bin/tmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$TMUX_ARGV_CAPTURE"
case "$1" in capture-pane) printf '\n\n❯\n' ;; send-keys) [ -n "${TMUX_SEND_FAIL:-}" ] && exit 1; exit 0 ;; *) exit 0 ;; esac
STUB
cat > "$T/bin/worker-idle" <<'STUB'
#!/bin/bash
pane=""; while [ $# -gt 0 ]; do case "$1" in --pane) pane="$2"; shift 2 ;; *) shift ;; esac; done
case " ${IDLE_BUSY_PANES:-} " in *" $pane "*) exit 1 ;; esac
case " ${IDLE_UNKNOWN_PANES:-} " in *" $pane "*) exit 2 ;; esac
exit 0
STUB
chmod +x "$T/bin/tmux" "$T/bin/worker-idle"

nudge() { # nudge <args...>: sets OUT and RC
  : > "$T/argv"
  OUT=$(cd "$REPO" && PATH="$T/bin:$PATH" TMUX_ARGV_CAPTURE="$T/argv" AUTOCODER_WORKER_IDLE="$T/bin/worker-idle" \
    AUTOCODER_MUX=tmux AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_ISSUE_EVENTS="$T/events.jsonl" HOME="$T/home" \
    bash "$SCRIPT" "$@" 2>&1); RC=$?
}
sends() { local c; c=$(grep -c '^send-keys' "$T/argv" 2>/dev/null); echo "${c:-0}"; }

echo "=== no swarm manifest: exit 2, nothing sent ==="
nudge --issue 101 --text "rebase please"
[ "$RC" -eq 2 ] && pass "no manifest: exit 2" || fail "no manifest: exit $RC ($OUT)"
[ "$(sends)" -eq 0 ] && pass "no manifest: nothing sent" || fail "no manifest: sent: $(cat "$T/argv")"
assert_contains "no manifest: says no pane" "no-pane" "$OUT"

write_manifest
echo "=== the idle worker's pane is sent the text once, and the event is written ==="
nudge --issue 101 --text "rebase please"
[ "$RC" -eq 0 ] && pass "sent: exit 0" || fail "sent: exit $RC ($OUT)"
grep -q -- '-t %101 rebase please' "$T/argv" && pass "sent: the text went to the worker's pane" || fail "sent: argv: $(cat "$T/argv")"
[ "$(grep -c -- 'rebase please' "$T/argv")" -eq 1 ] && pass "sent: once" || fail "sent: $(grep -c -- 'rebase please' "$T/argv") times"
grep -q '"issue":101,"worker":"wt-101","branch":"feature/issue-101","event":"hold-nudged"' "$T/events.jsonl" \
  && pass "sent: a hold-nudged event for #101" || fail "sent: events: $(cat "$T/events.jsonl" 2>/dev/null)"

echo "=== a busy pane: exit 1, nothing sent, no event ==="
: > "$T/events.jsonl"
IDLE_BUSY_PANES="%202" nudge --issue 202 --text "rebase please"
[ "$RC" -eq 1 ] && pass "busy: exit 1" || fail "busy: exit $RC ($OUT)"
[ "$(sends)" -eq 0 ] && pass "busy: nothing sent" || fail "busy: sent: $(cat "$T/argv")"
[ ! -s "$T/events.jsonl" ] && pass "busy: no event" || fail "busy: events: $(cat "$T/events.jsonl")"

echo "=== no worktree names the issue: exit 2 ==="
nudge --issue 303 --text "rebase please"
[ "$RC" -eq 2 ] && pass "no worktree: exit 2" || fail "no worktree: exit $RC ($OUT)"
assert_contains "no worktree: says so" "no-worktree" "$OUT"

echo "=== --dry-run and --json: says what it would send, sends nothing ==="
nudge --issue 101 --text "rebase please" --dry-run --json
[ "$RC" -eq 0 ] && pass "dry-run: exit 0" || fail "dry-run: exit $RC ($OUT)"
[ "$(sends)" -eq 0 ] && pass "dry-run: nothing sent" || fail "dry-run: sent: $(cat "$T/argv")"
printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["result"]=="dry-run" and d["pane"]=="%101" else 1)' \
  && pass "json: one object naming the result and the pane" || fail "json: $OUT"

echo "=== an unprobeable pane: exit 1, nothing sent ==="
IDLE_UNKNOWN_PANES="%101" nudge --issue 101 --text "rebase please"
[ "$RC" -eq 1 ] && pass "unprobeable: exit 1" || fail "unprobeable: exit $RC ($OUT)"
[ "$(sends)" -eq 0 ] && pass "unprobeable: nothing sent" || fail "unprobeable: sent: $(cat "$T/argv")"

echo "=== a send that fails: exit 3, no event ==="
: > "$T/events.jsonl"
TMUX_SEND_FAIL=1 nudge --issue 101 --text "rebase please"
[ "$RC" -eq 3 ] && pass "send failed: exit 3" || fail "send failed: exit $RC ($OUT)"
[ ! -s "$T/events.jsonl" ] && pass "send failed: no event" || fail "send failed: events: $(cat "$T/events.jsonl")"

echo "=== bad usage: exit 2, never a hang ==="
nudge --text "x"
[ "$RC" -eq 2 ] && pass "no --issue: exit 2" || fail "no --issue: exit $RC"
OUT=$(timeout 10 bash "$SCRIPT" --issue 2>&1); RC=$?
[ "$RC" -eq 2 ] && pass "a trailing --issue with no value: exit 2" || fail "trailing --issue: exit $RC ($OUT)"
OUT=$(timeout 10 bash "$SCRIPT" --issue 5 --text 2>&1); RC=$?
[ "$RC" -eq 2 ] && pass "a trailing --text with no value: exit 2" || fail "trailing --text: exit $RC ($OUT)"

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
