#!/bin/bash
# worker-launch-lib.sh — shared worker launch configuration.
#
# Sourced by launcher/lifecycle scripts so per-agent launch and loop commands
# live in exactly ONE place. Do not duplicate the Codex /goal string or the
# fix-loop wiring; change it here and callers stay in sync.
#
# Usage:
#   source "$(dirname "$0")/worker-launch-lib.sh"
#   resolve_worker_launch "$AGENT" "$AGENTS_REPO_ROOT" ["$MUX"] ["$TARGET_DIR"]
#   # -> sets globals AGENT_LAUNCH_CMD and WORKER_CMD
#
# $AGENTS_REPO_ROOT is the plugin's tree, used only to find scripts. The fourth
# argument is the project the agents will work on: the target repository or one
# of its worktrees (default: the current directory). Anything that belongs to
# that project, such as the git dir Codex must be allowed to write, is resolved
# from it, never from the plugin tree, which is a different repository (or no
# repository at all under an installed plugin) whenever autocoder works on
# another project (#649).
#
# The optional third argument is the multiplexer in use. herdr is the only
# value that changes the result: its UI lists a pane as a named, interactive
# agent only when a real agent TUI occupies it, so claude workers switch from
# the headless `claude -p` shell loop to an interactive session there.
#
# AGENT_LAUNCH_CMD: command that starts the agent REPL (may be empty for droid).
# WORKER_CMD:       command sent to the agent to begin the continuous fix loop.
# WORKER_LAUNCH_MODE:  interactive|shell
# WORKER_COMMAND_MODE: agent-input|shell
# MANAGER_LAUNCH_CMD:  command that starts the manager agent REPL, or empty.
# MANAGER_CMD:         command that starts manager monitoring.
# MANAGER_LAUNCH_MODE: interactive|shell
# MANAGER_COMMAND_MODE: argv|agent-input|shell -- how MANAGER_CMD reaches the
#                      manager. `argv` appends it to MANAGER_LAUNCH_CMD instead of
#                      typing it into the TUI after launch; see start-parallel-agents.sh.

# Directory this lib was sourced from. Scripts that ship alongside it (e.g.
# claude-worker-loop.sh) MUST be resolved from here, not from repo_root: callers
# derive repo_root as SCRIPT_DIR/../../.., which is only correct for a repo
# checkout. Installed plugins live at cache/plugin-marketplace/autocoder/<ver>/scripts,
# where that walk lands on the cache root and produces a path real in neither
# layout — killing the worker but never relaunching it (issue #94).
WORKER_LAUNCH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# pane_single_quote (#738): WORKER_CMD/MANAGER_CMD below are sent verbatim to a
# pane's shell, and a checkout path may hold quotes or spaces.
# shellcheck source=mux-send-lib.sh
source "$WORKER_LAUNCH_LIB_DIR/mux-send-lib.sh"

# Resolve a packaged script, preferring the directory this lib ships in.
#
# The per-runtime loop drivers (codex-fix-loop.sh, droid-fix-loop.sh, ...) used
# to be addressed as "$repo_root/scripts/<name>" unconditionally. That is the
# repo layout, not the installed one: a plugin installs to
# cache/plugin-marketplace/autocoder/<ver>/scripts with no top-level scripts/
# beside it, so every Codex and Droid launch pointed at a file that was not
# there -- the same class of break as issue #94, which fixed only
# claude-worker-loop.sh. The repo path stays as a fallback so a checkout that
# has not been re-packaged still works.
_wll_script() {
  local name="$1" repo_root="$2"
  if [ -f "$WORKER_LAUNCH_LIB_DIR/$name" ]; then
    printf '%s/%s' "$WORKER_LAUNCH_LIB_DIR" "$name"
  else
    printf '%s/scripts/%s' "$repo_root" "$name"
  fi
}

