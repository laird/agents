#!/bin/bash
# worker-pane-lib.sh — find a worker's pane from an issue number, and ask whether it is idle.
#
# Sourced by worker-verdict-watchdog.sh and worker-nudge.sh (the two scripts that type into a
# worker's pane), so the resolution is one piece of code: the worktree of the repository whose
# branch names the issue (`issue-N`, `issue/N`, or a leading `N-`), then that worktree's pane in
# any swarm manifest (.autocoder/swarm/*.json: tmuxTarget, cmuxWorkspace or herdrPane by mux).
#
# The caller sets, before sourcing: REPO (the repository root, a checkout), MUX (tmux|cmux|herdr)
# and WORKER_IDLE (the probe, worker-idle.sh by default). Nothing here writes.
# The worktrees of the repository: "<path>\t<branch>" per line (the branch empty when detached).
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
    python3 - "$f" "$wt" "$MUX" <<'PY' 2>/dev/null && return 0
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
pane_idle() { # 0 idle, 1 busy, 2 unknown
  "$WORKER_IDLE" --pane "$1" ${MUX:+--mux "$MUX"} >/dev/null 2>&1
  case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}
