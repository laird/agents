#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_restart_worker_manifest.sh: restart-worker.sh restarts only a worker
# its swarm manifest lists (#537). Pointed at any other worktree (a monitoring
# session's, a person's checkout) it exits 2 with a clear message and touches no
# pane: no respawn, no new workspace, no agent launch, no fix loop.
# Fake tmux and herdr record every call; nothing touches a real multiplexer.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
mkdir -p "$T/bin"
cat > "$T/bin/herdr" <<'EOF'
#!/bin/bash
printf 'herdr %s\n' "$*" >> "$MUX_LOG"
[ -z "${HERDR_DOWN:-}" ] || exit 1
case "$1 $2" in
  "workspace list")   echo '{"result":{"workspaces":[]}}' ;;
  "workspace create") echo '{"result":{"root_pane":{"pane_id":"w9:p1"}}}' ;;
  "agent start")      echo '{"result":{"agent":{"pane_id":"w9:p1"}}}' ;;
  "pane read")        echo "❯ " ;;
  *) exit 0 ;;
esac
EOF
cat > "$T/bin/tmux" <<'EOF'
#!/bin/bash
printf 'tmux %s\n' "$*" >> "$MUX_LOG"
[ -n "${TMUX_PANE_GONE:-}" ] && [ "$1" = respawn-pane ] && { echo "can't find pane" >&2; exit 1; }
exit 0
EOF
printf '#!/bin/bash\nexit 1\n' > "$T/bin/cmux"
chmod +x "$T/bin/"*

git init -q "$T/proj"
git -C "$T/proj" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
git -C "$T/proj" worktree add -q -b wt-1 "$T/proj-wt-1"
git -C "$T/proj" worktree add -q -b status "$T/proj-status"
ln -s "$T/proj-wt-1" "$T/link-wt-1"
SWARM="$T/proj/.autocoder/swarm"

# restart <worktree> [args...]: run restart-worker.sh from the project; sets RC, OUT and CALLS.
restart() {
  local wt="$1"; shift
  : > "$T/mux.log"
  OUT=$(cd "$T/proj" && env -u HERDR_PANE_ID -u TMUX PATH="$T/bin:$PATH" MUX_LOG="$T/mux.log" \
    AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_HERDR_PROBE_SECONDS=2 AUTOCODER_MUX_TIMEOUT_SECONDS=3 \
    AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_STRICT_AGENT=1 \
    bash "$SCRIPTS/restart-worker.sh" --worktree "$wt" --agent claude "$@" 2>&1 </dev/null)
  RC=$?
  CALLS=$(grep -vE '^(herdr (status|server|--version|version)|tmux (-V|has-session|display-message))' "$T/mux.log" || true)
}
refused() {  # refused <label>: exit 2, the message, and no multiplexer action
  [ "$RC" -eq 2 ] && pass "$1: exits 2" || fail "$1: exit $RC, want 2: $OUT"
  case "$OUT" in
    *"is not a worker in the swarm manifest; nothing restarted."*) pass "$1: says it is not a manifest worker" ;;
    *) fail "$1: no refusal message: $OUT" ;;
  esac
  [ -z "$CALLS" ] && pass "$1: touches no pane" || fail "$1: multiplexer was driven: $CALLS"
}

# ── 1. No manifest at all ────────────────────────────────────────────────────
restart "$T/proj-status" --mux herdr
refused "no manifest"

# ── 2. A manifest that does not list the worktree ────────────────────────────
mkdir -p "$SWARM"
printf '{"workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' "$T/proj-wt-1" > "$SWARM/claude-proj.json"
restart "$T/proj-status" --mux herdr
refused "worktree not in the manifest (herdr)"
restart "$T/proj-status" --mux tmux --pane %7
refused "worktree not in the manifest (tmux --pane)"
restart "$T/proj-status" --mux herdr --session claude-proj
refused "worktree not in the named swarm's manifest"
case "$OUT" in *"pane %7"*) fail "message names a pane that was not passed" ;; *) pass "message names only what was passed" ;; esac

# The main checkout (the manager's) is not a worker either.
restart "$T/proj" --mux herdr
refused "the manager's checkout"

# A malformed manifest lists nobody.
printf 'not json' > "$SWARM/broken.json"
restart "$T/proj-status" --mux herdr
refused "next to a malformed manifest"
rm -f "$SWARM/broken.json"

# ── 3. A listed worker is restarted ──────────────────────────────────────────
restart "$T/proj-wt-1" --mux herdr
[ "$RC" -eq 0 ] && pass "a manifest worker is restarted" || fail "worker restart exit $RC: $OUT"
grep -q '^herdr workspace create --cwd '"$T/proj-wt-1" "$T/mux.log" \
  && pass "the worker's workspace is reopened in its worktree" || fail "no workspace create: $CALLS"

