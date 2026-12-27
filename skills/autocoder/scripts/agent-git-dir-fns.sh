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

# agent_git_dir <repo>: print the absolute git dir of <repo> itself. In a linked
# worktree that is <common>/worktrees/<name>, which Codex keeps read-only even
# when the common git dir is granted (#661); elsewhere it is the common git dir.
agent_git_dir() {
  local repo="$1" dir
  dir=$(git -C "$repo" rev-parse --absolute-git-dir 2>/dev/null) || dir=""
  case "$dir" in
    /*) case "$dir" in *$'\n'*) ;; *) printf '%s\n' "$dir"; return 0 ;; esac ;;
  esac
  dir=$(git -C "$repo" rev-parse --git-dir 2>/dev/null) || return 1
  [ -n "$dir" ] || return 1
  case "$dir" in
    /*) ;;
    *) dir=$(cd "$repo" 2>/dev/null && cd "$dir" 2>/dev/null && pwd -P) || return 1 ;;
  esac
  printf '%s\n' "$dir"
}

# agent_issue_dir <repo>: print the file backend's issue directory when it lies
# outside <repo> and may be granted to a sandboxed agent, else nothing. A linked
# worktree shares the main checkout's .issues/, which Codex's sandbox leaves
# read-only, so a worker there could not claim, comment on or close an issue (#652).
# The location is looked up as issue-config.sh does it: the main checkout's
# .autocoder.json (a relative issueDir is relative to that checkout), then
# ISSUE_SOURCE / ISSUE_DIR_PATH.
#
# Only <main checkout>/.issues itself is granted without asking. .autocoder.json can
# come from the repository, or be edited by an agent working in the main checkout, so
# an issueDir of / or $HOME (or a symlinked .issues) must not widen the sandbox. Any
# other directory needs the operator: AUTOCODER_CODEX_ISSUE_DIR=<that directory>, or
# an issueDir configured in .autocoder.json, which the launch itself records
# (agent_issue_dir_allow, #727).
# python3 -I: this runs outside the sandbox, usually inside the repository, and a
# json.py there must not be imported.
agent_issue_dir() {
  local repo="$1" top main dir allowed
  top=$(cd "$repo" 2>/dev/null && pwd -P) || return 0
  main=$(git -C "$repo" worktree list --porcelain 2>/dev/null) || return 0
  main=$(printf '%s\n' "$main" | sed -n '1s/^worktree //p')
  main=$(cd "$main" 2>/dev/null && pwd -P) || return 0
  dir=$(python3 -I -c '
import json, os, sys
try:
    conf = json.load(open(os.path.join(sys.argv[1], ".autocoder.json")))
except (OSError, ValueError):
    conf = {}
if not isinstance(conf, dict):
    conf = {}
source = conf.get("issueSource") or ""
if source == "file":
    print(os.path.join(sys.argv[1], conf.get("issueDir") or ".issues"))
elif not source and os.environ.get("ISSUE_SOURCE") == "file":
    print(os.environ.get("ISSUE_DIR_PATH", ""))
' "$main" 2>/dev/null) || return 0
  case "$dir" in /*) ;; *) return 0 ;; esac
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 0
  case "$dir/" in "$top"/*) return 0 ;; esac
  if [ "$dir" != "$main/.issues" ]; then
    allowed=""
    [ -z "${AUTOCODER_CODEX_ISSUE_DIR:-}" ] || allowed=$(cd "$AUTOCODER_CODEX_ISSUE_DIR" 2>/dev/null && pwd -P) || allowed=""
    if [ "$dir" != "$allowed" ] \
       && ! grep -qxF -- "$main"$'\t'"$dir" "$(_agent_issue_dir_record)" 2>/dev/null; then
      echo "⚠️  Not granting Codex the issue directory $dir: it is not $main/.issues. Codex cannot claim issues there unless you set AUTOCODER_CODEX_ISSUE_DIR to it, or configure it as issueDir in .autocoder.json." >&2
      return 0
    fi
  fi
  printf '%s\n' "$dir"
}

# The issue directories an operator has allowed, one "<main checkout><TAB><dir>" a line.
# In the user's state dir, which no sandboxed agent can write, and not in the swarm
# manifest: that is in the main checkout, where a Codex manager could edit it. Every
# launch path reads it: shell loops in their panes, restarted and added workers, the
# sentinel and quota failover.
_agent_issue_dir_record() {
  printf '%s/autocoder/codex-issue-dirs' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

# agent_issue_dir_check <main checkout> <dir>: is <dir> free of a planted link?
# Refuses a <dir> whose resolution passes through a symlink that lives inside a checkout,
# at any hop of the chain (a link of the operator's own may lead into one): the repository
# or an agent can plant that link, so the operator did not choose where it leads.
# <dir> need not exist yet, and nothing is created here: the caller creates it only once
# this has approved it, so a refused path never gets a directory made through the link (#715).
# Prints the resolved <dir> and returns 0 when it is safe. Returns 2 for a planted link
# (#716) and 1 when <dir> cannot be resolved (a loop or an error); callers refuse both,
# so a walk that fails does not let the path through (#717).
agent_issue_dir_check() {
  local main tops walk
  main=$(CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P) || return 1
  tops=$(git -C "$main" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  [ -n "$tops" ] || tops="$main"
  # One pass (#715): resolve <dir> one component at a time, following each link, and either
  # stop at the first link found inside a checkout ("planted<TAB>link<TAB>target") or take
  # the walk's end as <dir> ("dir<TAB>path"). Resolving and checking separately left a window
  # in which a link swapped between the two got a target recorded that the check never saw.
  # A component that does not exist yet is taken as it is. `..` goes to the parent of where
  # the walk is, as cd -P does. Exit 2 when the walk cannot finish (a loop or an error).
  walk=$(python3 -I -c '
import os, sys
path, tops = sys.argv[1], [os.path.realpath(t) for t in sys.argv[2].split("\n") if t]
def inside(p):
    return any(p == t or p.startswith(t.rstrip("/") + "/") for t in tops)
todo = [c for c in os.path.join(os.getcwd(), path).split("/") if c][::-1]
cur, hops = "/", 0
while todo:
    c = todo.pop()
    if c == ".":
        continue
    if c == "..":
        cur = os.path.dirname(cur)
        continue
    nxt = os.path.join(cur, c)
    if os.path.islink(nxt):
        if inside(cur):
            print("planted\t%s\t%s" % (nxt, os.path.realpath(path))); sys.exit(0)
        hops += 1
        if hops > 64:
            sys.exit(2)
        target = os.readlink(nxt)
        if target.startswith("/"):
            cur = "/"
        todo.extend([t for t in target.split("/") if t][::-1])
    else:
        cur = nxt
print("dir\t%s" % cur)
' "$2" "$tops") || return 1
  case "$walk" in
    planted$'\t'*)
      walk=${walk#planted$'\t'}
      echo "⚠️  $2 resolves through the link ${walk%%$'\t'*} inside a checkout, to ${walk#*$'\t'}. Check where it leads, then name that directory itself." >&2
      return 2 ;;
    dir$'\t'/*) printf '%s\n' "${walk#dir$'\t'}" ;;
    *) return 1 ;;
  esac
}

# agent_issue_dir_allow <main checkout> <dir>: record that the operator named <dir>, once
# agent_issue_dir_check has passed it. Returns its 1 or 2 when it does not, and 3 when only
# writing the record failed: the path is safe, but Codex will not be granted it.
agent_issue_dir_allow() {
  local main dir file rc=0
  dir=$(agent_issue_dir_check "$1" "$2") || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  main=$(CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P) || return 1
  [ "$dir" != "$main/.issues" ] || return 0
  file=$(_agent_issue_dir_record)
  grep -qxF -- "$main"$'\t'"$dir" "$file" 2>/dev/null && return 0
  { mkdir -p "$(dirname "$file")" && printf '%s\t%s\n' "$main" "$dir" >> "$file"; } 2>/dev/null || return 3
}

# agent_issue_dir_launch_check <main checkout> <dir> <where it came from>: the check every
# launch runs on the issue directory, whatever set it (#717): issueDir in .autocoder.json,
# the default .issues, or issueDir in the swarm manifest, which a worker can edit and so is
# checked again on each read. Prints why and returns 1 when the launch must stop: a planted
# link, or a path that cannot be resolved (fail closed).
agent_issue_dir_launch_check() {
  local rc=0
  agent_issue_dir_check "$1" "$2" >/dev/null || rc=$?
  [ "$rc" -eq 0 ] && return 0
  agent_issue_dir_refusal "$rc" "$2" "$3"
  return 1
}

# agent_issue_dir_refusal <rc> <dir> <where it came from>: say why a launch stops, for an
# agent_issue_dir_check (or _allow) return code of 2 or 1.
agent_issue_dir_refusal() {
  if [ "$1" -eq 2 ]; then
    echo "❌ Not launching: the issue directory $2 (from $3) goes through a link inside a checkout, which the repository or an agent could have planted." >&2
  else
    echo "❌ Not launching: cannot resolve the issue directory $2 (from $3) to check it for a planted link." >&2
  fi
}

# agent_codex_exec_flags <repo>: fill two arrays for `codex exec` run on <repo>,
# to be used as  codex "${CODEX_GLOBAL_FLAGS[@]}" exec "${CODEX_FLAGS[@]}" ...
#   CODEX_GLOBAL_FLAGS: the approval policy. codex-cli 0.179 accepts
#     --ask-for-approval / -a only before the subcommand and exits 2 on it after
#     `exec` (#661), so it is moved here, from the default and from an override.
#   CODEX_FLAGS: everything else.
#   - AUTOCODER_CODEX_FLAGS unset: --ask-for-approval never, then --sandbox
#     workspace-write (#286), plus the git-dir grants below.
#   - AUTOCODER_CODEX_FLAGS set: its words (split on whitespace, no globbing),
#     plus the grants unless they already name an --add-dir or run without the
#     sandbox (danger-full-access, or the bypass flag), where they change nothing.
#   - AUTOCODER_CODEX_FLAGS="": no flags at all, so ~/.codex/config.toml decides.
#     A linked worktree then needs writable_roots for its git dirs in that file.
# The grants: --add-dir <common git dir>, and in a linked worktree also
# --add-dir <its own git dir>. Codex keeps <common>/worktrees/<name> read-only
# under the first grant alone, so git switch -c could not write HEAD.lock (#661).
# With the file backend, --add-dir <issue dir> too when it is outside <repo> (#652).
# When the git dir cannot be resolved it warns on stderr and leaves them out.
agent_codex_exec_flags() {
  local repo="$1" word git_common git_own issue_dir add=1 prev="" hoist=0
  local -a words=()
  CODEX_FLAGS=()
  CODEX_GLOBAL_FLAGS=()
  if [ -n "${AUTOCODER_CODEX_FLAGS+set}" ]; then
    [ -n "$AUTOCODER_CODEX_FLAGS" ] || return 0
    # read -a does not glob, so a flag value such as * stays literal.
    read -r -a words <<< "$AUTOCODER_CODEX_FLAGS"
  else
    words=(--ask-for-approval never --sandbox workspace-write)
  fi
  for word in ${words[@]+"${words[@]}"}; do
    if [ "$hoist" = 1 ]; then
      CODEX_GLOBAL_FLAGS+=("$word"); hoist=0; prev="$word"; continue
    fi
    case "$word" in
      --ask-for-approval|-a) CODEX_GLOBAL_FLAGS+=("$word"); hoist=1; prev="$word"; continue ;;
      --ask-for-approval=*) CODEX_GLOBAL_FLAGS+=("$word"); prev="$word"; continue ;;
      --add-dir|--add-dir=*|--dangerously-bypass-approvals-and-sandbox|--sandbox=danger-full-access) add=0 ;;
      danger-full-access) case "$prev" in --sandbox|-s) add=0 ;; esac ;;
    esac
    CODEX_FLAGS+=("$word")
    prev="$word"
  done
  [ "$add" = 1 ] || return 0
  if git_common=$(agent_common_git_dir "$repo"); then
    CODEX_FLAGS+=(--add-dir "$git_common")
    if git_own=$(agent_git_dir "$repo") && [ "$git_own" != "$git_common" ] \
       && [ "$(cd "$git_own" 2>/dev/null && pwd -P)" != "$(cd "$git_common" 2>/dev/null && pwd -P)" ]; then
      CODEX_FLAGS+=(--add-dir "$git_own")
    fi
    issue_dir=$(agent_issue_dir "$repo")
    [ -z "$issue_dir" ] || CODEX_FLAGS+=(--add-dir "$issue_dir")
  else
    echo "⚠️  Cannot resolve the git dir of $repo; launching codex without --add-dir, so git may be unable to write the index in a linked worktree" >&2
  fi
}
