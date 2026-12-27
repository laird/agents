#!/bin/bash
# Start all paused workers or one selected paused worker from a swarm manifest.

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

CMD_NAME="$(basename "$0")"
WORKER_NUMBER=""
MUX=""
AGENT=""
SESSION=""
YES=false

if [ "$CMD_NAME" = "start-worker" ]; then
  if [ $# -lt 1 ] || [[ "$1" == --* ]]; then
    echo "Usage: start-worker WORKER_NUMBER [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok] [--session SESSION] [--yes]" >&2
    exit 2
  fi
  WORKER_NUMBER="$1"
  shift
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mux) MUX="$2"; shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --session) SESSION="$2"; shift 2 ;;
    --yes) YES=true; shift ;;
    -h|--help)
      if [ "$CMD_NAME" = "start-worker" ]; then
        echo "Usage: start-worker WORKER_NUMBER [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok] [--session SESSION] [--yes]"
      else
        echo "Usage: start-workers [--mux tmux|cmux|herdr] [--agent claude|gemini|codex|droid|grok] [--session SESSION] [--yes]"
      fi
      exit 0
      ;;
    *)
      if [ "$CMD_NAME" != "start-worker" ] && [ -z "$WORKER_NUMBER" ] && [[ "$1" =~ ^[0-9]+$ ]]; then
        WORKER_NUMBER="$1"
        shift
      else
        echo "❌ Unknown argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done

MAIN_WORKTREE=$(resolve_main_worktree)
PROJECT_NAME=$(basename "$MAIN_WORKTREE")

