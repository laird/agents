#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_mux_tmux_semicolon.sh — tmux senders deliver a trailing `;` or
# `\;` exactly, on a REAL private tmux server (#751).
#
# tmux's own command-line parser treats an unescaped trailing `;` in a
# send-keys argument as ending that command: with nothing after it the
# text is silently dropped (send_tmux_text_enter), and with `C-m` appended
# in the same call (send_tmux_command) tmux fails with
# "unknown command: C-m" and the line is never submitted. mux_tmux_text()
# escapes a trailing `;` as `\;` so tmux emits it literally instead.
#
# Runs against a real tmux on a private server (-L), never the user's.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d)
SOCK="autocoder-test-semicolon-$$"
trap 'PATH="$TMP/realbin:$PATH" tmux -L "$SOCK" kill-server 2>/dev/null; rm -rf "$TMP"' EXIT

ok()   { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { [ "$2" = "$3" ] && ok "$1" || bad "$1 — want '$3', got '$2'"; }

if ! command -v tmux >/dev/null 2>&1; then
  echo "SKIP: tmux not installed; real-pane checks not run"
  echo "0 passed / 0 failed / 0 total"
  exit 0
fi

mkdir -p "$TMP/realbin"
printf '#!/bin/bash\nexec %q -L %q "$@"\n' "$(command -v tmux)" "$SOCK" > "$TMP/realbin/tmux"
chmod +x "$TMP/realbin/tmux"

# A fake agent: reads one line from its pane and records it verbatim.
cat > "$TMP/agent.sh" <<'EOF'
#!/bin/bash
IFS= read -r line
printf '%s' "$line" > "$1"
sleep 30
EOF
chmod +x "$TMP/agent.sh"

n=0
spawn_pane() {
  n=$((n + 1))
  local got="$TMP/got.$n"
  rm -f "$got"
  PATH="$TMP/realbin:$PATH" tmux new-session -d -s "sess$n" -x 80 -y 10 \
    "bash $TMP/agent.sh $got"
  sleep 0.3
  GOT_FILE="$got"
  TARGET=$(PATH="$TMP/realbin:$PATH" tmux display-message -p -t "sess$n" '#{pane_id}')
}

for lib in plugins/autocoder/scripts/mux-send-lib.sh .agent/scripts/mux-send-lib.sh; do
  f="$ROOT/$lib"
  [ -f "$f" ] || { bad "$lib exists"; continue; }
  ok "$lib exists"

  for text in 'x' 'x;' 'x\;'; do
    # send_tmux_text_enter: text, then a separate Enter.
    spawn_pane
    PATH="$TMP/realbin:$PATH" AUTOCODER_MUX_SUBMIT_DELAY=0.2 \
      bash -c "source '$f'; send_tmux_text_enter '$TARGET' \"\$1\"" _ "$text"
    sleep 0.3
    check "$lib: send_tmux_text_enter delivers '$text' verbatim" "$(cat "$GOT_FILE" 2>/dev/null)" "$text"

    # send_tmux_command: text and C-m in one call.
    spawn_pane
    rc=0
    PATH="$TMP/realbin:$PATH" bash -c "source '$f'; send_tmux_command '$TARGET' \"\$1\"" _ "$text" || rc=$?
    sleep 0.3
    check "$lib: send_tmux_command rc=0 for '$text'" "$rc" "0"
    check "$lib: send_tmux_command delivers '$text' verbatim" "$(cat "$GOT_FILE" 2>/dev/null)" "$text"

    # send_agent_prompt (the direct send-keys call at mux-send-lib.sh:352 in
    # the issue's numbering): text, then a separate Enter, with no dialog shown.
    spawn_pane
    PATH="$TMP/realbin:$PATH" AUTOCODER_MUX_SUBMIT_DELAY=0.2 \
      bash -c "source '$f'; send_agent_prompt tmux '$TARGET' \"\$1\"" _ "$text"
    sleep 0.3
    check "$lib: send_agent_prompt delivers '$text' verbatim" "$(cat "$GOT_FILE" 2>/dev/null)" "$text"
  done
done

TOTAL=$((PASS + FAIL))
echo "$PASS passed / $FAIL failed / $TOTAL total"
[ "$FAIL" -eq 0 ]
