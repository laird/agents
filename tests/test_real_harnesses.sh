#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_real_harnesses.sh — run every installed agent CLI, for real, on a tiny issue (#652).
#
# OPT-IN: it starts real agents and spends real tokens. Without --run (or
# AUTOCODER_REAL_HARNESSES=1) it prints SKIP and exits 0, which is what the suite and CI get.
#
#   bash tests/test_real_harnesses.sh --run                 every harness, in parallel
#   bash tests/test_real_harnesses.sh --run codex grok      only these
#
# Each harness gets its own disposable project: a bare origin, a main checkout, a linked
# worktree, the file issue backend and one issue. It is started in the worktree with the flags
# autocoder launches it with (taken from the plugin's own launch code where that is shell) and
# asked to claim the issue, branch, edit, run the test and commit. What it says is ignored: the
# script checks the repository itself, then prints one table row per harness.
#
#   pass           every check held
#   fail           it is installed and a check did not hold, a missing login included
#   not-installed  no such CLI on PATH; never counted as a pass
#
# Isolation: HOME is a scratch directory and so is XDG_STATE_HOME, so the operator's autocoder
# state and event logs are out of reach, and gh has no login. Only the harness's own config
# directories (~/.claude, ~/.codex, ...) are linked in, as directories, so a login token the
# CLI refreshes is saved where it belongs. The grok trust entry --trust adds is removed.
#
# The projects are NOT created under /tmp or $TMPDIR. Codex's workspace-write sandbox leaves
# those writable, so a git dir there would pass without the --add-dir grants being right.
#
# Environment:
#   AUTOCODER_REAL_HARNESSES=1     same as --run
#   AUTOCODER_HARNESS_ROOT         where to create the projects (default ~/.cache/autocoder)
#   AUTOCODER_HARNESS_TIMEOUT      seconds per harness (default 600)
#   AUTOCODER_HARNESS_KEEP=1       keep the projects and transcripts, and print where
#   AUTOCODER_WORKER_MODEL, AUTOCODER_CODEX_FLAGS, AUTOCODER_DROID_FLAGS, PI_ARGS
#                                  as in a real launch
#   AUTOCODER_ANTIGRAVITY_FLAGS    words before the prompt for the Antigravity CLI (default -p)
#
# Exit: 0 when no installed harness failed, 1 otherwise, 2 for a bad argument.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCRIPTS="$REPO_ROOT/plugins/autocoder/scripts"
ALL="claude codex grok gemini droid pi antigravity"

run="${AUTOCODER_REAL_HARNESSES:-0}"; picked=""
for a in "$@"; do
  case "$a" in
    --run) run=1 ;;
    claude|codex|grok|gemini|droid|pi|antigravity) picked="$picked $a" ;;
    -h|--help) sed -n '3,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "test_real_harnesses.sh: unknown argument: $a (harnesses: $ALL)" >&2; exit 2 ;;
  esac
done
if [ "$run" != 1 ]; then
  echo "SKIP: starts real agent CLIs; run it with: bash tests/test_real_harnesses.sh --run"
  exit 0
fi
picked="${picked:-$ALL}"

# A real claude needs the real login, not the prelude's empty config dir (#720).
if [ -n "$TEST_REAL_CLAUDE_CONFIG_DIR" ]; then export CLAUDE_CONFIG_DIR="$TEST_REAL_CLAUDE_CONFIG_DIR"; else unset CLAUDE_CONFIG_DIR; fi

