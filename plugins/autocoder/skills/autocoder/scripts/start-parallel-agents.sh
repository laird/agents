#!/bin/bash
# Start parallel AI agents using a terminal multiplexer and git worktrees
# Supports the tmux, cmux, and herdr multiplexers, and Claude, Gemini, Codex, Droid, Pi, and Grok agent frameworks
#
# Usage: start-parallel-agents.sh [num_agents] [options]
#
# Options:
#   --mux tmux|cmux|herdr  Terminal multiplexer to use (default: auto-detect)
#   --agent claude|gemini|codex|droid|pi|grok  Agent framework (default: the first one that can run, in agentPreference order; an --agent that is out of quota or logged out falls back the same way)
#   --issue-source file|github|jira|ado  Issue backend for this swarm run
#   --route self|manager   Issue-routing mode (default: self). In manager mode
#                          workers do NOT self-claim: they idle at a ready prompt
#                          and only act on a manager-dispatched /autocoder:fix <N>.
#   --manager-routing      Alias for --route manager
#   --paused, --no-start, --idle
#                          Create the swarm but do not start worker loops
#   --manager-only         Zero workers: create only the manager pane and the
#                          swarm manifest, and dispatch NOTHING to the manager
#                          (the caller — e.g. the idle sentinel — owns the
#                          dispatch). Implies --no-worktrees.
#   --no-worktrees         Run all agents in the same directory
#   --no-attach            Do not attach to the tmux session at the end (for
#                          callers with no terminal, such as autocoder-ctl start)
#
# Examples:
#   start-parallel-agents.sh 3 --mux tmux --agent claude
#   start-parallel-agents.sh 4 --mux cmux --agent gemini
#   start-parallel-agents.sh 3 --mux herdr --agent claude
#   start-parallel-agents.sh 3 --mux tmux --agent codex
#   start-parallel-agents.sh 3 --mux tmux --agent droid
#   start-parallel-agents.sh 3 --mux herdr --agent grok
#   start-parallel-agents.sh 5 --mux tmux --agent codex --issue-source github --paused
#   start-parallel-agents.sh 5 --mux tmux --agent claude --route manager
#   start-parallel-agents.sh 2 --no-worktrees

set -e

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done

SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
AGENTS_REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

# shellcheck source=worker-launch-lib.sh
source "$SCRIPT_DIR/worker-launch-lib.sh"
# shellcheck source=issue-source-lib.sh
source "$SCRIPT_DIR/issue-source-lib.sh"
# shellcheck source=swarm-manifest-lib.sh
source "$SCRIPT_DIR/swarm-manifest-lib.sh"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"

# Defaults
NUM_AGENTS=3
USE_WORKTREES=true
MUX=""
AGENT=""
PAUSED=false
MANAGER_ONLY=false
NO_ATTACH=false
CLI_ISSUE_SOURCE=""
ROUTE="self"

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --mux)
      MUX="$2"
      shift 2
      ;;
    --agent)
      AGENT="$2"
      shift 2
      ;;
    --no-worktrees)
      USE_WORKTREES=false
      shift
      ;;
    --paused|--no-start|--idle)
      PAUSED=true
      shift
      ;;
    --manager-only)
      MANAGER_ONLY=true
      shift
      ;;
    --no-attach)
      NO_ATTACH=true
      shift
      ;;
    --issue-source)
      CLI_ISSUE_SOURCE="$2"
      shift 2
      ;;
    --route)
      ROUTE="$2"
      shift 2
      ;;
    --manager-routing)
      ROUTE="manager"
      shift
      ;;
    [0-9]*)
      NUM_AGENTS="$1"
      shift
      ;;
    -h|--help)
      echo "Usage: start-parallel-agents.sh [num_agents] [options]"
      echo ""
      echo "Options:"
      echo "  --mux tmux|cmux|herdr  Terminal multiplexer (default: auto-detect)"
      echo "  --agent claude|gemini|codex|droid|pi|grok  Agent framework (default: the first one that can run, in agentPreference order; an --agent that is out of quota or logged out falls back the same way)"
      echo "  --issue-source file|github|jira|ado  Issue backend for this swarm run"
      echo "  --route self|manager   Issue-routing mode (default: self). In manager mode"
      echo "                         workers do NOT self-claim — they idle at a ready prompt"
      echo "                         and only act on a manager-dispatched /autocoder:fix <N>."
      echo "  --manager-routing      Alias for --route manager"
      echo "  --paused, --no-start, --idle"
      echo "                         Create swarm but do not start worker or manager loops"
      echo "  --manager-only         Zero workers: create only the manager pane and the"
      echo "                         swarm manifest, and dispatch NOTHING to the manager"
      echo "                         (the caller — e.g. the idle sentinel — owns the"
      echo "                         dispatch). Implies --no-worktrees."
      echo "  --no-worktrees         Run all agents in the same directory"
      echo "  --no-attach            Do not attach to the tmux session at the end"
      echo ""
      echo "Examples:"
      echo "  start-parallel-agents.sh 3 --mux tmux --agent claude"
      echo "  start-parallel-agents.sh 4 --mux cmux --agent gemini"
      echo "  start-parallel-agents.sh 3 --mux herdr --agent claude"
      echo "  start-parallel-agents.sh 3 --mux tmux --agent codex"
      echo "  start-parallel-agents.sh 3 --mux tmux --agent droid"
      echo "  start-parallel-agents.sh 3 --mux herdr --agent grok"
      echo "  start-parallel-agents.sh 5 --mux tmux --agent codex --issue-source github --paused"
      echo "  start-parallel-agents.sh 5 --mux tmux --agent claude --route manager"
      echo "  start-parallel-agents.sh --manager-only --mux tmux --agent claude"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1" >&2
      echo "   Use --help for usage information" >&2
      exit 1
      ;;
  esac
done

# Validate routing mode
case "$ROUTE" in
  self|manager) ;;
  *)
    echo "❌ Error: Unknown route '$ROUTE'. Use 'self' or 'manager'" >&2
    exit 1
    ;;
esac

# In manager-routing mode the manager (`/autocoder:monitor-workers`) is the SINGLE
# assigner: workers are launched WITHOUT the self-claim fix-loop, so they never
# select their own issue (zero worker-vs-worker claim races). They idle at a ready
# prompt and only act on a manager-dispatched `/autocoder:fix <N>`.
SEND_WORKER_LOOP=true
if [ "$ROUTE" = "manager" ]; then
  SEND_WORKER_LOOP=false
fi

# --manager-only (idle-sentinel spec, CDR #4): zero workers — no worktrees
# and no worker panes — a manifest carrying the manager entry only, and NO
# auto-dispatch to the manager pane. Exactly one party dispatches the manager
# command, and with this flag that party is the caller, not this script.
if [ "$MANAGER_ONLY" = true ]; then
  NUM_AGENTS=0
  USE_WORKTREES=false
  SEND_WORKER_LOOP=false
fi

