#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# tests/test_launch_model_config.sh: a pane launched by a launcher script takes
# its --model from workerModel / managerModel in .autocoder.json when no model
# env var is set; an env var still wins; no config means no --model flag.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
LIB="$SCRIPTS/worker-launch-lib.sh"
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; T=$(cd "$T" && pwd -P)

CLEAN=(env -u WORKER_MODEL -u MANAGER_MODEL -u AUTOCODER_WORKER_MODEL -u AUTOCODER_MANAGER_MODEL -u AUTOCODER_CLAUDE_PERMISSION_MODE)
args() {  # args <dir> <role> [VAR=val...]
  local d="$1" r="$2"; shift 2
  (cd "$d" && "${CLEAN[@]}" "$@" bash -c "source '$LIB'; claude_launch_args $r")
}

git init -q "$T/proj"
mkdir -p "$T/proj/sub/deeper" "$T/bare"
printf '{"workerModel":"cfg-worker","managerModel":"cfg-manager[1m]"}\n' > "$T/proj/.autocoder.json"

case "$(args "$T/proj" worker)" in *"--model cfg-worker") pass "worker model comes from workerModel" ;; *) fail "worker: $(args "$T/proj" worker)" ;; esac
case "$(args "$T/proj" manager)" in *"--model cfg-manager\[1m\]") pass "manager model comes from managerModel" ;; *) fail "manager: $(args "$T/proj" manager)" ;; esac
case "$(args "$T/proj/sub/deeper" worker)" in *"--model cfg-worker") pass "found from a subdirectory via the git top level" ;; *) fail "subdir: $(args "$T/proj/sub/deeper" worker)" ;; esac
case "$(args "$T/proj" worker AUTOCODER_WORKER_MODEL=env-w)" in *"--model env-w") pass "AUTOCODER_WORKER_MODEL beats the config" ;; *) fail "env precedence" ;; esac
case "$(args "$T/proj" worker WORKER_MODEL=env-w2)" in *"--model env-w2") pass "WORKER_MODEL beats the config" ;; *) fail "WORKER_MODEL precedence" ;; esac
case "$(args "$T/proj" manager MANAGER_MODEL=env-m)" in *"--model env-m") pass "MANAGER_MODEL beats the config" ;; *) fail "manager env precedence" ;; esac
case "$(args "$T/bare" worker)" in *--model*) fail "model passed with no config" ;; *) pass "no config, no --model" ;; esac
printf '{"workerModel":7,"managerModel":["x"]}\n' > "$T/proj/.autocoder.json"
case "$(args "$T/proj" worker)$(args "$T/proj" manager)" in *--model*) fail "non-string config value used" ;; *) pass "a non-string config value is ignored" ;; esac
printf 'not json' > "$T/proj/.autocoder.json"
case "$(args "$T/proj" worker)" in *--model*) fail "malformed config used" ;; *) pass "malformed config is ignored" ;; esac
printf '{"workerModel":"bad model;x"}\n' > "$T/proj/.autocoder.json"
case "$(args "$T/proj" worker 2>/dev/null)" in *--model*) fail "unsafe config value passed" ;; *) pass "an unsafe config value is refused like an env one" ;; esac

# Launcher scripts: the headless worker loop and the herdr restart path.
printf '{"workerModel":"cfg-worker"}\n' > "$T/proj/.autocoder.json"
git -C "$T/proj" add -A; git -C "$T/proj" -c user.email=t@e -c user.name=T commit -q -m init
git -C "$T/proj" worktree add -q -b wt-1 "$T/proj-wt-1"
mkdir -p "$T/loopbin"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$CLAUDE_LOG"\nexit 0\n' > "$T/loopbin/claude"; chmod +x "$T/loopbin/claude"
: > "$T/claude.log"
(cd "$T/proj-wt-1" && "${CLEAN[@]}" PATH="$T/loopbin:$PATH" CLAUDE_LOG="$T/claude.log" AUTOCODER_STREAM=0 \
  AUTOCODER_LOG_DIR="$T/logs" timeout 5 bash "$SCRIPTS/claude-worker-loop.sh" --sleep 0 --issue 1 --max-iterations 1 >/dev/null 2>&1)
case "$(head -1 "$T/claude.log")" in *"--model cfg-worker"*) pass "claude-worker-loop launches with the configured model" ;; *) fail "loop: $(head -1 "$T/claude.log")" ;; esac

mkdir -p "$T/bin" "$T/proj/.autocoder/swarm"
cat > "$T/bin/herdr" <<'H'
#!/bin/bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$1 $2" in
  "workspace list")   echo '{"result":{"workspaces":[]}}' ;;
  "workspace create") echo '{"result":{"root_pane":{"pane_id":"w9:p1"}}}' ;;
  "agent start")      echo '{"result":{"agent":{"pane_id":"w9:p1"}}}' ;;
  "pane read")        echo "❯ " ;;
  *) exit 0 ;;
esac
H
printf '#!/bin/bash\nexit 1\n' > "$T/bin/tmux"; cp "$T/bin/tmux" "$T/bin/cmux"; chmod +x "$T/bin/"*
printf '{"workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' "$T/proj-wt-1" > "$T/proj/.autocoder/swarm/claude-proj.json"
: > "$T/herdr.log"
# These launches name their agent. Keep it whatever this machine is logged in to: the prelude hides the real
# logins, so the launcher would otherwise start on another agent that can run (#741).
export AUTOCODER_STRICT_AGENT=1
(cd "$T/proj-wt-1" && "${CLEAN[@]}" -u HERDR_PANE_ID PATH="$T/bin:$PATH" HERDR_LOG="$T/herdr.log" AUTOCODER_MUX_SUBMIT_DELAY=0 \
  AUTOCODER_HERDR_PROBE_SECONDS=2 AUTOCODER_MUX_TIMEOUT_SECONDS=3 AUTOCODER_AGENT_READY_TIMEOUT=1 \
  bash "$SCRIPTS/restart-worker.sh" --worktree "$T/proj-wt-1" --mux herdr --agent claude >/dev/null 2>&1)
case "$(grep '^agent start' "$T/herdr.log")" in *"--model cfg-worker") pass "restart-worker launches with the configured model" ;; *) fail "restart: $(grep '^agent start' "$T/herdr.log")" ;; esac

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