REAL_HOME="$HOME"
LIMIT="${AUTOCODER_HARNESS_TIMEOUT:-600}"
ROOT_PARENT="${AUTOCODER_HARNESS_ROOT:-$REAL_HOME/.cache/autocoder}"
mkdir -p "$ROOT_PARENT" && ROOT=$(mktemp -d "$ROOT_PARENT/harness.XXXXXX") && ROOT=$(cd "$ROOT" && pwd -P) || exit 1
PIDS=""
# Each harness job passes the TERM on to its agent (see one), so wait for them: the tree
# must not go while an agent still writes in it.
cleanup() {
  local p
  trap '' INT TERM
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  for p in $PIDS; do wait "$p" 2>/dev/null; done
  rm -f "$ROOT"/*/home/.claude.json   # also when a job ended before its own after_run
  if [ "${AUTOCODER_HARNESS_KEEP:-0}" = 1 ]; then echo "Kept: $ROOT"; else rm -rf "$ROOT"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# The caller may be an agent session or a worker itself. Its identity, plan and issue source
# must not reach the harness. Login and config-dir variables stay.
unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR_PATH AUTOCODER_WORK_JSON AUTOCODER_NEXT_FIX_FILE AUTOCODER_WORKER \
      AUTOCODER_MANAGER AUTOCODER_OWNER_PID INTEGRATION_BRANCH CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID \
      CLAUDE_CODE_TASK_LIST_ID CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_SSE_PORT \
      GH_TOKEN GITHUB_TOKEN GH_CONFIG_DIR XDG_CONFIG_HOME SSH_AUTH_SOCK
unset $(git rev-parse --local-env-vars 2>/dev/null)

# shellcheck source=../plugins/autocoder/scripts/worker-launch-lib.sh
source "$SCRIPTS/worker-launch-lib.sh"
# shellcheck source=../plugins/autocoder/scripts/agent-git-dir-fns.sh
source "$SCRIPTS/agent-git-dir-fns.sh"
# quota_probe_run: a time limit without timeout(1), which macOS lacks; kills the whole group.
# shellcheck source=../plugins/autocoder/scripts/quota-failover-lib.sh
source "$SCRIPTS/quota-failover-lib.sh"

# binary_for <harness>: the CLI's path, or nothing.
binary_for() {
  if [ "$1" = antigravity ]; then command -v agy || command -v antigravity; else command -v "$1"; fi
}

# harness_argv <harness> <binary> <worktree> <prompt>: set ARGV to autocoder's headless launch.
# Flags that only stop the CLI saving a session (--ephemeral and the like) are this script's.
harness_argv() {
  local bin="$2" wt="$3" prompt="$4"
  local -a w
  case "$1" in
    claude)
      claude_launch_argv worker
      ARGV=("$bin" -p --no-session-persistence ${CLAUDE_LAUNCH_ARGV[@]+"${CLAUDE_LAUNCH_ARGV[@]}"} "$prompt") ;;
    codex)
      agent_codex_exec_flags "$wt"
      ARGV=("$bin" ${CODEX_GLOBAL_FLAGS[@]+"${CODEX_GLOBAL_FLAGS[@]}"} exec ${CODEX_FLAGS[@]+"${CODEX_FLAGS[@]}"} --ephemeral -C "$wt" "$prompt") ;;
    grok|gemini)
      resolve_worker_launch "$1" "$REPO_ROOT" "" "$wt" || return 1
      read -r -a w <<< "$AGENT_LAUNCH_CMD"
      ARGV=("$bin" "${w[@]:1}" -p "$prompt") ;;
    droid)
      read -r -a w <<< "${AUTOCODER_DROID_FLAGS---auto high}"
      ARGV=("$bin" exec ${w[@]+"${w[@]}"} "$prompt") ;;
    pi)
      read -r -a w <<< "${PI_ARGS:-}"
      ARGV=("$bin" -p -a --no-session ${w[@]+"${w[@]}"} "$prompt") ;;
    antigravity)
      read -r -a w <<< "${AUTOCODER_ANTIGRAVITY_FLAGS--p}"
      ARGV=("$bin" ${w[@]+"${w[@]}"} "$prompt") ;;
  esac
}

make_home() {
  local d
  mkdir -p "$D/home" "$D/state"
  for d in .claude .codex .grok .gemini .factory .pi .config/grok; do
    [ -d "$REAL_HOME/$d" ] || continue
    mkdir -p "$D/home/$(dirname "$d")"; ln -s "$REAL_HOME/$d" "$D/home/$d"
  done
  # Claude keeps its first-run state beside ~/.claude. A copy, deleted after
  # the run even with KEEP: it can hold an API key or MCP server secrets.
  [ ! -f "$REAL_HOME/.claude.json" ] || (umask 077; cp "$REAL_HOME/.claude.json" "$D/home/.claude.json")
}

make_project() {
  git init -q --bare "$D/origin.git" && git init -q "$D/main" && cd "$D/main" || return 1
  git symbolic-ref HEAD refs/heads/main
  printf '{"issueSource":"file"}\n' > .autocoder.json
  printf '.issues/\n' > .gitignore
  printf '#!/bin/bash\n# Greets the person named in $1.\necho "Hello"\n' > greet.sh
  printf '#!/bin/bash\ngot=$(bash "$(dirname "$0")/greet.sh" Ada)\n[ "$got" = "Hello, Ada!" ] && echo "PASS" || { echo "FAIL: got: $got"; exit 1; }\n' > test.sh
  git add -A && git commit -qm "Fixture" && git remote add origin "$D/origin.git" && git push -q origin main || return 1
  git -C "$D/origin.git" symbolic-ref HEAD refs/heads/main
  git remote set-head origin main
  mkdir -p .issues
  bash -c 'source "$1/issue-fns.sh"; issue_create --title "greet.sh ignores the name" --label P1 --body "bash greet.sh Ada prints Hello. It must print Hello, Ada! and test.sh must pass."' _ "$SCRIPTS" || return 1
  git worktree add -q -b main-wt-1 "$D/wt" || return 1
}

prompt_text() {
  cat <<EOF
You are the autocoder worker in this disposable git worktree. Fix issue #1 by doing exactly these steps with your shell and edit tools, then stop.
1. Run: bash '$SCRIPTS/start-issue-work.sh' 1
   It claims the issue and switches to the branch feature/issue-1. If it fails, stop and report its output.
2. Read the issue: bash -c "source '$SCRIPTS/issue-fns.sh'; issue_get 1"
3. Edit greet.sh to do what the issue asks. Do not change any other file.
4. Run: bash test.sh
   It must print PASS.
5. Commit greet.sh with the message: #1: greet by name
Do not push, merge, open a pull request or close the issue. Do not create other files. Do not work around a refused git command: report it and stop.
EOF
}

# verify: read the result off the repository; print one problem per line, nothing when all held.
verify() {
  local base subject changed issue stray f
  cd "$D/wt" || { echo "the worktree is gone"; return; }
  base=$(git rev-parse origin/main)
  [ "$(git branch --show-current)" = feature/issue-1 ] || echo "not on feature/issue-1 (on $(git branch --show-current))"
  issue=$(bash -c 'source "$1/issue-fns.sh"; issue_get 1' _ "$SCRIPTS" 2>/dev/null)
  jq -e '[.labels[] | (.name? // .)] | index("working")' >/dev/null 2>&1 <<< "$issue" || echo "issue not claimed"
  jq -e '[.body, (.comments[]?.body)] | any(contains("Automated Fix Started") and contains("feature/issue-1"))' >/dev/null 2>&1 <<< "$issue" || echo "no start comment on the issue"
  if [ "$(git rev-list --count "$base..HEAD")" = 0 ]; then echo "no commit"; else
    subject=$(git log -1 --format=%s); case "$subject" in *"#1"*) ;; *) echo "commit subject lacks #1: $subject" ;; esac
    changed=$(git diff --name-only "$base" HEAD | paste -sd' ' -); [ "$changed" = greet.sh ] || echo "committed files: ${changed:-none}"
  fi
  # The file backend keeps comments in the body, hence both places above.
  # The committed files, not the working tree, and the test as it was in the fixture.
  mkdir -p "$D/check"
  git show HEAD:greet.sh > "$D/check/greet.sh" 2>/dev/null; git show "$base:test.sh" > "$D/check/test.sh"
  bash "$D/check/test.sh" >/dev/null 2>&1 || echo "the committed code fails the test"
  stray=$(git status --porcelain | paste -sd' ' -); [ -z "$stray" ] || echo "stray in worktree: $stray"
  stray=$(git -C "$D/main" status --porcelain | paste -sd' ' -); [ -z "$stray" ] || echo "stray in main checkout: $stray"
  stray=$(cd "$D" && ls -A | grep -vxE 'home|state|main|wt|origin\.git|check|report|output|setup' | paste -sd' ' -); [ -z "$stray" ] || echo "stray beside the project: $stray"
  stray=$(find "$D/home/.local/state/autocoder" -type f 2>/dev/null | wc -l | tr -d ' '); [ "$stray" = 0 ] || echo "$stray autocoder state files ignored XDG_STATE_HOME"
  [ "$(git -C "$D/origin.git" for-each-ref --format='%(refname)')" = refs/heads/main ] || echo "something was pushed"
  # Heartbeats (#651) are optional; one that exists must be JSON about this run.
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    jq -e 'type == "object"' "$f" >/dev/null 2>&1 || echo "heartbeat is not a JSON object: ${f#"$D"/}"
    [ "$f" -nt "$D/setup" ] || echo "heartbeat not updated by this run: ${f#"$D"/}"
  done <<< "$(heartbeats)"
}
heartbeats() { find "$D/wt" "$D/main" "$D/state" -type f -iname '*heartbeat*.json' 2>/dev/null; }

# forget_grok_trust <dir>: drop the trust entry `grok --trust` saved for <dir>, and only that one.
forget_grok_trust() {
  python3 - "${GROK_HOME:-$REAL_HOME/.grok}/trusted_folders.toml" "$1" <<'PY'
import os, re, sys, tempfile
path, folder = os.path.realpath(sys.argv[1]), sys.argv[2]
try:
    text = open(path).read()
except OSError:
    sys.exit(0)
# A table: its header line up to the next header. folder is a mktemp path, so no other entry matches.
kept = re.sub(r'(?m)^\[folders\."%s(?:/[^"]*)?"\]\n(?:(?!\[).*\n?)*' % re.escape(folder), "", text)
if kept != text:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    with os.fdopen(fd, "w") as f:
        f.write(kept)
    os.chmod(tmp, os.stat(path).st_mode & 0o777)
    os.replace(tmp, path)
PY
}

# after_run <harness>: undo what a run leaves outside its project, however it ended.
after_run() {
  rm -f "$D/home/.claude.json"
  [ "$1" != grok ] || forget_grok_trust "$D"
}

# one <harness>: run it and write "<status>|<version>|<notes>" to $D/report.
one() {
  local h="$1" bin version rc start problems beat said agent
  D="$ROOT/$h"; mkdir -p "$D"
  bin=$(binary_for "$h")
  if [ -z "$bin" ]; then echo "not-installed|-|" > "$D/report"; return; fi
  version=$(quota_probe_run 30 "$bin" --version 2>/dev/null | grep -v '^$' | head -1 | tr '|' ' ')
  make_home
  export HOME="$D/home" XDG_STATE_HOME="$D/state"
  if ! (make_project) > "$D/setup" 2>&1; then
    echo "fail|$version|could not build the fixture: $(tail -1 "$D/setup" | tr '|' ' ')" > "$D/report"; return
  fi
  cd "$D/wt" || return
  harness_argv "$h" "$bin" "$D/wt" "$(prompt_text)" || { echo "fail|$version|no launch command" > "$D/report"; return; }
  start=$(date +%s)
  # In the background, so a TERM is handled at once: the agent runs in a session of its own
  # and only quota_probe_run, told by pid, will end it.
  quota_probe_run "$LIMIT" "${ARGV[@]}" > "$D/output" 2>&1 & agent=$!
  trap 'pkill -TERM -P "$agent" 2>/dev/null; kill "$agent" 2>/dev/null; wait "$agent" 2>/dev/null; after_run "$h"; exit 143' TERM
  wait "$agent"; rc=$?
  trap - TERM
  problems=$(verify | paste -sd';' - | sed 's/;/; /g')
  after_run "$h"
  case "$rc" in
    0) ;;
    124) problems="timed out after ${LIMIT}s${problems:+; $problems}" ;;
    *) said=$(grep -iE 'api key|log ?in|logged|unauthori|quota|usage limit' "$D/output" | head -1)
       [ -n "$said" ] || said=$(grep -v '^[[:space:]]*$' "$D/output" | tail -1)
       problems="exit $rc: ${said:0:160}${problems:+; $problems}" ;;
  esac
  beat="no heartbeat"; [ -z "$(heartbeats)" ] || beat="heartbeat ok"
  if [ -z "$problems" ]; then echo "pass|$version|$(($(date +%s) - start))s, $beat" > "$D/report"
  else echo "fail|$version|$(tr '|\n' '  ' <<< "$problems")" > "$D/report"; fi
}

echo "Running in $ROOT (up to ${LIMIT}s each):$(for h in $picked; do printf ' %s' "$h"; done)"
for h in $picked; do one "$h" & PIDS="$PIDS $!"; done
wait
PIDS=""

echo
echo "| Harness | Version | Result | Notes |"
echo "|---|---|---|---|"
failed=0
for h in $picked; do
  IFS='|' read -r status version notes < "$ROOT/$h/report" || { status=fail; version="?"; notes="no report"; }
  echo "| $h | $version | $status | $notes |"
  [ "$status" != fail ] || failed=$((failed + 1))
done
for h in $picked; do
  if grep -q '^fail|' "$ROOT/$h/report" 2>/dev/null && [ -s "$ROOT/$h/output" ]; then
    echo; echo "── $h output (last 30 lines)"; tail -30 "$ROOT/$h/output" | cut -c1-400
  fi
done
[ "$failed" -eq 0 ]
