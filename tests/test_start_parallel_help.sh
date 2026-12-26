#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/start-parallel-agents.sh"
HELP=$("$SCRIPT" --help)

for expected in "--paused" "--no-start" "--issue-source file|github" "--issue-dir PATH" "--route self|manager" "--manager-routing" "start-parallel-agents.sh 5 --mux tmux --agent codex --issue-source github --paused"; do
  if ! grep -Fq -- "$expected" <<<"$HELP"; then
    echo "FAIL: help missing '$expected'" >&2
    exit 1
  fi
done

ADD_WORKER="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/add-worker.sh"
ADD_HELP=$("$ADD_WORKER" --help)
grep -Fq "Usage: add-worker.sh [count]" <<<"$ADD_HELP"

REMOVE_WORKER="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/remove-worker.sh"
REMOVE_HELP=$("$REMOVE_WORKER" --help)
grep -Fq "Usage: remove-worker WORKER_NUMBER" <<<"$REMOVE_HELP"

# #720: the status line is installed only after the arguments, agent and issue source are
# accepted. --help, or a launch refused on any of those, writes nothing to the Claude config.
T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/repo" "$T/elsewhere"; git -C "$T/repo" init -q -b main; git -C "$T/repo" commit -q --allow-empty -m init
printf '#!/bin/sh\nexit 0\n' | tee "$T/bin/claude" > "$T/bin/tmux"; chmod +x "$T/bin/claude" "$T/bin/tmux"
ln -s "$T/elsewhere" "$T/repo/link"; printf '{"issueSource":"file","issueDir":"link/issues"}' > "$T/repo/.autocoder.json"
writes_nothing() { # writes_nothing <want rc> <text the output must hold> <args...>
  local want="$1" text="$2" rc=0 out; shift 2
  out=$(cd "$T/repo" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH AUTOCODER_STRICT_AGENT=1 HOME="$T/home" CLAUDE_CONFIG_DIR="$T/home/.claude" \
    PATH="$T/bin:$PATH" bash "$SCRIPT" "$@" 2>&1 </dev/null) || rc=$?
  [ "$rc" -eq "$want" ] && grep -Fq -- "$text" <<<"$out" || { echo "FAIL: '$*' exited $rc, want $want with '$text': $(tail -3 <<<"$out")" >&2; exit 1; }
  [ ! -e "$T/home/.claude" ] || { echo "FAIL: '$*' wrote to the Claude config: $(ls -A "$T/home/.claude" | paste -sd' ' -)" >&2; exit 1; }
}
writes_nothing 0 "Usage: start-parallel-agents.sh" --help
writes_nothing 1 "Unknown argument" --no-such-flag
writes_nothing 1 "Unknown route" --route nowhere
writes_nothing 1 "Unknown multiplexer" --mux nosuchmux
writes_nothing 1 "Not launching" 1 --mux tmux --agent claude

# #721: an installed multiplexer that is not running is refused before a worktree or branch
# is created and before the Claude config is written, by the plugin and Antigravity copies.
printf '#!/bin/sh\nexit 1\n' | tee "$T/bin/cmux" > "$T/bin/herdr"; chmod +x "$T/bin/cmux" "$T/bin/herdr"
git init -q -b main "$T/live"; git -C "$T/live" commit -q --allow-empty -m init
for launcher in "$SCRIPT" "$(cd "$(dirname "$0")/.." && pwd)/.agent/scripts/start-parallel-agents.sh"; do
  for mux in cmux herdr; do
    rc=0
    out=$(cd "$T/live" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH AUTOCODER_STRICT_AGENT=1 HOME="$T/home" CLAUDE_CONFIG_DIR="$T/home/.claude" \
      PATH="$T/bin:$PATH" bash "$launcher" 2 --mux "$mux" --agent claude --issue-source file 2>&1 </dev/null) || rc=$?
    what="$launcher --mux $mux, not running"
    [ "$rc" -ne 0 ] && grep -Eq "cmux is not running|no herdr server is running" <<<"$out" || { echo "FAIL: $what: exit $rc: $(tail -3 <<<"$out")" >&2; exit 1; }
    [ "$(git -C "$T/live" worktree list | wc -l)" -eq 1 ] && [ ! -e "$T/live-wt-1" ] || { echo "FAIL: $what: left a worktree" >&2; exit 1; }
    [ "$(git -C "$T/live" branch | wc -l)" -eq 1 ] || { echo "FAIL: $what: left a branch" >&2; exit 1; }
    [ ! -e "$T/home/.claude" ] || { echo "FAIL: $what: wrote to the Claude config" >&2; exit 1; }
  done
