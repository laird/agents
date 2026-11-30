#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_reboot_recover.sh: reboot-recover.sh starts exactly one manager per
# swarm after a host reboot (#274, part of #271).
#
# herdr is a stub: `agent list` prints $HERDR_DIR/agents.json, `pane get <p>`
# reports the cwd in $HERDR_DIR/cwd-<p>, and every `agent prompt` is recorded.
# The sentinel is a stub (AUTOCODER_REBOOT_SENTINEL) that records how it was
# called. Covered hosts: herdr live, tmux only (panes never survive a reboot, so
# always spawned), and no multiplexer at all.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/reboot-recover.sh"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
has()  { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1: '$2' not in: $3"; fi; }
eq()   { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: wanted '$2', got '$3'"; fi; }
hasnt(){ if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1: unexpected '$2' in: $3"; else pass "$1"; fi; }

T=$(mktemp -d)
trap 'herdr_socket_stop; rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
# herdr's socket (#372): a private listener, never the real ~/.config one; waits off.
source "$(dirname "${BASH_SOURCE[0]}")/lib/fake-herdr-socket.sh"
herdr_socket_start
export AUTOCODER_REBOOT_PANE_WAIT=0
mkdir -p "$T/herdrbin" "$T/tmuxbin" "$T/nobin" "$T/state"

cat > "$T/herdrbin/herdr" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$HERDR_DIR/argv"
case "$1 $2" in
  "workspace list") cat "$HERDR_DIR/workspaces.json" 2>/dev/null || echo '{"result":{"workspaces":[]}}' ;;
  "agent list")     # LATE_AGENTS=N: herdr's restore is still under way for the first N reads (#372).
                    n=$(( $(cat "$HERDR_DIR/agent-reads" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$HERDR_DIR/agent-reads"
                    if [ "$n" -le "${LATE_AGENTS:-0}" ]; then echo '{"result":{"agents":[]}}'; else cat "$HERDR_DIR/agents.json"; fi ;;
  "agent prompt"|"pane send-text") [ "${PROMPT_FAIL:-0}" = 1 ] && { echo '{"error":{"code":"agent_not_found"}}'; exit 1; }
                    [ "$2" = prompt ] && printf 'PROMPT %s %s\n' "$3" "$4" >> "$HERDR_DIR/prompts"; exit 0 ;;
  "pane get")       printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s","workspace_id":"%s"}}}\n' "$3" "$(cat "$HERDR_DIR/cwd-${3//:/_}")" "${3%%:*}" ;;
  "pane read")      echo "❯ " ;;
  *) exit 0 ;;
esac
STUB
# Hosts without herdr: a herdr that never answers, ahead of any real one.
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HERDR_DIR/argv"\nexit 1\n' > "$T/tmuxbin/herdr"
cp "$T/tmuxbin/herdr" "$T/nobin/herdr"
printf '#!/bin/bash\nprintf "tmux %%s\\n" "$*" >> "$HERDR_DIR/argv"\nexit 0\n' > "$T/tmuxbin/tmux"
printf '#!/bin/bash\nexit 1\n' > "$T/nobin/tmux"
printf '#!/bin/bash\nexit 1\n' > "$T/nobin/cmux"; cp "$T/nobin/cmux" "$T/tmuxbin/cmux"; cp "$T/nobin/cmux" "$T/herdrbin/cmux"
cat > "$T/sentinel" <<'STUB'
#!/bin/bash
printf 'SENTINEL %s recover=%s wake=%s\n' "$*" "${AUTOCODER_REBOOT_RECOVER:-}" \
  "$([ -e "${3:-x}/.autocoder/wake" ] && echo present || echo absent)" >> "$HERDR_DIR/sentinel"
