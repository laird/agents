#!/bin/bash
# worker-pane-lib.sh — find the worker that holds an issue: its git worktree and its multiplexer pane.
#
# Sourced by worker-verdict-watchdog.sh (#7134) and worker-nudge.sh (#563), so both resolve a worker
# the same way. The caller sets two globals first:
#   REPO  the repository's main checkout (absolute), whose worktrees and swarm manifests are read
#   MUX   tmux, cmux or herdr (pane_lib_detect_mux sets it when it is empty)
#
#   worktree_of_issue <n>    the worktree whose checked-out branch names the issue (`issue-N`, `issue/N`,
#                            or a leading `N-`); nothing and exit 1 when none does
#   pane_of_worktree <wt>    that worktree's pane for $MUX from any swarm manifest of the repository
#                            (.autocoder/swarm/*.json: tmuxTarget, cmuxWorkspace or herdrPane); exit 1 when none
#   list_worktrees           "<path>\t<branch>" per worktree (the branch empty when detached)
#   pane_lib_detect_mux      sets MUX from the environment when it is empty: tmux under tmux or with
#                            AUTOCODER_TMUX_SOCKET, else herdr or cmux when one is running, else tmux.
#                            Needs mux-send-lib.sh sourced first (herdr_is_running, cmux_is_running).

list_worktrees() {
  git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '
    /^worktree /{p=substr($0,10)} /^branch /{b=substr($0,8); sub("^refs/heads/","",b)}
    /^$/{if(p!=""){print p "\t" b}; p=""; b=""} END{if(p!="")print p "\t" b}'
}

worktree_of_issue() { # prints the worktree path whose branch names the issue, else nothing
  local n="$1" path branch
  while IFS=$'\t' read -r path branch; do
    [ -n "$branch" ] || continue
    if [[ "$branch" =~ (^|[^0-9])issue[-/]?${n}([^0-9]|$) ]] || [[ "$branch" =~ (^|/)${n}-[^/]*$ ]]; then printf '%s\n' "$path"; return 0; fi
  done < <(list_worktrees)
  return 1
}

pane_of_worktree() { # the worker's pane for this mux, from any swarm manifest of the repository
  local wt="$1" f
  for f in "$REPO"/.autocoder/swarm/*.json; do
    [ -f "$f" ] || continue
    python3 -I - "$f" "$wt" "$MUX" <<'PY' 2>/dev/null && return 0
import json, os, sys
path, wt, mux = sys.argv[1:]
key = {"tmux": "tmuxTarget", "cmux": "cmuxWorkspace", "herdr": "herdrPane"}.get(mux, "tmuxTarget")
d = json.load(open(path))
for w in d.get("workers", []):
    if os.path.realpath(str(w.get("worktree") or "")) == os.path.realpath(wt) and w.get(key):
        print(w[key]); sys.exit(0)
sys.exit(1)
PY
  done
  return 1
}

pane_lib_detect_mux() {
  [ -z "${MUX:-}" ] || return 0
  if [ -n "${AUTOCODER_TMUX_SOCKET:-}" ] || [ -n "${TMUX:-}" ]; then MUX=tmux
  elif herdr_is_running 2>/dev/null; then MUX=herdr
  elif cmux_is_running 2>/dev/null; then MUX=cmux
  else MUX=tmux; fi
}
