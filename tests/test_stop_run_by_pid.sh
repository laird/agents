#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_stop_run_by_pid.sh — a worker stops only its own run (#739). bg-run.sh starts, waits for and stops
# runs in two repos whose suites have the same script name; fix.md and monitor-workers.md carry the rule.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BG="$ROOT/plugins/autocoder/scripts/bg-run.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi; }
T=$(cd "$(mktemp -d)" && pwd -P)
PIDS=()   # every process this test started
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$T"' EXIT

# A by-name kill is what this test guards against: were it to come back, it must hit these, not the live host.
mkdir "$T/bin"
for c in pkill pgrep killall; do printf '#!/bin/bash\necho "%s $*" >> "%s/by-name"\nexit 1\n' "$c" "$T" > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
export PATH="$T/bin:$PATH"

wait_for() { local i; for i in $(seq 200); do "$@" && return 0; sleep 0.1; done; return 1; }
gone() { ! kill -0 "$1" 2>/dev/null; }
bg() { (cd "$T/$1" && shift && bash "$BG" "$@" 2>&1); }

for r in mine other; do
  mkdir -p "$T/$r/sub"; git init -q "$T/$r"
  # One child in the run's process group and one that leaves it, as anything under `timeout` does.
  printf '#!/bin/bash\nsleep 300 & a=$!\ntimeout 300 sleep 300 & b=$!\necho "$a $b" > "%s/%s.kids"\nwait\n' "$T" "$r" > "$T/$r/run-shell-suite.sh"
done
start_suite() {   # <repo> <command> [dir]: start it and collect LEAD and KIDS
  rm -f "$T/$1.kids"
  bg "$1/${3:-}" start "$2" > "$T/out"; check "$1: start ($2)" 0 "$?"
  wait_for test -s "$T/$1.kids" || bad "$1: the run did not start"
  LEAD=$(cat "$T/$1/.git/autocoder-bg-run.pid"); KIDS=$(cat "$T/$1.kids"); PIDS+=("$LEAD" $KIDS)
}
all_gone() { local p; for p in "$@"; do gone "$p" || return 1; done; }

start_suite other "bash run-shell-suite.sh"; other="$LEAD $KIDS"
start_suite mine "bash run-shell-suite.sh"; mine="$LEAD $KIDS"

out=$(bg mine start "true"); check "a second start while one runs is refused" 1 "$?"
case "$out" in *"run-shell-suite.sh"*"nothing new was started"*) ok "the refusal names the run that is alive" ;; *) bad "the refusal names the run that is alive ($out)" ;; esac
check "the refused start keeps the first run's pid" "${mine%% *}" "$(cat "$T/mine/.git/autocoder-bg-run.pid")"
bg mine wait 1 >/dev/null; check "wait on a live run says so" 75 "$?"

cp "$T/mine/.git/autocoder-bg-run.pid" "$T/keep"
echo "${other%% *}" > "$T/mine/.git/autocoder-bg-run.pid"
out=$(bg mine stop); case "$out" in *"nothing stopped"*) ok "another worktree's pid is left alone" ;; *) bad "another worktree's pid is left alone ($out)" ;; esac
sleep 300 & stranger=$!; PIDS+=("$stranger"); echo "$stranger" > "$T/mine/.git/autocoder-bg-run.pid"   # a reused pid
bg mine stop >/dev/null; gone "$stranger" && bad "a reused pid is left alone" || ok "a reused pid is left alone"
cp "$T/keep" "$T/mine/.git/autocoder-bg-run.pid"

bg mine stop >/dev/null
wait_for all_gone $mine && ok "stop ends the run and its children, in its group or out of it" || bad "stop ends the run and its children ($mine)"
alive=yes; for p in $other; do gone "$p" && alive=no; done
check "the other worktree's run of the same script lives on" yes "$alive"
bg mine wait 1 >/dev/null; check "a stopped run has no verdict" 2 "$?"
bg mine stop >/dev/null; check "stop with nothing running" 0 "$?"

