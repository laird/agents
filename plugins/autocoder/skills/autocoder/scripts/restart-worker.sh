#!/bin/bash
# restart-worker.sh — restart a single unhealthy worker IN PLACE.
#
# Kills the worker's running agent process (the one wedged / bloated) and
# relaunches a fresh agent in the SAME worktree on the SAME branch. The worker
# resumes its assigned issue via the existing "working" label — committed
# progress is preserved; only uncommitted in-memory state (already lost on a
# hung process) is discarded.
#
# This is the recovery action the manager (/monitor-workers) takes when
# worker-health.sh flags a worker as UNHEALTHY (stalled AND high memory).
#
# Usage:
#   restart-worker.sh --worktree <path> [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok]
#                     [--session NAME] [--prompt TEXT] [--pane TARGET]
#
# Only a worker listed in a swarm manifest is restarted (#537). For any other
# worktree it prints "<worktree> is not a worker in the swarm manifest; nothing
# restarted." and exits 2 before touching a pane, so a manager, a monitoring
# session or a person's checkout never gets a fix loop it did not ask for.
#
# --pane (tmux) names the pane to relaunch in, instead of the first pane in any
# session whose directory is the worktree. autocoder-ctl resume passes a pane of the
# swarm's own session, so a person's own pane in the worktree is never taken over.
#
# --session names the swarm the worker belongs to, whose manifest
# (.autocoder/swarm/<NAME>.json) supplies the issue backend and the worker's
# state (#475). Callers that know the swarm (autocoder-ctl restart, quota
# failover) pass it, so a swarm started under another session name is found.
# Without it the name is derived as <agent>-<project>, and every other manifest of
# the project is searched too. A --session with no manifest exits 1; a worktree no
# searched manifest lists as a worker exits 2.
#
# --prompt replaces the agent's usual loop command. Quota failover passes
# /fix N or /autocoder:fix N so the new agent resumes that issue. The worktree
# is never git-reset: the branch, uncommitted files, and working claim stay.
# A shell-loop agent takes no typed prompt: --prompt for one exits 3 before any
# pane is touched, so a caller can restart it without --prompt instead (#696).
#
# Examples:
#   restart-worker.sh --worktree /Users/me/src/agents-wt-2
#   restart-worker.sh --worktree /Users/me/src/agents-wt-2 --mux cmux --agent codex

set -e

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
AGENTS_REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