done

# #722: add-worker.sh refuses a missing tmux session, a cmux or herdr that is not running,
# and an unknown multiplexer, before it creates or writes anything.
printf '#!/bin/sh\n[ "$1" != has-session ]\n' > "$T/bin/tmux"
refuses_add() { # refuses_add <text the output must hold> <args...>
  local text="$1" rc=0 out; shift
  out=$(cd "$T/live" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH -u TMUX AUTOCODER_STRICT_AGENT=1 HOME="$T/home" CLAUDE_CONFIG_DIR="$T/home/.claude" \
    PATH="$T/bin:$PATH" bash "$ADD_WORKER" "$@" --agent claude --no-attach 2>&1 </dev/null) || rc=$?
  [ "$rc" -eq 1 ] && grep -Fq -- "$text" <<<"$out" || { echo "FAIL: add-worker $*: exit $rc, want 1 with '$text': $(tail -3 <<<"$out")" >&2; exit 1; }
  [ "$(git -C "$T/live" worktree list | wc -l)" -eq 1 ] && [ ! -e "$T/live-wt-1" ] || { echo "FAIL: add-worker $*: left a worktree" >&2; exit 1; }
  [ "$(git -C "$T/live" branch | wc -l)" -eq 1 ] || { echo "FAIL: add-worker $*: left a branch" >&2; exit 1; }
  [ ! -e "$T/home/.claude" ] || { echo "FAIL: add-worker $*: wrote to the Claude config" >&2; exit 1; }
}
refuses_add "No tmux session 'claude-live' found" --mux tmux
refuses_add "No tmux session 'claude-live' found" 2 --mux tmux
refuses_add "cmux is not running" --mux cmux
refuses_add "No herdr server is running" --mux herdr
refuses_add "Unknown multiplexer 'nosuchmux'" --mux nosuchmux
# A paused worker in the manifest is not started either: the manifest is left as it was.
mkdir -p "$T/live/.autocoder/swarm"
printf '{"version":1,"session":"claude-live","agent":"claude","mux":"tmux","state":"paused","workers":[{"number":1,"worktree":"%s","launchMode":"interactive","commandMode":"agent-input","agentLaunched":true,"tmuxTarget":"%%1","state":"paused","stateUpdatedAt":"2026-01-01T00:00:00Z"}]}\n' "$T/live" \
  | tee "$T/paused.json" > "$T/live/.autocoder/swarm/claude-live.json"
refuses_add "No tmux session 'claude-live' found" --mux tmux
cmp -s "$T/paused.json" "$T/live/.autocoder/swarm/claude-live.json" || { echo "FAIL: a refused add-worker started a paused worker" >&2; exit 1; }

# #723: none of the launches refused above was remembered for reboot recovery; one refused
# on its issue directory is not either, and an accepted one is.
ROOTS="$AUTOCODER_REBOOT_STATE_DIR/swarm-roots"
AG_SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/.agent/scripts/start-parallel-agents.sh"
launch_in() { # launch_in <repo> <script> <args...>: sets rc and out
  local repo="$1"; shift; rc=0
  out=$(cd "$repo" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH -u TMUX AUTOCODER_STRICT_AGENT=1 AUTOCODER_MANAGER_PID_WAIT=0 HOME="$T/home" \
    CLAUDE_CONFIG_DIR="$T/home/.claude" PATH="$T/bin:$PATH" bash "$@" 2>&1 </dev/null) || rc=$?
}
[ ! -e "$ROOTS" ] || { echo "FAIL: a refused launch registered a swarm root: $(cat "$ROOTS")" >&2; exit 1; }
for launcher in "$SCRIPT" "$AG_SCRIPT" "$ADD_WORKER"; do
  launch_in "$T/repo" "$launcher" 1 --mux tmux --agent claude
  [ "$rc" -eq 1 ] && grep -Fq "Not launching" <<<"$out" || { echo "FAIL: $launcher, linked issue directory: exit $rc: $(tail -3 <<<"$out")" >&2; exit 1; }
  [ ! -e "$ROOTS" ] || { echo "FAIL: $launcher registered a swarm root for a refused launch" >&2; exit 1; }