# Auto-detect multiplexer if not specified.
# The order is mux_detect's (mux-send-lib.sh): the multiplexer this was launched
# from first, so the swarm lands where the user is looking, then a running one.
if [ -z "$MUX" ]; then
  if MUX=$(mux_detect); then
    if [ "$MUX" = "tmux" ] && mux_detect_is_fallback; then
      if command -v cmux &> /dev/null; then
        echo "ℹ️  cmux installed but not running — falling back to tmux"
      fi
      if command -v herdr &> /dev/null; then
        echo "ℹ️  herdr installed but not running — falling back to tmux"
      fi
    fi
  else
    echo "❌ Error: No terminal multiplexer found." >&2
    echo "" >&2
    echo "Install tmux, cmux, or herdr, then re-run:" >&2
    echo "" >&2
    echo "  tmux  (recommended — available on all platforms)" >&2
    echo "    macOS:   brew install tmux" >&2
    echo "    Linux:   sudo apt install tmux  (Debian/Ubuntu)" >&2
    echo "             sudo dnf install tmux  (Fedora/RHEL)" >&2
    echo "    Docs:    https://github.com/tmux/tmux/wiki/Installing" >&2
    echo "" >&2
    echo "  cmux  (macOS GUI terminal multiplexer)" >&2
    echo "    macOS:   brew tap manaflow-ai/cmux && brew install --cask cmux" >&2
    echo "    Info:    https://manaflow.ai/cmux" >&2
    echo "" >&2
    echo "  herdr  (terminal workspace manager for AI coding agents)" >&2
    echo "    Info:    https://herdr.dev" >&2
    echo "" >&2
    exit 1
  fi
fi

# Validate multiplexer choice
case "$MUX" in
  tmux|cmux|herdr)
    if ! command -v "$MUX" &> /dev/null; then
      echo "❌ Error: $MUX is not installed." >&2
      echo "" >&2
      case "$MUX" in
        tmux)
          echo "Install tmux:" >&2
          echo "  macOS:   brew install tmux" >&2
          echo "  Linux:   sudo apt install tmux  (Debian/Ubuntu)" >&2
          echo "           sudo dnf install tmux  (Fedora/RHEL)" >&2
          echo "  Docs:    https://github.com/tmux/tmux/wiki/Installing" >&2
          ;;
        cmux)
          echo "Install cmux:" >&2
          echo "  macOS:   brew tap manaflow-ai/cmux && brew install --cask cmux" >&2
          echo "  Info:    https://manaflow.ai/cmux" >&2
          echo "" >&2
          echo "  (cmux is macOS-only; use --mux tmux on Linux)" >&2
          ;;
        herdr)
          echo "Install herdr:" >&2
          echo "  Info:    https://herdr.dev" >&2
          ;;
      esac
      echo "" >&2
      exit 1
    fi
    ;;
  *)
    echo "❌ Error: Unknown multiplexer '$MUX'. Use 'tmux', 'cmux', or 'herdr'" >&2
    exit 1
    ;;
esac

# An installed multiplexer may still not be running. Refuse here, before any worktree
# is created or anything is written under ~/.claude (#721).
if [ "$MUX" = "cmux" ]; then
  # Verify cmux is running (it's a GUI app, must be open)
  if ! cmux ping &>/dev/null; then
    echo "❌ Error: cmux is not running" >&2
    echo "   Please launch cmux.app first, then re-run this script" >&2
    exit 1
  fi
elif [ "$MUX" = "herdr" ]; then
  # Verify a herdr server is up (herdr status alone only describes the client).
  if ! herdr_is_running; then
    echo "❌ Error: no herdr server is running" >&2
    echo "   Launch herdr first (run \`herdr\` or \`herdr server\`), then re-run this script" >&2
    exit 1
  fi
fi

# Pick the agent: the requested one if it can run, else the first agent in the
# preference order (.autocoder.json agentPreference) that is installed, logged
# in and not out of quota on this host -- the same rule quota-failover.sh uses
# to move a running swarm, so a swarm never starts on an agent that cannot run.
# shellcheck source=repo-id-fns.sh
source "$SCRIPT_DIR/repo-id-fns.sh"
# shellcheck source=quota-failover-lib.sh
source "$SCRIPT_DIR/quota-failover-lib.sh"
if ! AGENT=$(quota_launch_agent "$AGENT" "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"); then
  echo "❌ Error: No agent framework found" >&2
  echo "" >&2
  echo "Install one of the following:" >&2
  echo "  Claude Code: https://claude.ai/download" >&2
  echo "  Gemini CLI:  https://github.com/google-gemini/gemini-cli" >&2
  echo "  Codex CLI:   codex" >&2
  echo "  Droid CLI:   https://docs.factory.ai/" >&2
  echo "  Grok CLI:    https://docs.x.ai/build/cli" >&2
  echo "" >&2
  exit 1
fi

# Validate agent choice and set launch/loop commands
case "$AGENT" in
  claude)
    if ! command -v claude &> /dev/null; then
      echo "❌ Error: claude command is not installed" >&2
      echo "   Install Claude Code: https://claude.ai/download" >&2
      exit 1
    fi
    ;;
  gemini)
    if ! command -v gemini &> /dev/null; then
      echo "❌ Error: gemini command is not installed" >&2
      echo "   Install Gemini CLI: https://github.com/google-gemini/gemini-cli" >&2
      exit 1
    fi
    ;;
  codex)
    if ! command -v codex &> /dev/null; then
      echo "❌ Error: codex command is not installed" >&2
      exit 1
    fi
    ;;
  droid)
    if ! command -v droid &> /dev/null; then
      echo "❌ Error: droid command is not installed" >&2
      echo "   Install Droid: https://docs.factory.ai/" >&2
      exit 1
    fi
    ;;
  pi)
    if ! command -v pi &> /dev/null; then
      echo "❌ Error: pi command is not installed" >&2
      echo "   Install Pi: curl -fsSL https://pi.dev/install.sh | sh" >&2
      exit 1
    fi
    ;;
  grok)
    if ! command -v grok &> /dev/null; then
      echo "❌ Error: grok command is not installed" >&2
      echo "   Install the Grok CLI: https://docs.x.ai/build/cli" >&2
      exit 1
    fi
    ;;
  *)
    echo "❌ Error: Unknown agent framework '$AGENT'. Use 'claude', 'gemini', 'codex', 'droid', 'pi', or 'grok'" >&2
    exit 1
    ;;
esac

# Validate we're in a git repo (if using worktrees)
if [ "$USE_WORKTREES" = true ]; then
  if ! git rev-parse --git-dir > /dev/null 2>&1; then
    echo "❌ Error: Not in a git repository" >&2
    echo "   Use --no-worktrees flag to run without git worktrees" >&2
    exit 1
  fi
  # A worktree needs a commit to start from (#725).
  if ! git rev-parse --verify --quiet HEAD >/dev/null; then
    echo "❌ Error: The current branch has no commits yet" >&2
    echo "   Make a first commit, then launch again: worktrees need one to start from" >&2
    exit 1
  fi
fi

# Get project info
PROJECT_ROOT=$(pwd)
PROJECT_NAME=$(basename "$PROJECT_ROOT")
# A tmux launch always takes the tmux-safe name; a cmux or herdr relaunch reuses the
# manifest an earlier version wrote (#752).
if [ "$MUX" = "tmux" ]; then
  SESSION_NAME=$(swarm_session_name "$AGENT" "$PROJECT_NAME")
else
  SESSION_NAME=$(swarm_session_name "$AGENT" "$PROJECT_NAME" "$PROJECT_ROOT")
fi
# With no commits git prints HEAD and still fails: replace that output, don't add to it (#725).
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || CURRENT_BRANCH="main"

