#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_codex_issue_dir_launch.sh — `start-parallel --agent codex --issue-dir DIR` lets the
# manager and the workers write DIR (#652). The manager's launch line used to be built before the
# issue source was known, so its sandbox refused every comment and label.
#
# Not --paused: that never starts the manager. Runs the real launcher against a private tmux server with a stub codex that records its argv.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
command -v tmux >/dev/null 2>&1 || { echo "SKIP: tmux not available"; exit 0; }

# Private tmux server, never the developer's: unset TMUX, kill only our socket.
T=$(cd "$(mktemp -d /tmp/cidl.XXXXXX)" && pwd -P)
export TMUX_TMPDIR="$T/s"
unset TMUX ISSUE_SOURCE ISSUE_DIR_PATH AUTOCODER_CODEX_ISSUE_DIR
mkdir -p "$TMUX_TMPDIR" "$T/bin" "$T/calls" "$T/proj" "$T/shared issues"
cleanup() {
  case "$(tmux display-message -p '#{socket_path}' 2>/dev/null)" in "$T"/*) tmux kill-server 2>/dev/null ;; esac
  rm -rf "$T" "/tmp/codex-goals-probe-codex-cli-stub.$$"   # the probe caches per version
}
trap cleanup EXIT
cat > "$T/bin/codex" <<STUB
#!/bin/bash
case "\$*" in
  --version) echo "codex-cli stub.$$"; exit 0 ;;
  "features list") echo "goals  stable  true"; exit 0 ;;
esac
f=\$(mktemp "$T/calls/tmp.XXXXXX"); { pwd; printf '[%s]' "\$@"; } > "\$f"; mv "\$f" "$T/calls/call.\$\$"
exec sleep 600
STUB
chmod +x "$T/bin/codex"
export AUTOCODER_QUOTA_AUTH_CODEX='exit 0' XDG_CACHE_HOME="$T/cache"
# The panes must find the stub, never an installed codex: PATH is set before the server
# starts, and the pane shell reads no startup file that could change it.
export PATH="$T/bin:$PATH"
printf 'set -g default-command "exec bash --noprofile --norc"\n' > "$T/tmux.conf"
tmux -f "$T/tmux.conf" new-session -d -s keepalive
git -C "$T/proj" init -q -b main . && git -C "$T/proj" commit -q --allow-empty -m init

OUT=$(cd "$T/proj" && AUTOCODER_MANAGER_PID_WAIT=1 \
  bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent codex \
    --issue-source file --issue-dir "$T/shared issues" 2>&1 </dev/null) || true

argv_in() {  # argv_in <dir>: the argv of the codex started there, once there is one
  local n=0 f
  while [ "$n" -le 40 ]; do
    for f in "$T"/calls/call.*; do
      [ -f "$f" ] && [ "$(head -1 "$f")" = "$1" ] && { sed -n 2p "$f"; return 0; }
    done
    n=$((n + 1)); sleep 0.25
  done
}
for who in "manager:$T/proj" "worker:$T/proj-wt-1"; do
  got=$(argv_in "${who#*:}")
  case "$got" in
    *"[--add-dir][$T/shared issues]"*) ok "the ${who%%:*} may write the --issue-dir directory" ;;
    *) bad "the ${who%%:*} was started with '${got:-nothing}': $(tail -5 <<< "$OUT")" ;;
  esac
done
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
