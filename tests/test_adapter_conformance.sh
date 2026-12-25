#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_adapter_conformance.sh — every platform's package passes the same checks (#652).
#
# Platforms: claude, codex, grok, gemini, droid, pi, and the Antigravity (.agent) layout.
# Each package is copied out of the repository the way it is installed, into a path with a
# space, so nothing can fall back to the checkout. It then works on a disposable project
# (also with a space in its path): a linked worktree, a local bare origin, the file backend.
#
#   layout     the package has the scripts it needs, and its launch commands name files in it
#   git dirs   the linked worktree's common and own git dirs resolve
#   gate       the package's fix-loop-gate.sh claims the issue headlessly and writes the plan
#   launch     the platform's own entry point starts the CLI once, with the documented argv,
#              each argument intact, in the worktree
#   quota      its allowance banner reads as exhausted; retries and GitHub limits do not
#   auth       a logged-out CLI is unusable, a logged-in one usable
#
# Stubs come first on PATH for every agent CLI, multiplexer and gh, so no real agent can
# start. The real CLIs are covered by the opt-in tests/test_real_harnesses.sh. The
# platforms run in parallel, each in its own directory. Bash 3.2 and BSD tools must do.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/conformance.XXXXXX") && TMP=$(cd "$TMP" && pwd -P) || exit 1
trap 'rm -rf "$TMP"' EXIT
PLATFORMS="claude codex grok gemini droid pi antigravity"

unset AUTOCODER_CODEX_FLAGS AUTOCODER_DROID_FLAGS AUTOCODER_CLAUDE_PERMISSION_MODE AUTOCODER_WORKER_MODEL \
      WORKER_MODEL AUTOCODER_MANAGER_MODEL MANAGER_MODEL PI_ARGS PI_BIN PI_CODING_AGENT_DIR ISSUE_SOURCE ISSUE_BACKEND \
      ISSUE_DIR_PATH AUTOCODER_WORK_JSON AUTOCODER_NEXT_FIX_FILE INTEGRATION_BRANCH AUTOCODER_WORKER AUTOCODER_MANAGER

# ── Stubs ────────────────────────────────────────────────────────────────────
# An agent stub appends its argv to $STUB_LOG, one bracketed word each, then "|cwd=".
# STUB_AUTH=out makes its login probe report logged out. Run as a /autocoder:gate session it
# hands issue 1 over, and on the tick after the fix it ends the loop that started it.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/agent-stub" <<'STUB'
#!/bin/bash
name=$(basename "$0")
case "$*" in
  "auth status"|"login status"|"auth check"*)
    if [ "${STUB_AUTH:-in}" = out ]; then echo "Not logged in"; exit 1; fi
    echo "Logged in"; exit 0 ;;
  "features list") exit 1 ;;   # probe-codex-goals.sh: no /goal, so codex uses its shell loop
  models)                      # grok's login probe (#669): exits 0 either way
    if [ "${STUB_AUTH:-in}" = out ]; then echo "You are not authenticated."; else echo "You are logged in with grok.com."; fi
    exit 0 ;;
esac
{ printf '%s ' "$name"; for a in "$@"; do printf '[%s]' "$a"; done; printf '|cwd=%s\n' "$PWD"; } >> "$STUB_LOG"
case "$*" in
  *"/autocoder:gate"*)
    if [ -f "$STUB_LOG.gated" ]; then kill "$AUTOCODER_OWNER_PID"; exit 0; fi
    touch "$STUB_LOG.gated"; echo 1 > "$AUTOCODER_NEXT_FIX_FILE" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/agent-stub"
for c in claude codex grok gemini droid pi agy antigravity gh tmux herdr cmux; do ln -s agent-stub "$TMP/bin/$c"; done
export PATH="$TMP/bin:$PATH"

# ── Checks for one platform ──────────────────────────────────────────────────
ok()   { echo "  ok - $P: $1"; }
fail() { echo "  FAIL - $P: $1"; }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: want '$3', got '${2:0:400}'"; fi; }

