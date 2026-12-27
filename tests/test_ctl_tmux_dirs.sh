#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_ctl_tmux_dirs.sh — pins #753: autocoder-ctl stop and resume open tmux panes
# in the checkout itself when its name means something to tmux. A ; that ends a
# `-c <dir>` argument is dropped, so `proj;` opened its sibling `proj`; `#{...}` is
# expanded and `#(...)` is run as a command.
#
# Real panes on a private tmux server. The agent, the issue lookup and the sentinel are
# stubs passed through the AUTOCODER_CTL_* hooks.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTL="$ROOT/plugins/autocoder/scripts/autocoder-ctl.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: expected '$3', got '$2'"; }
finish() { echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"; [ "$FAIL" -eq 0 ]; exit; }

for c in tmux git jq; do command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c not available"; finish; }; done

# Private tmux server, never the developer's: unset TMUX, kill only our socket.
T=$(mktemp -d /tmp/ctd.XXXXXX) || exit 1; T=$(cd "$T" && pwd -P)
export TMUX_TMPDIR="$T/s" CANARY="$T/canary" OUT_DIR="$T/out"
unset TMUX HERDR_PANE_ID ISSUE_SOURCE ISSUE_DIR_PATH AUTOCODER_CTL_PROJECT_ROOT
mkdir -p "$TMUX_TMPDIR" "$T/bin" "$OUT_DIR"
cleanup() {
  local sock
  sock=$(tmux display-message -p '#{socket_path}' 2>/dev/null || true)
  case "$sock" in
    "$T"/*) tmux kill-server 2>/dev/null ;;
    "")     : ;;
    *)      echo "WARNING: refusing 'tmux kill-server' — socket '$sock' is outside $T" >&2 ;;
  esac
  rm -rf "$T"
}
trap cleanup EXIT
tmux new-session -d -s keepalive

# The pane's directory once its shell is up: "<want>", or what it still is after 5s.
pane_dir() {  # <pane> <want>
  local n=0 d=""
  while [ "$n" -lt 20 ]; do
    d=$(tmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null)
    [ "$d" = "$2" ] && break
    n=$((n + 1)); sleep 0.25
  done
  printf '%s\n' "$d"
}
export -f pane_dir

# The issue lookup runs while resume's placeholder window is open: record its directory.
cat > "$T/bin/issues" <<'SH'
#!/bin/bash
pane_dir "=$SESSION:resume" "$CHECKOUT" > "$OUT_DIR/placeholder"
printf '%s\tmain\t-\tnone\t/autocoder:fix-loop\n' "$WT"
SH
# restart-worker.sh: record the directory of the pane it was handed.
cat > "$T/bin/restart" <<'SH'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = --pane ] && pane=$2; shift; done
pane_dir "$pane" "$WT" > "$OUT_DIR/worker"
echo "✅ Worker restarted in tmux pane $pane (worktree: $WT)"
SH
printf '#!/bin/bash\nexit 0\n' > "$T/bin/noop"
chmod +x "$T"/bin/*
export AUTOCODER_CTL_RESTART_CMD="$T/bin/restart" AUTOCODER_CTL_RESUME_ISSUES_CMD="$T/bin/issues" \
       AUTOCODER_CTL_RESUME_SENTINEL_CMD="$T/bin/noop" AUTOCODER_CTL_RESUME_DISPATCH_CMD="$T/bin/noop" \
       AUTOCODER_CTL_PROMPT_WAIT=0

source "$ROOT/plugins/autocoder/scripts/mux-send-lib.sh"
is "a plain path is unchanged"        "$(tmux_dir_arg '/a b/c;d')" '/a b/c;d'
is "a backslash before the ; is kept" "$(tmux_dir_arg '/a\;')"     '/a\\;'

# Every mix of # and what may follow it, in one real window each.
while IFS= read -r name; do
  mkdir -p "$T/mix/$name"
  P=$(tmux new-window -d -P -F '#{pane_id}' -t keepalive: -c "$(tmux_dir_arg "$T/mix/$name")")
  is "tmux opens '$name'" "$(pane_dir "$P" "$T/mix/$name")" "$T/mix/$name"
  tmux kill-pane -t "$P"
done <<'NAMES'
a#[b
###[x
#[#{pid}
#{pid}#[b
#[fg=red]x;
#[#(echo ran > $CANARY)]
[x]#
#S#H%H
NAMES

mkdir -p "$T/proj" "$T/wt/proj"   # the siblings `proj;` used to open in
i=0
for name in 'plain' 'proj;' 'a#{pid}' 'a##b' 'a##[b#{pid}[' '#(echo ran > $CANARY)'; do
  i=$((i + 1)); export SESSION="claude-t$i" CHECKOUT="$T/$name" WT="$T/wt/$name"
  git init -q -b main "$CHECKOUT"
  git -C "$CHECKOUT" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  git -C "$CHECKOUT" worktree add -q --detach "$WT"
  mkdir -p "$CHECKOUT/.autocoder/swarm"
  MF="$CHECKOUT/.autocoder/swarm/$SESSION.json"

  # A plain shell, as in a real swarm: respawn-pane would rerun a start command.
  tmux new-session -d -s "$SESSION"
  PANE=$(tmux list-panes -t "=$SESSION:" -F '#{pane_id}')
  tmux send-keys -t "$PANE" "cd $(pane_single_quote "$WT")" Enter
  [ "$(pane_dir "$PANE" "$WT")" = "$WT" ] || bad "setup: the pane is not in '$WT'"
  jq -n --arg s "$SESSION" --arg r "$CHECKOUT" --arg w "$WT" --arg p "$PANE" \
    '{session: $s, projectRoot: $r, agent: "claude", mux: "tmux", state: "running",
      workers: [{number: 1, worktree: $w, tmuxTarget: $p, state: "started"}], manager: null}' > "$MF"

  OUT=$(cd "$CHECKOUT" && "$CTL" stop "$WT" 2>&1)
  is "stop leaves a shell in '$name'" "$(pane_dir "$PANE" "$WT")" "$WT"
  jq -e .ok <<<"$OUT" >/dev/null 2>&1 || bad "stop in '$name': $OUT"

  tmux kill-session -t "=$SESSION"
  jq '.state = "stopped"' "$MF" > "$T/mf" && mv "$T/mf" "$MF"
  rm -f "$OUT_DIR"/*
  OUT=$("$CTL" resume --repo "$CHECKOUT" 2>&1)
  is "resume opens its session in '$name'" "$(cat "$OUT_DIR/placeholder" 2>&1)" "$CHECKOUT"
  is "resume opens the worker's window in '$name'" "$(cat "$OUT_DIR/worker" 2>&1)" "$WT"
done
[ ! -e "$CANARY" ] && ok "a directory name is never run as a command" || bad "tmux ran the directory's name"
finish