# _wll_plugin_script <name> <repo_root>: like _wll_script, for a script that ships
# only in the plugin's scripts tree (start-issue-work.sh, merge-launch.sh),
# so its fallback is the checkout's plugins/autocoder/scripts, not scripts/.
_wll_plugin_script() {
  local name="$1" repo_root="$2"
  if [ -f "$WORKER_LAUNCH_LIB_DIR/$name" ]; then
    printf '%s/%s' "$WORKER_LAUNCH_LIB_DIR" "$name"
  else
    printf '%s/plugins/autocoder/scripts/%s' "$repo_root" "$name"
  fi
}

# The /fix protocol a Codex /goal worker follows (#658). The goal names this
# file instead of restating /fix, so the two cannot drift: the plugin tree's
# commands/fix.md beside this lib (plugins/autocoder, or an installed
# <ver>/scripts), else the repo's own copy. A packaged tree with neither
# (codex-plugins/ in a user's project) names the command instead of a path
# that does not exist.
_wll_fix_protocol() {
  local repo_root="$1"
  if [ -f "$WORKER_LAUNCH_LIB_DIR/../commands/fix.md" ]; then
    printf '%s' "$(cd "$WORKER_LAUNCH_LIB_DIR/../commands" && pwd)/fix.md"
  elif [ -f "$repo_root/plugins/autocoder/commands/fix.md" ]; then
    printf '%s/plugins/autocoder/commands/fix.md' "$repo_root"
  else
    printf 'commands/fix.md in the autocoder plugin'
  fi
}

# codex_launch_cmd <worktree>: the interactive Codex launch for an agent working in
# <worktree> (#647, #649). workspace-write lets Codex write the worktree but not
# its git dirs, so git cannot create a branch or commit there. The grants:
#   --add-dir <common git dir>   objects, refs and config, shared by every worktree
#   --add-dir <worktree git dir> <common>/worktrees/<name>/ (HEAD, index) of a
#                                linked worktree. Codex keeps that dir read-only
#                                even inside a granted common dir; only granting
#                                it by its own path makes it writable (codex-cli
#                                0.179; a grant of <common>/worktrees is not enough).
# and with the file backend, --add-dir <issue dir> when it is outside <worktree>:
# a linked worktree claims issues in the main checkout's .issues/ (#652).
# Each path is quoted with pane_quote: the command is typed into a pane's shell (#746).
codex_launch_cmd() {
  local wt="$1" cmd="codex --ask-for-approval never" common="" own="" issues="" fns
  fns="$(_wll_script agent-git-dir-fns.sh "")"
  # shellcheck source=agent-git-dir-fns.sh
  if [ -f "$fns" ] && source "$fns" && common=$(agent_common_git_dir "$wt"); then
    cmd="$cmd --add-dir $(pane_quote "$common")"
    own=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || own=""
    if [ -n "$own" ] && [ "$own" != "$common" ]; then
      cmd="$cmd --add-dir $(pane_quote "$own")"
    fi
    issues=$(agent_issue_dir "$wt")
    [ -z "$issues" ] || cmd="$cmd --add-dir $(pane_quote "$issues")"
  else
    echo "⚠️  Cannot resolve the git dir of $wt; launching codex without --add-dir, so git may be unable to write the index in a linked worktree" >&2
  fi
  printf '%s' "$cmd"
}

# worker_launch_cmd_for <worktree>: the AGENT_LAUNCH_CMD for the worker that runs
# in <worktree>, after resolve_worker_launch. Only an interactive Codex launch
# depends on the worktree (codex_launch_cmd); every other agent's is the same
# for all workers.
worker_launch_cmd_for() {
  if [ "${WORKER_LAUNCH_AGENT:-}" = "codex" ] && [ "${WORKER_LAUNCH_MODE:-}" = "interactive" ]; then
    codex_launch_cmd "$1"
  else
    printf '%s' "$AGENT_LAUNCH_CMD"
  fi
}