# install_package: copy the package outside the repository; set TREE (its scripts dir).
install_package() {
  local src dest inst="$D/inst dir"
  case "$P" in
    claude)      src=plugins/autocoder;                 dest="$inst/cache/market/autocoder/1.0.0" ;;
    grok)        src=plugins/autocoder;                 dest="$inst/installed-plugins/autocoder-1a2b3c" ;;
    codex)       src=codex-plugins/autocoder;           dest="$inst/codex/autocoder" ;;
    gemini)      src=skills/autocoder;                  dest="$inst/gemini/skills/autocoder" ;;
    droid)       src=.factory-plugin/plugins/autocoder; dest="$inst/droid/autocoder" ;;
    pi)          src=.pi;                               dest="$inst/project/.pi" ;;
    antigravity) src=.agent;                            dest="$inst/project/.agent" ;;
  esac
  mkdir -p "$dest" && cp -R "$REPO_ROOT/$src/." "$dest/" || return 1
  TREE="$dest/scripts"
}

# make_project: main checkout, bare origin, linked worktree, file backend, issues 1 and 2.
make_project() {
  local main="$D/my project"
  WT="$D/my project wt 1"
  git init -q --bare "$D/origin.git" && git init -q "$main" && cd "$main" || return 1
  git symbolic-ref HEAD refs/heads/main
  printf '{"issueSource":"file"}\n' > .autocoder.json
  printf '.issues/\n' > .gitignore
  git add -A && git commit -qm init && git remote add origin "$D/origin.git" && git push -q origin main || return 1
  git -C "$D/origin.git" symbolic-ref HEAD refs/heads/main
  git remote set-head origin main
  mkdir -p .issues
  bash -c 'source "$1/issue-fns.sh"; issue_create --title "First" --body "b" --label P1 && issue_create --title "Second" --body "b" --label P2' _ "$TREE" >/dev/null || return 1
  git worktree add -q -b main-wt-1 "$WT" || return 1
  cd "$WT" || return 1
  COMMON="$main/.git"
  OWN=$(cd "$(git rev-parse --git-dir)" && pwd -P)
}

issue_labels() { bash -c 'source "$1/issue-fns.sh"; issue_get "$2"' _ "$TREE" "$1" | jq -r '[.labels[] | (.name? // .)] | join(",")'; }

check_layout() {
  local f missing=""
  for f in issue-fns.sh fix-loop-gate.sh start-issue-work.sh work-plan.sh worker-launch-lib.sh agent-git-dir-fns.sh merge-launch.sh quota-failover-lib.sh; do
    [ -f "$TREE/$f" ] || missing="$missing $f"
  done
  is "the installed package has the scripts a worker needs" "${missing:-none missing}" "none missing"
}

check_git_dirs() {
  is "a linked worktree's common git dir resolves" "$(source "$TREE/agent-git-dir-fns.sh"; agent_common_git_dir "$WT")" "$COMMON"
  is "a linked worktree's own git dir resolves" "$(source "$TREE/agent-git-dir-fns.sh"; agent_git_dir "$WT")" "$OWN"
}

check_gate() {
  local rc plan
  bash "$TREE/fix-loop-gate.sh" </dev/null >"$D/gate.out" 2>&1; rc=$?
  is "the gate finds work with no terminal" "$rc" 0
  [ "$rc" = 0 ] || sed 's/^/      | /' "$D/gate.out" | tail -8
  plan=$(bash "$TREE/work-plan.sh" path)
  is "the plan is private to the worktree" "$(cd "$(dirname "$plan")" && pwd -P)" "$OWN"
  is "the plan hands off issue 1" "$(jq -r '"\(.phase) \(.issue) \(.worktree)"' "$plan" 2>/dev/null)" "fix 1 $WT"
  case ",$(issue_labels 1)," in *,working,*) ok "the gate claimed the issue" ;; *) fail "issue 1 is not claimed: $(issue_labels 1)" ;; esac
}

