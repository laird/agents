#!/bin/bash
# Add a single worker to an already-running parallel agent fleet.
#
# Usage: add-worker.sh [count] [options]
#
# Options:
#   --mux tmux|cmux|herdr  Terminal multiplexer to use (default: auto-detect)
#   --agent claude|gemini|codex|droid|grok  Agent framework (default: the first one that can run, in agentPreference order; an --agent that is out of quota or logged out falls back the same way)
#   --no-worktrees         Run in the same directory as the main repo
#
# Examples:
#   add-worker.sh
#   add-worker.sh 2
#   add-worker.sh --mux tmux --agent claude
#   add-worker.sh --mux cmux --agent codex
#   add-worker.sh --mux herdr --agent claude

set -e

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
AGENTS_REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"

MUX=""
AGENT=""
USE_WORKTREES=true
NUM_WORKERS=1
NO_ATTACH=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --mux)   MUX="$2";   shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --no-worktrees) USE_WORKTREES=false; shift ;;
    --no-attach) NO_ATTACH=true; shift ;;
    -h|--help)
      echo "Usage: add-worker.sh [count] [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok] [--no-worktrees]"
      echo ""
      echo "Adds and starts one or more workers in an existing swarm."
      exit 0
      ;;
    [0-9]*)
      NUM_WORKERS="$1"
      shift
      ;;
    *)
      echo "❌ Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# ── Auto-detect multiplexer ──────────────────────────────────────────────────
# Prefer cmux/herdr only when actually running — see cmux_is_running() /
# herdr_is_running(). Inside a herdr pane (HERDR_ENV=1), prefer herdr.
if [ -z "$MUX" ]; then
  if [ "${HERDR_ENV:-}" = "1" ] && herdr_is_running; then MUX="herdr"
  elif cmux_is_running; then MUX="cmux"
  elif herdr_is_running; then MUX="herdr"
  elif command -v tmux &>/dev/null; then
    MUX="tmux"
    if command -v cmux &>/dev/null; then
      echo "ℹ️  cmux installed but not running — falling back to tmux"
    fi
    if command -v herdr &>/dev/null; then
      echo "ℹ️  herdr installed but not running — falling back to tmux"
    fi
  else
    echo "❌ No terminal multiplexer found (tmux, cmux, or herdr)" >&2
    exit 1
  fi
fi

# ── Auto-detect agent framework ──────────────────────────────────────────────
# shellcheck source=repo-id-fns.sh
source "$SCRIPT_DIR/repo-id-fns.sh"
# shellcheck source=quota-failover-lib.sh
source "$SCRIPT_DIR/quota-failover-lib.sh"
# The requested agent if it can run, else the first usable one in preference
# order (see quota_launch_agent): never start a worker on an agent out of quota.
AGENT=$(quota_launch_agent "$AGENT" "$(git rev-parse --show-toplevel 2>/dev/null || pwd)") \
  || { echo "❌ No agent framework found" >&2; exit 1; }

if ! [[ "$NUM_WORKERS" =~ ^[1-9][0-9]*$ ]]; then
  echo "❌ Worker count must be a positive integer: $NUM_WORKERS" >&2
  exit 2
fi

# ── Agent launch config ───────────────────────────────────────────────────────
# shellcheck source=worker-launch-lib.sh
source "$SCRIPT_DIR/worker-launch-lib.sh"
# shellcheck source=issue-source-lib.sh
source "$SCRIPT_DIR/issue-source-lib.sh"
# shellcheck source=swarm-manifest-lib.sh
source "$SCRIPT_DIR/swarm-manifest-lib.sh"
PROJECT_ROOT=$(resolve_main_worktree)
resolve_worker_launch "$AGENT" "$AGENTS_REPO_ROOT" "$MUX" "$PROJECT_ROOT" || exit 1
PROJECT_NAME=$(basename "$PROJECT_ROOT")
SESSION_NAME="${AGENT}-${PROJECT_NAME}"
# With no commits git prints HEAD and still fails: replace that output, don't add to it (#725).
CURRENT_BRANCH=$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null) || CURRENT_BRANCH="main"
MANIFEST_PATH=$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")
SWARM_STATE=""
HAS_MANIFEST=false
if [ -f "$MANIFEST_PATH" ]; then
  HAS_MANIFEST=true
  SWARM_STATE=$(manifest_get "$MANIFEST_PATH" 'm.get("state")')
