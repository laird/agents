#!/bin/bash
# grok-bot-swarm.sh — JSON control surface a Grok Bot uses to supervise an
# autocoder swarm on herdr (or tmux/cmux).
#
# A Grok Bot is not a herdr pane occupant. Workers and the manager stay
# coding-agent CLIs (`grok`, `claude`, `codex`, ...). The Bot runs this script
# on the swarm host (local execution, or SSH) and relays the JSON to the person.
# Every verb prints exactly one JSON object on stdout. Diagnostics go to stderr.
#
# Usage:
#   grok-bot-swarm.sh help
#   grok-bot-swarm.sh status   [--repo DIR] [--session NAME]
#   grok-bot-swarm.sh start    <repo> [--workers N] [--agent grok|claude|...]
#                                    [--mux herdr|tmux|cmux] [--paused]
#   grok-bot-swarm.sh blocked  [--repo DIR]
#   grok-bot-swarm.sh nudge    <worktree> [text] [--session NAME]
#   grok-bot-swarm.sh restart  <worktree> [--session NAME]
#   grok-bot-swarm.sh stop     <worktree> [--session NAME]
#   grok-bot-swarm.sh add-worker [--repo DIR] [count]
#   grok-bot-swarm.sh stop-swarm [--repo DIR]
#   grok-bot-swarm.sh quota    [--repo DIR]
#
# Environment:
#   AUTOCODER_CTL_ACTOR   recorded on tracker writes (default: grok-bot)
#   AUTOCODER_GROK_BOT_CTL  override path to autocoder-ctl.sh (tests)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CTL="${AUTOCODER_GROK_BOT_CTL:-$SCRIPT_DIR/autocoder-ctl.sh}"
BLOCKED="$SCRIPT_DIR/fetch-blocked-issues.sh"

export AUTOCODER_CTL_ACTOR="${AUTOCODER_CTL_ACTOR:-grok-bot}"

json_fail() {
  local action="$1" detail="$2" code="${3:-1}"
  python3 -I -c 'import json,sys; print(json.dumps({"ok": False, "action": sys.argv[1], "target": None, "detail": sys.argv[2]}))' \
    "$action" "$detail"
  exit "$code"
}

usage() {
  python3 -I - <<'PY'
import json
print(json.dumps({
  "ok": True,
  "action": "help",
  "target": None,
  "detail": {
    "verbs": ["help", "status", "start", "blocked", "nudge", "restart", "stop",
              "add-worker", "stop-swarm", "quota"],
    "role": "Grok Bot supervises; herdr panes run coding-agent CLIs",
    "docs": "docs/GROK-BOT.md",
  },
}))
PY
}

herdr_probe() {
  python3 -I - <<'PY'
import json, os, shutil, subprocess
herdr = shutil.which("herdr")
running = False
detail = "herdr is not on PATH"
if herdr:
    try:
        r = subprocess.run([herdr, "workspace", "list"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=5)
        running = r.returncode == 0
        detail = "herdr server is running" if running else "herdr is installed but no server is running"
    except Exception as e:
        detail = f"herdr probe failed: {e}"
print(json.dumps({"installed": bool(herdr), "running": running, "detail": detail}))
PY
}

heartbeat_probe() {
  local repo="$1"
  python3 -I - "$repo" <<'PY'
import json, os, sys, time
from datetime import datetime, timezone
repo = sys.argv[1]
path = os.path.join(repo, ".autocoder", "manager-heartbeat")
out = {"path": path, "present": False, "fresh": False, "ageSeconds": None, "line": None}
if os.path.isfile(path):
    out["present"] = True
    try:
        line = open(path, encoding="utf-8").read().strip().splitlines()[0]
        out["line"] = line
        stamp = line.split()[0]
        # Accept 2027-01-02T13:00:00Z and similar ISO stamps.
        ts = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
        age = (datetime.now(timezone.utc) - ts).total_seconds()
        out["ageSeconds"] = int(age)
        out["fresh"] = age <= 45 * 60
    except Exception:
        out["fresh"] = False
print(json.dumps(out))
PY
}

wrap_ctl() {
  local action="$1"
  shift
  local out rc=0
  local err
  err=$(mktemp "${TMPDIR:-/tmp}/grok-bot-swarm.XXXXXX")
  out=$("$CTL" "$@" 2>"$err") || rc=$?
  rm -f "$err"
  # ctl already prints one JSON object. Re-emit it so a Bot always sees JSON
  # even when ctl is missing or prints nothing.
  if [ -z "$out" ]; then
    json_fail "$action" "autocoder-ctl produced no JSON (exit $rc)" "$rc"
  fi
  printf '%s\n' "$out"
  return "$rc"
}

REPO=""
SESSION=""
VERB="${1:-help}"
[ $# -gt 0 ] && shift || true

# Pull --repo / --session out of the remaining args; leave the rest for the verb.
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || json_fail "$VERB" "--repo needs a directory" 2
      REPO="$2"; shift 2 ;;
    --session)
      [ $# -ge 2 ] || json_fail "$VERB" "--session needs a name" 2
      SESSION="$2"; shift 2 ;;
    *)
      ARGS+=("$1"); shift ;;
  esac
done

if [ -n "$REPO" ]; then
  [ -d "$REPO" ] || json_fail "$VERB" "no such directory: $REPO" 1
  REPO="$(cd "$REPO" && pwd -P)"
  export AUTOCODER_CTL_PROJECT_ROOT="$REPO"
  cd "$REPO"
fi

[ -x "$CTL" ] || [ -f "$CTL" ] || json_fail "$VERB" "autocoder-ctl.sh not found at $CTL" 1

case "$VERB" in
  help|-h|--help)
    usage
    ;;
  status)
    STATUS_ARGS=(status)
    [ -n "$SESSION" ] && STATUS_ARGS+=(--session "$SESSION")
    CTL_JSON=$(wrap_ctl status "${STATUS_ARGS[@]}") || true
    HERDR_JSON=$(herdr_probe)
    HB_JSON='{"path":null,"present":false,"fresh":false,"ageSeconds":null,"line":null}'
    ROOT="${REPO:-${AUTOCODER_CTL_PROJECT_ROOT:-$(pwd)}}"
    if [ -d "$ROOT" ]; then
      HB_JSON=$(heartbeat_probe "$ROOT")
    fi
    python3 -I - "$CTL_JSON" "$HERDR_JSON" "$HB_JSON" <<'PY'