# Install the ctx/mem/model/worktree/branch status line into the user's Claude
# settings, so every pane reports its own health and the manager can read
# context pressure straight off a capture-pane instead of guessing.
#
# Deliberately advisory: a missing jq or an unwritable settings file must not
# stop a swarm from launching. Resolved from WORKER_LAUNCH_LIB_DIR for the same
# reason claude-worker-loop.sh is (see the note above) -- the repo_root walk is
# wrong under an installed plugin.
ensure_statusline() {
  local installer="$WORKER_LAUNCH_LIB_DIR/install-statusline.sh"
  [ -f "$installer" ] || return 0
  bash "$installer" "$@" || true
}

# Worker identity marker (#216): the export line a launcher sends into a
# worker pane BEFORE the agent starts, so the worker process carries
# AUTOCODER_WORKER=<session>:<N> in its environment, the way the manager carries
# AUTOCODER_MANAGER=<session>. Tools (swarm-register.sh, the sentinel) can then
# recognise a worker by evidence instead of by pane name or cwd. A worker
# started by hand has no marker and registers itself instead.
#   worker_marker_export <session> <worker number>
worker_marker_export() {
  local session="$1" number="$2"
  if [ -z "$session" ] || ! [[ "$number" =~ ^[0-9]+$ ]]; then
    echo "worker_marker_export: need <session> <number>, got '$session' '$number'" >&2
    return 1
  fi
  printf 'export AUTOCODER_WORKER=%q\n' "$session:$number"
}

# claude_launch_argv <role>: set CLAUDE_LAUNCH_ARGV to the flags a claude launch
# gets (#283). A swarm pane must not sit on a tool-permission prompt, so the
# default mode is bypassPermissions (Claude's skip-permissions mode). That is
# --permission-mode, not --dangerously-skip-permissions: the latter opens a
# consent dialog whose default is "No, exit", and an unattended pane stalls
# there. Set AUTOCODER_CLAUDE_PERMISSION_MODE to another mode name to override,
# or to empty to pass no permission flag.
#   AUTOCODER_CLAUDE_PERMISSION_MODE  e.g. auto | acceptEdits | bypassPermissions
#   AUTOCODER_WORKER_MODEL / WORKER_MODEL    worker --model
#   AUTOCODER_MANAGER_MODEL / MANAGER_MODEL  manager --model
# With neither variable set, the model comes from workerModel / managerModel in
# the project's .autocoder.json (the same order fix-config.sh uses: env, then
# config, then none), so a pane started by a launcher script gets the tier the
# project configured. No config value means no --model flag.
# A headless worker (`claude -p`) cannot answer a permission prompt. The same
# default mode is exported into its pane, so its tools are not left at a prompt.
# Values must be plain words (letters, digits, . _ - and [ ] for e.g. opus[1m]);
# anything else is refused with a warning.
# _launch_config_model <key>: print the named string from .autocoder.json in the
# current directory (else the git top level), or nothing.
_launch_config_model() {
  local f=".autocoder.json" top
  if [ ! -f "$f" ]; then
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 0
    f="$top/.autocoder.json"
  fi
  [ -f "$f" ] && command -v python3 >/dev/null 2>&1 || return 0
  python3 -I -c 'import json,sys
v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
print(v if isinstance(v, str) else "")' "$f" "$1" 2>/dev/null || true
}

claude_launch_argv() {
  local role="$1" model mode
  CLAUDE_LAUNCH_ARGV=()
  case "$role" in
    manager)
      model="${AUTOCODER_MANAGER_MODEL:-${MANAGER_MODEL:-}}"
      [ -n "$model" ] || model="$(_launch_config_model managerModel)" ;;
    *)
      model="${AUTOCODER_WORKER_MODEL:-${WORKER_MODEL:-}}"
      [ -n "$model" ] || model="$(_launch_config_model workerModel)" ;;
  esac
  # Unset means the swarm default. An empty value means "pass no mode".
  if [ -z "${AUTOCODER_CLAUDE_PERMISSION_MODE+x}" ]; then
    mode="bypassPermissions"
  else
    mode="${AUTOCODER_CLAUDE_PERMISSION_MODE}"
  fi
  if [ -n "$mode" ]; then
    case "$mode" in
      *[!A-Za-z]*) echo "worker-launch-lib: ignoring AUTOCODER_CLAUDE_PERMISSION_MODE='$mode' (expected a mode name such as auto)" >&2 ;;
      *) CLAUDE_LAUNCH_ARGV+=(--permission-mode "$mode") ;;
    esac
  fi
  if [ -n "$model" ]; then
    case "$model" in
      *[!A-Za-z0-9._\[\]-]*) echo "worker-launch-lib: ignoring model '$model' (unexpected characters)" >&2 ;;
      *) CLAUDE_LAUNCH_ARGV+=(--model "$model") ;;
    esac
  fi
}