# launched <script args...>: run an entry point of the package, print the agent calls it made.
launched() { : > "$STUB_LOG"; "$@" </dev/null >"$D/launch.out" 2>&1; cat "$STUB_LOG"; }

check_launch() {
  local got prompt cwd="|cwd=$WT"
  case "$P" in
    claude)
      # The shared worker loop (#653) runs the gate in the shell, then the fix in a new
      # session; one tick is enough, and bounds the run.
      got=$(AUTOCODER_LOG_DIR="$D/logs dir" AUTOCODER_STREAM=0 launched bash "$TREE/claude-worker-loop.sh" --sleep 0 --max-iterations 1 --model 'opus[1m]')
      is "the worker loop runs the gate, then the fix in a new session" "$got" \
"claude [-p][--permission-mode][bypassPermissions][--model][opus[1m]][/autocoder:fix 1]$cwd" ;;
    codex)
      # The loop claims through start-issue-work.sh before it starts codex. Issue 2: 1 is the gate's.
      got=$(launched bash "$TREE/codex-fix-loop.sh" --issue 2 --max-iterations 1)
      is "codex exec gets the approval flag first, both git dirs, the issue dir and the worktree" "$(head -1 <<< "$got" | sed 's/\(\[-C\]\[[^]]*\]\).*/\1/')" \
        "codex [--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$COMMON][--add-dir][$OWN][--add-dir][$D/my project/.issues][-C][$WT]"
      is "the claim handshake switched the worktree to the issue branch" "$(git branch --show-current)" feature/issue-2
      prompt=$(grep -o "bash '[^']*'" <<< "$got" | sed "s/^bash '//; s/'\$//" | sort -u)
      [ -n "$prompt" ] || fail "the prompt names no scripts"
      while IFS= read -r f; do
        [ -f "$f" ] && ok "the prompt names a script the package has: $(basename "$f")" || fail "the prompt names a missing script: $f"
      done <<< "$prompt" ;;
    gemini)
      got=$(launched bash "$TREE/gemini-fix-loop.sh" --issue 1 --max-iterations 1)
      is "gemini runs /fix 1 headless" "$got" "gemini [-p][/fix 1][--sandbox=false][-y]$cwd" ;;
    droid)
      got=$(launched bash "$TREE/droid-autocoder.sh" fix 1)
      is "droid exec runs /fix 1" "$got" "droid [exec][--auto][high][/fix 1]$cwd" ;;
    pi)
      got=$(launched bash "$TREE/pi-autocoder.sh" fix 1)
      is "pi runs /fix 1 with project trust" "$got" "pi [-p][-a][/fix 1]$cwd" ;;
    grok)
      got=$(launched bash -c 'source "$1/worker-launch-lib.sh" && resolve_worker_launch grok "$1/../../.." "" "$PWD" && eval "$AGENT_LAUNCH_CMD"' _ "$TREE")
      is "grok starts trusted, with approvals answered by a flag" "$got" "grok [--trust][--always-approve]$cwd" ;;
    antigravity)
      # No launcher of its own: the engine reads .agent/workflows. Its commands must exist there.
      for f in fix fix-loop monitor-workers; do
        [ -s "$TREE/../workflows/$f.md" ] && ok "the /$f workflow ships" || fail "no .agent/workflows/$f.md"
      done
      bash "$TREE/start-issue-work.sh" 2 </dev/null >"$D/launch.out" 2>&1
      is "the claim handshake switched the worktree to the issue branch" "$(git branch --show-current)" feature/issue-2 ;;
  esac
}

