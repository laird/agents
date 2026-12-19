#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# The manager arms the event watch and acts on its wakes (#639). The check in monitor-workers Step 0c is
# run as written, in a private temp repo; the rest are the tokens the commands and the scripts share.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/watch-docs.XXXXXX"); FIRST=""
trap '[ -z "$FIRST" ] || kill "$FIRST" 2>/dev/null; rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok: $1"; else FAIL=$((FAIL + 1)); printf '  FAIL: %s\n    expected [%s], got [%s]\n' "$1" "$3" "$2"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then eq "$1" yes yes; else eq "$1" "no '$3'" yes; fi; }
section() { awk -v h="$2" 'index($0, h) == 1 {on = 1; print; next} on && /^##/ {exit} on' "$ROOT/$1"; }
flat() { tr '\n' ' ' | tr -s ' '; }

git init -q "$TMP/repo"; cd "$TMP/repo" || exit 1
git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
git worktree add -q "$TMP/wt"

for d in plugins/autocoder/commands .agent/workflows; do
  echo "── $d"
  STEP=$(section "$d/monitor-workers.md" "### Step 0c:"); WAKE=$(section "$d/monitor-workers.md" "### Between ticks:")
  LOOP=$(section "$d/monitor-loop.md" "### Arm the event watch")
  has "monitor-loop names the script" "$LOOP" "manager-watch.sh"
  has "monitor-loop names the setting" "$LOOP" "manager.eventWatch: true"
  has "monitor-loop has the first iteration arm it" "$(flat <<<"$LOOP")" "Step 0c of"
  has "a runtime with no Monitor is told the tick is the only trigger" "$(flat <<<"$LOOP")" "the tick is the only trigger"
  has "and so is a tick" "$(flat <<<"$STEP")" "the tick is the only trigger"
  has "an expired watch is armed again" "$(flat <<<"$STEP")" "**expired**, arm it again at once"
  has "a watch that ended, never started or is in doubt is armed" "$(flat <<<"$STEP")" "or you cannot tell** (after a compaction, say): arm it."
  has "with the longest timeout" "$STEP" "timeout_ms\` 1800000"
  has "with its output left attached" "$(flat <<<"$STEP")" "no redirect, no pipe"
  has "and not once the loop has stopped" "$(flat <<<"$STEP")" "After the loop has been stopped, don't arm it again"
  has "stopping the loop stops the watch" "$(flat <<<"$LOOP")" "means stopping the watch too"
  has "a worker still busy when its signal arrives is checked again" "$(flat <<<"$WAKE")" "check that worker once more"
  has "green checks have their own rule, and it is not a merge" "$(grep -F 'PR now green' <<<"$WAKE")" "Never merge it"
  has "once, and no more" "$(flat <<<"$WAKE")" "Still busy then: leave it to the next tick"
  has "a wake during a tick waits for it" "$(flat <<<"$WAKE")" "finish the whole tick first"
  has "a verdict counts only from the claim's holder" "$(flat <<<"$WAKE")" "take a verdict only from the worker that holds the claim"
  has "a wake runs no full tick" "$(flat <<<"$WAKE")" "A wake is not a tick."
  for k in finished blocked verdict-ready checks merge-conflict head-changed state-changed; do
    has "a wake of kind $k has a rule" "$(grep '^| `' <<<"$WAKE")" "\`$k\`"
  done
  has "step-down stops the watch" "$(section "$d/monitor-workers.md" "### Step 6b:")" "**Stop the event watch**"
  has "a sentinel-woken manager arms it too" "$(cat "$ROOT/$d/manager-resume.md")" "arms the event watch when \`manager.eventWatch\`"

  awk '/^```bash/ {on = 1; next} /^```/ {on = 0} on' <<<"$STEP" > "$TMP/check.sh"
  check() { SCRIPT_DIR="$ROOT/plugins/autocoder/scripts" bash "$TMP/check.sh"; }
  rm -f .autocoder.json; eq "no config: off" "$(check)" "event watch: off"
  echo '{}' > .autocoder.json; eq "unset: off" "$(check)" "event watch: off"
  echo '{"manager": {"eventWatch": "true"}}' > .autocoder.json; eq "a string is not true: off, as in the script" "$(check)" "event watch: off"
  echo '{"manager": {"eventWatch": true}}' > .autocoder.json
  OUT=$(check); eq "on: it prints the command" "$OUT" "event watch: on. Command: bash \"$ROOT/plugins/autocoder/scripts/manager-watch.sh\""
  eq "and reads the main checkout's setting from a worktree" "$(cd "$TMP/wt" && check)" "$OUT"
done

echo "── arming twice"
CMD=${OUT#*Command: }
bash -c "exec $CMD" > "$TMP/wakes" 2> "$TMP/err" & FIRST=$!
for _ in $(seq 100); do grep -q 'watching' "$TMP/err" && break; sleep 0.1; done
bash -c "$CMD" > /dev/null 2>&1; eq "a second watch exits 3" "$?" 3
bash "$ROOT/plugins/autocoder/scripts/manager-signal.sh" 7 blocked "needs-design: which?"
for _ in $(seq 100); do [ -s "$TMP/wakes" ] && break; sleep 0.1; done
eq "and the first still delivers" "$(cat "$TMP/wakes")" "MANAGER_WAKE issue-7 blocked needs-design: which?"

has "a handoff stops the watch (Step 0, Claude copy only)" "$(section plugins/autocoder/commands/monitor-workers.md "### Step 0:")" "stop the event watch if one is armed"

echo "── both copies"
for s in "### Step 0c:" "### Between ticks:"; do
  eq "$s the copies match" "$(section .agent/workflows/monitor-workers.md "$s")" \
    "$(section plugins/autocoder/commands/monitor-workers.md "$s" | sed 's#/autocoder:#/#g')"
done
eq "### Arm the event watch: the copies match" "$(section .agent/workflows/monitor-loop.md "### Arm the event watch" | sed '/^\*\*If `scheduler_create`/,$d')" \
  "$(section plugins/autocoder/commands/monitor-loop.md "### Arm the event watch" | sed 's#/autocoder:#/#g')"
for k in eventWatch inbox wakeWindowSeconds; do
  has "the settings page documents manager.$k" "$(grep '^|' "$ROOT/docs/manager-event-watch.md")" "\`manager.$k\`"
done

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
