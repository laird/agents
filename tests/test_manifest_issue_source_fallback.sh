#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_manifest_issue_source_fallback.sh — the swarm manifest's issueSource
# (and issueBackend) is the fallback behind .autocoder.json for add-worker.sh,
# restart-worker.sh and start-workers.sh (#728 follow-up to #718): a swarm
# started with --issue-source or an exported ISSUE_SOURCE has no other record
# of that choice once .autocoder.json names none. issueDir is NOT part of this
# fallback (#718, #728): it always comes from .autocoder.json or the default
# .issues, never the manifest.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_contains() {
  if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — missing '$2' in: $3"; fi
}
assert_not_contains() {
  if printf '%s' "$3" | grep -qF -- "$2"; then bad "$1 — unexpected '$2' in: $3"; else ok "$1"; fi
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
mkdir -p "$T/bin"
cat > "$T/bin/tmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "${TMUX_ARGV:?}"
case "$1" in
  has-session)   exit "${TMUX_HAS_SESSION_RC:-1}" ;;
  list-panes)    printf '%s|s1:0.1\n' "${TMUX_WT:?}" ;;
  list-windows)  printf '%%1 agents\n' ;;
  split-window)  printf '%%9\n' ;;
  display-message) printf '1\n' ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$T/bin/tmux"
printf '#!/bin/bash\nexit 1\n' > "$T/bin/cmux"
chmod +x "$T/bin/cmux"
export PATH="$T/bin:$PATH"
# These launches name their agent. Keep it whatever this machine is logged in to: the prelude hides the real
# logins, so the launcher would otherwise start on another agent that can run (#741).
export AUTOCODER_STRICT_AGENT=1

REPO="$T/repo"
WT="$REPO-wt-1"
git init -q -b master "$REPO"
git -C "$REPO" config user.email t@example.com
git -C "$REPO" config user.name t
git -C "$REPO" commit -q --allow-empty -m init
git -C "$REPO" worktree add -q -b wt-1 "$WT"
MF="$REPO/.autocoder/swarm/s1.json"
mkdir -p "$(dirname "$MF")"

# write_manifest_at <path> <session> <state> <issueSource-or-empty>: a one-worker manifest.
write_manifest_at() {
  python3 -I - "$1" "$REPO" "$WT" "$2" "$3" "$4" <<'PY'
import json, sys
path, root, wt, session, state, src = sys.argv[1:]
data = {"version": 1, "session": session, "projectRoot": root, "projectName": "repo",
        "agent": "grok", "mux": "tmux", "state": "running",
        "workers": [{"number": 1, "worktree": wt, "state": state, "agent": "grok",
                     "herdrPane": None, "tmuxTarget": None, "cmuxWorkspace": None,
                     "commandMode": "shell"}],
        "manager": {"herdrPane": None}}
if src:
    data["issueSource"] = src
json.dump(data, open(path, "w"))
PY
}
# write_manifest <state> <issueSource-or-empty>: for session s1 (restart-worker/start-workers).
write_manifest() { write_manifest_at "$MF" s1 "$1" "$2"; }
# write_manifest_grok <state> <issueSource-or-empty>: add-worker.sh derives its own
# session name (<agent>-<projectName>) and takes no --session flag.
AW_MF="$REPO/.autocoder/swarm/grok-repo.json"
write_manifest_grok() { write_manifest_at "$AW_MF" grok-repo "$1" "$2"; }
no_config() { rm -f "$REPO/.autocoder.json"; }
configure() { printf '{"issueSource":"%s","issueDir":"%s"}' "$1" "$2" > "$REPO/.autocoder.json"; }
export TMUX_ARGV="$T/tmux-argv" TMUX_WT="$WT"

# ── restart-worker.sh (paused worker, --session flow) ───────────────────────
restart_s1() {
  : > "$T/tmux-argv"
  OUT=$(cd "$WT" && env -u ISSUE_SOURCE -u ISSUE_BACKEND -u ISSUE_DIR_PATH "${ENVOVR[@]}" \
    bash "$SCRIPTS/restart-worker.sh" --worktree "$WT" --mux tmux --agent grok \
      --session s1 --prompt '/fix 1' 2>&1 </dev/null)
  RC=$?
  LOG=$(cat "$T/tmux-argv")
}

no_config
write_manifest paused file
ENVOVR=()
restart_s1
[ "$RC" -eq 0 ] && ok "restart-worker: no configured source, manifest file: succeeds" \
  || bad "restart-worker: no configured source, manifest file: exit $RC — $OUT"
assert_contains "restart-worker: gets the manifest's issueSource" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "restart-worker: gets the default .issues dir" "export ISSUE_DIR_PATH=$REPO/.issues" "$LOG"

ENVOVR=(ISSUE_SOURCE=github)
restart_s1
[ "$RC" -eq 0 ] && ok "restart-worker: caller env set, manifest file: succeeds" \
  || bad "restart-worker: caller env set, manifest file: exit $RC — $OUT"
