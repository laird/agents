#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_stop_run_by_pid.sh — a worker stops only its own run (#739). fix.md's start-run and stop-run
# snippets are taken from the file and run in two repos whose suites have the same script name: stopping
# one ends its children too and leaves the other alone. Both platform copies; monitor-workers has the rule.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
T=$(cd "$(mktemp -d)" && pwd -P)
PIDS=()   # every process this test started; nothing else is ever signalled
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$T"' EXIT

# snippet <file> <marker>: the body of the ```bash block whose first line is "# <marker> (#739)"
snippet() { awk -v m="# $2 (#739)" '
  /^ *```bash$/ { getline; if (index($0, m)) on = 1 }
  on && /^ *```$/ { exit }
  on { sub(/^   /, ""); print }' "$1"; }
# wait_for <what>...: up to 10 s for the command to succeed
wait_for() { local i; for i in $(seq 100); do "$@" && return 0; sleep 0.1; done; return 1; }
gone() { ! kill -0 "$1" 2>/dev/null; }

for r in mine other; do
  git init -q "$T/$r"
  printf '#!/bin/bash\nsleep 300 &\necho $! > child.pid\nwait\n' > "$T/$r/run-shell-suite.sh"
done

for f in plugins/autocoder/commands/fix.md .agent/workflows/fix.md; do
  snippet "$ROOT/$f" start-run > "$T/start.sh"; snippet "$ROOT/$f" stop-run > "$T/stop.sh"
  if [ ! -s "$T/start.sh" ] || [ ! -s "$T/stop.sh" ]; then bad "$f: start-run or stop-run snippet missing"; continue; fi
  rm -f "$T"/*/child.pid
  for r in mine other; do
    (cd "$T/$r" && TEST_COMMAND="bash run-shell-suite.sh" bash "$T/start.sh")
    PIDS+=("$(cat "$T/$r/.git/autocoder-test-run.pid")")
    wait_for test -s "$T/$r/child.pid" || bad "$f: the run in $r did not start"
    PIDS+=("$(cat "$T/$r/child.pid")")
  done
  mine=$(cat "$T/mine/.git/autocoder-test-run.pid"); mine_child=$(cat "$T/mine/child.pid")
  other=$(cat "$T/other/.git/autocoder-test-run.pid"); other_child=$(cat "$T/other/child.pid")

  # A recorded pid that now belongs to another worktree is left alone.
  echo "$other" > "$T/mine/.git/autocoder-test-run.pid"
  out=$(cd "$T/mine" && bash "$T/stop.sh" 2>&1)
  case "$out" in *"nothing stopped"*) ok "$f: another worktree's pid is refused" ;; *) bad "$f: another worktree's pid is refused (got: $out)" ;; esac
  echo "$mine" > "$T/mine/.git/autocoder-test-run.pid"

  (cd "$T/mine" && bash "$T/stop.sh")
  wait_for gone "$mine" && ok "$f: my run stops" || bad "$f: my run stops"
  wait_for gone "$mine_child" && ok "$f: its children stop with it" || bad "$f: its children stop with it"
  if ! gone "$other" && ! gone "$other_child"; then ok "$f: the other worktree's run of the same script lives on"
  else bad "$f: the other worktree's run of the same script lives on"; fi
  (cd "$T/other" && bash "$T/stop.sh"); wait_for gone "$other_child"
done

for f in plugins/autocoder/commands/{fix,monitor-workers}.md .agent/workflows/{fix,monitor-workers}.md; do
  text=$(tr -s ' \n' '  ' < "$ROOT/$f")
  case "$text" in *"Stop a run only by "*"(#739)"*"Never \`pkill -f\` or \`pgrep -f | kill\` a script name"*"run-shell-suite.sh"*"If the pid is lost"*"/proc/<pid>/cwd"*) ok "$f: the rule" ;; *) bad "$f: the rule" ;; esac
done

echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
