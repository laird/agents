#!/bin/bash
# agent-git-dir-fns.sh — let a sandboxed agent write this checkout's git dir (#647).
# Source this file; do not execute it.
#
# A linked worktree keeps its index and per-worktree metadata under the main
# repository's common git dir (<main>/.git/worktrees/<name>/), outside the
# worktree. Codex's workspace-write sandbox can write the worktree but not that
# dir, so git checkout -b, git switch and git commit fail there. Codex's
# --add-dir <dir> makes it writable. Both Codex launch paths use these helpers:
# the interactive one (worker-launch-lib.sh) and the shell loop
# (codex-autocoder.sh, codex-monitor-workers.sh), so the two cannot drift.

# agent_common_git_dir <repo>: print the absolute common git dir; fail when
# <repo> is not a git checkout. Older git lacks --path-format and echoes the
# option back, so anything but one absolute path falls back to the plain form,
# which is relative to <repo>.
agent_common_git_dir() {
  local repo="$1" dir
  dir=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || dir=""
  case "$dir" in
    /*) case "$dir" in *$'\n'*) ;; *) printf '%s\n' "$dir"; return 0 ;; esac ;;
  esac
  dir=$(git -C "$repo" rev-parse --git-common-dir 2>/dev/null) || return 1
  [ -n "$dir" ] || return 1
  case "$dir" in
    /*) ;;
    *) dir=$(cd "$repo" 2>/dev/null && cd "$dir" 2>/dev/null && pwd -P) || return 1 ;;
  esac
  printf '%s\n' "$dir"
}

# agent_codex_exec_flags <repo>: fill the array CODEX_FLAGS with the flags for
# `codex exec` run on <repo>.
#   - AUTOCODER_CODEX_FLAGS unset: --sandbox workspace-write --ask-for-approval
#     never (#286), plus --add-dir <common git dir>.
#   - AUTOCODER_CODEX_FLAGS set: its words (split on whitespace, no globbing),
#     plus --add-dir unless they already name one or run without the sandbox
#     (danger-full-access, or the bypass flag), where it changes nothing.
#   - AUTOCODER_CODEX_FLAGS="": no flags at all, so ~/.codex/config.toml decides.
#     A linked worktree then needs writable_roots for its git dir in that file.
# When the git dir cannot be resolved it warns on stderr and leaves --add-dir out.
agent_codex_exec_flags() {
  local repo="$1" word git_common add=1 prev=""
  CODEX_FLAGS=()
  if [ -n "${AUTOCODER_CODEX_FLAGS+set}" ]; then
    [ -n "$AUTOCODER_CODEX_FLAGS" ] || return 0
    # read -a does not glob, so a flag value such as * stays literal.
    read -r -a CODEX_FLAGS <<< "$AUTOCODER_CODEX_FLAGS"
  else
    CODEX_FLAGS=(--sandbox workspace-write --ask-for-approval never)
  fi
  for word in ${CODEX_FLAGS[@]+"${CODEX_FLAGS[@]}"}; do
    case "$word" in
      --add-dir|--add-dir=*|--dangerously-bypass-approvals-and-sandbox|--sandbox=danger-full-access) add=0 ;;
      danger-full-access) case "$prev" in --sandbox|-s) add=0 ;; esac ;;
    esac
    prev="$word"
  done
  [ "$add" = 1 ] || return 0
  if git_common=$(agent_common_git_dir "$repo"); then
    CODEX_FLAGS+=(--add-dir "$git_common")
  else
    echo "⚠️  Cannot resolve the git dir of $repo; launching codex without --add-dir, so git may be unable to write the index in a linked worktree" >&2
  fi
}