resolve_effective_issue_source "$CLI_ISSUE_SOURCE" "$(resolve_main_worktree)" || exit 1
# Every route to a file-backend issue directory is checked for a planted link before the
# launch (#717): issueDir in .autocoder.json and the default .issues. A link planted in a
# checkout, or a path that cannot be resolved, stops the launch (#716), since every agent,
# and issues-file.py on its first write, would go through it.
# .autocoder.json can come from the repository, or be edited by an agent working in the main
# checkout (#718, #727), so naming a directory there is not the operator's own action the way
# typing a CLI flag used to be: it only clears this safety check, never the Codex sandbox grant.
# AUTOCODER_CODEX_ISSUE_DIR naming this same directory IS the operator's own action, so that
# still runs agent_issue_dir_allow and records the approval, exactly as --issue-dir used to:
# a worker restarted, added, or moved to Codex by quota failover later needs the record, since
# it will not have the variable in its own environment.
if [ "$ISSUE_SOURCE" = "file" ] && [ -n "${ISSUE_DIR_PATH:-}" ]; then
  # shellcheck source=agent-git-dir-fns.sh
  source "$SCRIPT_DIR/agent-git-dir-fns.sh"
  _issue_dir_approved=""
  if [ -n "${AUTOCODER_CODEX_ISSUE_DIR:-}" ] \
     && [ "$(_issue_source_abs_path "$AUTOCODER_CODEX_ISSUE_DIR")" = "$ISSUE_DIR_PATH" ]; then
    _issue_dir_approved=1
  fi
  if [ -n "$_issue_dir_approved" ]; then
    _issue_dir_rc=0
    agent_issue_dir_allow "$(resolve_main_worktree)" "$ISSUE_DIR_PATH" || _issue_dir_rc=$?
    case $_issue_dir_rc in
      0) mkdir -p "$ISSUE_DIR_PATH" ;;
      3) echo "⚠️  Could not record $ISSUE_DIR_PATH as writable by Codex; its workers may be unable to claim issues" >&2
         mkdir -p "$ISSUE_DIR_PATH" ;;
      *) agent_issue_dir_refusal "$_issue_dir_rc" "$ISSUE_DIR_PATH" "AUTOCODER_CODEX_ISSUE_DIR"
         exit 1 ;;
    esac
  else
    agent_issue_dir_launch_check "$(resolve_main_worktree)" "$ISSUE_DIR_PATH" "the ${ISSUE_SOURCE_ORIGIN/cli/command-line} issue source" \
      || exit 1
  fi
fi

resolve_worker_launch "$AGENT" "$AGENTS_REPO_ROOT" "$MUX" "$PWD" || exit 1

# Remember this swarm root for reboot recovery (#275): on a tmux host nothing
# else names it after a reboot. Best effort. After the last refusal, so a
# launch that is refused is not remembered (#723).
# shellcheck source=reboot-lib.sh
source "$SCRIPT_DIR/reboot-lib.sh"
swarm_roots_register "$PROJECT_ROOT"