import json, sys
ctl = json.loads(sys.argv[1])
herdr = json.loads(sys.argv[2])
hb = json.loads(sys.argv[3])
detail = ctl.get("detail")
if not isinstance(detail, dict):
    detail = {"ctl": detail}
detail = dict(detail)
detail["herdr"] = herdr
detail["managerHeartbeat"] = hb
detail["supervisor"] = "grok-bot"
print(json.dumps({
    "ok": bool(ctl.get("ok")),
    "action": "status",
    "target": ctl.get("target"),
    "detail": detail,
}))
sys.exit(0 if ctl.get("ok") else 1)
PY
    ;;
  start)
    [ ${#ARGS[@]} -ge 1 ] || json_fail start "usage: start <repo> [--workers N] [--agent grok] [--mux herdr]" 2
    START_ARGS=(start "${ARGS[0]}")
    rest=("${ARGS[@]:1}")
    # Default a Bot-started swarm to herdr + grok when the caller did not say.
    has_mux=false; has_agent=false
    for a in "${rest[@]+"${rest[@]}"}"; do
      [ "$a" = "--mux" ] && has_mux=true
      [ "$a" = "--agent" ] && has_agent=true
    done
    $has_mux || START_ARGS+=(--mux herdr)
    $has_agent || START_ARGS+=(--agent grok)
    START_ARGS+=("${rest[@]+"${rest[@]}"}")
    wrap_ctl start "${START_ARGS[@]}"
    ;;
  blocked)
    [ -f "$BLOCKED" ] || json_fail blocked "fetch-blocked-issues.sh not found" 1
    BLOCKED_JSON=$(bash "$BLOCKED")
    python3 -I - "$BLOCKED_JSON" <<'PY'
import json, sys
blocked = json.loads(sys.argv[1])
print(json.dumps({
    "ok": True,
    "action": "blocked",
    "target": None,
    "detail": blocked,
}))
PY
    ;;
  nudge|restart|stop)
    [ ${#ARGS[@]} -ge 1 ] || json_fail "$VERB" "usage: $VERB <worktree>" 2
    CTL_ARGS=("$VERB" "${ARGS[@]}")
    [ -n "$SESSION" ] && CTL_ARGS+=(--session "$SESSION")
    wrap_ctl "$VERB" "${CTL_ARGS[@]}"
    ;;
  add-worker)
    CTL_ARGS=(add-worker)
    [ -n "$REPO" ] && CTL_ARGS+=(--repo "$REPO")
    [ -n "$SESSION" ] && CTL_ARGS+=(--session "$SESSION")
    CTL_ARGS+=("${ARGS[@]+"${ARGS[@]}"}")
    wrap_ctl add-worker "${CTL_ARGS[@]}"
    ;;
  stop-swarm)
    CTL_ARGS=(stop-swarm)
    [ -n "$REPO" ] && CTL_ARGS+=(--repo "$REPO")
    wrap_ctl stop-swarm "${CTL_ARGS[@]}"
    ;;
  quota)
    CTL_ARGS=(quota)
    [ -n "$REPO" ] && CTL_ARGS+=(--repo "$REPO")
    wrap_ctl quota "${CTL_ARGS[@]}"
    ;;
  *)
    json_fail "$VERB" "unknown verb '$VERB'" 2
    ;;
esac
