#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_swarm_session_hash.sh — pins #754: a checkout whose directory name
# contains tmux format syntax (#{...}, #(...)) must not have it expanded, or run,
# when a swarm starts. tmux's own command-line parser expands a #(...) format in
# a `new-session -s <name>` argument as a shell command, and truncates the name at
# the first # either way, so a directory named e.g. `p#(echo pwned > x)` ran that
# command and started a session misnamed `gemini-p`.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: expected '$3', got '$2'"; }
finish() { echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"; [ "$FAIL" -eq 0 ]; exit; }

# ── the helper ──────────────────────────────────────────────────────────────
source "$SCRIPTS/swarm-manifest-lib.sh"
is "a plain name is unchanged"               "$(swarm_session_name claude proj)"           "claude-proj"
is "a mid-name # becomes _"                  "$(swarm_session_name claude 'p#(echo hi)')"  "claude-p_(echo hi)"
is "#{...} also becomes _"                   "$(swarm_session_name claude 'p#{window_id}')" "claude-p_{window_id}"
is "every # becomes _"                       "$(swarm_session_name claude 'a#b#c')"        "claude-a_b_c"
is "a typed name gets the same rule"         "$(swarm_session_safe 'gemini-p#(echo hi)')"  "gemini-p_(echo hi)"
is "# and a trailing ; both get neutralized" "$(swarm_session_name claude 'p#;')"          "claude-p__"

if ! command -v tmux >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
  echo "SKIP: tmux/git not available for the launch check"; finish
fi

# ── real launch: the directory name's #(...) must not run ──────────────────
T=$(mktemp -d /tmp/ssh.XXXXXX)
export TMUX_TMPDIR="$T/s"
unset TMUX HERDR_PANE_ID ISSUE_SOURCE ISSUE_DIR_PATH
mkdir -p "$TMUX_TMPDIR" "$T/bin" "$T/ran"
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
cat > "$T/bin/gemini" <<STUB
#!/bin/bash
printf '%s\n' "\$PWD" > "$T/ran/\$\$"
exec sleep 600
STUB
chmod +x "$T/bin/gemini"
export PATH="$T/bin:$PATH" AUTOCODER_QUOTA_AUTH_GEMINI='exit 0'
export AUTOCODER_MUX_SUBMIT_DELAY=0 AUTOCODER_AGENT_READY_TIMEOUT=1 AUTOCODER_MANAGER_PID_WAIT=0

# A directory name is a single path component and cannot itself contain "/",
# so the canary token embedded in it must be a bare relative name. tmux's
# server forks from the launching shell's cwd (here, $P), so a RUN format
# command would write the canary inside $P itself (matching how the issue's
# own repro observed it).
CANARY_NAME="754canary"
project() {  # project <dir>: a file-backend repo there
  mkdir -p "$1"
  git -C "$1" init -q -b main
  git -C "$1" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  printf '{"issueSource":"file","issueDir":"%s"}' "$T/issues" > "$1/.autocoder.json"
}
session() { tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -qxF -- "$1"; }
agent_in() {
  local n=0
  while [ "$n" -le 60 ]; do
    grep -qxF -- "$1" "$T"/ran/* 2>/dev/null && return 0
    n=$((n + 1)); sleep 0.25
  done
  return 1
}

P="$T/p#(echo ran > $CANARY_NAME)"
project "$P"
( cd "$P" && timeout 120 bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini --no-worktrees --no-attach \
  </dev/null > "$T/start.out" 2>&1 )

[ -f "$P/$CANARY_NAME" ] && bad "the embedded command ran: $(cat "$P/$CANARY_NAME")" \
  || ok "the directory name's embedded command did not run"
session "gemini-p_(echo ran > $CANARY_NAME)" && ok "the swarm starts under the sanitized name" \
  || bad "no session with the sanitized name: $(tail -5 "$T/start.out")"
agent_in "$P" && ok "the agent runs in the # directory" || bad "no agent started in $P: $(cat "$T"/ran/* 2>/dev/null)"

# ── ctl resume on a manifest written before this fix ────────────────────────
# `autocoder-ctl.sh resume`'s session picker (_ctls_pick in ctl-swarm.sh) reads
# the session name from the manifest's own FILE NAME, bypassing
# swarm_session_name entirely. A manifest a pre-#754 build wrote still carries
# a raw # in that file name, and `tmux new-session -s` on it would re-run the
# embedded command on every resume (review of #754).
RESUME_CANARY="resume-canary"
RP="$T/resume-dir"
mkdir -p "$RP/.autocoder/swarm"
MF_NAME="claude-p#(echo ran > $RESUME_CANARY).json"
printf '{"version":1,"session":"claude-p#(echo ran > %s)","agent":"claude","mux":"tmux"}' "$RESUME_CANARY" \
  > "$RP/.autocoder/swarm/$MF_NAME"
(
  cd "$RP"
  source "$SCRIPTS/ctl-swarm.sh"
  _S_ROOT="$RP"
  _ctls_pick ""
  [ "$_S_SESSION" = "claude-p_(echo ran > $RESUME_CANARY)" ]
) && ok "_ctls_pick sanitizes a pre-fix manifest's file name" \
  || bad "_ctls_pick did not sanitize the stale manifest name"
(
  cd "$RP"
  source "$SCRIPTS/ctl-swarm.sh"
  _S_ROOT="$RP"
  _ctls_pick ""
  tmux new-session -d -s "$_S_SESSION" -c "$RP" 2>&1
)
sleep 0.5
[ -f "$RP/$RESUME_CANARY" ] && bad "resuming a stale manifest ran the embedded command: $(cat "$RP/$RESUME_CANARY")" \
  || ok "resuming a stale manifest does not run the embedded command"
session "claude-p_(echo ran > $RESUME_CANARY)" && ok "the resumed session has the sanitized name" \
  || bad "no resumed session with the sanitized name"

finish
