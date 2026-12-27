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

# ── swarm_session_name's project-root preference (review of #754, same
# approach #752 took for . and :) ───────────────────────────────────────────
# cmux and herdr never had tmux's parsing limits, so an existing swarm recorded
# under the raw (unsafe) name keeps it — freshly computing the safe name must
# not strand it under a name no caller looks for anymore. Kept ONLY when the
# caller's own mux (4th arg) matches the old manifest's: a fresh *tmux* launch
# must always get the safe name, even when an unrelated cmux/herdr manifest
# happens to already sit under the raw one — else it would both run the
# embedded command on `new-session -s` AND write its manifest over that
# unrelated swarm's (same raw file name), corrupting it (second review of
# #754). An empty/omitted mux (caller doesn't know its own yet) is treated
# the same as a mismatch: safe, never raw.
SSNROOT=$(mktemp -d "${TMPDIR:-/tmp}/ssn-root.XXXXXX")
mkdir -p "$SSNROOT/.autocoder/swarm"
printf '{"mux":"cmux"}'  > "$SSNROOT/.autocoder/swarm/claude-p#(x).json"
is "an old cmux manifest keeps its raw name for a cmux caller" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT" cmux)" "claude-p#(x)"
is "...but not for a tmux caller (would collide and inject)" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT" tmux)" "claude-p_(x)"
is "...nor when the caller's mux is not yet known" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT")" "claude-p_(x)"
rm -f "$SSNROOT/.autocoder/swarm"/*.json
printf '{"mux":"herdr"}' > "$SSNROOT/.autocoder/swarm/claude-p#(x).json"
is "an old herdr manifest keeps its raw name for a herdr caller" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT" herdr)" "claude-p#(x)"
is "...but not for a cmux caller (different mux, no match)" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT" cmux)" "claude-p_(x)"
rm -f "$SSNROOT/.autocoder/swarm"/*.json
printf '{"mux":"tmux"}'  > "$SSNROOT/.autocoder/swarm/claude-p#(x).json"
is "an old tmux manifest never keeps it, even for a tmux caller" \
  "$(swarm_session_name claude 'p#(x)' "$SSNROOT" tmux)" "claude-p_(x)"
rm -f "$SSNROOT/.autocoder/swarm"/*.json
is "no existing manifest: the safe name"        "$(swarm_session_name claude 'p#(x)' "$SSNROOT" tmux)" "claude-p_(x)"
printf '{"mux":"cmux"}'  > "$SSNROOT/.autocoder/swarm/claude-p_(x).json"
is "a manifest already under the safe name wins" "$(swarm_session_name claude 'p#(x)' "$SSNROOT" cmux)" "claude-p_(x)"
rm -rf "$SSNROOT"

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

# ── a tmux launch beside an unrelated old herdr manifest at the same raw
# name (second review of #754) ──────────────────────────────────────────────
# start-parallel-agents.sh computes SESSION_NAME through swarm_session_name,
# which keeps an old cmux/herdr manifest's raw name — but only for a caller
# whose own mux matches it. Without that check, a fresh tmux launch here would
# get the raw name back (an unrelated herdr manifest already owns it), both
# running the embedded command on `new-session -s` and overwriting that
# herdr manifest with this tmux launch's own (same raw file name).
CANARY2="754canary2"
P2="$T/q#(echo ran > $CANARY2)"
project "$P2"
HERDR_MF="$P2/.autocoder/swarm/gemini-q#(echo ran > $CANARY2).json"
mkdir -p "$(dirname "$HERDR_MF")"
HERDR_CONTENT='{"version":1,"session":"unrelated-herdr-swarm","agent":"gemini","mux":"herdr","workers":[]}'
printf '%s' "$HERDR_CONTENT" > "$HERDR_MF"
( cd "$P2" && timeout 120 bash "$SCRIPTS/start-parallel-agents.sh" 1 --mux tmux --agent gemini --no-worktrees --no-attach \
  </dev/null > "$T/start2.out" 2>&1 )

[ -f "$P2/$CANARY2" ] && bad "the embedded command ran (unrelated-herdr-manifest case): $(cat "$P2/$CANARY2")" \
  || ok "a tmux launch beside an unrelated old herdr manifest does not run the embedded command"
session "gemini-q_(echo ran > $CANARY2)" && ok "...and starts under the sanitized name anyway" \
  || bad "no session with the sanitized name: $(tail -5 "$T/start2.out")"
[ "$(cat "$HERDR_MF" 2>/dev/null)" = "$HERDR_CONTENT" ] && ok "...and the unrelated herdr manifest is left untouched" \
  || bad "the herdr manifest was overwritten: $(cat "$HERDR_MF" 2>/dev/null)"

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
RAW_SESSION="claude-p#(echo ran > $RESUME_CANARY)"
SAFE_SESSION="claude-p_(echo ran > $RESUME_CANARY)"
printf '{"version":1,"session":"%s","agent":"claude","mux":"tmux"}' "$RAW_SESSION" \
  > "$RP/.autocoder/swarm/$MF_NAME"
(
  cd "$RP"
  source "$SCRIPTS/ctl-swarm.sh"
  _S_ROOT="$RP"
  _ctls_pick ""
  # _S_SESSION is the manifest's own key: restart-worker.sh and remove-worker.sh
  # look a swarm up by this same name (--session), so it must stay exactly what
  # the manifest's file name is, never pass through swarm_session_safe (review
  # of #754: sanitizing it here broke those lookups for a stale manifest).
  [ "$_S_SESSION" = "$RAW_SESSION" ]
) && ok "_ctls_pick keeps the manifest's own (unsanitized) key" \
  || bad "_ctls_pick changed the manifest's key"
(
  cd "$RP"
  source "$SCRIPTS/ctl-swarm.sh"
  _S_ROOT="$RP"
  _ctls_pick ""
  # ctl-resume.sh computes this same tmux-only value right where it calls tmux
  # (ctl_verb_resume); only a literal tmux call ever sees the safe form.
  tmux new-session -d -s "$(swarm_session_safe "$_S_SESSION")" -c "$RP" 2>&1
)
sleep 0.5
[ -f "$RP/$RESUME_CANARY" ] && bad "resuming a stale manifest ran the embedded command: $(cat "$RP/$RESUME_CANARY")" \
  || ok "resuming a stale manifest does not run the embedded command"
session "$SAFE_SESSION" && ok "the resumed session has the sanitized name" \
  || bad "no resumed session with the sanitized name"

# ── a real ctl resume, end to end, on that same stale manifest ──────────────
# Exercises the actual fixed code path in ctl-resume.sh (ctl_verb_resume),
# not a hand-rolled substitute: the manifest needs no workers and no manager
# alive to reach the point that creates the placeholder tmux session.
tmux kill-session -t "$SAFE_SESSION" 2>/dev/null || true
printf '{"version":1,"session":"%s","agent":"claude","mux":"tmux","workers":[]}' "$RAW_SESSION" \
  > "$RP/.autocoder/swarm/$MF_NAME"
(
  cd "$RP"
  export AUTOCODER_CTL_RESUME_SENTINEL_CMD="true"
  export AUTOCODER_CTL_RESUME_ISSUES_CMD="true"
  source "$SCRIPTS/autocoder-ctl.sh"   # defines ctl_ok/ctl_fail/ctl_usage, _ctl_DIR
  source "$SCRIPTS/ctl-swarm.sh"       # defines _ctls_libs/_ctls_root/_ctls_pick
  source "$SCRIPTS/ctl-resume.sh"      # defines ctl_verb_resume
  ctl_verb_resume --repo "$RP" 2>&1
)
sleep 0.5
[ -f "$RP/$RESUME_CANARY" ] && bad "ctl resume on a stale manifest ran the embedded command: $(cat "$RP/$RESUME_CANARY")" \
  || ok "ctl resume on a stale manifest does not run the embedded command"
session "$SAFE_SESSION" && ok "ctl resume creates the placeholder session under the sanitized name" \
  || bad "ctl resume did not create a session named $SAFE_SESSION"
tmux kill-session -t "$SAFE_SESSION" 2>/dev/null || true

# ── scale-down (remove-worker) against a stale manifest, tmux and herdr ─────
# Review of #754: sanitizing _S_SESSION in _ctls_pick (the first fix attempt)
# made restart-worker.sh/remove-worker.sh's --session lookup miss a stale
# manifest's real file name, so scaling down an old swarm would fail. Neither
# mux here needs a real session: with no tmuxTarget/herdrPane recorded, the
# worker entry is just removed from the manifest.
scaledown_test() {  # <mux>
  local mux="$1" sd="$T/scaledown-$mux" raw="claude-p#(echo ran > scaledown-canary-$mux).json"
  mkdir -p "$sd/.autocoder/swarm"
  printf '{"version":1,"session":"%s","agent":"claude","mux":"%s","workers":[{"number":1,"worktree":"%s"}]}' \
    "${raw%.json}" "$mux" "$sd" > "$sd/.autocoder/swarm/$raw"
  ( cd "$sd" && bash "$SCRIPTS/remove-worker.sh" 1 --session "${raw%.json}" --mux "$mux" ) >"$T/sd-$mux.out" 2>&1
  if grep -q "No swarm manifest found" "$T/sd-$mux.out"; then
    bad "remove-worker ($mux) could not find the stale manifest: $(cat "$T/sd-$mux.out")"
  else
    ok "remove-worker ($mux) finds a stale manifest by its own (raw) name"
  fi
  [ -f "$sd/scaledown-canary-$mux" ] && bad "remove-worker ($mux) ran the embedded command" \
    || ok "remove-worker ($mux) does not run the embedded command"
}
scaledown_test tmux
scaledown_test herdr
scaledown_test cmux

# ── scale-down with no --session or --mux, agent given (review of #754) ────
# remove-worker.sh/start-workers.sh learn $MUX from the manifest they find —
# too late to pass it to swarm_session_name's own-mux preference, so without
# --session an old herdr/cmux manifest under a raw # name was found only by
# the "exactly one manifest" fallback, which used to skip itself whenever
# --agent was given. --agent claude here matches the sole manifest, so it
# must still be found; a mismatched --agent is rejected after being found
# (checked separately, unit-level, above).
noargs_test() {  # <mux>
  local mux="$1" sd="$T/noargs-$mux" raw="claude-r#(echo ran > noargs-canary-$mux).json"
  mkdir -p "$sd/.autocoder/swarm"
  printf '{"version":1,"session":"%s","agent":"claude","mux":"%s","workers":[{"number":1,"worktree":"%s"}]}' \
    "${raw%.json}" "$mux" "$sd" > "$sd/.autocoder/swarm/$raw"
  ( cd "$sd" && bash "$SCRIPTS/remove-worker.sh" 1 --agent claude ) >"$T/na-$mux.out" 2>&1
  if grep -q "No swarm manifest found" "$T/na-$mux.out"; then
    bad "remove-worker ($mux, no --session/--mux) could not find the sole manifest: $(cat "$T/na-$mux.out")"
  else
    ok "remove-worker ($mux, no --session/--mux) finds the sole manifest via --agent alone"
  fi
  [ -f "$sd/noargs-canary-$mux" ] && bad "remove-worker ($mux, no --session/--mux) ran the embedded command" \
    || ok "remove-worker ($mux, no --session/--mux) does not run the embedded command"
}
noargs_test herdr
noargs_test cmux

finish