# claude_launch_args <role>: the same flags as one string for a command typed into
# a pane's shell, each word %q-quoted (so opus[1m] is not a glob under zsh).
claude_launch_args() {
  local a out=""
  claude_launch_argv "$1"
  for a in ${CLAUDE_LAUNCH_ARGV[@]+"${CLAUDE_LAUNCH_ARGV[@]}"}; do
    out="${out:+$out }$(printf '%q' "$a")"
  done
  printf '%s' "$out"
}

# claude_env_exports: `export` lines carrying the launch configuration into a new
# pane, one per variable that is set. A tmux/cmux/herdr pane's shell does not
# inherit the caller's environment (an already-running tmux server keeps its own),
# so without these the worker loop there would never see the opt-in.
claude_env_exports() {
  local v
  for v in AUTOCODER_CLAUDE_PERMISSION_MODE AUTOCODER_WORKER_MODEL AUTOCODER_MANAGER_MODEL WORKER_MODEL MANAGER_MODEL; do
    [ -n "${!v:-}" ] && printf 'export %s=%q\n' "$v" "${!v}"
  done
  return 0
}

# _wll_codex_goals <repo_root> <pane mode>: whether a codex worker takes a /goal. A pane that
# already runs decides by its recorded command mode: agent-input is a Codex TUI, shell is a
# shell. Only for a new pane (no mode, or neither of those) is codex asked (#668).
_wll_codex_goals() {
  case "$2" in
    agent-input) return 0 ;;
    shell) return 1 ;;
  esac
  local probe; probe="$(_wll_script probe-codex-goals.sh "$1")"
  [ -f "$probe" ] && bash "$probe" 2>/dev/null
}