# Adopt the sole manifest even when --agent (but not --session) was given:
# without this, an old cmux/herdr swarm recorded under a raw # name is found
# only through swarm_session_name's own-mux preference below, which needs a
# $MUX this script does not have yet — it only learns the manifest's mux by
# reading the manifest it is trying to find (review of #754).
if [ -z "$SESSION" ]; then
  shopt -s nullglob
  manifests=("$MAIN_WORKTREE/$SWARM_STATE_DIR"/*.json)
  shopt -u nullglob
  if [ "${#manifests[@]}" -eq 1 ]; then
    SESSION=$(basename "${manifests[0]}" .json)
  fi
fi

if [ -z "$AGENT" ] && [ -z "$SESSION" ]; then
  for a in claude gemini codex droid grok; do
    command -v "$a" >/dev/null 2>&1 && { AGENT="$a"; break; }
  done
  AGENT="${AGENT:-claude}"
fi

SESSION="${SESSION:-$(swarm_session_name "$AGENT" "$PROJECT_NAME" "$MAIN_WORKTREE" "$MUX")}"
MANIFEST_PATH=$(manifest_path_for_session "$MAIN_WORKTREE" "$SESSION")
LOCK_PATH=$(manifest_lock_path_for_session "$MAIN_WORKTREE" "$SESSION")

if [ ! -f "$MANIFEST_PATH" ]; then
  echo "❌ No paused swarm manifest found: $MANIFEST_PATH" >&2
  echo "   Start a paused swarm first: start-parallel --paused" >&2
  exit 1
fi

MANIFEST_AGENT=$(manifest_get "$MANIFEST_PATH" 'm.get("agent")')
MANIFEST_MUX=$(manifest_get "$MANIFEST_PATH" 'm.get("mux")')
if [ -n "$AGENT" ] && [ "$AGENT" != "$MANIFEST_AGENT" ]; then
  echo "❌ --agent $AGENT does not match manifest agent $MANIFEST_AGENT" >&2
  exit 2
fi
if [ -n "$MUX" ] && [ "$MUX" != "$MANIFEST_MUX" ]; then
  echo "❌ --mux $MUX does not match manifest mux $MANIFEST_MUX" >&2
  exit 2
fi
AGENT="${AGENT:-$MANIFEST_AGENT}"
MUX="${MUX:-$MANIFEST_MUX}"
resolve_worker_launch "$MANIFEST_AGENT" "$AGENTS_REPO_ROOT" "$MUX" "$MAIN_WORKTREE" || exit 1

mkdir -p "$(dirname "$LOCK_PATH")"
exec 9>"$LOCK_PATH"
flock -x 9
SWARM_MANIFEST_LOCK_HELD="$LOCK_PATH"   # the manifest helpers must not lock again (#238)

# Each restarted worker resolves its issue directory fresh, from .autocoder.json or the
# default .issues, not from the manifest (#718, #728): every worker already re-derives
# this fresh from the main checkout at runtime, so the manifest carries no issueDir
# field for it to read (dropped from the schema, #729). A link planted in the
# resolved directory stops this before any worker is marked starting (#717).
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
if resolve_effective_issue_source "" "$MAIN_WORKTREE" 2>/dev/null \
   && [ "$ISSUE_SOURCE" = "file" ] && [ -n "${ISSUE_DIR_PATH:-}" ]; then
  # shellcheck source=agent-git-dir-fns.sh
  source "$SCRIPT_DIR/agent-git-dir-fns.sh"
  # The resolver only knows cli/configured/environment; name the manifest fallback
  # correctly rather than call it "environment" (it clobbered any real one, #728).
  _issue_source_label="the ${ISSUE_SOURCE_ORIGIN/cli/command-line} issue source"
  [ "$ISSUE_SOURCE_ORIGIN" = "environment" ] && [ -n "${_manifest_issue_source:-}" ] \
    && _issue_source_label="the swarm's recorded issue source"
  agent_issue_dir_launch_check "$MAIN_WORKTREE" "$ISSUE_DIR_PATH" "$_issue_source_label" || exit 1
fi

SELECTED_FILE=$(mktemp)
trap 'rm -f "$SELECTED_FILE"' EXIT

python3 -I - "$MANIFEST_PATH" "$CMD_NAME" "${WORKER_NUMBER:-}" "$YES" "${AUTOCODER_STARTING_STALE_SECONDS:-300}" > "$SELECTED_FILE" <<'PY'
from datetime import datetime, timezone
import json
import os
import sys
import tempfile

path, cmd_name, worker_number, yes, stale_seconds = sys.argv[1:]
yes = yes == "true"
stale_seconds = int(stale_seconds)
now = datetime.now(timezone.utc).replace(microsecond=0)
now_s = now.isoformat().replace("+00:00", "Z")

with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)

if data.get("state") not in ("paused", "partial", "running"):
    print(f"Unsupported swarm state: {data.get('state')}", file=sys.stderr)
    sys.exit(1)

workers = data.get("workers", [])
if worker_number:
    wanted = {int(worker_number)}
else:
    wanted = {
        int(w["number"])
        for w in workers
        if w.get("state") == "paused" or (yes and w.get("state") in ("starting", "failed"))
    }

selected = []
for worker in workers:
    number = int(worker.get("number", -1))
    if number not in wanted:
        continue
    state = worker.get("state")
    if state == "started" and not yes:
        print(f"Worker {number} is already started; use --yes to resend.", file=sys.stderr)
        sys.exit(1)
    if state == "starting":
        ts = worker.get("stateUpdatedAt", "")
        stale = False
        try:
            started = datetime.fromisoformat(ts.replace("Z", "+00:00"))
            stale = (now - started).total_seconds() > stale_seconds
        except Exception:
            stale = True
        if not yes or not stale:
            print(f"Worker {number} is already starting; use --yes after it is stale.", file=sys.stderr)
            sys.exit(1)
        worker["state"] = "failed"
        worker["stateUpdatedAt"] = now_s
    if state == "failed" and not yes:
        print(f"Worker {number} previously failed; use --yes to retry.", file=sys.stderr)
        sys.exit(1)
    if state not in ("paused", "failed", "started", "starting"):
        print(f"Worker {number} state is {state}; use --yes to override.", file=sys.stderr)
        if not yes:
            sys.exit(1)
    worker["state"] = "starting"
    worker["stateUpdatedAt"] = now_s
    selected.append(worker)

if worker_number and not selected:
    print(f"Worker {worker_number} not found in manifest.", file=sys.stderr)
    sys.exit(1)
if not selected:
    print("No paused workers to start.", file=sys.stderr)
    sys.exit(1)

directory = os.path.dirname(path)
fd, tmp = tempfile.mkstemp(prefix=".manifest.", suffix=".json", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)

for worker in selected:
    print(json.dumps(worker))
PY

# Send WORKER_CMD to one worker. An agent-input worker hosts an agent TUI that
# may be showing a consent or trust dialog; send_agent_prompt returns 3 and
# leaves the dialog alone rather than answer it with the prompt's Enter (#253).
# herdr agent-input workers take the prompt through the agent surface, with
# typing into the raw pane as the fallback (inside send_agent_prompt).
deliver_worker_cmd() {  # <mux> <target> <command mode>
  if [ "$3" = "agent-input" ]; then
    send_agent_prompt "$1" "$2" "$WORKER_CMD"
    return
  fi
  case "$1" in
    tmux)  send_tmux_text_enter "$2" "$WORKER_CMD" ;;
    cmux)  send_cmux_command "$2" "$WORKER_CMD" ;;
    herdr) send_herdr_command "$2" "$WORKER_CMD" ;;
  esac
}

report_delivery_failure() {  # <number> <target> <rc>
  manifest_update_worker_state "$MANIFEST_PATH" "$1" failed || true
  delivery_failed=1
  if [ "$3" -eq 3 ]; then
    echo "❌ Worker $1 ($2) is showing a consent or trust dialog; answer it, then run start-workers.sh $1" >&2
  else
    echo "❌ Worker $1 command delivery failed: $2" >&2
  fi
}

delivery_failed=0
while IFS= read -r worker_json; do
  [ -z "$worker_json" ] && continue
  number=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["number"])' "$worker_json")
  command_mode=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["commandMode"])' "$worker_json")
  tmux_target=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1]).get("tmuxTarget") or "")' "$worker_json")
  cmux_workspace=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1]).get("cmuxWorkspace") or "")' "$worker_json")
  herdr_pane=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1]).get("herdrPane") or "")' "$worker_json")

  # The pane was set up for one kind of command when it was launched; Codex's goals flag may
  # have changed since (#668). Resolve the command for that kind, not for the flag now.
  resolve_worker_launch "$MANIFEST_AGENT" "$AGENTS_REPO_ROOT" "$MUX" "$MAIN_WORKTREE" "$command_mode" </dev/null || exit 1

  echo "Starting worker $number..."
  if [ "$MANIFEST_MUX" = "tmux" ]; then
    if ! validate_tmux_target "$tmux_target"; then
      echo "❌ Worker $number target missing: $tmux_target" >&2
      manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
      delivery_failed=1
      continue
    fi
    if [ "$command_mode" = "shell" ]; then
      env_failed=0
      while IFS= read -r line; do
        if [ -n "$line" ] && ! send_tmux_command "$tmux_target" "$line"; then
          env_failed=1
          break
        fi
      done < <(issue_env_exports)
      if [ "$env_failed" -ne 0 ]; then
        manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
        delivery_failed=1
        echo "❌ Worker $number issue-source export failed: $tmux_target" >&2
        continue
      fi
    fi
    if deliver_worker_cmd tmux "$tmux_target" "$command_mode"; then
      manifest_update_worker_state "$MANIFEST_PATH" "$number" started
      echo "✅ Worker $number command sent to $tmux_target"
    else
      report_delivery_failure "$number" "$tmux_target" "$?"
    fi
  elif [ "$MANIFEST_MUX" = "cmux" ]; then
    if ! validate_cmux_target "$cmux_workspace"; then
      echo "❌ Worker $number target missing: $cmux_workspace" >&2
      manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
      delivery_failed=1
      continue
    fi
    if [ "$command_mode" = "shell" ]; then
      env_failed=0
      while IFS= read -r line; do
        if [ -n "$line" ] && ! send_cmux_command "$cmux_workspace" "$line"; then
          env_failed=1
          break
        fi
      done < <(issue_env_exports)
      if [ "$env_failed" -ne 0 ]; then
        manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
        delivery_failed=1
        echo "❌ Worker $number issue-source export failed: $cmux_workspace" >&2
        continue
      fi
    fi
    if deliver_worker_cmd cmux "$cmux_workspace" "$command_mode"; then
      manifest_update_worker_state "$MANIFEST_PATH" "$number" started
      echo "✅ Worker $number command sent to $cmux_workspace"
    else
      report_delivery_failure "$number" "$cmux_workspace" "$?"
    fi
  elif [ "$MANIFEST_MUX" = "herdr" ]; then
    if ! validate_herdr_target "$herdr_pane"; then
      echo "❌ Worker $number target missing: $herdr_pane" >&2
      manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
      delivery_failed=1
      continue
    fi
    if [ "$command_mode" = "shell" ]; then
      env_failed=0
      while IFS= read -r line; do
        if [ -n "$line" ] && ! send_herdr_command "$herdr_pane" "$line"; then
          env_failed=1
          break
        fi
      done < <(issue_env_exports)
      if [ "$env_failed" -ne 0 ]; then
        manifest_update_worker_state "$MANIFEST_PATH" "$number" failed || true
        delivery_failed=1
        echo "❌ Worker $number issue-source export failed: $herdr_pane" >&2
        continue
      fi
    fi
    if deliver_worker_cmd herdr "$herdr_pane" "$command_mode"; then
      manifest_update_worker_state "$MANIFEST_PATH" "$number" started
      echo "✅ Worker $number command sent to $herdr_pane"
    else
      report_delivery_failure "$number" "$herdr_pane" "$?"
    fi
  else
    echo "❌ Unknown mux in manifest: $MANIFEST_MUX" >&2
    exit 1
  fi
done < "$SELECTED_FILE"

exit "$delivery_failed"