fi
# The new worker resolves its issue directory fresh, from .autocoder.json or the
# default .issues, the same way whether or not a swarm manifest exists (#718, #728):
# every worker already re-derives this fresh from the main checkout at runtime, so the
# manifest's issueDir field (still written by start-parallel-agents.sh; dropping it
# from the schema is a later sub-task) would only be a stale copy. A link planted in
# the resolved directory stops this worker before it starts (#717).
# issueSource/issueBackend are different: a swarm started with --issue-source or an
# exported ISSUE_SOURCE has no OTHER record of that choice once .autocoder.json names
# none, so the manifest is still the fallback behind it (#728 follow-up) — set it as the
# resolver's own environment fallback before calling it, so .autocoder.json still wins
# when it sets one, and the manifest still wins over anything in the caller's shell.
if [ "$HAS_MANIFEST" = true ]; then
  _manifest_issue_source=$(manifest_get "$MANIFEST_PATH" 'm.get("issueSource")')
  if [ -n "$_manifest_issue_source" ]; then
    ISSUE_SOURCE="$_manifest_issue_source"
    ISSUE_BACKEND=$(manifest_get "$MANIFEST_PATH" 'm.get("issueBackend")')
  fi
fi
if resolve_effective_issue_source "" "$PROJECT_ROOT" 2>/dev/null \
   && [ "$ISSUE_SOURCE" = "file" ] && [ -n "${ISSUE_DIR_PATH:-}" ]; then
  # shellcheck source=agent-git-dir-fns.sh
  source "$SCRIPT_DIR/agent-git-dir-fns.sh"
  # The resolver only knows cli/configured/environment; name the manifest fallback
  # correctly rather than call it "environment" (it clobbered any real one, #728).
  _issue_source_label="the ${ISSUE_SOURCE_ORIGIN/cli/command-line} issue source"
  [ "$ISSUE_SOURCE_ORIGIN" = "environment" ] && [ -n "${_manifest_issue_source:-}" ] \
    && _issue_source_label="the swarm's recorded issue source"
  agent_issue_dir_launch_check "$PROJECT_ROOT" "$ISSUE_DIR_PATH" "$_issue_source_label" || exit 1
fi

# There must be a fleet to add to. Refuse here, before a paused worker is started, a
# worktree or branch is created, or anything is written under ~/.claude (#722).
case "$MUX" in
  tmux)
    if ! tmux has-session -t "$SESSION_NAME" 2>/dev/null; then
      echo "❌ No tmux session '$SESSION_NAME' found." >&2
      echo "   Start the fleet first with: start-parallel" >&2
      exit 1
    fi
    ;;
  cmux)
    if ! cmux ping &>/dev/null; then
      echo "❌ cmux is not running. Launch cmux.app first." >&2
      exit 1
    fi
    ;;
  herdr)
    if ! herdr_is_running; then
      echo "❌ No herdr server is running. Launch herdr first (run \`herdr\` or \`herdr server\`)." >&2
      exit 1
    fi
    ;;
  *)
    echo "❌ Unknown multiplexer '$MUX'. Use 'tmux', 'cmux', or 'herdr'" >&2
    exit 1
    ;;
esac

# A new worktree needs a commit to start from (#725). Paused workers are started first and
# need none, so refuse only when there are not enough of them.
if [ "$USE_WORKTREES" = true ] && git -C "$PROJECT_ROOT" rev-parse --git-dir >/dev/null 2>&1 \
   && ! git -C "$PROJECT_ROOT" rev-parse --verify --quiet HEAD >/dev/null; then
  PAUSED_WORKERS=0
  [ "$HAS_MANIFEST" = false ] \
    || PAUSED_WORKERS=$(manifest_get "$MANIFEST_PATH" 'len([w for w in m.get("workers", []) if w.get("state") == "paused"])')
  if [ "${PAUSED_WORKERS:-0}" -lt "$NUM_WORKERS" ]; then
    echo "❌ The current branch has no commits yet" >&2
    echo "   Make a first commit, then add the worker: a new worktree needs one to start from" >&2
    exit 1
  fi
fi

# Remember this swarm root for reboot recovery (#275): on a tmux host nothing
# else names it after a reboot. Best effort. After the last refusal, so a
# launch that is refused is not remembered (#723).
# shellcheck source=reboot-lib.sh
source "$SCRIPT_DIR/reboot-lib.sh"
swarm_roots_register "$PROJECT_ROOT"

# Every pane reports ctx/mem/model/worktree/branch. Advisory: never blocks launch.
ensure_statusline --quiet