# The worker's state is read from the manifest: a paused worker gets no loop command.
printf '{"workers":[{"number":1,"worktree":"%s","state":"paused"}]}\n' "$T/proj-wt-1" > "$SWARM/claude-proj.json"
restart "$T/proj-wt-1" --mux herdr
case "$RC|$OUT" in
  0\|*"Paused worker relaunched; WORKER_CMD was not sent."*) pass "a paused worker's state is read from the manifest" ;;
  *) fail "paused worker: exit $RC: $OUT" ;;
esac
printf '{"workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' "$T/proj-wt-1" > "$SWARM/claude-proj.json"

# Through a symlink to its worktree, the worker is still found.
restart "$T/link-wt-1" --mux herdr
[ "$RC" -eq 0 ] && pass "a symlinked path to a worker's worktree matches" || fail "symlinked worker exit $RC: $OUT"

# From a cwd outside the project, the worktree's own project and manifest are read.
: > "$T/mux.log"
(cd "$T" && env -u HERDR_PANE_ID -u TMUX PATH="$T/bin:$PATH" MUX_LOG="$T/mux.log" \
  AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_HERDR_PROBE_SECONDS=2 AUTOCODER_MUX_TIMEOUT_SECONDS=3 \
  AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_STRICT_AGENT=1 \
  bash "$SCRIPTS/restart-worker.sh" --worktree "$T/proj-wt-1" --agent claude --mux herdr >"$T/out" 2>&1 </dev/null) \
  && pass "run from outside the project, a worker is still found" \
  || fail "run from outside the project: $(cat "$T/out")"

# Under a swarm whose session is not <agent>-<project>, found without --session.
mv "$SWARM/claude-proj.json" "$SWARM/night-shift.json"
restart "$T/proj-wt-1" --mux herdr
[ "$RC" -eq 0 ] && pass "a worker of another swarm in the project is found without --session" \
  || fail "worker in night-shift.json exit $RC: $OUT"
# ...but --session names one swarm, and only its manifest counts.
printf '{"workers":[]}\n' > "$SWARM/day-shift.json"
restart "$T/proj-wt-1" --mux herdr --session day-shift
refused "a worker of a different swarm than --session names"

# ── 4. --prompt for a shell-loop worker (claude under tmux): exit 3, no pane touched (#696) ──
restart "$T/proj-wt-1" --mux tmux --pane %7 --prompt "/autocoder:fix 1"
[ "$RC" -eq 3 ] && pass "--prompt for a shell-loop worker exits 3" || fail "shell-loop --prompt: exit $RC, want 3: $OUT"
case "$OUT" in *"--prompt is only for an interactive agent"*) pass "--prompt refusal says why" ;; *) fail "no --prompt refusal message: $OUT" ;; esac
[ -z "$CALLS" ] && pass "--prompt refusal touches no pane" || fail "--prompt refusal drove the multiplexer: $CALLS"

# ── 5. The status line is installed only once the pane is found or opened (#721) ──
export CLAUDE_CONFIG_DIR="$T/claude-config"
for mux in tmux cmux herdr; do
  HERDR_DOWN=1 restart "$T/proj-wt-1" --mux "$mux"
  [ "$RC" -eq 1 ] && pass "$mux: no pane to restart exits 1" || fail "$mux: exit $RC, want 1: $OUT"
  [ ! -e "$CLAUDE_CONFIG_DIR" ] && pass "$mux: a refused restart writes nothing to the Claude config" \
    || fail "$mux: refused restart wrote: $(ls -A "$CLAUDE_CONFIG_DIR" | paste -sd' ' -)"
  rm -rf "$CLAUDE_CONFIG_DIR"
done
TMUX_PANE_GONE=1 restart "$T/proj-wt-1" --mux tmux --pane %999
[ "$RC" -ne 0 ] && [ ! -e "$CLAUDE_CONFIG_DIR" ] && grep -q '^tmux respawn-pane' "$T/mux.log" \
  && pass "tmux: a --pane that is gone writes nothing to the Claude config" || fail "gone --pane: exit $RC: $OUT"
rm -rf "$CLAUDE_CONFIG_DIR"
restart "$T/proj-wt-1" --mux herdr
[ "$RC" -eq 0 ] && [ -f "$CLAUDE_CONFIG_DIR/autocoder-statusline.sh" ] \
  && pass "an accepted restart installs the status line" || fail "no status line after a restart (exit $RC): $OUT"

# ── 6. In a repository with no commits the integration branch is one name (#731) ──
# git prints HEAD and fails there; the fallback must replace that, not add to it.
git init -q "$T/unborn"; mkdir -p "$T/unborn/.autocoder/swarm"
printf '{"workers":[{"number":1,"worktree":"%s","state":"started"}]}\n' "$T/unborn" > "$T/unborn/.autocoder/swarm/claude-unborn.json"
restart "$T/unborn" --mux herdr
[ "$RC" -eq 0 ] && grep -Fq "export CLAUDE_CODE_INTEGRATION_BRANCH='main'" "$T/mux.log" \
  && pass "no commits: the worker's integration branch is one name" \
  || fail "no commits: exit $RC: $(grep -A1 INTEGRATION_BRANCH "$T/mux.log"): $OUT"

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