# The run is still recognised when it was started in a subdirectory and its command changes directory.
start_suite mine "cd sub && bash ../run-shell-suite.sh" sub
bg mine stop >/dev/null; wait_for all_gone $LEAD $KIDS && ok "a run whose command changes directory is stopped" || bad "a run whose command changes directory is stopped"

bg mine start "echo all good" >/dev/null; out=$(bg mine wait 20); check "a passing run" 0 "$?"
case "$out" in *"all good"*"PASS (exit 0)"*) ok "its log and verdict are printed" ;; *) bad "its log and verdict are printed ($out)" ;; esac
bg mine start "echo broken; exit 7" >/dev/null; out=$(bg mine wait 20); check "a failing run" 1 "$?"
case "$out" in *broken*"FAIL (exit 7)"*) ok "the failure names the command's status" ;; *) bad "the failure names the command's status ($out)" ;; esac
case "$out" in *"command: echo broken; exit 7"*) ok "the verdict names its command" ;; *) bad "the verdict names its command ($out)" ;; esac
# It ignores TERM and starts another process while stop waits for it to end.
printf '#!/bin/bash\ntrap "" TERM\necho $$ > "%s/mine.kids"\nsleep 1\nsleep 300 & echo $! > "%s/late"\nwait\n' "$T" "$T" > "$T/mine/late.sh"
start_suite mine "bash late.sh"
bg mine stop >/dev/null; check "a run that ignores TERM: stop succeeds" 0 "$?"; late=$(cat "$T/late"); PIDS+=("$late")
[ -n "$late" ] && all_gone "$LEAD" $KIDS "$late" && ok "nothing of it is left, nor what it started while stop waited" || bad "nothing of it is left, nor what it started while stop waited"
git init -q "$T/café"
(cd "$T/café" && export LC_ALL=C && bash "$BG" start "sleep 300" && bash "$BG" stop) > "$T/out" 2>&1
case "$(cat "$T/out")" in *"stopped pid"*) ok "a repo path that is not ASCII" ;; *) bad "a repo path that is not ASCII ($(cat "$T/out"))" ;; esac
bg mine start "" >/dev/null; check "an empty command is refused" 2 "$?"
(cd "$T" && GIT_CEILING_DIRECTORIES="$T" bash "$BG" stop >/dev/null 2>&1); check "outside a worktree" 2 "$?"
bg other stop >/dev/null; wait_for all_gone $other
[ ! -e "$T/by-name" ] && ok "nothing is looked up or killed by name" || bad "nothing is looked up or killed by name ($(cat "$T/by-name"))"

for f in plugins/autocoder/commands/{fix,monitor-workers}.md .agent/workflows/{fix,monitor-workers}.md; do
  text=$(tr -s ' \n' '  ' < "$ROOT/$f")
  case "$text" in *"Stop a run only by "*"(#739)"*"Never \`pkill -f\` or \`pgrep -f | kill\` a script name"*"run-shell-suite.sh"*"kill -- -<pid>"*"f the pid is lost"*"/proc/<pid>/cwd"*) ok "$f: the rule" ;; *) bad "$f: the rule" ;; esac
done
for f in plugins/autocoder/commands/fix.md .agent/workflows/fix.md; do
  # The wait is chained to the start: after a refused start it would report the old run's verdict as the new one's.
  tr -s ' \n' '  ' < "$ROOT/$f" | grep -qF 'bg-run.sh" start "${TEST_COMMAND:?}" \ && bash "${SCRIPT_DIR}/bg-run.sh" wait 540' \
    && ok "$f: wait runs only after a start" || bad "$f: wait runs only after a start"
  for verb in 'start "${TEST_COMMAND:?}"' 'wait 540' stop; do
    grep -qF 'bash "${SCRIPT_DIR}/bg-run.sh" '"$verb" "$ROOT/$f" && ok "$f: shows bg-run.sh ${verb%% *}" || bad "$f: shows bg-run.sh ${verb%% *}"
  done
done

echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
