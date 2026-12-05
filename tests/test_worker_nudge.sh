#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worker_nudge.sh — pins worker-nudge.sh: one message typed into the pane of the worker
# who owns an issue, an idle pane only, with a `hold-nudged` lifecycle event; every other state is
# an exit status and a last line that says why, never a send.
#
# The fleet is a scratch repository with one worktree per issue (the branch names the issue), a
# swarm manifest naming each worktree's tmux pane, a fake `tmux` on PATH that records every send,
# and a fake worker-idle that reads a list of busy panes. The same shape as the verdict watchdog's
# test, since the two scripts share worker-pane-lib.sh.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-nudge.sh"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_contains() { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1 — '$2' not in: $3"; fi; }
assert_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi; }

T=$(mktemp -d)
cleanup() { rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin" "$T/home"

REPO="$T/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
ISSUES="$T/.issues"
mkdir -p "$ISSUES/open" "$ISSUES/working" "$ISSUES/blocked" "$ISSUES/closed"
printf '{"issueSource": "file", "issueDir": "%s"}\n' "$ISSUES" > "$REPO/.autocoder.json"
for n in 101 303 404; do printf -- '---\ntitle: issue %s\nlabels: [P2, working]\n---\nbody of %s\n' "$n" "$n" > "$ISSUES/working/$n.md"; done
git -C "$REPO" worktree add -q "$T/wt-101" -b feature/issue-101 HEAD 2>/dev/null
git -C "$REPO" worktree add -q "$T/wt-303" -b 303-a-slug HEAD 2>/dev/null
git -C "$REPO" worktree add -q "$T/wt-404" -b feature/issue-404 HEAD 2>/dev/null
mkdir -p "$REPO/.autocoder/swarm"
python3 - "$REPO/.autocoder/swarm/s.json" "$T" <<'PY'
import json, sys
path, t = sys.argv[1:]
workers = [{"number": 1, "worktree": f"{t}/wt-101", "tmuxTarget": "%101", "cmuxWorkspace": None, "herdrPane": None, "state": "running"},
           {"number": 2, "worktree": f"{t}/wt-303", "tmuxTarget": "%303", "cmuxWorkspace": None, "herdrPane": None, "state": "running"},
           {"number": 3, "worktree": f"{t}/wt-404", "tmuxTarget": None, "cmuxWorkspace": None, "herdrPane": None, "state": "running"}]
json.dump({"session": "s", "workers": workers}, open(path, "w"), indent=1)
PY

cat > "$T/bin/tmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$TMUX_ARGV_CAPTURE"
case "$1" in
  capture-pane) printf '\n\n❯\n' ;;
  *) exit 0 ;;
esac
STUB
cat > "$T/bin/worker-idle" <<'STUB'
#!/bin/bash
pane=""; while [ $# -gt 0 ]; do case "$1" in --pane) pane="$2"; shift 2 ;; *) shift ;; esac; done
case " ${IDLE_BUSY_PANES:-} " in *" $pane "*) exit 1 ;; esac
exit 0
STUB
chmod +x "$T/bin/tmux" "$T/bin/worker-idle"

run() { # run <args...>; prints the output, leaves the exit status in RC
  : > "$T/argv"
  OUT=$(PATH="$T/bin:$PATH" TMUX_ARGV_CAPTURE="$T/argv" IDLE_BUSY_PANES="%303" AUTOCODER_WORKER_IDLE="$T/bin/worker-idle" \
    AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_ISSUE_EVENTS="$T/events.jsonl" HOME="$T/home" \
    bash "$SCRIPT" --repo "$REPO" --mux tmux "$@" 2>&1); RC=$?
  printf '%s' "$OUT"
  return "$RC"
}
sends() { grep -E '^send-keys' "$T/argv" || true; }

# ── Dry run: resolved and probed, nothing typed, nothing recorded ────────────────────────
OUT=$(run --issue 101 --text 'rebase please' --dry-run); RC=$?
assert_eq "dry-run exits 0" 0 "$RC"
assert_contains "dry-run names the idle pane and types nothing" "worker-nudge: #101 would-send (idle pane %101; dry run, nothing typed)" "$OUT"
[ -z "$(sends)" ] && pass "dry-run: zero sends" || fail "dry-run: zero sends — $(sends)"
[ ! -s "$T/events.jsonl" ] && pass "dry-run: no lifecycle event" || fail "dry-run: events recorded: $(cat "$T/events.jsonl")"

# ── An idle pane gets the text, once, with the event ─────────────────────────────────────
OUT=$(run --issue 101 --text 'rebase please: files/a.txt' --tip abc1234567 --json); RC=$?
assert_eq "an idle pane: exit 0" 0 "$RC"
assert_contains "the last line says sent and names the pane" "worker-nudge: #101 sent (typed into %101)" "$OUT"
assert_contains "--json carries the facts" '"issue": "101", "outcome": "sent", "worktree": "'"$T"'/wt-101", "pane": "%101", "mux": "tmux", "tip": "abc1234567"' "$OUT"
assert_contains "the text is typed into the pane" "send-keys -t %101 rebase please: files/a.txt" "$(sends)"
assert_eq "text then Enter: two send-keys" 2 "$(sends | wc -l | tr -d ' ')"
EV=$(cat "$T/events.jsonl" 2>/dev/null)
assert_contains "a hold-nudged event names the issue" '"issue":101' "$EV"
assert_contains "the event is hold-nudged" '"event":"hold-nudged"' "$EV"
assert_contains "the event carries the pane" '"pane":"%101"' "$EV"
assert_contains "the event carries the tip" '"tip":"abc1234567"' "$EV"

# ── A busy pane: nothing typed, exit 1 (the caller tries again later) ────────────────────
OUT=$(run --issue 303 --text 'rebase please'); RC=$?
assert_eq "a busy pane: exit 1" 1 "$RC"
assert_contains "the last line says busy" "worker-nudge: #303 busy (the pane %303 is working; nothing typed)" "$OUT"
[ -z "$(sends)" ] && pass "busy: zero sends" || fail "busy: zero sends — $(sends)"

# ── No pane in the manifest, no worktree at all: exit 2 ──────────────────────────────────
OUT=$(run --issue 404 --text 'rebase please'); RC=$?
assert_eq "a worktree without a pane: exit 2" 2 "$RC"
assert_contains "the last line says no-pane" "worker-nudge: #404 no-pane (no tmux pane for $T/wt-404 in $REPO/.autocoder/swarm/*.json)" "$OUT"
OUT=$(run --issue 505 --text 'rebase please'); RC=$?
assert_eq "no worktree names the issue: exit 2" 2 "$RC"
assert_contains "the last line says no-worktree" "worker-nudge: #505 no-worktree (no worktree of $REPO checks out a branch naming #505)" "$OUT"
[ -z "$(sends)" ] && pass "unresolved: zero sends" || fail "unresolved: zero sends — $(sends)"

# ── Usage ────────────────────────────────────────────────────────────────────────────────
OUT=$(run --issue x --text 'y'); RC=$?
assert_eq "a non-numeric issue is a usage error (exit 4)" 4 "$RC"
OUT=$(run --issue 101); RC=$?
assert_eq "no text is a usage error (exit 4)" 4 "$RC"

echo
echo "worker-nudge: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