# resolve_worker_launch <agent> <repo_root> [mux] [target_dir] [pane mode]
# <pane mode> is the commandMode the manifest records for a pane that is already set up.
resolve_worker_launch() {
  local agent="$1"
  local repo_root="$2"
  local mux="${3:-}"
  local target_dir="${4:-$PWD}"
  local pane_mode="${5:-}"

  WORKER_LAUNCH_AGENT="$agent"
  AGENT_LAUNCH_CMD=""
  WORKER_CMD=""
  WORKER_LAUNCH_MODE="shell"
  WORKER_COMMAND_MODE="shell"
  MANAGER_LAUNCH_CMD=""
  MANAGER_CMD=""
  MANAGER_LAUNCH_MODE="shell"
  MANAGER_COMMAND_MODE="shell"

  case "$agent" in
    claude)
      # Workers: shell loop that restarts Claude per issue (fresh context per fix).
      # Each worker is visible as its own tmux pane running claude-worker-loop.sh.
      # Manager: interactive Claude session. Model and permission mode come from the
      # user's own settings unless configured (claude_launch_args, #283).
      local worker_args manager_args
      worker_args=$(claude_launch_args worker)
      manager_args=$(claude_launch_args manager)
      AGENT_LAUNCH_CMD=""
      local worker_loop="$WORKER_LAUNCH_LIB_DIR/claude-worker-loop.sh"
      if [ ! -f "$worker_loop" ]; then
        echo "❌ claude-worker-loop.sh not found next to worker-launch-lib.sh ($worker_loop)" >&2
        return 1
      fi
      WORKER_CMD="bash $(pane_single_quote "$worker_loop")"
      WORKER_LAUNCH_MODE="shell"
      WORKER_COMMAND_MODE="shell"
      MANAGER_LAUNCH_CMD="claude${manager_args:+ $manager_args}"
      MANAGER_CMD="/autocoder:monitor-loop"
      MANAGER_LAUNCH_MODE="interactive"
      MANAGER_COMMAND_MODE="argv"
      if [ "$mux" = "herdr" ]; then
        # herdr's agent list only shows panes occupied by an interactive agent
        # it can detect; a `claude -p` shell loop is invisible there and cannot
        # be clicked on or interacted with. Under herdr, workers therefore run
        # an interactive claude driven by /autocoder:fix-loop (the same shape
        # the gemini path uses), and the manager takes its prompt through
        # `herdr agent prompt` instead of an argv-appended one.
        AGENT_LAUNCH_CMD="claude${worker_args:+ $worker_args}"
        WORKER_CMD="/autocoder:fix-loop"
        WORKER_LAUNCH_MODE="interactive"
        WORKER_COMMAND_MODE="agent-input"
        MANAGER_COMMAND_MODE="agent-input"
      fi
      ;;
    gemini)
      # Workers: interactive Gemini session running /fix-loop (matches .agent/workflows/).
      # Manager: interactive Gemini session for coordination (monitor-loop).
      # -y is Gemini's auto-approve (the same flag the headless wrapper passes),
      # so a swarm pane does not stop on a tool confirmation.
      AGENT_LAUNCH_CMD="gemini --sandbox=false -y"
      WORKER_CMD="/fix-loop"
      WORKER_LAUNCH_MODE="interactive"
      WORKER_COMMAND_MODE="agent-input"
      MANAGER_LAUNCH_CMD="gemini --sandbox=false -y"
      MANAGER_CMD="/monitor-loop"
      MANAGER_LAUNCH_MODE="interactive"
      MANAGER_COMMAND_MODE="agent-input"
      ;;
    codex)
      if _wll_codex_goals "$repo_root" "$pane_mode"; then
        # Current codex rejects --full-auto ("unexpected argument"). Approval-never
        # is --ask-for-approval never, which is the same idea: do not stop for a
        # tool-approval prompt. The shell-loop fallback sets the same flag on
        # `codex exec` (CODEX_FLAGS_DEFAULT in codex-autocoder.sh).
        # The git dirs Codex may write are those of the TARGET project, not the
        # plugin tree's (#649); codex_launch_cmd explains the grants. A launcher
        # that starts workers in other worktrees asks worker_launch_cmd_for.
        AGENT_LAUNCH_CMD="$(codex_launch_cmd "$target_dir")"
        # The /goal names scripts by absolute path. They ship beside this lib in a
        # checkout, an installed plugin and every platform package; the
        # agents-repo path ($repo_root/plugins/autocoder/scripts) exists only in a
        # checkout of this repository (#649).
        # The landing steps here are the ones fix.md's "Landing the Work" runs;
        # tests/test_codex_goal_parity.sh fails when they disagree (#658).
        local start_work land fix_protocol
        start_work="$(_wll_plugin_script start-issue-work.sh "$repo_root")"
        land="$(_wll_plugin_script merge-launch.sh "$repo_root")"
        fix_protocol="$(_wll_fix_protocol "$repo_root")"
        WORKER_CMD="/goal Work the issue queue repeatedly, one issue at a time. The protocol is the /fix command at '$fix_protocol': read it and follow it for each issue. For each issue N, before editing files, run: bash '$start_work' N. This helper is mandatory because it claims the issue, switches to the issue branch (feature/issue-N unless .autocoder.json branch.pattern says otherwise), and posts the Implementation Started marker peers use to validate the lock. If it fails, do not work that issue; choose another claimable issue. Then fix the issue, run the repo tests, and commit. Before landing, rebase onto the integration branch and run the Pre-Landing Review Gate from fix.md, then write the review digest; fix.md's Landing the Work block refuses to land without both. Land by running that block, which calls bash '$land' --own-issue with the arguments it needs: it runs the merge gate detached and swaps the working label for merging itself, so write no label after it launches. Do not open a pull request. Otherwise remove the working label only when the issue is blocked or abandoned, with a release comment, and repeat until the queue is empty or you are paused."
        WORKER_LAUNCH_MODE="interactive"
        WORKER_COMMAND_MODE="agent-input"
        MANAGER_LAUNCH_CMD="$AGENT_LAUNCH_CMD"
        MANAGER_CMD="/goal Monitor and coordinate workers: check worker status, unblock stuck agents, and confirm finished work has passed the test gate and merged to the integration branch. Do not open a pull request. Triage new issues, and repeat indefinitely."
        MANAGER_LAUNCH_MODE="interactive"
        MANAGER_COMMAND_MODE="agent-input"
      else
        WORKER_CMD="bash $(pane_single_quote "$(_wll_script codex-fix-loop.sh "$repo_root")")"
        WORKER_LAUNCH_MODE="shell"
        WORKER_COMMAND_MODE="shell"
        MANAGER_CMD="bash $(pane_single_quote "$(_wll_script codex-manage-workers-loop.sh "$repo_root")")"
        MANAGER_LAUNCH_MODE="shell"
      fi
      ;;
    pi)
      # Pi has no permission prompts and a first-class non-interactive mode, so
      # both roles run as shell loops: nothing is typed into a TUI, so there is
      # no readiness race and no consent dialog for a stray Enter to answer.
      WORKER_CMD="bash $(pane_single_quote "$(_wll_script pi-fix-loop.sh "$repo_root")")"
      WORKER_LAUNCH_MODE="shell"
      WORKER_COMMAND_MODE="shell"
      MANAGER_CMD="bash $(pane_single_quote "$(_wll_script pi-manage-workers-loop.sh "$repo_root")")"
      MANAGER_LAUNCH_MODE="shell"
      MANAGER_COMMAND_MODE="shell"
      ;;
    droid)
      AGENT_LAUNCH_CMD=""
      WORKER_CMD="bash $(pane_single_quote "$(_wll_script droid-fix-loop.sh "$repo_root")")"
      WORKER_LAUNCH_MODE="shell"
      WORKER_COMMAND_MODE="shell"
      MANAGER_LAUNCH_CMD=""
      MANAGER_CMD="bash $(pane_single_quote "$(_wll_script droid-manage-workers-loop.sh "$repo_root")")"
      MANAGER_LAUNCH_MODE="shell"
      ;;
    grok)
      # Interactive Grok TUI, same shape as Gemini: herdr registers it with
      # `herdr agent start --kind grok`, then the slash command is typed in.
      # `grok inspect` lists this plugin's commands as bare names (/fix,
      # /fix-loop, /monitor-loop, /manager-resume), not /autocoder:….
      #
      # Folder trust is `--trust` (docs.x.ai hooks: the decision is stored in
      # ~/.grok/trusted_folders.toml). Tool permissions are `--always-approve`,
      # so a swarm pane does not sit on an approval prompt. That is the flag,
      # not a keystroke into a dialog, and not `--yolo`. A usage-limit dialog
      # is never answered here; quota-failover.sh restarts the pane instead of
      # choosing "Add funds".
      AGENT_LAUNCH_CMD="grok --trust --always-approve"
      WORKER_CMD="/fix-loop"
      WORKER_LAUNCH_MODE="interactive"
      WORKER_COMMAND_MODE="agent-input"
      MANAGER_LAUNCH_CMD="grok --trust --always-approve"
      MANAGER_CMD="/monitor-loop"
      MANAGER_LAUNCH_MODE="interactive"
      MANAGER_COMMAND_MODE="agent-input"
      ;;
    *)
      echo "❌ Unknown agent: $agent" >&2
      return 1
      ;;
  esac
}

resolve_manager_readiness_mode() {
  MANAGER_READINESS_MODE="shell"
}
