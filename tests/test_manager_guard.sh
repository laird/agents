#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
source "$(dirname "${BASH_SOURCE[0]}")/lib/file-time.sh"  # #694: touch_ago, portable file times
# tests/test_manager_guard.sh — one manager loop per repo after a restart (#709).
# manager-guard.sh records who wrote the manager heartbeat, refuses a second
# /monitor-loop while another live manager ticks, and lists the other agent
# panes in the repo root without closing any.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
G="$ROOT/plugins/autocoder/scripts/manager-guard.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
cleanup() { [ -f "$TMP/pids" ] && while read -r p; do kill "$p" 2>/dev/null; done < "$TMP/pids"; rm -rf "$TMP"; }
trap cleanup EXIT
unset AUTOCODER_WORKER AUTOCODER_MANAGER TMUX_PANE HERDR_PANE_ID CMUX_WORKSPACE_ID

P="$TMP/proj"
git init -q "$P"; git -C "$P" config user.email t@example.com; git -C "$P" config user.name T
git -C "$P" commit -q --allow-empty -m init; git -C "$P" branch -M main
git -C "$P" worktree add -q -b main-wt-2 "$P-wt-2"
P=$(cd "$P" && pwd -P)
HB="$P/.autocoder/manager-heartbeat"
# A long-lived process standing in for another manager agent.
# Detached from stdout, so $(live) returns at once.
live() { sleep 300 </dev/null >/dev/null 2>&1 & echo "$!" >> "$TMP/pids"; echo "$!"; }

# ── no heartbeat: start normally ────────────────────────────────────────────
(cd "$P" && bash "$G" check --pid 999999 >/dev/null 2>&1); eq "no heartbeat: the loop may start" 0 $?

# ── heartbeat format: time first, then owner and pane ───────────────────────
OTHER=$(live)
(cd "$P" && HERDR_PANE_ID="w1:p1" bash "$G" heartbeat "dispatched #12 to wt-2" --pid "$OTHER")
LINE=$(head -n1 "$HB")
case "$LINE" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*Z\ owner=$OTHER:*\ pane=herdr:w1:p1\ dispatched\ \#12\ to\ wt-2)
    ok "the heartbeat keeps the timestamp first, then owner, pane and summary" ;;
  *) bad "heartbeat line: $LINE" ;;
esac
(cd "$P-wt-2" && bash "$G" heartbeat "from a worktree" --pid "$OTHER")
[ ! -e "$P-wt-2/.autocoder/manager-heartbeat" ] && grep -q "from a worktree" "$HB" \
  && ok "the heartbeat goes to the repo root's .autocoder, from any worktree" \
  || bad "heartbeat written outside the repo root"
(cd "$P" && HERDR_PANE_ID="w1:p1" bash "$G" heartbeat "dispatched #12" --pid "$OTHER")

# ── another live manager ticking: refuse, naming its pane ───────────────────
# The manifest names the caller, as it did in the incident; the guard does not
# trust it.
mkdir -p "$P/.autocoder/swarm"
printf '{"session":"s","manager":{"pid":%s,"herdrPane":"w2:p1"}}\n' "$$" > "$P/.autocoder/swarm/s.json"
OUT=$(cd "$P" && bash "$G" check --pid "$$" 2>&1); RC=$?
eq "a fresh heartbeat from another live process: exit 3" 3 "$RC"
case "$OUT" in *"pid $OTHER in pane herdr:w1:p1"*) ok "the refusal names the other manager's pid and pane" ;;
  *) bad "refusal message: $OUT" ;; esac
(cd "$P" && bash "$G" check --pid "$OTHER" >/dev/null 2>&1)
eq "the manager that wrote the heartbeat may start its own loop again" 0 $?

# ── after a restart: the old heartbeat's process is gone ────────────────────
kill "$OTHER"; wait "$OTHER" 2>/dev/null
OUT=$(cd "$P" && bash "$G" check --pid "$$" 2>&1); RC=$?
eq "the heartbeat's writer has exited (restart): the loop may start" 0 "$RC"
case "$OUT" in *"has exited"*) ok "it says the writer has exited" ;; *) bad "message: $OUT" ;; esac