if [ "$HAS_MANIFEST" = true ]; then
  STARTED_EXISTING=0
  while IFS= read -r IDLE_WORKER_NUM; do
    [ -z "$IDLE_WORKER_NUM" ] && continue
    [ "$STARTED_EXISTING" -ge "$NUM_WORKERS" ] && break
    echo "▶️  Starting idle worker $IDLE_WORKER_NUM in $SESSION_NAME..."
    bash "$SCRIPT_DIR/start-workers.sh" "$IDLE_WORKER_NUM" --session "$SESSION_NAME" --agent "$AGENT" --mux "$MUX"
    STARTED_EXISTING=$((STARTED_EXISTING + 1))
  done < <(python3 -I - "$MANIFEST_PATH" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
for worker in data.get("workers", []):
    if worker.get("state") == "paused":
        print(worker.get("number"))
PY
)
  if [ "$STARTED_EXISTING" -gt 0 ]; then
    NUM_WORKERS=$((NUM_WORKERS - STARTED_EXISTING))
    if [ "$NUM_WORKERS" -eq 0 ]; then
      echo "✅ Started $STARTED_EXISTING idle worker(s)."
      exit 0
    fi
    echo "   Started $STARTED_EXISTING idle worker(s); adding $NUM_WORKERS more worker(s)."
  fi
fi

if [ "$NUM_WORKERS" -gt 1 ]; then
  echo "🤖 Adding and starting $NUM_WORKERS workers..."
  COMMON_ARGS=(--mux "$MUX" --agent "$AGENT" --no-attach)
  [ "$USE_WORKTREES" = false ] && COMMON_ARGS+=(--no-worktrees)
  for _ in $(seq 1 "$NUM_WORKERS"); do
    bash "$SCRIPT_DIR/add-worker.sh" "${COMMON_ARGS[@]}"
  done
  if [ "$MUX" = "tmux" ] && [ "$NO_ATTACH" = false ] && [ -z "${TMUX:-}" ]; then
    echo ""
    echo "   Attaching to session."
    tmux attach-session -t "$SESSION_NAME"
  fi
  exit 0
fi

# ── Pick the new worker's number (and, with worktrees, its -wt-N dir) ─────────
# Skip numbers the manifest already uses, and with worktrees existing -wt-N dirs (#233).
WORKER_NUM=$(next_worker_number "$([ "$HAS_MANIFEST" = true ] && echo "$MANIFEST_PATH")" "$PROJECT_ROOT" "$USE_WORKTREES")
if [ "$USE_WORKTREES" = true ]; then
  WORKTREE_PATH="${PROJECT_ROOT}-wt-${WORKER_NUM}"
  WORKTREE_BRANCH="${CURRENT_BRANCH}-wt-${WORKER_NUM}"

  echo "📁 Creating worktree: $WORKTREE_PATH"
  if ! git show-ref --verify --quiet "refs/heads/$WORKTREE_BRANCH"; then
    git branch "$WORKTREE_BRANCH" "$CURRENT_BRANCH"
  fi
  git worktree add "$WORKTREE_PATH" "$WORKTREE_BRANCH"

  # Replicate .agent symlink if present
  if [ -L "$PROJECT_ROOT/.agent" ]; then
    AGENT_TARGET=$(readlink "$PROJECT_ROOT/.agent")
    ln -s "$AGENT_TARGET" "$WORKTREE_PATH/.agent" 2>/dev/null || true
    echo "   ✓ Replicated .agent symlink"
  fi

  WORKER_DIR="$WORKTREE_PATH"
else
  WORKER_DIR="$PROJECT_ROOT"
fi

echo "🤖 Adding worker $WORKER_NUM to fleet ($SESSION_NAME)..."
echo ""