exit "${SENTINEL_RC:-0}"
STUB
# No herdr user service on these hosts: never ask the real user manager.
for d in herdrbin tmuxbin nobin; do printf '#!/bin/bash\nexit 1\n' > "$T/$d/systemctl"; done
chmod +x "$T"/herdrbin/* "$T"/tmuxbin/* "$T"/nobin/* "$T/sentinel"

# AUTOCODER_PROC_ROOT: a fake /proc, so live processes on this host never count
# as manager markers.
mkdir -p "$T/proc"
export HERDR_DIR="$T/state" AUTOCODER_REBOOT_SENTINEL="$T/sentinel" AUTOCODER_MUX_SUBMIT_DELAY=0 \
  AUTOCODER_HERDR_PROBE_SECONDS=2 AUTOCODER_MUX_TIMEOUT_SECONDS=5 AUTOCODER_PROC_ROOT="$T/proc"
unset HERDR_PANE_ID AUTOCODER_AGENT

mkrepo() {  # mkrepo <name> <worktree-suffix>...
  local name="$1"; shift
  git init -q "$T/$name"
  git -C "$T/$name" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  for s in "$@"; do git -C "$T/$name" worktree add -q -b "b-$name-$s" "$T/$name-$s"; done
}
setup() {
  rm -rf "$T"/alpha* "$T"/beta* "$T"/gamma* "$T/state"/* "$T/proc"/*
  mkrepo alpha wt-1 wt-2   # swarm with a restored manager pane
  mkrepo beta  wt-1        # swarm without one
  mkrepo gamma scratch     # worktree not named <repo>-wt-*: not a swarm
  : > "$HERDR_DIR/prompts"; : > "$HERDR_DIR/argv"; : > "$HERDR_DIR/sentinel"; rm -f "$HERDR_DIR/agent-reads"
}
agents() {  # agents <pane>=<dir>...
  local spec list=""
  for spec in "$@"; do
    printf '%s' "${spec#*=}" > "$HERDR_DIR/cwd-$(printf '%s' "${spec%%=*}" | tr ':' '_')"
    list="$list${list:+,}{\"pane_id\":\"${spec%%=*}\",\"agent_status\":\"idle\"}"
  done
  printf '{"result":{"agents":[%s]}}\n' "$list" > "$HERDR_DIR/agents.json"
}
workspaces() {  # workspaces <workspace>=<label>...
  local spec list=""
  for spec in "$@"; do list="$list${list:+,}{\"workspace_id\":\"${spec%%=*}\",\"label\":\"${spec#*=}\"}"; done
  printf '{"result":{"workspaces":[%s]}}\n' "$list" > "$HERDR_DIR/workspaces.json"
}
marker() {  # marker <pid> <pane> <session>: a fake process carrying the manager marker
  mkdir -p "$T/proc/$1"
  printf 'PATH=/bin\0HERDR_PANE_ID=%s\0AUTOCODER_MANAGER=%s\0' "$2" "$3" > "$T/proc/$1/environ"
}
manifest() {  # manifest <repo> <state> [agent]
  mkdir -p "$T/$1/.autocoder/swarm"
  printf '{"session":"s","state":"%s","agent":"%s"}\n' "$2" "${3:-claude}" > "$T/$1/.autocoder/swarm/s.json"
}
# Run from the temp dir (#292): a case that names no swarm must never fall back
# to this checkout. stdin is not a terminal, so the script does not use $PWD anyway.
run() { local bin="$1"; shift; (cd "$T" && PATH="$bin:$PATH" bash "$SCRIPT" "$@" 2>&1 </dev/null); }

# ── 1. herdr: two swarms, one restored manager, one non-swarm repo ───────────
setup
agents "w0:p1=$T/alpha" "w1:p1=$T/alpha-wt-1" "w2:p1=$T/beta-wt-1" "w3:p1=$T/gamma"
OUT=$(run "$T/herdrbin"); RC=$?
P=$(cat "$HERDR_DIR/prompts"); S=$(cat "$HERDR_DIR/sentinel"); A=$(cat "$HERDR_DIR/argv")
[ "$RC" -eq 0 ] && pass "exits 0" || fail "rc=$RC: $OUT"
has "host detection is printed" " mux=herdr " "$OUT"
has "restored manager pane in alpha's root is prompted" "PROMPT w0:p1 Run /autocoder:manager-resume --non-interactive" "$P"
has "manager prompt chains monitor-loop" "Then run /autocoder:monitor-loop" "$P"
[ "$(grep -c PROMPT "$HERDR_DIR/prompts")" -eq 1 ] && pass "only one prompt sent (no worker driven)" || fail "prompts: $P"
hasnt "alpha is not handed to the sentinel (not duplicated)" "--project $T/alpha " "$S "
has "beta (no manager pane) is started through the sentinel" "SENTINEL --once --project $T/beta" "$S"
has "the sentinel run is marked as reboot recovery" "recover=1" "$S"
has "the wake file exists when the sentinel runs" "wake=present" "$S"
[ "$(grep -c SENTINEL "$HERDR_DIR/sentinel")" -eq 1 ] && pass "exactly one sentinel spawn" || fail "sentinel calls: $S"
hasnt "gamma (no <repo>-wt-* worktree) gets no manager" "gamma" "$P$S"
hasnt "no workspace created by the script" "workspace create" "$A"
hasnt "no agent started by the script" "agent start" "$A"
has "summary" "managers prompted=1 started=1 skipped(paused)=0 problems=0" "$OUT"

# Worktree panes alone also lead to their swarm (beta found via beta-wt-1 above).
has "swarm found from a worker pane's cwd" "swarm $T/beta" "$OUT"

# ── 2. Paused manifest: skipped ──────────────────────────────────────────────
setup
manifest beta paused
agents "w0:p1=$T/alpha" "w2:p1=$T/beta-wt-1"
OUT=$(run "$T/herdrbin")
has "paused swarm reported" "$T/beta: paused (manifest); skipped" "$OUT"
hasnt "paused swarm not started" "beta" "$(cat "$HERDR_DIR/sentinel")"
[ ! -e "$T/beta/.autocoder/wake" ] && pass "paused swarm gets no wake file" || fail "wake file written for a paused swarm"
manifest beta stopped
OUT=$(run "$T/herdrbin")
has "a stopped swarm is skipped like a paused one (#457)" "$T/beta: paused (manifest); skipped" "$OUT"
[ ! -e "$T/beta/.autocoder/wake" ] && pass "stopped swarm gets no wake file" || fail "wake file written for a stopped swarm"
manifest beta running
OUT=$(run "$T/herdrbin")
has "running manifest is not skipped" "SENTINEL --once --project $T/beta" "$(cat "$HERDR_DIR/sentinel")"

# ── 3. --dry-run changes nothing ─────────────────────────────────────────────
setup
agents "w0:p1=$T/alpha" "w2:p1=$T/beta-wt-1"
OUT=$(run "$T/herdrbin" --dry-run)
[ ! -s "$HERDR_DIR/prompts" ] && pass "dry run prompts nothing" || fail "dry run prompted: $(cat "$HERDR_DIR/prompts")"
[ ! -s "$HERDR_DIR/sentinel" ] && pass "dry run runs no sentinel" || fail "dry run ran the sentinel"
[ ! -e "$T/beta/.autocoder/wake" ] && pass "dry run writes no wake file" || fail "dry run wrote a wake file"
has "dry run lists alpha" "swarm $T/alpha" "$OUT"
has "dry run says it would prompt alpha's pane" "DRY-RUN would prompt restored manager pane w0:p1" "$OUT"
has "dry run says it would start beta" "DRY-RUN would create $T/beta/.autocoder/wake" "$OUT"

# ── 4. Two agents in one root: neither prompted, nothing spawned ─────────────
setup
agents "w0:p1=$T/alpha" "w0:p2=$T/alpha"
OUT=$(run "$T/herdrbin")
[ ! -s "$HERDR_DIR/prompts" ] && pass "duplicate managers: none prompted" || fail "prompted: $(cat "$HERDR_DIR/prompts")"
hasnt "duplicate managers: no spawn" "alpha" "$(cat "$HERDR_DIR/sentinel")"
has "duplicate managers reported" "2 agent panes in $T/alpha" "$OUT"

# ── 4b. Two agents in one root, one in workspace manager-<project> (#291) ────
setup
agents "w0:p1=$T/alpha" "w5:p1=$T/alpha"
workspaces "w0=alpha" "w5=manager-alpha"
OUT=$(run "$T/herdrbin")
P=$(cat "$HERDR_DIR/prompts")
has "manager-<project> workspace: that pane is prompted" "PROMPT w5:p1 Run /autocoder:manager-resume" "$P"
hasnt "manager-<project> workspace: the other pane is untouched" "w0:p1" "$P"
has "the other pane is reported as left alone" "w0:p1: not the manager, left alone" "$OUT"
has "the reason is given" "its workspace is named manager-alpha" "$OUT"
has "no problem counted" "problems=0" "$OUT"
hasnt "no sentinel spawn when a manager was picked" "alpha" "$(cat "$HERDR_DIR/sentinel")"

# ── 4c. The manifest names the manager pane, listed second ───────────────────
setup
agents "w0:p1=$T/alpha" "w0:p2=$T/alpha"
mkdir -p "$T/alpha/.autocoder/swarm"
printf '{"session":"s","state":"running","agent":"claude","manager":{"herdrPane":"w0:p2"}}\n' > "$T/alpha/.autocoder/swarm/s.json"
OUT=$(run "$T/herdrbin")
P=$(cat "$HERDR_DIR/prompts")
has "manifest manager pane is prompted" "PROMPT w0:p2 " "$P"
hasnt "the pane named first is untouched" "PROMPT w0:p1 " "$P"
has "manifest reason given" "the manifest records it as the manager" "$OUT"
# The manifest outranks the workspace name.
workspaces "w0=manager-alpha"
: > "$HERDR_DIR/prompts"
OUT=$(run "$T/herdrbin")
has "manifest wins over the workspace name" "PROMPT w0:p2 " "$(cat "$HERDR_DIR/prompts")"

# ── 4d. The AUTOCODER_MANAGER marker picks the pane ──────────────────────────
setup
agents "w0:p1=$T/alpha" "w0:p2=$T/alpha"
manifest alpha running
marker 4242 "w0:p2" s
marker 4243 "w0:p1" other-session   # another swarm's marker does not count
OUT=$(run "$T/herdrbin")
has "marker pane is prompted" "PROMPT w0:p2 " "$(cat "$HERDR_DIR/prompts")"
has "marker reason given" "carries the AUTOCODER_MANAGER marker" "$OUT"
hasnt "a marker for another session does not count" "PROMPT w0:p1" "$(cat "$HERDR_DIR/prompts")"

# ── 4e. Run from the manager pane itself ─────────────────────────────────────
setup
agents "w0:p1=$T/alpha" "w5:p1=$T/alpha"
workspaces "w5=manager-alpha"
OUT=$(HERDR_PANE_ID=w5:p1 run "$T/herdrbin" --dry-run)
has "dry run from the manager pane names it as this pane" "DRY-RUN would prompt restored manager pane w5:p1 (this pane)" "$OUT"
hasnt "dry run from the manager pane does not offer the other pane" "would prompt restored manager pane w0:p1" "$OUT"
OUT=$(HERDR_PANE_ID=w5:p1 run "$T/herdrbin")
[ ! -s "$HERDR_DIR/prompts" ] && pass "the pane running the script is not prompted, nor the other" || fail "prompted: $(cat "$HERDR_DIR/prompts")"
has "says the manager is this pane" "manager is w5:p1, the pane running this script" "$OUT"
has "running from the manager is not a problem" "problems=0" "$OUT"

# ── 4f. Run from a person's own session in the root (review of #291) ──────────
# Nothing names that pane the manager, so it is never picked by elimination.
setup
agents "w0:p1=$T/alpha"
OUT=$(HERDR_PANE_ID=w0:p1 run "$T/herdrbin")
has "own session alone in the root: the sentinel starts a manager" "SENTINEL --once --project $T/alpha" "$(cat "$HERDR_DIR/sentinel")"
[ ! -s "$HERDR_DIR/prompts" ] && pass "own session alone: not prompted" || fail "prompted: $(cat "$HERDR_DIR/prompts")"
has "own session reported as left alone" "w0:p1 (this pane): not the manager, left alone" "$OUT"
setup
agents "w0:p1=$T/alpha" "w5:p1=$T/alpha"
workspaces "w5=old-name"
OUT=$(HERDR_PANE_ID=w0:p1 run "$T/herdrbin")
has "own session plus an unlabelled manager: the other pane is prompted" "PROMPT w5:p1 " "$(cat "$HERDR_DIR/prompts")"
has "and it is not a problem" "problems=0" "$OUT"

# ── 5. tmux host: never adopted, always spawned via the sentinel ─────────────
setup
OUT=$(run "$T/tmuxbin" --project "$T/alpha-wt-2" --project "$T/beta")
has "tmux detected" " mux=tmux " "$OUT"
S=$(cat "$HERDR_DIR/sentinel")
has "tmux: alpha started via the sentinel (from a worktree path)" "--project $T/alpha" "$S"
has "tmux: beta started via the sentinel" "--project $T/beta" "$S"
[ ! -s "$HERDR_DIR/prompts" ] && pass "tmux: no pane prompted" || fail "tmux prompted a pane"
hasnt "tmux: herdr asked nothing beyond the probe" "agent" "$(cat "$HERDR_DIR/argv")"

# ── 6. No multiplexer at all: the sentinel decides (it reports what it lacks) ──
setup
OUT=$(run "$T/nobin" --project "$T/beta")
has "no mux detected" " mux=none " "$OUT"
has "no mux: sentinel still asked to start beta" "--project $T/beta" "$(cat "$HERDR_DIR/sentinel")"
setup
OUT=$(SENTINEL_RC=1 run "$T/nobin" --project "$T/beta")
has "a failed sentinel run is reported" "did not start a manager in $T/beta" "$OUT"
has "a failed sentinel run is counted" "problems=1" "$OUT"

# ── 7. Agent kind from the manifest: bare command names for non-claude ───────
setup
manifest alpha running gemini
agents "w0:p1=$T/alpha"
run "$T/herdrbin" >/dev/null
has "gemini manager gets bare names" "PROMPT w0:p1 Run /manager-resume --non-interactive" "$(cat "$HERDR_DIR/prompts")"

# ── 8. Not a swarm / usage ───────────────────────────────────────────────────
setup
OUT=$(run "$T/nobin" --project "$T/gamma")
[ ! -s "$HERDR_DIR/sentinel" ] && pass "repo without <repo>-wt-* worktrees: nothing started" || fail "started: $(cat "$HERDR_DIR/sentinel")"
OUT=$(run "$T/nobin" --project /nonexistent-dir); RC=$?
[ "$RC" -eq 0 ] && [ ! -s "$HERDR_DIR/sentinel" ] && pass "a non-repo directory is ignored" || fail "rc=$RC: $OUT"
# ── 9. Nothing names a swarm, not at a terminal: $PWD is not used (#292) ─────
setup
OUT=$(cd "$T/alpha" && PATH="$T/nobin:$PATH" bash "$SCRIPT" 2>&1 </dev/null); RC=$?
[ "$RC" -eq 0 ] && [ ! -s "$HERDR_DIR/sentinel" ] && pass "no named swarm: nothing started from \$PWD" || fail "rc=$RC sentinel=$(cat "$HERDR_DIR/sentinel"): $OUT"
[ ! -e "$T/alpha/.autocoder/wake" ] && pass "no named swarm: no wake file in \$PWD's repo" || fail "wake file written in \$PWD's repo"
has "no named swarm: says so" "nothing names a swarm" "$OUT"
OUT=$(cd "$T/alpha" && PATH="$T/nobin:$PATH" bash "$SCRIPT" --project . 2>&1 </dev/null)
has "an explicit --project . still works non-interactively" "SENTINEL --once --project $T/alpha" "$(cat "$HERDR_DIR/sentinel")"

OUT=$(bash "$SCRIPT" --bogus 2>&1); RC=$?
[ "$RC" -eq 1 ] && pass "unknown argument exits 1" || fail "rc=$RC"

# ── 9. manager-resume records the manager pane the recovery looks for (#291) ─
for f in "$ROOT/plugins/autocoder/commands/manager-resume.md" "$ROOT/.agent/workflows/manager-resume.md"; do
  grep -q 'bash "$REGISTER_SH" --manager' "$f" && pass "$(basename "$(dirname "$f")")/manager-resume registers the manager" \
    || fail "$f does not run swarm-register.sh --manager"
done

# ── 10. At boot: herdr's restore, an unreachable manager, no server (#372) ───
# bootrun <bin> [args]: --boot on a new boot, with its own state dir.
bootrun() {
  local bin="$1"; shift
  rm -rf "$T/rstate"; mkdir -p "$T/rstate"; echo old-boot > "$T/rstate/last-boot-id"; echo new-boot > "$T/bootid"
  (cd "$T" && PATH="$bin:$PATH" AUTOCODER_REBOOT_STATE_DIR="$T/rstate" AUTOCODER_BOOT_ID_FILE="$T/bootid" \
    bash "$SCRIPT" --boot --project "$T/alpha" "$@" 2>&1 </dev/null)
}
# The manager's agent shows up only on the 4th read of herdr (the workspace is
# already restored): it is prompted on the first boot attempt, nothing spawned.
setup
agents "w0:p1=$T/alpha"; workspaces "w0=manager-alpha"
OUT=$(LATE_AGENTS=3 bootrun "$T/herdrbin")
has "late agents: the manager is prompted" "PROMPT w0:p1 Run /autocoder:manager-resume" "$(cat "$HERDR_DIR/prompts")"
[ ! -s "$HERDR_DIR/sentinel" ] && pass "late agents: no second manager spawned" || fail "spawned: $(cat "$HERDR_DIR/sentinel")"
has "late agents: waited for the restore, said so" "no agent is live in its root yet (read 1 of 10)" "$OUT"
has "late agents: recovered on the first attempt (boot recorded)" "boot new-boot recorded" "$OUT"
has "the log names the herdr server that answered" "herdr server pid=$HERDR_SOCKET_PID answers at $HERDR_SOCKET_PATH" "$OUT"
# Without --boot nobody waits: a person's run reads herdr once.
setup
agents "w0:p1=$T/alpha"; workspaces "w0=manager-alpha"
OUT=$(LATE_AGENTS=3 run "$T/herdrbin" --project "$T/alpha")
eq "no --boot: herdr's agents read once" "1" "$(cat "$HERDR_DIR/agent-reads")"

# The chosen manager pane never takes the prompt: after the reads, a manager
# is started through the sentinel instead of failing every attempt.
setup
agents "w0:p1=$T/alpha"
OUT=$(PROMPT_FAIL=1 AUTOCODER_REBOOT_PANE_TRIES=3 bootrun "$T/herdrbin")
has "unreachable manager: retried" "did not take the prompt (read 2 of 3)" "$OUT"
has "unreachable manager: falls back to the sentinel" "SENTINEL --once --project $T/alpha recover=1" "$(cat "$HERDR_DIR/sentinel")"
has "...and says why" "manager pane w0:p1 never took the prompt; starting a manager through the sentinel instead" "$OUT"
has "...the boot is recovered" "managers prompted=0 started=1 skipped(paused)=0 problems=0" "$OUT"

# A swarm left unrecovered when the boot is recorded: its notify hook is told.
setup
agents "w0:p1=$T/alpha"
mkdir -p "$T/alpha/.autocoder"
printf 'sentinel_notify() { printf "%%s\\n" "$1" >> %q; }\n' "$HERDR_DIR/notified" > "$T/alpha/.autocoder/sentinel-hooks.sh"
rm -f "$HERDR_DIR/notified"
OUT=$(PROMPT_FAIL=1 SENTINEL_RC=1 AUTOCODER_REBOOT_PANE_TRIES=1 AUTOCODER_REBOOT_MAX_ATTEMPTS=1 bootrun "$T/herdrbin")
has "unrecovered at the last attempt: boot recorded" "still not recovered after 1 attempts" "$OUT"
has "...and the swarm's notify hook is called" "swarm $T/alpha was not recovered after the reboot" "$(cat "$HERDR_DIR/notified" 2>/dev/null)"
rm -f "$T/alpha/.autocoder/sentinel-hooks.sh"
OUT=$(PROMPT_FAIL=1 SENTINEL_RC=1 AUTOCODER_REBOOT_PANE_TRIES=1 AUTOCODER_REBOOT_MAX_ATTEMPTS=1 bootrun "$T/herdrbin")
has "no notify hook: the log says nobody was notified" "nobody was notified" "$OUT"
OUT=$(PROMPT_FAIL=1 SENTINEL_RC=1 AUTOCODER_REBOOT_PANE_TRIES=1 AUTOCODER_REBOOT_MAX_ATTEMPTS=3 bootrun "$T/herdrbin")
hasnt "an attempt that will be retried notifies nobody" "notified" "$OUT"

# No socket: no herdr command runs, so none can start a server.
setup
agents "w0:p1=$T/alpha"
herdr_socket_stop
OUT=$(run "$T/herdrbin" --project "$T/alpha")
eq "no socket: herdr is never run" "" "$(cat "$HERDR_DIR/argv")"
hasnt "no socket: herdr not detected" " mux=herdr " "$OUT"
printf 'x' > "$HERDR_SOCKET_PATH"   # a stale file is not a server either
OUT=$(run "$T/herdrbin" --project "$T/alpha")
eq "a socket file nobody listens on: herdr is never run" "" "$(cat "$HERDR_DIR/argv")"
herdr_socket_start

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