# A pid reused by an unrelated process does not match the recorded start time.
REUSED=$(live)
sed -i.bak "s/owner=[0-9]*:/owner=$REUSED:/" "$HB" && rm -f "$HB.bak"
(cd "$P" && bash "$G" check --pid "$$" >/dev/null 2>&1)
eq "a live pid with a different start time is not the writer" 0 $?

# ── a stale heartbeat from a live process does not block ────────────────────
OTHER=$(live)
(cd "$P" && bash "$G" heartbeat "x" --pid "$OTHER")
touch_ago 7200 "$HB"
(cd "$P" && bash "$G" check --pid "$$" --interval 15 >/dev/null 2>&1)
eq "a heartbeat older than 3x the interval does not block" 0 $?
touch_ago 600 "$HB"
(cd "$P" && bash "$G" check --pid "$$" --interval 15 >/dev/null 2>&1)
eq "a heartbeat inside 3x the interval blocks" 3 $?
(cd "$P" && bash "$G" check --pid "$$" --interval 2 >/dev/null 2>&1)
eq "the window follows --interval" 0 $?

# ── an old-format heartbeat has no owner and never blocks ───────────────────
printf '%s quiescent (1/2)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$HB"
(cd "$P" && bash "$G" check --pid "$$" >/dev/null 2>&1)
eq "a heartbeat with no owner does not block" 0 $?

# ── off Linux the start time is a `ps -o lstart=` date, with spaces ─────────
# A copy of the guard whose process_start_time answers the way macOS's does.
MAC="$TMP/manager-guard-mac.sh"
SD="$ROOT/plugins/autocoder/scripts"
sed -e "s|\$SCRIPT_DIR/|$SD/|g" \
    -e '/^source .*mux-send-lib.sh"$/a\
process_start_time() { kill -0 "$1" 2>/dev/null || return 1; echo "Fri Dec 25 10:34:2$(( $1 % 7 )) 2026"; }' \
    "$G" > "$MAC"
OTHER=$(live)
(cd "$P" && HERDR_PANE_ID="w1:p1" bash "$MAC" heartbeat "mac tick" --pid "$OTHER")
grep -q "owner=$OTHER:Fri_Dec_25_10:34:2[0-6]_2026 pane=herdr:w1:p1 mac tick" "$HB" \
  && ok "a start time with spaces is written as one token" || bad "mac heartbeat: $(cat "$HB")"
OUT=$(cd "$P" && bash "$MAC" check --pid "$$" 2>&1); RC=$?
eq "with a macOS start time, another live manager is still refused" 3 "$RC"
case "$OUT" in *"in pane herdr:w1:p1"*) ok "and its pane is still named" ;; *) bad "mac refusal: $OUT" ;; esac
kill "$OTHER"; wait "$OTHER" 2>/dev/null
(cd "$P" && bash "$MAC" check --pid "$$" >/dev/null 2>&1)
eq "with a macOS start time, an exited writer does not block" 0 $?

# ── --claim: a passing check writes this session's heartbeat at once ────────
rm -f "$HB"
ME=$(live)
(cd "$P" && HERDR_PANE_ID="w2:p1" bash "$G" check --pid "$ME" --claim >/dev/null 2>&1)
eq "check --claim passes with no other manager" 0 $?
grep -q "owner=$ME:.* pane=herdr:w2:p1 monitor-loop starting" "$HB" \
  && ok "--claim writes the starting manager's heartbeat" || bad "claim heartbeat: $(cat "$HB" 2>/dev/null)"
(cd "$P" && bash "$G" check --pid "$$" --claim >/dev/null 2>&1)
eq "a second manager arriving before the first iteration ends is refused" 3 $?
grep -q "owner=$ME:" "$HB" && ok "a refused --claim leaves the first manager's heartbeat in place" \
  || bad "refused claim overwrote the heartbeat: $(cat "$HB")"