# Every pane reports ctx/mem/model/worktree/branch. Advisory: never blocks launch.
# After the arguments, agent and issue source are accepted: --help or a launch refused
# on any of those must not edit ~/.claude (#720).
ensure_statusline --quiet
if [ "$AGENT" = "codex" ]; then
  if [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    echo "✅ Codex /goal available — using native goal loop"
  else
    echo "⚠️  Codex /goal not available — using shell loop fallback"
  fi
fi
resolve_manager_readiness_mode "$AGENT"

# Generate shared task list ID for coordination
TASK_LIST_ID="parallel-$(date +%Y%m%d-%H%M%S)"

echo "🚀 Starting parallel agent system"
echo "   Project: $PROJECT_NAME"
echo "   Main path: $PROJECT_ROOT"
echo "   Num agents: $NUM_AGENTS"
echo "   Multiplexer: $MUX"
echo "   Agent framework: $AGENT"
echo "   Issue source: $ISSUE_SOURCE"
if [ "$ISSUE_SOURCE" = "file" ]; then
  echo "   Issue dir: $ISSUE_DIR_PATH"
fi
echo "   Task list ID: $TASK_LIST_ID"
echo "   Branch: $CURRENT_BRANCH"
echo "   Routing mode: $ROUTE$([ "$ROUTE" = manager ] && echo " (manager is the sole assigner; workers do not self-claim)")"
if [ "$PAUSED" = true ]; then
  echo "   Mode: paused (workers will not pull issues yet)"
fi
if [ "$MANAGER_ONLY" = true ]; then
  echo "   Mode: manager-only (zero workers; nothing dispatched to the manager)"
fi
echo ""

# Create worktrees if needed
WORKTREE_PATHS=()

if [ "$USE_WORKTREES" = true ]; then
  echo "📁 Setting up git worktrees..."

  # Create N worktrees for N agents (all workers in worktrees)
  for i in $(seq 1 $NUM_AGENTS); do
    WORKTREE_PATH="${PROJECT_ROOT}-wt-${i}"
    WORKTREE_BRANCH="${CURRENT_BRANCH}-wt-${i}"

    if [ -d "$WORKTREE_PATH" ]; then
      echo "   ✓ Worktree already exists: $WORKTREE_PATH"
    else
      echo "   Creating worktree: $WORKTREE_PATH"

      # Create branch if it doesn't exist
      if ! git show-ref --verify --quiet "refs/heads/$WORKTREE_BRANCH"; then
        git branch "$WORKTREE_BRANCH" "$CURRENT_BRANCH"
      fi

      git worktree add "$WORKTREE_PATH" "$WORKTREE_BRANCH"
    fi

    WORKTREE_PATHS+=("$WORKTREE_PATH")
  done

  # Replicate .agent symlink to worktrees if it exists (for Gemini/Antigravity)
  if [ -L "$PROJECT_ROOT/.agent" ]; then
    AGENT_TARGET=$(readlink "$PROJECT_ROOT/.agent")
    echo ""
    echo "📁 Detected .agent/ symlink, replicating to worktrees..."

    for i in $(seq 1 $NUM_AGENTS); do
      WORKTREE_PATH="${WORKTREE_PATHS[$((i-1))]}"

      if [ ! -L "$WORKTREE_PATH/.agent" ]; then
        ln -s "$AGENT_TARGET" "$WORKTREE_PATH/.agent"
        echo "   ✓ Created symlink in worktree $i: .agent -> $AGENT_TARGET"
      else
        echo "   ✓ Symlink already exists in worktree $i"
      fi
    done
  fi

  echo ""
elif [ "$MANAGER_ONLY" = true ]; then
  echo "📁 Manager-only: no worker worktrees"
  echo ""
else
  echo "⚠️  Running without worktrees (all agents in same directory)"
  echo ""
fi

READY_REL="$SWARM_STATE_DIR/${SESSION_NAME}.ready.txt"
READY_FILE="$PROJECT_ROOT/$READY_REL"
MANIFEST_PATH=$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")

write_ready_file() {
  mkdir -p "$(dirname "$READY_FILE")"
  cat > "$READY_FILE" <<EOF
The autocoder swarm is ready and paused.

Workers have been configured, but they are not pulling issues yet.
The manager agent was not launched because paused mode keeps manager
instructions visible without submitting a manager prompt.

Issue source: $ISSUE_SOURCE
Session: $SESSION_NAME
Readiness file: $READY_REL

From this shell you can start workers:
- add-worker
- add-worker 2

To review issues or run manager slash commands, launch the manager agent
manually in this pane, then use:
- /list-issues
- /review-blocked
- /monitor-loop
EOF
}

# Manager identity marker (idle-sentinel spec, R2-F1/R2-F4): every manager
# pane exports AUTOCODER_MANAGER=<session> BEFORE any agent launch, so the
# manager process (and only it) carries the marker in its environment. The
# sentinel's two-manager guard verifies manifest pid + pid_start_time and
# corroborates via this marker in /proc/<pid>/environ (Linux) or ps -E
# (darwin). Pane ids and titles are never identity.
MANAGER_MARKER="AUTOCODER_MANAGER=$SESSION_NAME"

# Worker manifest entries record the state they are actually launched in:
# "paused" swarms park workers, live launches start them.
WORKER_STATE=paused
if [ "$PAUSED" = false ] && [ "$MANAGER_ONLY" = false ]; then
  WORKER_STATE=started
fi

# R2-F1 (idle-sentinel spec): EVERY launch path — live and paused, all three
# muxes — writes the swarm manifest, not just paused launches. An installed
# sentinel next to a hand-launched live swarm must be able to see that
# swarm's manager; without this the two-manager guard fails open on the most
# common launch path. Live launches discover the manager PID by its
# environment marker (best-effort: the REPL appears asynchronously; on
# timeout the manifest records pid null and the sentinel's own probes
# refresh it — a wrong pid would be worse than an absent one).
#   $1 swarm state  $2 manager launchMode  $3 manager agentLaunched
#   $4 tmux target  $5 cmux workspace      $6 herdr pane
write_launch_manifest() {
  local state="$1" mgr_launch_mode="$2" mgr_launched="$3"
  local tmux_target="$4" cmux_ws="$5" herdr_pane="$6"
  local pid="" pid_start=""
  if [ "$mgr_launched" = "true" ]; then
    if pid=$(wait_for_manager_pid "$SESSION_NAME" "${AUTOCODER_MANAGER_PID_WAIT:-15}"); then
      pid_start=$(process_start_time "$pid") || pid_start=""
    else
      pid=""
      echo "   ⚠️  Manager process not visible by marker yet — manifest records pid null"
    fi
  fi
  local workers_json manager_json
  workers_json=$(printf '%s\n' "${WORKER_JSONS[@]-}" | json_array_from_lines)
  manager_json=$(manifest_manager_json "$mgr_launch_mode" "$mgr_launched" "$MANAGER_READINESS_MODE" "$READY_REL" \
    "$tmux_target" "$cmux_ws" "$herdr_pane" "$pid" "$pid_start" "$MANAGER_MARKER")
  write_swarm_manifest "$MANIFEST_PATH" "$SESSION_NAME" "$PROJECT_ROOT" "$PROJECT_NAME" "$AGENT" "$MUX" \
    "$ISSUE_SOURCE" "$ISSUE_SOURCE_ORIGIN" "${ISSUE_BACKEND:-}" "$TASK_LIST_ID" \
    "$CURRENT_BRANCH" "$workers_json" "$manager_json" "$state"
  if [ "$MUX" = "tmux" ]; then swarm_drop_old_manifest "$PROJECT_ROOT" "$AGENT" "$PROJECT_NAME"; fi
}

send_issue_env_tmux() {
  local target="$1"
  while IFS= read -r line; do
    [ -n "$line" ] && send_tmux_command "$target" "$line"
  done < <(issue_env_exports)
}

send_issue_env_cmux() {
  local workspace="$1"
  while IFS= read -r line; do
    [ -n "$line" ] && send_cmux_command "$workspace" "$line"
  done < <(issue_env_exports)
}

send_issue_env_herdr() {
  local pane="$1"
  while IFS= read -r line; do
    [ -n "$line" ] && send_herdr_command "$pane" "$line"
  done < <(issue_env_exports)
}

# ============================================================================
# TMUX MODE
# ============================================================================
if [ "$MUX" = "tmux" ]; then

  # A swarm an earlier version started under the unchanged name (claude-site.js) would
  # share its worktrees with this one (#752).
  if OLD_SESSION=$(swarm_old_session_id "$AGENT" "$PROJECT_NAME"); then
    echo "❌ Error: a swarm started by an earlier version is still running here (tmux session $OLD_SESSION)" >&2
    echo "   Stop it first: stop-parallel-agents.sh --mux tmux" >&2
    exit 1
  fi

  # Check if session already exists
  if tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
    if [ "$MANAGER_ONLY" = true ]; then
      # Manager-only callers (the idle sentinel, cron) have no tty to attach
      # from; an existing session means there is nothing for this mode to do.
      echo "⚠️  Session '$SESSION_NAME' already exists — nothing to bootstrap"
      echo "   Inspect it with: tmux attach -t $SESSION_NAME"
      exit 0
    fi
    echo "⚠️  Session '$SESSION_NAME' already exists"
    if [ "$NO_ATTACH" = true ]; then
      echo "   Inspect it with: tmux attach -t $SESSION_NAME"
      exit 0
    fi
    echo "   Attaching to existing session..."
    tmux attach-session -t "$SESSION_NAME"
    exit 0
  fi

  # Manager-only bootstrap: a single review window, environment exported
  # (including the identity marker), manifest written, and NOTHING dispatched
  # — the caller launches the manager itself (idle-sentinel spec, CDR #4).
  if [ "$MANAGER_ONLY" = true ]; then
    echo "🖥️  Creating manager-only tmux session: $SESSION_NAME"
    REVIEW_WINDOW=$(tmux new-session -d -s "$SESSION_NAME" -n "review" -P -F '#{window_id}')
    MANAGER_TARGET=$(tmux display-message -p -t "$REVIEW_WINDOW" '#{pane_id}')
    send_tmux_command "$MANAGER_TARGET" "cd $(pane_single_quote "$PROJECT_ROOT")"
    send_issue_env_tmux "$MANAGER_TARGET"
    send_tmux_command "$MANAGER_TARGET" "$(pane_export AUTOCODER_ROUTE "$ROUTE")"
    send_tmux_command "$MANAGER_TARGET" "$(pane_export AUTOCODER_MANAGER "$SESSION_NAME")"
    if [ "$AGENT" = "claude" ]; then
      send_tmux_command "$MANAGER_TARGET" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
    fi
    WORKER_JSONS=()
    write_launch_manifest paused shell false "$MANAGER_TARGET" "" ""
    echo ""
    echo "✅ Manager-only session ready (no workers, nothing dispatched)"
    echo "   Manager pane: $MANAGER_TARGET"
    echo "   Manifest: $MANIFEST_PATH"
    echo "   Attach: tmux attach -t $SESSION_NAME"
    exit 0
  fi

  # Create tmux session with first window (parallel agents)
  echo "🖥️  Creating tmux session: $SESSION_NAME"
  # Capture the window id (@N) rather than assuming index 0: tmux honours the
  # user's `base-index` setting, so a `base-index 1` config makes every
  # hardcoded ":0" target fail with "can't find window: 0".
  AGENTS_WINDOW=$(tmux new-session -d -s "$SESSION_NAME" -n "agents" -P -F '#{window_id}')
  WORKER_TARGETS=()
  WORKER_DIRS=()   # each worker's directory, for its launch command (#649)
  WORKER_JSONS=()

  # First pane (leftmost) - worker 1 in wt-1
  echo "   Setting up worker agent 1..."
  PANE_ID=$(tmux display-message -p -t "$AGENTS_WINDOW" '#{pane_id}')
  WORKER_TARGETS+=("$PANE_ID")
  if [ "$USE_WORKTREES" = true ]; then
    send_tmux_command "$PANE_ID" "cd $(pane_single_quote "${WORKTREE_PATHS[0]}")"
    WORKER_DIR="${WORKTREE_PATHS[0]}"
  else
    send_tmux_command "$PANE_ID" "cd $(pane_single_quote "$PROJECT_ROOT")"
    WORKER_DIR="$PROJECT_ROOT"
  fi
  send_issue_env_tmux "$PANE_ID"
  send_tmux_command "$PANE_ID" "$(worker_marker_export "$SESSION_NAME" 1)"

  # Set environment variables for Claude Code coordination
  if [ "$AGENT" = "claude" ]; then
    send_tmux_command "$PANE_ID" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
    send_tmux_command "$PANE_ID" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")"
    while IFS= read -r _cl; do send_tmux_command "$PANE_ID" "$_cl"; done < <(claude_env_exports)
  fi
  WORKER_DIRS+=("$WORKER_DIR")
  WORKER_JSONS+=("$(manifest_worker_json 1 "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" false "$PANE_ID" "" "$WORKER_STATE")")

  # Create panes for remaining workers
  for i in $(seq 2 $NUM_AGENTS); do
    echo "   Setting up worker agent $i..."
    PANE_ID=$(tmux split-window -h -t "$AGENTS_WINDOW" -P -F '#{pane_id}')
    WORKER_TARGETS+=("$PANE_ID")

    if [ "$USE_WORKTREES" = true ]; then
      send_tmux_command "$PANE_ID" "cd $(pane_single_quote "${WORKTREE_PATHS[$((i-1))]}")"
      WORKER_DIR="${WORKTREE_PATHS[$((i-1))]}"
    else
      send_tmux_command "$PANE_ID" "cd $(pane_single_quote "$PROJECT_ROOT")"
      WORKER_DIR="$PROJECT_ROOT"
    fi
    send_issue_env_tmux "$PANE_ID"
    send_tmux_command "$PANE_ID" "$(worker_marker_export "$SESSION_NAME" "$i")"

    if [ "$AGENT" = "claude" ]; then
      send_tmux_command "$PANE_ID" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
      send_tmux_command "$PANE_ID" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")"
      while IFS= read -r _cl; do send_tmux_command "$PANE_ID" "$_cl"; done < <(claude_env_exports)
    fi
    WORKER_DIRS+=("$WORKER_DIR")
    WORKER_JSONS+=("$(manifest_worker_json "$i" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" false "$PANE_ID" "" "$WORKER_STATE")")
  done

  # Balance the panes to make them equal width
  tmux select-layout -t "$AGENTS_WINDOW" even-horizontal

  # Launch agent in each pane sequentially with individual waits
  echo ""
  echo "🤖 Starting $AGENT sessions..."

  for i in $(seq 0 $((NUM_AGENTS - 1))); do
    echo "   Starting worker $((i+1))/$NUM_AGENTS..."
    target="${WORKER_TARGETS[$i]}"
    if [ "$WORKER_LAUNCH_MODE" = "interactive" ] && [ -n "$AGENT_LAUNCH_CMD" ]; then
      send_tmux_command "$target" "$(worker_launch_cmd_for "${WORKER_DIRS[$i]}")"
      sleep 5
      WORKER_JSONS[$i]="$(echo "${WORKER_JSONS[$i]}" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["agentLaunched"]=True; print(json.dumps(d))')"
    fi
  done

  # Wait for all instances to be fully ready
  echo "   Waiting for all instances to stabilize..."
  sleep 3

  if [ "$PAUSED" = false ] && [ "$SEND_WORKER_LOOP" = true ]; then
    # Send $WORKER_CMD command to agents ONE AT A TIME with full initialization wait
    echo "   Starting $WORKER_CMD in all agents (sequential)..."
    for i in $(seq 0 $((NUM_AGENTS - 1))); do
      echo "   → Agent $((i+1)): sending $WORKER_CMD..."
      if [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
        # The agent was just launched and may be showing a consent or trust
        # dialog; send_agent_prompt leaves one alone instead of answering it.
        send_agent_prompt tmux "${WORKER_TARGETS[$i]}" "$WORKER_CMD" || true
      else
        send_tmux_text_enter "${WORKER_TARGETS[$i]}" "$WORKER_CMD"
      fi

      # Wait for THIS agent to fully process $WORKER_CMD before starting next
      echo "   → Agent $((i+1)): waiting for initialization..."
      sleep 10
    done
    echo "   All agents initialized"
  elif [ "$PAUSED" = false ]; then
    # Manager-routing mode: workers stay idle at a ready prompt (no self-claim
    # fix-loop). The manager dispatches /autocoder:fix <N> to each idle worker.
    echo "   Manager-routing mode: workers idle at ready prompt (no self-claim loop)"
  else
    echo "   Paused mode: worker loop commands were not sent"
  fi

  # Create second window for review/planning (single pane)
  echo ""
  echo "📋 Setting up review/planning window..."
  REVIEW_WINDOW=$(tmux new-window -t "$SESSION_NAME" -n "review" -P -F '#{window_id}')
  MANAGER_TARGET=$(tmux display-message -p -t "$REVIEW_WINDOW" '#{pane_id}')

  # Set up review window
  echo "   Starting coordinator..."
  send_tmux_command "$MANAGER_TARGET" "cd $(pane_single_quote "$PROJECT_ROOT")"
  send_issue_env_tmux "$MANAGER_TARGET"

  # Thread routing mode to the manager loop so /autocoder:monitor-workers knows
  # whether it is the sole assigner (manager) or a co-monitor of self-claiming
  # workers (self). Exported before the REPL launches so the agent inherits it.
  send_tmux_command "$MANAGER_TARGET" "$(pane_export AUTOCODER_ROUTE "$ROUTE")"
  # Identity marker: exported before the REPL launches so the manager process
  # carries it in /proc/<pid>/environ (see MANAGER_MARKER above).
  send_tmux_command "$MANAGER_TARGET" "$(pane_export AUTOCODER_MANAGER "$SESSION_NAME")"

  if [ "$AGENT" = "claude" ]; then
    send_tmux_command "$MANAGER_TARGET" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
  fi

  if [ "$PAUSED" = false ]; then
    if [ "$MANAGER_LAUNCH_MODE" = "interactive" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
      # MANAGER_COMMAND_MODE=argv passes the manager prompt as an argument to the
      # launch command instead of typing it into the TUI after a fixed sleep.
      # A claude in bypass-permissions mode (opt-in since #283) opens a consent dialog whose
      # default selection is "No, exit". A blind post-launch Enter answers that
      # dialog rather than submitting the prompt, so the manager exits to a bare
      # shell and the review window looks like an unrelated login session. With
      # the prompt in argv there is no stray Enter: the dialog waits for a real
      # keypress and the prompt runs once it is accepted.
      if [ "$MANAGER_COMMAND_MODE" = "argv" ]; then
        send_tmux_command "$MANAGER_TARGET" "$MANAGER_LAUNCH_CMD $(printf '%q' "$MANAGER_CMD")"
      else
        send_tmux_command "$MANAGER_TARGET" "$MANAGER_LAUNCH_CMD"
        sleep 5
        # Agents with no argv prompt: hold the prompt back if the agent is
        # showing a consent or trust dialog rather than answer it with Enter.
        send_agent_prompt tmux "$MANAGER_TARGET" "$MANAGER_CMD" || true
      fi
    else
      send_tmux_text_enter "$MANAGER_TARGET" "$MANAGER_CMD"
    fi
    # R2-F1: live launches record the manifest too, not just paused ones.
    write_launch_manifest running "$MANAGER_LAUNCH_MODE" true "$MANAGER_TARGET" "" ""
  else
    write_ready_file
    send_tmux_command "$MANAGER_TARGET" "cat $(pane_single_quote "$READY_FILE")"
    write_launch_manifest paused shell false "$MANAGER_TARGET" "" ""
  fi

  # Select the first window (agents) by default
  tmux select-window -t "$AGENTS_WINDOW"

  # Report the real window indexes: they follow the user's `base-index`.
  AGENTS_WINDOW_INDEX=$(tmux display-message -p -t "$AGENTS_WINDOW" '#{window_index}')
  REVIEW_WINDOW_INDEX=$(tmux display-message -p -t "$REVIEW_WINDOW" '#{window_index}')

  echo ""
  echo "✅ Parallel agent system started!"
  echo ""
  echo "📊 Session Info:"
  echo "   Session name: $SESSION_NAME"
  echo "   Multiplexer: tmux"
  echo "   Agent framework: $AGENT"
  echo "   Task list ID: $TASK_LIST_ID"
  if [ "$PAUSED" = true ]; then
    echo "   Window $AGENTS_WINDOW_INDEX: $NUM_AGENTS worker agents configured and paused"
    echo "   Window $REVIEW_WINDOW_INDEX: Manager readiness instructions"
    echo "   Manifest: $MANIFEST_PATH"
    echo ""
    echo "The swarm is ready for issue review and worker start commands:"
    echo "   add-worker"
    echo "   add-worker 2"
  elif [ "$SEND_WORKER_LOOP" = true ]; then
    echo "   Window $AGENTS_WINDOW_INDEX: $NUM_AGENTS worker agents in worktrees running $WORKER_CMD"
    echo "   Window $REVIEW_WINDOW_INDEX: Manager in main repo running $MANAGER_CMD"
  else
    echo "   Window $AGENTS_WINDOW_INDEX: $NUM_AGENTS worker agents idle (manager-routing; no self-claim loop)"
    echo "   Window $REVIEW_WINDOW_INDEX: Manager in main repo running $MANAGER_CMD (sole assigner)"
  fi
  echo ""
  echo "🔧 Useful tmux commands:"
  echo "   Switch windows: Ctrl+b then $AGENTS_WINDOW_INDEX or $REVIEW_WINDOW_INDEX"
  echo "   Detach: Ctrl+b then d"
  echo "   Reattach: tmux attach -t $SESSION_NAME"
  echo "   Kill session: tmux kill-session -t $SESSION_NAME"
  echo ""
  echo "📌 To join this session later, use:"
  echo "   tmux attach -t $SESSION_NAME"
  echo ""

  # Attach to the session
  [ "$NO_ATTACH" = true ] || tmux attach-session -t "$SESSION_NAME"

# ============================================================================
# CMUX MODE
# ============================================================================
elif [ "$MUX" = "cmux" ]; then

  # Extract workspace ref (e.g. "workspace:3") from "OK workspace:3" output
  parse_ws_ref() {
    echo "$1" | grep -o 'workspace:[0-9]*'
  }

  WORKER_WS_REFS=()
  WORKER_JSONS=()

  # --- Create one workspace per worker agent ---
  echo "🤖 Starting $AGENT worker sessions..."
  echo ""

  for i in $(seq 1 $NUM_AGENTS); do
    echo "   Setting up worker agent $i/$NUM_AGENTS..."

    # Create a new workspace in the worktree directory
    if [ "$USE_WORKTREES" = true ]; then
      WS_OUTPUT=$(cmux new-workspace --cwd "${WORKTREE_PATHS[$((i-1))]}")
      WORKER_DIR="${WORKTREE_PATHS[$((i-1))]}"
    else
      WS_OUTPUT=$(cmux new-workspace --cwd "$PROJECT_ROOT")
      WORKER_DIR="$PROJECT_ROOT"
    fi
    WS_REF=$(parse_ws_ref "$WS_OUTPUT")
    echo "   Created $WS_REF"

    if [ -z "$WS_REF" ]; then
      echo "   ⚠️  Could not parse workspace ref from: $WS_OUTPUT"
      continue
    fi

    WORKER_WS_REFS+=("$WS_REF")
    sleep 1

    # Rename workspace: wt<N>-<project>
    cmux rename-workspace --workspace "$WS_REF" "wt${i}-${PROJECT_NAME}" >/dev/null || true

    # Set environment variables for Claude Code coordination
    send_issue_env_cmux "$WS_REF"
    send_cmux_command "$WS_REF" "$(worker_marker_export "$SESSION_NAME" "$i")"
    if [ "$AGENT" = "claude" ]; then
      send_cmux_command "$WS_REF" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
      send_cmux_command "$WS_REF" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")"
      while IFS= read -r _cl; do send_cmux_command "$WS_REF" "$_cl"; done < <(claude_env_exports)
      sleep 0.5
    fi
    WORKER_JSONS+=("$(manifest_worker_json "$i" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" false "" "$WS_REF" "$WORKER_STATE")")

    # Launch agent
    if [ "$WORKER_LAUNCH_MODE" = "interactive" ] && [ -n "$AGENT_LAUNCH_CMD" ]; then
      echo "   Starting $AGENT in worker $i..."
      send_cmux_command "$WS_REF" "$(worker_launch_cmd_for "$WORKER_DIR")"
      sleep 5
      WORKER_JSONS[$((i-1))]="$(echo "${WORKER_JSONS[$((i-1))]}" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["agentLaunched"]=True; print(json.dumps(d))')"
    fi

    if [ "$PAUSED" = false ] && [ "$SEND_WORKER_LOOP" = true ]; then
      # Send worker command
      echo "   → Worker $i: sending $WORKER_CMD..."
      if [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
        send_agent_prompt cmux "$WS_REF" "$WORKER_CMD" || true
      else
        send_cmux_command "$WS_REF" "$WORKER_CMD"
      fi

      echo "   → Worker $i: waiting for initialization..."
      sleep 10
    fi
  done

  if [ "$MANAGER_ONLY" = true ]; then
    : # manager-only: there are no workers to report on
  elif [ "$PAUSED" = false ] && [ "$SEND_WORKER_LOOP" = true ]; then
    echo "   All workers initialized"
  elif [ "$PAUSED" = false ]; then
    # Manager-routing mode: workers idle at a ready prompt; the manager dispatches
    # /autocoder:fix <N> to each idle worker (no self-claim fix-loop).
    echo "   Manager-routing mode: workers idle at ready prompt (no self-claim loop)"
  else
    echo "   Paused mode: worker loop commands were not sent"
  fi

  # --- Review Workspace ---
  echo ""
  echo "📋 Setting up review/planning workspace..."
  REVIEW_OUTPUT=$(cmux new-workspace --cwd "$PROJECT_ROOT")
  MANAGER_WS_REF=$(parse_ws_ref "$REVIEW_OUTPUT")
  echo "   Created $MANAGER_WS_REF"
  sleep 1

  if [ -n "$MANAGER_WS_REF" ]; then
    # Manager workspace: manager-<project> (same pattern as wt<N>-<project> workers)
    cmux rename-workspace --workspace "$MANAGER_WS_REF" "manager-${PROJECT_NAME}" >/dev/null || true

    if [ "$AGENT" = "claude" ]; then
      send_issue_env_cmux "$MANAGER_WS_REF"
      send_cmux_command "$MANAGER_WS_REF" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
      sleep 0.5
    else
      send_issue_env_cmux "$MANAGER_WS_REF"
    fi

    # Thread routing mode to the manager loop (see tmux path for rationale).
    send_cmux_command "$MANAGER_WS_REF" "$(pane_export AUTOCODER_ROUTE "$ROUTE")"
    # Identity marker: exported before the REPL launches so the manager
    # process carries it in its environment (see MANAGER_MARKER above).
    send_cmux_command "$MANAGER_WS_REF" "$(pane_export AUTOCODER_MANAGER "$SESSION_NAME")"

    if [ "$MANAGER_ONLY" = true ]; then
      # CDR #4: nothing is dispatched to the manager pane — the caller
      # (the idle sentinel) owns the dispatch.
      echo "   Manager-only: nothing dispatched (caller owns the dispatch)"
      write_launch_manifest paused shell false "" "$MANAGER_WS_REF" ""
    elif [ "$PAUSED" = false ]; then
      if [ "$MANAGER_LAUNCH_MODE" = "interactive" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
        echo "   Starting coordinator..."
        # See the tmux path for why argv mode exists.
        if [ "$MANAGER_COMMAND_MODE" = "argv" ]; then
          send_cmux_command "$MANAGER_WS_REF" "$MANAGER_LAUNCH_CMD $(printf '%q' "$MANAGER_CMD")"
        else
          send_cmux_command "$MANAGER_WS_REF" "$MANAGER_LAUNCH_CMD"
          sleep 5
          echo "   → Manager: sending $MANAGER_CMD..."
          send_agent_prompt cmux "$MANAGER_WS_REF" "$MANAGER_CMD" || true
        fi
      else
        echo "   → Manager: sending $MANAGER_CMD..."
        send_cmux_command "$MANAGER_WS_REF" "$MANAGER_CMD"
      fi
      # R2-F1: live launches record the manifest too, not just paused ones.
      write_launch_manifest running "$MANAGER_LAUNCH_MODE" true "" "$MANAGER_WS_REF" ""
    else
      write_ready_file
      send_cmux_command "$MANAGER_WS_REF" "cat $(pane_single_quote "$READY_FILE")"
      write_launch_manifest paused shell false "" "$MANAGER_WS_REF" ""
    fi
  else
    echo "   ⚠️  Could not parse workspace ref from: $REVIEW_OUTPUT"
  fi

  # Switch back to the first worker workspace
  if [ -n "${WORKER_WS_REFS[0]}" ]; then
    cmux select-workspace --workspace "${WORKER_WS_REFS[0]}" >/dev/null || true
  fi

  echo ""
  echo "✅ Parallel agent system started!"
  echo ""
  echo "📊 Session Info:"
  echo "   Multiplexer: cmux"
  echo "   Agent framework: $AGENT"
  echo "   Task list ID: $TASK_LIST_ID"
  if [ "$MANAGER_ONLY" = true ]; then
    echo "   Manager-only: 1 manager workspace, zero workers, nothing dispatched"
    echo "   Manifest: $MANIFEST_PATH"
    echo "   The caller owns the manager dispatch."
  elif [ "$PAUSED" = true ]; then
    echo "   $NUM_AGENTS worker workspaces configured and paused"
    echo "   1 manager workspace with readiness instructions"
    echo "   Manifest: $MANIFEST_PATH"
    echo ""
    echo "The swarm is ready for issue review and worker start commands:"
    echo "   add-worker"
    echo "   add-worker 2"
  elif [ "$SEND_WORKER_LOOP" = true ]; then
    echo "   $NUM_AGENTS worker workspaces running $WORKER_CMD"
    echo "   1 manager workspace running $MANAGER_CMD"
  else
    echo "   $NUM_AGENTS worker workspaces idle (manager-routing; no self-claim loop)"
    echo "   1 manager workspace running $MANAGER_CMD (sole assigner)"
  fi
  echo ""
  echo "   Worker workspaces: ${WORKER_WS_REFS[*]}"
  if [ -n "$MANAGER_WS_REF" ]; then
    echo "   Review workspace: $MANAGER_WS_REF"
  fi
  echo ""
  echo "🔧 Useful cmux commands:"
  echo "   List workspaces:  cmux list-workspaces"
  echo "   List panes:       cmux list-panes --workspace <ref>"
  echo "   Read screen:      cmux read-screen --workspace <ref>"
  echo "   Send text:        cmux send --workspace <ref> \"text\""
  echo "   Send enter:       cmux send-key --workspace <ref> enter"
  echo "   Close workspace:  cmux close-workspace --workspace <ref>"
  echo ""

# ============================================================================
# HERDR MODE
# ============================================================================
elif [ "$MUX" = "herdr" ]; then

  # `herdr workspace create` answers in JSON; the root pane of each worker's
  # workspace is the send target recorded in the manifest, and its workspace id
  # is always recoverable as the pane id's prefix (w3:p1 -> w3).
  parse_herdr_pane_id() {
    python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null
  }

  WORKER_PANE_IDS=()
  WORKER_JSONS=()

  # --- Create one workspace per worker agent (mirrors the cmux layout) ---
  echo "🤖 Starting $AGENT worker sessions..."
  echo ""

  for i in $(seq 1 $NUM_AGENTS); do
    echo "   Setting up worker agent $i/$NUM_AGENTS..."

    # Workspace label matches the cmux convention: wt<N>-<project>.
    if [ "$USE_WORKTREES" = true ]; then
      WORKER_DIR="${WORKTREE_PATHS[$((i-1))]}"
    else
      WORKER_DIR="$PROJECT_ROOT"
    fi
    PANE_ID=$(herdr workspace create --cwd "$WORKER_DIR" --label "wt${i}-${PROJECT_NAME}" --no-focus | parse_herdr_pane_id)

    if [ -z "$PANE_ID" ]; then
      echo "   ⚠️  Could not create herdr workspace for worker $i"
      continue
    fi
    echo "   Created workspace wt${i}-${PROJECT_NAME} (pane $PANE_ID)"

    WORKER_PANE_IDS+=("$PANE_ID")
    sleep 1

    # Set environment variables for Claude Code coordination
    send_issue_env_herdr "$PANE_ID"
    send_herdr_command "$PANE_ID" "$(worker_marker_export "$SESSION_NAME" "$i")"
    if [ "$AGENT" = "claude" ]; then
      send_herdr_command "$PANE_ID" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
      send_herdr_command "$PANE_ID" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")"
      while IFS= read -r _cl; do send_herdr_command "$PANE_ID" "$_cl"; done < <(claude_env_exports)
      sleep 0.5
    fi
    WORKER_JSONS+=("$(manifest_worker_json "$i" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" false "" "" "$WORKER_STATE" "$PANE_ID")")

    # Launch agent. Register it via `herdr agent start` so every worker gets
    # its OWN named entry in herdr's agent list — a swarm of one manager and
    # N workers must show as N+1 clickable agents, not anonymous terminals.
    # `agent start` blocks until the agent is detected and ready for input,
    # so no sleep heuristics are needed before prompting it.
    if [ "$WORKER_LAUNCH_MODE" = "interactive" ] && [ -n "$AGENT_LAUNCH_CMD" ]; then
      echo "   Starting $AGENT in worker $i..."
      launch_herdr_agent "$(herdr_agent_name "wt${i}-${PROJECT_NAME}")" "$AGENT" "$PANE_ID" "$(worker_launch_cmd_for "$WORKER_DIR")"
      WORKER_JSONS[$((i-1))]="$(echo "${WORKER_JSONS[$((i-1))]}" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["agentLaunched"]=True; print(json.dumps(d))')"
    fi

    if [ "$PAUSED" = false ] && [ "$SEND_WORKER_LOOP" = true ]; then
      # Send worker command
      echo "   → Worker $i: sending $WORKER_CMD..."
      if [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
        # Agent surface: the pane ID resolves to the agent occupying it.
        send_agent_prompt herdr "$PANE_ID" "$WORKER_CMD" || true
      else
        send_herdr_command "$PANE_ID" "$WORKER_CMD"
        echo "   → Worker $i: waiting for initialization..."
        sleep 10
      fi
    fi
  done

  if [ "$MANAGER_ONLY" = true ]; then
    : # manager-only: there are no workers to report on
  elif [ "$PAUSED" = false ] && [ "$SEND_WORKER_LOOP" = true ]; then
    echo "   All workers initialized"
  elif [ "$PAUSED" = false ]; then
    # Manager-routing mode: workers idle at a ready prompt; the manager dispatches
    # /autocoder:fix <N> to each idle worker (no self-claim fix-loop).
    echo "   Manager-routing mode: workers idle at ready prompt (no self-claim loop)"
  else
    echo "   Paused mode: worker loop commands were not sent"
  fi

  # --- Review Workspace ---
  echo ""
  echo "📋 Setting up review/planning workspace..."
  MANAGER_PANE_ID=$(herdr workspace create --cwd "$PROJECT_ROOT" --label "manager-${PROJECT_NAME}" --no-focus | parse_herdr_pane_id)

  if [ -n "$MANAGER_PANE_ID" ]; then
    echo "   Created workspace manager-${PROJECT_NAME} (pane $MANAGER_PANE_ID)"
    sleep 1

    send_issue_env_herdr "$MANAGER_PANE_ID"
    if [ "$AGENT" = "claude" ]; then
      send_herdr_command "$MANAGER_PANE_ID" "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")"
      sleep 0.5
    fi

    # Thread routing mode to the manager loop (see tmux path for rationale).
    send_herdr_command "$MANAGER_PANE_ID" "$(pane_export AUTOCODER_ROUTE "$ROUTE")"
    # Identity marker: exported before the REPL launches so the manager
    # process carries it in its environment (see MANAGER_MARKER above).
    send_herdr_command "$MANAGER_PANE_ID" "$(pane_export AUTOCODER_MANAGER "$SESSION_NAME")"

    if [ "$MANAGER_ONLY" = true ]; then
      # CDR #4: nothing is dispatched to the manager pane — the caller
      # (the idle sentinel) owns the dispatch.
      echo "   Manager-only: nothing dispatched (caller owns the dispatch)"
      write_launch_manifest paused shell false "" "" "$MANAGER_PANE_ID"
    elif [ "$PAUSED" = false ]; then
      if [ "$MANAGER_LAUNCH_MODE" = "interactive" ] && [ -n "$MANAGER_LAUNCH_CMD" ]; then
        echo "   Starting coordinator..."
        # See the tmux path for why argv mode exists. argv mode cannot go
        # through `agent start` (the appended argv IS the prompt), so it keeps
        # the typed form; interactive agents register like the workers do so
        # the manager is the swarm's final named entry in the agent list.
        if [ "$MANAGER_COMMAND_MODE" = "argv" ]; then
          send_herdr_command "$MANAGER_PANE_ID" "$MANAGER_LAUNCH_CMD $(printf '%q' "$MANAGER_CMD")"
        else
          launch_herdr_agent "$(herdr_agent_name "manager-${PROJECT_NAME}")" "$AGENT" "$MANAGER_PANE_ID" "$MANAGER_LAUNCH_CMD"
          echo "   → Manager: sending $MANAGER_CMD..."
          send_agent_prompt herdr "$MANAGER_PANE_ID" "$MANAGER_CMD" || true
        fi
      else
        echo "   → Manager: sending $MANAGER_CMD..."
        send_herdr_command "$MANAGER_PANE_ID" "$MANAGER_CMD"
      fi
      # R2-F1: live launches record the manifest too, not just paused ones.
      write_launch_manifest running "$MANAGER_LAUNCH_MODE" true "" "" "$MANAGER_PANE_ID"
    else
      write_ready_file
      send_herdr_command "$MANAGER_PANE_ID" "cat $(pane_single_quote "$READY_FILE")"
      write_launch_manifest paused shell false "" "" "$MANAGER_PANE_ID"
    fi
  else
    echo "   ⚠️  Could not create the manager workspace"
  fi

  # Focus the first worker workspace (pane id prefix is the workspace id).
  if [ -n "${WORKER_PANE_IDS[0]:-}" ]; then
    herdr workspace focus "${WORKER_PANE_IDS[0]%%:*}" >/dev/null 2>&1 || true
  fi

  echo ""
  echo "✅ Parallel agent system started!"
  echo ""
  echo "📊 Session Info:"
  echo "   Multiplexer: herdr"
  echo "   Agent framework: $AGENT"
  echo "   Task list ID: $TASK_LIST_ID"
  if [ "$MANAGER_ONLY" = true ]; then
    echo "   Manager-only: 1 manager workspace, zero workers, nothing dispatched"
    echo "   Manifest: $MANIFEST_PATH"
    echo "   The caller owns the manager dispatch."
  elif [ "$PAUSED" = true ]; then
    echo "   $NUM_AGENTS worker workspaces configured and paused"
    echo "   1 manager workspace with readiness instructions"
    echo "   Manifest: $MANIFEST_PATH"
    echo ""
    echo "The swarm is ready for issue review and worker start commands:"
    echo "   add-worker"
    echo "   add-worker 2"
  elif [ "$SEND_WORKER_LOOP" = true ]; then
    echo "   $NUM_AGENTS worker workspaces running $WORKER_CMD"
    echo "   1 manager workspace running $MANAGER_CMD"
  else
    echo "   $NUM_AGENTS worker workspaces idle (manager-routing; no self-claim loop)"
    echo "   1 manager workspace running $MANAGER_CMD (sole assigner)"
  fi
  echo ""
  echo "   Worker panes: ${WORKER_PANE_IDS[*]}"
  if [ -n "${MANAGER_PANE_ID:-}" ]; then
    echo "   Review pane: $MANAGER_PANE_ID"
  fi
  echo ""
  echo "🔧 Useful herdr commands:"
  echo "   List agents:      herdr agent list"
  echo "   Prompt agent:     herdr agent prompt <name-or-pane-id> \"text\""
  echo "   Read agent:       herdr agent read <name-or-pane-id> --source recent-unwrapped"
  echo "   List workspaces:  herdr workspace list"
  echo "   Read screen:      herdr pane read <pane-id>"
  echo "   Send text:        herdr pane send-text <pane-id> \"text\""
  echo "   Send enter:       herdr pane send-keys <pane-id> enter"
  echo "   Close workspace:  herdr workspace close <workspace-id>"
  echo ""

fi