MUX=""
AGENT=""
WORKTREE=""
PROMPT_OVERRIDE=""
PANE_TARGET=""
SESSION_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case $1 in
    --mux)      MUX="$2";      shift 2 ;;
    --agent)    AGENT="$2";    shift 2 ;;
    --worktree) WORKTREE="$2"; shift 2 ;;
    --prompt)   PROMPT_OVERRIDE="$2"; shift 2 ;;
    --pane)     PANE_TARGET="$2"; shift 2 ;;
    --session)  SESSION_OVERRIDE="$2"; shift 2
                case "$SESSION_OVERRIDE" in
                  */*|.*|"") echo "❌ --session: '$SESSION_OVERRIDE' is not a session name" >&2; exit 1 ;;
                esac ;;
    -h|--help)
      echo "Usage: restart-worker.sh --worktree <path> [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok] [--session NAME] [--prompt TEXT] [--pane TARGET]"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

if [ -z "$WORKTREE" ]; then
  echo "❌ --worktree <path> is required" >&2
  exit 1
fi
# Normalize to an absolute path with no trailing slash.
WORKTREE="$(cd "$WORKTREE" 2>/dev/null && pwd)" || { echo "❌ Worktree not found: $WORKTREE" >&2; exit 1; }

# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"

# ── Auto-detect multiplexer ──────────────────────────────────────────────────
if [ -z "$MUX" ]; then
  if [ "${HERDR_ENV:-}" = "1" ] && herdr_is_running; then MUX="herdr"
  elif command -v cmux &>/dev/null; then MUX="cmux"
  elif herdr_is_running; then MUX="herdr"
  elif command -v tmux &>/dev/null; then MUX="tmux"
  else echo "❌ No terminal multiplexer found (tmux, cmux, or herdr)" >&2; exit 1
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

# shellcheck source=issue-source-lib.sh
source "$SCRIPT_DIR/issue-source-lib.sh"
# shellcheck source=swarm-manifest-lib.sh
source "$SCRIPT_DIR/swarm-manifest-lib.sh"

# The project is the worktree's own, not the caller's cwd: its manifests are the
# ones that can list it.
PROJECT_ROOT=$(cd "$WORKTREE" && resolve_main_worktree)
PROJECT_NAME=$(basename "$PROJECT_ROOT")
SESSION_NAME="${SESSION_OVERRIDE:-$(swarm_session_name "$AGENT" "$PROJECT_NAME" "$PROJECT_ROOT" "$MUX")}"
# With no commits git prints HEAD and still fails: replace that output, don't add to it (#731).
CURRENT_BRANCH=$(git -C "$PROJECT_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null) || CURRENT_BRANCH="main"
MANIFEST_PATH=$(manifest_path_for_session "$PROJECT_ROOT" "$SESSION_NAME")
# A swarm the caller named must have a manifest: relaunching without it would
# drop the swarm's issue backend and ignore a paused slot (#475).
if [ -n "$SESSION_OVERRIDE" ] && [ ! -f "$MANIFEST_PATH" ]; then
  echo "❌ No swarm manifest for session '$SESSION_OVERRIDE' ($MANIFEST_PATH)" >&2
  exit 1
fi

# Only a worker the swarm manifest lists is restarted (#537). Anything else (a
# manager, a person's checkout, a monitoring session's worktree) would get a fix
# loop it never asked for, able to claim issues and create crons there. Look it
# up before any pane is touched: in the named swarm's manifest, else in the
# derived one, then in every other manifest of this project.
_manifests=("$MANIFEST_PATH")
if [ -z "$SESSION_OVERRIDE" ]; then
  for _m in "$PROJECT_ROOT/$SWARM_STATE_DIR"/*.json; do
    [ -f "$_m" ] && [ "$_m" != "$MANIFEST_PATH" ] && _manifests+=("$_m")
  done
fi
WORKER_INFO=$(manifest_find_worker "$WORKTREE" "${_manifests[@]}") || {
  echo "restart-worker.sh: ${PANE_TARGET:+pane $PANE_TARGET in }$WORKTREE is not a worker in the swarm manifest; nothing restarted." >&2
  exit 2
}
{ IFS= read -r WORKER_NUM; IFS= read -r WORKER_STATE; IFS= read -r MANIFEST_PATH; } <<< "$WORKER_INFO"
# The restarted worker resolves its issue directory fresh, from .autocoder.json or the
# default .issues, not from the manifest (#718, #728): every worker already re-derives
# this fresh from the main checkout at runtime, so the manifest carries no issueDir
# field for it to read (dropped from the schema, #729). A link planted in the
# resolved directory stops this worker
# before it starts (#717).
# issueSource/issueBackend are different: a swarm started with --issue-source or an
# exported ISSUE_SOURCE has no OTHER record of that choice once .autocoder.json names
# none, so the manifest is still the fallback behind it (#728 follow-up) — set it as the
# resolver's own environment fallback before calling it, so .autocoder.json still wins
# when it sets one, and the manifest still wins over anything in the caller's shell.
_manifest_issue_source=$(manifest_get "$MANIFEST_PATH" 'm.get("issueSource")')
if [ -n "$_manifest_issue_source" ]; then
  ISSUE_SOURCE="$_manifest_issue_source"
  ISSUE_BACKEND=$(manifest_get "$MANIFEST_PATH" 'm.get("issueBackend")')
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

# ── Agent launch config (shared with add-worker.sh) ──────────────────────────
# shellcheck source=worker-launch-lib.sh
source "$SCRIPT_DIR/worker-launch-lib.sh"

resolve_worker_launch "$AGENT" "$AGENTS_REPO_ROOT" "$MUX" "$WORKTREE" || exit 1

# Quota failover passes the resume slash command. A shell-loop agent (pi,
# droid, codex without goals) resumes through that loop instead; typing a
# slash command at its shell would not start it.
if [ -n "$PROMPT_OVERRIDE" ]; then
  if [ "$WORKER_COMMAND_MODE" != "agent-input" ]; then
    echo "❌ --prompt is only for an interactive agent; $AGENT resumes with its shell loop" >&2
    exit 3
  fi
  WORKER_CMD="$PROMPT_OVERRIDE"
fi

echo "♻️  Restarting worker in worktree: $WORKTREE"

# ── tmux: respawn the pane whose cwd is the worktree ─────────────────────────
if [ "$MUX" = "tmux" ]; then
  # SESSION_NAME is the manifest's own key, which may still carry a raw # from
  # before #754's fix; tmux itself only ever answers to the safe form.
  TMUX_SESSION=$(swarm_session_safe "$SESSION_NAME")

  # Find the pane whose current path matches the worktree, in any session.
  # A quota failover changes the agent, so the live pane may still sit in the
  # previous agent's session (<old>-<project>) rather than $SESSION_NAME.
  case "$PANE_TARGET" in -*|*[[:cntrl:]]*) echo "❌ --pane '$PANE_TARGET' is not a pane target" >&2; exit 1 ;; esac
  [ -n "$PANE_TARGET" ] && PANE="$PANE_TARGET" || PANE=$(tmux list-panes -a \
      -F '#{pane_current_path}|#{session_name}:#{window_index}.#{pane_index}' 2>/dev/null \
    | awk -F'|' -v w="$WORKTREE" '$1==w {print $2; exit}')

  if [ -z "$PANE" ]; then
    if ! tmux has-session -t "$TMUX_SESSION" 2>/dev/null; then
      echo "❌ No tmux session '$SESSION_NAME' and no pane with cwd '$WORKTREE'." >&2
    else
      echo "❌ No tmux pane found with cwd '$WORKTREE'. Is the worker still in this worktree?" >&2
    fi
    exit 1
  fi

  echo "   Killing hung process and respawning pane $PANE ..."
  # -k kills the pane's running process and starts a fresh login shell in the
  # same pane, preserving its cwd.
  tmux respawn-pane -k -t "$PANE"
  # Every pane reports ctx/mem/model/worktree/branch. Advisory: never blocks launch.
  # Only once the pane is respawned or opened: a refused restart writes nothing to ~/.claude (#721).
  ensure_statusline --quiet
  sleep 1

  tmux send-keys -t "$PANE" "cd $(pane_single_quote "$WORKTREE")" C-m
  if [ -n "${ISSUE_SOURCE:-}" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && tmux send-keys -t "$PANE" "$line" C-m
    done < <(issue_env_exports)
  fi

  if [ "$AGENT" = "claude" ]; then
    TASK_LIST_ID=$(tmux show-environment -t "$TMUX_SESSION" CLAUDE_CODE_TASK_LIST_ID 2>/dev/null | cut -d= -f2 || true)
    [ -n "$TASK_LIST_ID" ] && tmux send-keys -t "$PANE" \
      "$(pane_export CLAUDE_CODE_TASK_LIST_ID "$TASK_LIST_ID")" C-m
    tmux send-keys -t "$PANE" \
      "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")" C-m
    while IFS= read -r _cl; do tmux send-keys -t "$PANE" "$_cl" C-m; done < <(claude_env_exports)
  fi

  if [ -n "$AGENT_LAUNCH_CMD" ]; then
    tmux send-keys -t "$PANE" "$AGENT_LAUNCH_CMD" C-m
    sleep 5
  fi

  if [ "$WORKER_STATE" = "paused" ]; then
    [ -n "$WORKER_NUM" ] && manifest_update_worker_state "$MANIFEST_PATH" "$WORKER_NUM" paused || true
    echo "   Paused worker relaunched; WORKER_CMD was not sent."
  else
    if [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
      # Leave a consent or trust dialog alone rather than answer it (#253).
      send_agent_prompt tmux "$PANE" "$WORKER_CMD" || true
    else
      tmux send-keys -t "$PANE" "$WORKER_CMD" C-m
    fi

    # Confirm the relaunch actually took. A respawned pane that failed to start
    # the loop sits at a bare shell, and reporting success there hides a dead
    # worker from the manager's recovery loop (issue #94).
    sleep 2
    PANE_TAIL=$(tmux capture-pane -p -t "$PANE" 2>/dev/null | tail -5 || true)
    case "$PANE_TAIL" in
      *"No such file or directory"*|*"command not found"*)
        echo "❌ Relaunch failed — the pane reported:" >&2
        echo "$PANE_TAIL" >&2
        echo "   Worker was killed but did NOT restart. Fix the launch command before retrying." >&2
        exit 1
        ;;
    esac
  fi

  echo "✅ Worker restarted in tmux pane $PANE (worktree: $WORKTREE)"

# ── cmux: close the wedged workspace and reopen one at the same cwd ───────────
elif [ "$MUX" = "cmux" ]; then

  if ! cmux ping &>/dev/null; then
    echo "❌ cmux is not running. Launch cmux.app first." >&2
    exit 1
  fi

  # Derive the workspace name from the worktree index (matches add-worker.sh:
  # `${PROJECT_ROOT}-wt-N` -> workspace `wtN-<project>`).
  WT_NUM=$(echo "$WORKTREE" | sed -n 's/.*-wt-\([0-9]\{1,\}\)$/\1/p')
  OLD_REF=""
  if [ -n "$WT_NUM" ]; then
    OLD_REF=$(cmux tree --all 2>/dev/null \
      | grep -o "workspace:[0-9]*[^\n]*wt${WT_NUM}-${PROJECT_NAME}" \
      | grep -o 'workspace:[0-9]*' | head -1)
  fi

  if [ -n "$OLD_REF" ]; then
    echo "   Closing wedged workspace $OLD_REF ..."
    cmux close-workspace --workspace "$OLD_REF" >/dev/null 2>&1 || true
    sleep 1
  else
    echo "   ⚠️  Could not locate the old cmux workspace by name; opening a fresh one." >&2
  fi

  WS_OUTPUT=$(cmux new-workspace --cwd "$WORKTREE")
  WS_REF=$(echo "$WS_OUTPUT" | grep -o 'workspace:[0-9]*')
  [ -z "$WS_REF" ] && { echo "❌ Could not create cmux workspace" >&2; exit 1; }
  ensure_statusline --quiet  # not before the workspace is open (#721)

  [ -n "$WT_NUM" ] && cmux rename-workspace --workspace "$WS_REF" "wt${WT_NUM}-${PROJECT_NAME}" >/dev/null || true

  if [ -n "${ISSUE_SOURCE:-}" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && cmux send --workspace "$WS_REF" "$line" >/dev/null && cmux send-key --workspace "$WS_REF" enter >/dev/null
    done < <(issue_env_exports)
  fi

  if [ "$AGENT" = "claude" ]; then
    cmux send --workspace "$WS_REF" "$(pane_export CLAUDE_CODE_INTEGRATION_BRANCH "$CURRENT_BRANCH")" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
    while IFS= read -r _cl; do
      cmux send --workspace "$WS_REF" "$_cl" >/dev/null; cmux send-key --workspace "$WS_REF" enter >/dev/null
    done < <(claude_env_exports)
  fi

  if [ -n "$AGENT_LAUNCH_CMD" ]; then
    cmux send --workspace "$WS_REF" "$AGENT_LAUNCH_CMD" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
    sleep 5
  fi

  if [ "$WORKER_STATE" = "paused" ]; then
    [ -n "$WORKER_NUM" ] && manifest_update_worker_state "$MANIFEST_PATH" "$WORKER_NUM" paused || true
    echo "   Paused worker relaunched; WORKER_CMD was not sent."
  elif [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    send_agent_prompt cmux "$WS_REF" "$WORKER_CMD" || true
  else
    cmux send --workspace "$WS_REF" "$WORKER_CMD" >/dev/null
    cmux send-key --workspace "$WS_REF" enter >/dev/null
  fi

  echo "✅ Worker restarted in cmux workspace $WS_REF (worktree: $WORKTREE)"

# ── herdr: close the wedged workspace and reopen one at the same cwd ─────────
elif [ "$MUX" = "herdr" ]; then

  if ! herdr_is_running; then
    echo "❌ No herdr server is running. Launch herdr first (run \`herdr\` or \`herdr server\`)." >&2
    exit 1
  fi

  # Derive the workspace label from the worktree index (matches add-worker.sh:
  # `${PROJECT_ROOT}-wt-N` -> workspace `wtN-<project>`), and look it up over
  # the socket API.
  WT_NUM=$(echo "$WORKTREE" | sed -n 's/.*-wt-\([0-9]\{1,\}\)$/\1/p')
  # The old agent's workspace: the one the manifest records for this worker
  # (its herdrPane is <workspace>:<pane>), and the one labelled wtN-<project>.
  # Both are closed, and the new workspace opens only once neither is listed:
  # a restart that leaves the old pane running gives the worktree two agents,
  # and quota failover then reads the old pane's banner again and again (#590).
  OLD_PANE=""
  [ -n "$WORKER_NUM" ] && OLD_PANE=$(manifest_get "$MANIFEST_PATH" \
    "next((w.get('herdrPane') for w in (m.get('workers') or []) if str(w.get('number')) == '$WORKER_NUM'), None)" 2>/dev/null)
  herdr_old_workspaces() {  # prints the listed workspace ids to replace; fails if herdr cannot list
    local listing
    listing=$(herdr workspace list 2>/dev/null) || return 1
    printf '%s' "$listing" | python3 -I -c '
import json, sys
label, by_pane = sys.argv[1], sys.argv[2]
data = json.load(sys.stdin)
for ws in (data.get("result") or {}).get("workspaces") or []:
    wid = ws.get("workspace_id") or ""
    if wid and ((label and ws.get("label") == label) or (by_pane and wid == by_pane)):
        print(wid)
' "${WT_NUM:+wt${WT_NUM}-${PROJECT_NAME}}" "${OLD_PANE%%:*}"
  }
  if ! OLD_WS=$(herdr_old_workspaces); then
    echo "❌ herdr workspace list failed; cannot confirm the old agent is gone, so no second agent is opened." >&2
    exit 1
  fi
  if [ -n "$OLD_WS" ]; then
    for _ws in $OLD_WS; do
      echo "   Closing wedged workspace $_ws ..."
      herdr workspace close "$_ws" >/dev/null 2>&1 || true
    done
    # herdr may close asynchronously: give it a few seconds to drop them.
    for _try in 1 2 3 4 5; do
      sleep 1
      STILL=$(herdr_old_workspaces) || STILL="$OLD_WS"
      [ -z "$STILL" ] && break
    done
    if [ -n "$STILL" ]; then
      echo "❌ herdr workspace $(echo $STILL) is still open after close; not opening a second agent in $WORKTREE." >&2
      exit 1
    fi
  else
    echo "   No open herdr workspace for this worker; opening a fresh one."
  fi

  PANE_ID=$(herdr workspace create --cwd "$WORKTREE" --label "wt${WT_NUM:-x}-${PROJECT_NAME}" --no-focus \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)
  [ -z "$PANE_ID" ] && { echo "❌ Could not create herdr workspace" >&2; exit 1; }
  ensure_statusline --quiet  # not before the workspace is open (#721)
  # The manifest names the live pane, so the next quota tick reads this one (#590).
  if [ -n "$WORKER_NUM" ]; then
    manifest_set_worker_field "$MANIFEST_PATH" "$WORKER_NUM" herdrPane "$PANE_ID" \
      || echo "   ⚠️  Could not record herdr pane $PANE_ID in the manifest" >&2
  fi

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
      # Re-register under the worker's name so the restarted worker reclaims
      # its own entry in herdr's agent list (the old entry died with the old
      # workspace).
      launch_herdr_agent "$(herdr_agent_name "wt${WT_NUM:-x}-${PROJECT_NAME}")" "$AGENT" "$PANE_ID" "$AGENT_LAUNCH_CMD"
    else
      send_herdr_command "$PANE_ID" "$AGENT_LAUNCH_CMD"
      sleep 5
    fi
  fi

  if [ "$WORKER_STATE" = "paused" ]; then
    [ -n "$WORKER_NUM" ] && manifest_update_worker_state "$MANIFEST_PATH" "$WORKER_NUM" paused || true
    echo "   Paused worker relaunched; WORKER_CMD was not sent."
  elif [ "$WORKER_COMMAND_MODE" = "agent-input" ]; then
    send_agent_prompt herdr "$PANE_ID" "$WORKER_CMD" || true
  else
    send_herdr_command "$PANE_ID" "$WORKER_CMD"
  fi

  echo "✅ Worker restarted in herdr pane $PANE_ID (worktree: $WORKTREE)"

else
  echo "❌ Unknown multiplexer '$MUX'. Use 'tmux', 'cmux', or 'herdr'" >&2
  exit 1
fi

# The relaunched pane may take the other kind of command than the old one did (Codex's goals
# flag, #668); start-workers.sh sends what the manifest records. Readers pair commandMode with
# the manifest's swarm-wide agent and mux, so a failover to another agent leaves it alone.
if [ -n "$WORKER_NUM" ] \
   && [ "$(manifest_get "$MANIFEST_PATH" 'm.get("agent")')/$(manifest_get "$MANIFEST_PATH" 'm.get("mux")')" = "$AGENT/$MUX" ]; then
  manifest_set_worker_field "$MANIFEST_PATH" "$WORKER_NUM" commandMode "$WORKER_COMMAND_MODE" \
    || echo "   ⚠️  Could not record the worker's command mode in the manifest" >&2
fi