# ── bad arguments ───────────────────────────────────────────────────────────
(cd "$P" && bash "$G" check --interval x >/dev/null 2>&1); eq "a bad --interval exits 2" 2 $?
(cd "$P" && bash "$G" frob >/dev/null 2>&1); eq "an unknown command exits 2" 2 $?

# ── panes: the other agent panes in the repo root, reported, never closed ───
BIN="$TMP/bin"; mkdir -p "$BIN"; CALLS="$TMP/herdr-calls"
cat > "$BIN/herdr" <<EOF
#!/bin/bash
echo "\$*" >> "$CALLS"
case "\$1 \$2" in
  "agent list") echo '{"result":{"agents":[{"pane_id":"w1:p1"},{"pane_id":"w2:p1"},{"pane_id":"w3:p1"},{"pane_id":"w4:p1"}]}}' ;;
  "pane get")
    case "\$3" in
      w1:p1) d="$P" ;; w2:p1) d="$P" ;; w3:p1) d="$P-wt-2" ;; *) d="$TMP" ;;
    esac
    printf '{"result":{"pane":{"foreground_cwd":"%s"}}}\n' "\$d" ;;
  *) exit 1 ;;
esac
EOF
printf '#!/bin/sh\nexit 1\n' > "$BIN/tmux"
chmod +x "$BIN/herdr" "$BIN/tmux"
OUT=$(cd "$P" && PATH="$BIN:$PATH" HERDR_PANE_ID="w2:p1" bash "$G" panes 2>&1)
eq "panes lists the other agent pane in the root, not this pane, a worker or another repo" \
  "herdr w1:p1 $P" "$OUT"
grep -qvE '^(agent list|pane get .*)$' "$CALLS" \
  && bad "panes ran a herdr command other than agent list / pane get: $(grep -vE '^(agent list|pane get .*)$' "$CALLS")" \
  || ok "panes only reads herdr; it closes nothing"
OUT=$(cd "$P" && PATH="$BIN:$PATH" HERDR_PANE_ID="w1:p1" bash "$G" panes 2>&1)
eq "from the other pane, this one is the extra" "herdr w2:p1 $P" "$OUT"
printf '#!/bin/sh\nexit 1\n' > "$BIN/herdr"
OUT=$(cd "$P" && PATH="$BIN:$PATH" bash "$G" panes 2>&1)
eq "no other pane: (none)" "(none)" "$OUT"

# ── the commands wire it in, in both copies ─────────────────────────────────
for f in plugins/autocoder/commands .agent/workflows; do
  ML="$ROOT/$f/monitor-loop.md"; MW="$ROOT/$f/monitor-workers.md"; MR="$ROOT/$f/manager-resume.md"
  grep -q '"$GUARD_SH" check --interval' "$ML" && grep -q 'exit 3' "$ML" \
    && ok "$f/monitor-loop.md checks for another manager before scheduling" \
    || bad "$f/monitor-loop.md lacks the manager-guard check"
  [ "$(grep -n '"$GUARD_SH" check' "$ML" | head -1 | cut -d: -f1)" -lt \
    "$(grep -n '^### Register in the swarm manifest' "$ML" | head -1 | cut -d: -f1)" ] \
    && ok "$f/monitor-loop.md checks before it registers or schedules" || bad "$f/monitor-loop.md registers before the check"
  grep -q 'manager-guard.sh" heartbeat' "$MW" \
    && ok "$f/monitor-workers.md writes the heartbeat with its owner" \
    || bad "$f/monitor-workers.md does not record the heartbeat owner"
  grep -q 'manager-guard.sh" panes' "$MR" && grep -q 'Other agent panes in the repo root' "$MR" \
    && ok "$f/manager-resume.md reports the other agent panes" \
    || bad "$f/manager-resume.md does not report extra panes"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