assert_contains "restart-worker: the manifest wins over the caller's own environment" "export ISSUE_SOURCE=file" "$LOG"
assert_not_contains "restart-worker: does not keep the caller's stray source" "export ISSUE_SOURCE=github" "$LOG"

configure file "$T/configured-issues"
write_manifest paused github
ENVOVR=()
restart_s1
[ "$RC" -eq 0 ] && ok "restart-worker: configured source, different manifest value: succeeds" \
  || bad "restart-worker: configured source, different manifest value: exit $RC — $OUT"
assert_contains "restart-worker: .autocoder.json wins over the manifest" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "restart-worker: issueDir still comes from .autocoder.json, not the manifest" "export ISSUE_DIR_PATH=$T/configured-issues" "$LOG"

# ── start-workers.sh (paused worker, --session flow) ────────────────────────
start_s1() {
  : > "$T/tmux-argv"
  OUT=$(cd "$REPO" && env -u ISSUE_SOURCE -u ISSUE_BACKEND -u ISSUE_DIR_PATH "${ENVOVR[@]}" \
    bash "$SCRIPTS/start-workers.sh" --session s1 1 2>&1 </dev/null)
  RC=$?
  LOG=$(cat "$T/tmux-argv")
}

no_config
write_manifest paused file
ENVOVR=()
start_s1
[ "$RC" -eq 0 ] && ok "start-workers: no configured source, manifest file: succeeds" \
  || bad "start-workers: no configured source, manifest file: exit $RC — $OUT"
assert_contains "start-workers: gets the manifest's issueSource" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "start-workers: gets the default .issues dir" "export ISSUE_DIR_PATH=$REPO/.issues" "$LOG"

ENVOVR=(ISSUE_SOURCE=github)
write_manifest paused file
start_s1
[ "$RC" -eq 0 ] && ok "start-workers: caller env set, manifest file: succeeds" \
  || bad "start-workers: caller env set, manifest file: exit $RC — $OUT"
assert_contains "start-workers: the manifest wins over the caller's own environment" "export ISSUE_SOURCE=file" "$LOG"
assert_not_contains "start-workers: does not keep the caller's stray source" "export ISSUE_SOURCE=github" "$LOG"

configure file "$T/configured-issues"
write_manifest paused github
ENVOVR=()
start_s1
[ "$RC" -eq 0 ] && ok "start-workers: configured source, different manifest value: succeeds" \
  || bad "start-workers: configured source, different manifest value: exit $RC — $OUT"
assert_contains "start-workers: .autocoder.json wins over the manifest" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "start-workers: issueDir still comes from .autocoder.json, not the manifest" "export ISSUE_DIR_PATH=$T/configured-issues" "$LOG"

# ── add-worker.sh (running worker already in the fleet; adds a new one) ─────
export TMUX_HAS_SESSION_RC=0   # add-worker.sh refuses unless the fleet's tmux session exists
add_worker_s1() {
  : > "$T/tmux-argv"
  OUT=$(cd "$REPO" && env -u ISSUE_SOURCE -u ISSUE_BACKEND -u ISSUE_DIR_PATH "${ENVOVR[@]}" \
    bash "$SCRIPTS/add-worker.sh" 1 --mux tmux --agent grok --no-attach 2>&1 </dev/null)
  RC=$?
  LOG=$(cat "$T/tmux-argv")
}

no_config
write_manifest_grok running file
ENVOVR=()
add_worker_s1
[ "$RC" -eq 0 ] && ok "add-worker: no configured source, manifest file: succeeds" \
  || bad "add-worker: no configured source, manifest file: exit $RC — $OUT"
assert_contains "add-worker: gets the manifest's issueSource" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "add-worker: gets the default .issues dir" "export ISSUE_DIR_PATH=$REPO/.issues" "$LOG"

ENVOVR=(ISSUE_SOURCE=github)
write_manifest_grok running file
add_worker_s1
[ "$RC" -eq 0 ] && ok "add-worker: caller env set, manifest file: succeeds" \
  || bad "add-worker: caller env set, manifest file: exit $RC — $OUT"
assert_contains "add-worker: the manifest wins over the caller's own environment" "export ISSUE_SOURCE=file" "$LOG"
assert_not_contains "add-worker: does not keep the caller's stray source" "export ISSUE_SOURCE=github" "$LOG"

configure file "$T/configured-issues"
write_manifest_grok running github
ENVOVR=()
add_worker_s1
[ "$RC" -eq 0 ] && ok "add-worker: configured source, different manifest value: succeeds" \
  || bad "add-worker: configured source, different manifest value: exit $RC — $OUT"
assert_contains "add-worker: .autocoder.json wins over the manifest" "export ISSUE_SOURCE=file" "$LOG"
assert_contains "add-worker: issueDir still comes from .autocoder.json, not the manifest" "export ISSUE_DIR_PATH=$T/configured-issues" "$LOG"

TOTAL=$((PASS + FAIL))
echo "$PASS passed / $FAIL failed / $TOTAL total"
[ "$FAIL" -eq 0 ]