# The commands a swarm launcher types for this platform: each quoted file must exist in the
# package, and the whole line must survive a shell.
check_worker_cmd() {
  local agent="$P" cmd f
  [ "$P" = antigravity ] && agent=gemini
  cmd=$(bash -c 'source "$1/worker-launch-lib.sh" && resolve_worker_launch "$2" "$1/../../.." "" "$PWD" && printf "%s\n%s\n" "$WORKER_CMD" "$MANAGER_CMD"' _ "$TREE" "$agent" 2>&1) \
    || { fail "resolve_worker_launch: $cmd"; return; }
  while IFS= read -r f; do
    case "$f" in
      "bash '"*"'") f=${f#bash \'}; f=${f%\'}; [ -f "$f" ] && ok "launch command names a packaged file: $(basename "$f")" || fail "launch command names a missing file: $f" ;;
      /*) ok "launch command is the agent command ${f}" ;;
      *) fail "unexpected launch command: $f" ;;
    esac
  done <<< "$cmd"
}

banner_for() {
  case "$1" in
    claude) echo "You've hit your weekly limit · resets Dec 11, 3pm" ;;
    codex)  echo "You've hit your usage limit. Try again at 11 Dec 2026, 3:00 PM." ;;
    grok)   echo "You have run out of credits or need a Grok subscription" ;;
    gemini) echo "You have exhausted your daily quota on this model." ;;
    *)      echo "You've reached your usage limit" ;;
  esac
}

check_quota_auth() {
  local agent="$P" line
  [ "$P" = antigravity ] && agent=gemini
  source "$TREE/quota-failover-lib.sh"
  if banner_for "$agent" | quota_pane_exhausted "$agent"; then ok "its allowance banner is exhaustion"; else fail "its allowance banner was not recognised"; fi
  for line in "gh: API rate limit exceeded for user ID 1" "Rate limit reached: tokens per min. Please try again in 1.5s" "All tests passed"; do
    if quota_pane_exhausted "$agent" <<< "$line"; then fail "read as exhaustion: $line"; else ok "not exhaustion: ${line%%:*}"; fi
  done
  if [ "$agent" = pi ]; then mkdir -p .pi; printf '{"defaultProvider":"openai"}\n' > .pi/settings.json; fi
  # gemini and droid have no login command; their probe reads the saved credentials (#671).
  local cred=""
  case "$agent" in gemini) cred="$HOME/.gemini/oauth_creds.json" ;; droid) cred="$HOME/.factory/auth.v2.file" ;; esac
  [ -z "$cred" ] || { mkdir -p "$(dirname "$cred")"; echo '{}' > "$cred"; }
  if STUB_AUTH=in quota_agent_usable "$agent"; then ok "a logged-in CLI is usable"; else fail "a logged-in CLI was called unusable"; fi
  [ -z "$cred" ] || rm -f "$cred"
  if STUB_AUTH=out quota_agent_usable "$agent"; then fail "a logged-out CLI was called usable"; else ok "a logged-out CLI is not usable"; fi
}

run_platform() (
  P="$1"; D="$TMP/$P"
  mkdir -p "$D/home" || exit 1
  export HOME="$D/home" XDG_STATE_HOME="$D/state" STUB_LOG="$D/calls.log"
  : > "$STUB_LOG"
  install_package || { fail "cannot copy the package"; exit; }
  make_project > "$D/setup.out" 2>&1 || { fail "cannot build the fixture project: $(tail -3 "$D/setup.out")"; exit; }
  check_layout; check_git_dirs; check_worker_cmd; check_gate; check_launch; check_quota_auth
  is "nothing reached the home state dir" "$(find "$HOME/.local/state" -type f 2>/dev/null)" ""
  echo done > "$D/finished"
)

for p in $PLATFORMS; do run_platform "$p" > "$TMP/$p.report" 2>&1 & done
wait
pass=0; failed=0
for p in $PLATFORMS; do
  echo "$p"; cat "$TMP/$p.report"
  pass=$((pass + $(grep -c '^  ok - ' "$TMP/$p.report")))
  failed=$((failed + $(grep -c '^  FAIL - ' "$TMP/$p.report")))
  [ -f "$TMP/$p/finished" ] || { echo "  FAIL - $p: its checks did not finish"; failed=$((failed + 1)); }
done
echo
echo "Results: $pass passed, $failed failed"
[ "$failed" -eq 0 ]