done
printf '#!/bin/sh\necho %%1\n' > "$T/bin/tmux"
# #725: a repository with no commits is refused before anything is created or written, and
# without worktrees the branch it reports is one name.
git init -q -b main "$T/unborn"; printf '{"issueSource":"file"}' > "$T/unborn/.autocoder.json"
for launcher in "$SCRIPT" "$AG_SCRIPT" "$ADD_WORKER"; do
  launch_in "$T/unborn" "$launcher" 1 --mux tmux --agent claude
  [ "$rc" -eq 1 ] && grep -Fq "has no commits yet" <<<"$out" || { echo "FAIL: $launcher, no commits: exit $rc: $(tail -3 <<<"$out")" >&2; exit 1; }
  [ -z "$(ls -d "$T"/unborn-wt-* 2>/dev/null)" ] && [ -z "$(git -C "$T/unborn" for-each-ref)" ] || { echo "FAIL: $launcher, no commits: left a worktree or branch" >&2; exit 1; }
  [ "$(ls -A "$T/unborn" | paste -sd' ' -)" = ".autocoder.json .git" ] || { echo "FAIL: $launcher, no commits: wrote to the repository" >&2; exit 1; }
  [ ! -e "$T/home/.claude" ] && [ ! -e "$ROOTS" ] || { echo "FAIL: $launcher, no commits: wrote to the Claude config or swarm-roots" >&2; exit 1; }
done
printf '#!/bin/sh\n[ "$1" != has-session ] || exit 1\necho %%1\n' > "$T/bin/tmux"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"; chmod +x "$T/bin/sleep"   # don't wait for stub panes
for launcher in "$SCRIPT" "$AG_SCRIPT"; do
  rm -rf "$T/unborn/.autocoder"
  launch_in "$T/unborn" "$launcher" 1 --mux tmux --agent claude --no-worktrees
  got=$(jq -r '[.. | strings | select(test("^HEAD|^main"))] | unique | @json' "$T"/unborn/.autocoder/swarm/*.json 2>&1) || true
  [ "$got" = '["main"]' ] || { echo "FAIL: $launcher --no-worktrees, no commits: branch $got (exit $rc): $(tail -3 <<<"$out")" >&2; exit 1; }
done
# A paused worker is started, not refused: it needs no new worktree. Asking for more is refused.
rm -rf "$T/unborn/.autocoder"
launch_in "$T/unborn" "$SCRIPT" 1 --mux tmux --agent claude --no-worktrees --paused
printf '#!/bin/sh\necho %%1\n' > "$T/bin/tmux"
states() { jq -c '[.workers[].state]' "$T/unborn/.autocoder/swarm/claude-unborn.json"; }
launch_in "$T/unborn" "$ADD_WORKER" 2 --mux tmux --agent claude --no-attach
[ "$rc" -eq 1 ] && grep -Fq "has no commits yet" <<<"$out" && [ "$(states)" = '["paused"]' ] || { echo "FAIL: add-worker 2, one paused, no commits: exit $rc, $(states): $(tail -3 <<<"$out")" >&2; exit 1; }
launch_in "$T/unborn" "$ADD_WORKER" --mux tmux --agent claude --no-attach
[ "$rc" -eq 0 ] && [ "$(states)" = '["started"]' ] || { echo "FAIL: add-worker, one paused, no commits: exit $rc, $(states): $(tail -3 <<<"$out")" >&2; exit 1; }
for launcher in "$SCRIPT" "$AG_SCRIPT" "$ADD_WORKER"; do
  repo="$T/accepted-$(basename "$(dirname "$(dirname "$launcher")")")-$(basename "$launcher" .sh)"
  git init -q -b main "$repo"; git -C "$repo" commit -q --allow-empty -m init
  printf '{"issueSource":"file"}' > "$repo/.autocoder.json"
  launch_in "$repo" "$launcher" 1 --mux tmux --agent claude
  grep -qxF "$repo" "$ROOTS" 2>/dev/null || { echo "FAIL: $launcher did not register an accepted launch (exit $rc): $(tail -3 <<<"$out")" >&2; exit 1; }
done

echo "ok start-parallel help"
