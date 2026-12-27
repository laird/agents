#!/bin/bash
# bg-run.sh -- run one long command (a test suite, a pre-check) in the background of this worktree, wait for
# its verdict in chunks, and stop it without touching anyone else's run (#739).
#
#   bg-run.sh start "<command>"   start it at the worktree root; refused while this worktree's last run is alive
#   bg-run.sh wait [seconds]      wait up to <seconds> (default 540) for it to end, then print the log's tail
#   bg-run.sh stop                stop it and every process under it (TERM, then KILL after 5 s)
#
# Other workers and the merge gate run the same scripts on the same host, so a run is never looked up by name.
# Its pid is recorded in the worktree's own git dir with a token made for that run, and is signalled only while
# that process still carries the token in its arguments: a reused pid, or another worktree's, is left alone.
#
# Exit: 0 started / passed / stopped or nothing to stop; 1 refused, the command failed, or it would not stop;
# 2 usage, or the run died without a verdict; 75 still running (as merge-poll.sh).
set -u

GIT_DIR_ABS=$(git rev-parse --absolute-git-dir 2>/dev/null) && ROOT=$(git rev-parse --show-toplevel 2>/dev/null) \
  || { echo "bg-run: not inside a git worktree" >&2; exit 2; }
RUN="$GIT_DIR_ABS/autocoder-bg-run"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# live_pid: the recorded pid, when it is still this worktree's run
live_pid() {
  local pid args token
  pid=$(cat "$RUN.pid" 2>/dev/null); token=$(cat "$RUN.token" 2>/dev/null)
  [ -n "$token" ] || return 1
  case "$pid" in ''|0|1|*[!0-9]*) return 1 ;; esac
  args=$(ps -ww -o args= -p "$pid" 2>/dev/null) || return 1
  case "$args" in *" $token") echo "$pid" ;; *) return 1 ;; esac
}

# members <in|out|all> <leader> [pid...]: the live processes of the run: its process group, the given pids, and
# all that is under any of them. `in` prints those in the leader's group, `out` those that left it (`timeout` does).
members() {
  local which=$1 top=$2; shift 2
  ps -A -o pid= -o ppid= -o pgid= -o stat= | awk -v which="$which" -v top="$top" -v known="$*" '
    BEGIN { n = split(known, a, " "); for (i = 1; i <= n; i++) run[a[i]] = 1; run[top] = 1 }
    { pid[NR] = $1; up[$1] = $2; grp[$1] = $3; dead[$1] = ($4 ~ /^Z/); if ($3 == top) run[$1] = 1 }
    END {
      do { more = 0; for (i = 1; i <= NR; i++) { p = pid[i]; if (!(p in run) && (up[p] in run)) { run[p] = 1; more = 1 } } } while (more)
      for (i = 1; i <= NR; i++) { p = pid[i]
        if ((p in run) && !dead[p] && (which == "all" || (which == "in") == (grp[p] == top))) printf "%s ", p }
    }'
}

case "${1:-}" in
  start)
    [ -n "${2:-}" ] || { echo 'usage: bg-run.sh start "<command>" (the command is empty)' >&2; exit 2; }
    if pid=$(live_pid); then
      echo "bg-run: this worktree's run is still alive (pid $pid, log $RUN.log): $(head -n 1 "$RUN.cmd" 2>/dev/null)" >&2
      echo "bg-run: nothing new was started. Its verdict is for the code it started on; stop it if that has changed" >&2
      exit 1
    fi
    cd "$ROOT" || exit 2
    rm -f "$RUN.exit"
    token="bg-run-$$-$RANDOM$RANDOM-$(date +%s)"   # plain ASCII: some `ps` escape a path that is not
    echo "$token" > "$RUN.token"; printf '%s\n' "$2" > "$RUN.cmd"
    set -m   # the run leads its own process group
    # The command runs in a subshell, so an `exit` or a `cd` in it leaves the recorded process as it is.
    nohup bash -c '(eval "$1"); rc=$?; echo "$rc" > "$2"; exit "$rc"' bg-run "$2" "$RUN.exit" "$token" > "$RUN.log" 2>&1 < /dev/null &
    pid=$!
    set +m
    echo "$pid" > "$RUN.pid"
    # Until the new process has become the run, `wait` would take it for a dead one.
    for _ in $(seq 50); do [ -f "$RUN.exit" ] || live_pid >/dev/null && break; sleep 0.1; done
    echo "bg-run: started pid $pid, log $RUN.log"
    echo "bg-run: for its verdict: bash '$SELF' wait" ;;
  wait)
    secs=${2:-540}
    case "$secs" in *[!0-9]*) echo "usage: bg-run.sh wait [seconds]" >&2; exit 2 ;; esac
    [ -f "$RUN.pid" ] || { echo "bg-run: no run was started in this worktree" >&2; exit 2; }
    end=$((SECONDS + secs))
    while pid=$(live_pid); do
      if [ "$SECONDS" -ge "$end" ]; then echo "bg-run: pid $pid is still running (log $RUN.log); wait again: bash '$SELF' wait $secs"; exit 75; fi
      sleep 1
    done
    tail -n 40 "$RUN.log"
    echo "bg-run: command: $(head -n 1 "$RUN.cmd" 2>/dev/null)"
    rc=$(cat "$RUN.exit" 2>/dev/null)
    case "$rc" in
      0) echo "bg-run: PASS (exit 0)" ;;
      '') echo "bg-run: the run ended without a verdict (stopped or killed); start it again" >&2; exit 2 ;;
      *) echo "bg-run: FAIL (exit $rc)"; exit 1 ;;
    esac ;;
  stop)
    pid=$(live_pid) || { echo "bg-run: no live run of this worktree; nothing stopped"; exit 0; }
    # shellcheck disable=SC2086  # one pid per word, throughout
    {
      left=$(members all "$pid"); out=$(members out "$pid")
      kill -- "-$pid" 2>/dev/null
      # Only those outside the group: a second TERM would cut short the cleanup the first one started.
      [ -z "$out" ] || kill $out 2>/dev/null
      # Look again each time: what ignores TERM may still start processes.
      for _ in $(seq 50); do left=$(members all "$pid" $left); [ -n "$left" ] || break; sleep 0.1; done
      for _ in $(seq 10); do [ -n "$left" ] || break; kill -9 $left 2>/dev/null; sleep 0.1; left=$(members all "$pid" $left); done
    }
    [ -z "$left" ] || { echo "bg-run: still alive after KILL: $left" >&2; exit 1; }
    echo "bg-run: stopped pid $pid and what it started" ;;
  *)
    echo 'usage: bg-run.sh start "<command>" | wait [seconds] | stop' >&2; exit 2 ;;
esac