# ── Inject into existing session ─────────────────────────────────────────────
if [ "$MUX" = "tmux" ]; then

  # Resolve the agents window by name (falling back to the first window) rather
  # than assuming index 0: tmux honours the user's `base-index` setting, so a
  # hardcoded ":0" fails with "can't find window: 0" under `base-index 1`.
  AGENTS_WINDOW=$(tmux list-windows -t "$SESSION_NAME" -F '#{window_id} #{window_name}' \
    | awk '$2 == "agents" { print $1; exit }')
  if [ -z "$AGENTS_WINDOW" ]; then
    AGENTS_WINDOW=$(tmux list-windows -t "$SESSION_NAME" -F '#{window_id}' | head -1)
  fi

  # Add a pane to the agents window; address it by pane id, not by index
  PANE_ID=$(tmux split-window -h -t "$AGENTS_WINDOW" -P -F '#{pane_id}')
  PANE_INDEX=$(tmux display-message -p -t "$PANE_ID" '#{pane_index}')

  tmux send-keys -t "$PANE_ID" "$(printf 'cd %q' "$WORKER_DIR")" C-m
  tmux send-keys -t "$PANE_ID" "$(worker_marker_export "$SESSION_NAME" "$WORKER_NUM")" C-m
  if [ -n "${ISSUE_SOURCE:-}" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && tmux send-keys -t "$PANE_ID" "$line" C-m
    done < <(issue_env_exports)
  fi

  if [ "$AGENT" = "claude" ]; then
    TASK_LIST_ID=$(tmux show-environment -t "$SESSION_NAME" CLAUDE_CODE_TASK_LIST_ID 2>/dev/null | cut -d= -f2 || true)
    [ -n "$TASK_LIST_ID" ] && tmux send-keys -t "$PANE_ID" \
      "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")" C-m
    tmux send-keys -t "$PANE_ID" \
      "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")" C-m
    while IFS= read -r _cl; do tmux send-keys -t "$PANE_ID" "$_cl" C-m; done < <(claude_env_exports)
  fi

  tmux select-layout -t "$AGENTS_WINDOW" even-horizontal

  if [ -n "$AGENT_LAUNCH_CMD" ]; then
    tmux send-keys -t "$PANE_ID" "$(worker_launch_cmd_for "$WORKER_DIR")" C-m
    sleep 5
  fi

  if [ "$HAS_MANIFEST" = true ]; then
    WORKER_JSON=$(manifest_worker_json "$WORKER_NUM" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" "$([ -n "$AGENT_LAUNCH_CMD" ] && echo true || echo false)" "$PANE_ID" "" paused)
    manifest_add_worker_json "$MANIFEST_PATH" "$WORKER_JSON"
    echo "   Manifest-backed swarm detected: starting newly added worker $WORKER_NUM."
    bash "$SCRIPT_DIR/start-workers.sh" "$WORKER_NUM" --session "$SESSION_NAME" --agent "$AGENT" --mux "$MUX"
  elif [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    # Leave a consent or trust dialog alone rather than answer it (#253).
    send_agent_prompt tmux "$PANE_ID" "$WORKER_CMD" || true
  else
    tmux send-keys -t "$PANE_ID" "$WORKER_CMD" C-m
  fi

  # Focus the new pane so the user can see the worker starting
  tmux select-window -t "$AGENTS_WINDOW"
  tmux select-pane -t "$PANE_ID"

  echo "✅ Worker $WORKER_NUM added to tmux session '$SESSION_NAME' (pane $PANE_INDEX)"
  echo "   Worktree: $WORKER_DIR"

  # Only attach if not already inside a tmux session (e.g. called by the manager agent)
  if [ "$NO_ATTACH" = false ] && [ -z "${TMUX:-}" ]; then
    echo ""
    echo "   Attaching to session — new worker is focused."
    tmux attach-session -t "$SESSION_NAME"
  fi

elif [ "$MUX" = "cmux" ]; then

  WS_OUTPUT=$(cmux new-workspace --cwd "$WORKER_DIR")
  WS_REF=$(echo "$WS_OUTPUT" | grep -o 'workspace:[0-9]*')

  if [ -z "$WS_REF" ]; then
    echo "❌ Could not create cmux workspace" >&2
    exit 1
  fi

  cmux rename-workspace --workspace "$WS_REF" "wt${WORKER_NUM}-${PROJECT_NAME}" >/dev/null || true
  cmux send --workspace "$WS_REF" "$(worker_marker_export "$SESSION_NAME" "$WORKER_NUM")" >/dev/null
  cmux send-key --workspace "$WS_REF" enter >/dev/null

  if [ "$AGENT" = "claude" ]; then
    if [ -n "${ISSUE_SOURCE:-}" ]; then
      while IFS= read -r line; do
        [ -n "$line" ] && cmux send --workspace "$WS_REF" "$line" >/dev/null && cmux send-key --workspace "$WS_REF" enter >/dev/null
      done < <(issue_env_exports)
    fi
    cmux send --workspace "$WS_REF" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
    while IFS= read -r _cl; do
      cmux send --workspace "$WS_REF" "$_cl" >/dev/null; cmux send-key --workspace "$WS_REF" enter >/dev/null
    done < <(claude_env_exports)
  elif [ -n "${ISSUE_SOURCE:-}" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && cmux send --workspace "$WS_REF" "$line" >/dev/null && cmux send-key --workspace "$WS_REF" enter >/dev/null
    done < <(issue_env_exports)
  fi

  if [ -n "$AGENT_LAUNCH_CMD" ]; then
    cmux send --workspace "$WS_REF" "$(worker_launch_cmd_for "$WORKER_DIR")" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
    sleep 5
  fi

  if [ "$HAS_MANIFEST" = true ]; then
    WORKER_JSON=$(manifest_worker_json "$WORKER_NUM" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" "$([ -n "$AGENT_LAUNCH_CMD" ] && echo true || echo false)" "" "$WS_REF" paused)
    manifest_add_worker_json "$MANIFEST_PATH" "$WORKER_JSON"
    echo "   Manifest-backed swarm detected: starting newly added worker $WORKER_NUM."
    bash "$SCRIPT_DIR/start-workers.sh" "$WORKER_NUM" --session "$SESSION_NAME" --agent "$AGENT" --mux "$MUX"
  elif [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    send_agent_prompt cmux "$WS_REF" "$WORKER_CMD" || true
  else
    cmux send --workspace "$WS_REF" "$WORKER_CMD" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
  fi

  # Focus the new workspace so the user can see the worker starting
  cmux select-workspace --workspace "$WS_REF" >/dev/null || true

  echo "✅ Worker $WORKER_NUM added to cmux fleet ($WS_REF: wt${WORKER_NUM}-${PROJECT_NAME})"
  echo "   Worktree: $WORKER_DIR"

elif [ "$MUX" = "herdr" ]; then

  # One workspace per worker, labeled wt<N>-<project> like the cmux layout.
  # The workspace's root pane is the send target.
  PANE_ID=$(herdr workspace create --cwd "$WORKER_DIR" --label "wt${WORKER_NUM}-${PROJECT_NAME}" --no-focus \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)

  if [ -z "$PANE_ID" ]; then
    echo "❌ Could not create herdr workspace" >&2
    exit 1
  fi

  send_herdr_command "$PANE_ID" "$(worker_marker_export "$SESSION_NAME" "$WORKER_NUM")"
  if [ -n "${ISSUE_SOURCE:-}" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && send_herdr_command "$PANE_ID" "$line"
    done < <(issue_env_exports)
  fi
  if [ "$AGENT" = "claude" ]; then
    send_herdr_command "$PANE_ID" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")"
    while IFS= read -r _cl; do send_herdr_command "$PANE_ID" "$_cl"; done < <(claude_env_exports)
  fi

  if [ -n "$AGENT_LAUNCH_CMD" ]; then
    if [ "$WORKER_LAUNCH_MODE" = "interactive" ]; then
      # Register as a named herdr agent so the new worker gets its own entry
      # in the agent list, like the workers created at swarm start.
      launch_herdr_agent "$(herdr_agent_name "wt${WORKER_NUM}-${PROJECT_NAME}")" "$AGENT" "$PANE_ID" "$(worker_launch_cmd_for "$WORKER_DIR")"
    else
      send_herdr_command "$PANE_ID" "$(worker_launch_cmd_for "$WORKER_DIR")"
      sleep 5
    fi
  fi

  if [ "$HAS_MANIFEST" = true ]; then
    WORKER_JSON=$(manifest_worker_json "$WORKER_NUM" "$WORKER_DIR" "$WORKER_LAUNCH_MODE" "$WORKER_COMMAND_MODE" "$([ -n "$AGENT_LAUNCH_CMD" ] && echo true || echo false)" "" "" paused "$PANE_ID")
    manifest_add_worker_json "$MANIFEST_PATH" "$WORKER_JSON"
    echo "   Manifest-backed swarm detected: starting newly added worker $WORKER_NUM."
    bash "$SCRIPT_DIR/start-workers.sh" "$WORKER_NUM" --session "$SESSION_NAME" --agent "$AGENT" --mux "$MUX"
  elif [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    send_agent_prompt herdr "$PANE_ID" "$WORKER_CMD" || true
  else
    send_herdr_command "$PANE_ID" "$WORKER_CMD"
  fi

  # Focus the new workspace so the user can see the worker starting
  herdr workspace focus "${PANE_ID%%:*}" >/dev/null 2>&1 || true

  echo "✅ Worker $WORKER_NUM added to herdr fleet (pane $PANE_ID: wt${WORKER_NUM}-${PROJECT_NAME})"
  echo "   Worktree: $WORKER_DIR"

fi
