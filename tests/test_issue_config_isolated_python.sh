#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# issue-config.sh runs its inline Python isolated and hands it paths as arguments
# (#672). Every issue command sources it from inside the user's repository, so a
# json.py there used to be imported in place of the standard library one, and a
# quote in the checkout's path broke (or could rewrite) the program.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "PASS  $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL  $1" >&2; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$2', got '$3'"; fi; }

TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP"' EXIT
unset ISSUE_SOURCE ISSUE_DIR_PATH ISSUE_BACKEND AUTOCODER_CONFIG

# new_repo <dir>: a repository holding a stand-in json.py that records its import.
new_repo() {
  git init -q -b master "$1"
  printf 'open(%s, "w").close()\nraise ImportError("stand-in json.py was imported")\n' "\"$TMP/imported\"" > "$1/json.py"
}
# Source the script in <repo>, as a script would (no terminal).
read_config() {
  (cd "$1" && bash -c 'source "$1/issue-config.sh" </dev/null >/dev/null; printf "%s|%s|%s" "$ISSUE_SOURCE" "${ISSUE_DIR_PATH:-}" "${ISSUE_BACKEND:-}"' _ "$SCRIPT_DIR" 2>&1)
}
# Source it in <repo> with <answers> on stdin and a terminal on stdout, so it prompts.
answer_prompts() {
  python3 -I - "$SCRIPT_DIR/issue-config.sh" "$1" "$2" <<'PY'
import pty, subprocess, sys
script, repo, answers = sys.argv[1:]
master, slave = pty.openpty()  # both stay open until this process exits
subprocess.run(["bash", "-c", 'source "$1"', "_", script], cwd=repo, input=answers.encode(),
               stdout=slave, stderr=subprocess.DEVNULL, timeout=30)
PY
}
config() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print("|".join(str(d.get(k, "")) for k in sys.argv[2:]))' "$1/.autocoder.json" issueSource issueDir keep 2>&1; }

# The stand-in must be able to fail this test: plain python3 does import it.
new_repo "$TMP/control"
(cd "$TMP/control" && python3 -c 'import json') 2>/dev/null
[ -e "$TMP/imported" ] && ok "control: python3 without -I imports the stand-in json.py" \
  || bad "control: the stand-in json.py was not imported, so this test proves nothing"
rm -f "$TMP/imported"

# No quote in this path, so only the import can go wrong here.
R="$TMP/plain"
new_repo "$R"
printf '{"issueSource": "file", "issueDir": "/some/issues"}\n' > "$R/.autocoder.json"
eq "reads the config beside a stand-in json.py" "file|/some/issues|" "$(read_config "$R")"
[ ! -e "$TMP/imported" ] && ok "reading the config did not import the stand-in" \
  || bad "reading the config imported the stand-in json.py"
rm -f "$TMP/imported"

R="$TMP/it's a \"repo\""
new_repo "$R"
printf '{"issueSource": "file", "issueDir": "/some/issues", "issueBackend": "custom"}\n' > "$R/.autocoder.json"
eq "reads source, directory and backend beside a stand-in json.py, in a path with quotes" \
  "file|/some/issues|custom" "$(read_config "$R")"

printf '{"issueSource": "file"}\n' > "$R/.autocoder.json"
eq "falls back to .issues in the main worktree when issueDir is unset" "file|$R/.issues|" "$(read_config "$R")"

# The four places that save an answer. "keep" checks that other settings survive.
R="$TMP/found's"; new_repo "$R"; mkdir "$R/.issues"; echo '{"keep": "yes"}' > "$R/.autocoder.json"
answer_prompts "$R" $'y\n'
eq "saves an existing .issues/ as the source" "file|$R/.issues|yes" "$(config "$R")"

R="$TMP/hub's"; new_repo "$R"; git -C "$R" remote add origin https://github.com/example/example.git
answer_prompts "$R" $'y\n'
eq "saves GitHub as the source" "github||" "$(config "$R")"

R="$TMP/create's"; new_repo "$R"; echo '{"keep": "yes"}' > "$R/.autocoder.json"
answer_prompts "$R" $'1\n'
eq "menu choice 1 saves a new .issues/" "file|$R/.issues|yes" "$(config "$R")"

R="$TMP/menu's"; new_repo "$R"; git -C "$R" remote add origin https://github.com/example/example.git
answer_prompts "$R" $'n\n2\n'
eq "menu choice 2 saves GitHub" "github||" "$(config "$R")"

[ ! -e "$TMP/imported" ] && ok "the stand-in json.py was never imported" \
  || bad "the stand-in json.py was imported by issue-config.sh"

echo "Tests: $FAIL failed, $PASS passed, $((PASS+FAIL)) total"
[ "$FAIL" -eq 0 ]
