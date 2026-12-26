#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_agent_exec_flags.sh — codex/droid launch flags are documented defaults
# and overridable (#286).
#
# The codex and droid wrappers used to hard-code --full-auto. Current codex rejects
# that flag outright ("unexpected argument"), and it is not droid's flag either.
# Codex's default is --sandbox workspace-write --ask-for-approval never (the
# approval-never form of the old --full-auto). Droid's default is --auto high.
# AUTOCODER_CODEX_FLAGS / AUTOCODER_DROID_FLAGS replace the default, and an empty
# value passes nothing.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok - $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL - $1"; }

TMP=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/repo"
for cli in codex droid; do
  cat > "$TMP/bin/$cli" <<STUB
#!/bin/bash
for a in "\$@"; do printf '[%s]' "\$a"; done > "$TMP/$cli.args"
STUB
  chmod +x "$TMP/bin/$cli"
done
git -C "$TMP/repo" init -q

# run <cli> <script> [args...]: run a wrapper from inside the scratch repo, print the
# stub's argv (each word bracketed). The env is the caller's.
run() {
  local cli="$1" script="$2"; shift 2
  rm -f "$TMP/$cli.args"
  (cd "$TMP/repo" && PATH="$TMP/bin:$PATH" bash "$REPO_ROOT/scripts/$script" "$@") >/dev/null 2>&1
  cat "$TMP/$cli.args" 2>/dev/null
}

expect() {  # expect <desc> <actual> <literal argv prefix>
  case "$2" in "$3"*) ok "$1" ;; *) fail "$1: got '${2:0:120}'" ;; esac
}

echo "codex"
unset AUTOCODER_CODEX_FLAGS AUTOCODER_DROID_FLAGS AUTOCODER_CODEX_ISSUE_DIR
GD=$(git -C "$TMP/repo" rev-parse --path-format=absolute --git-common-dir)
expect "codex-autocoder default: approval-never before exec, workspace-write, git dir writable" "$(run codex codex-autocoder.sh review-blocked)" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$GD][-C]"
expect "codex-monitor-workers default"             "$(run codex codex-monitor-workers.sh)"        "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$GD][/monitor-workers]"
expect "override replaces the default, keeps --add-dir" "$(AUTOCODER_CODEX_FLAGS='-s read-only -m o3' run codex codex-autocoder.sh fix)" "[exec][-s][read-only][-m][o3][--add-dir][$GD][-C]"
expect "an override's own --add-dir is not doubled" "$(AUTOCODER_CODEX_FLAGS='--add-dir /x' run codex codex-autocoder.sh fix)" "[exec][--add-dir][/x][-C]"
expect "no --add-dir without a sandbox"   "$(AUTOCODER_CODEX_FLAGS='-s danger-full-access' run codex codex-autocoder.sh fix)" "[exec][-s][danger-full-access][-C]"
expect "empty defers to config.toml"     "$(AUTOCODER_CODEX_FLAGS='' run codex codex-autocoder.sh fix)"        "[exec][-C]"
expect "monitor empty"                   "$(AUTOCODER_CODEX_FLAGS='' run codex codex-monitor-workers.sh)"      "[exec][/monitor-workers]"
expect "flag values are not globbed"     "$(AUTOCODER_CODEX_FLAGS='-m *' run codex codex-monitor-workers.sh)"  "[exec][-m][*][--add-dir][$GD][/monitor-workers]"
# codex-cli 0.179 exits 2 on --ask-for-approval after exec (#661): an override that
# names it, in any spelling, has it moved before the subcommand.
expect "override's --ask-for-approval goes before exec" "$(AUTOCODER_CODEX_FLAGS='--sandbox workspace-write --ask-for-approval never' run codex codex-autocoder.sh fix)" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$GD][-C]"
expect "override's -a goes before exec"  "$(AUTOCODER_CODEX_FLAGS='-a on-request -m o3' run codex codex-monitor-workers.sh)" "[-a][on-request][exec][-m][o3][--add-dir][$GD][/monitor-workers]"
expect "override's --ask-for-approval=X goes before exec" "$(AUTOCODER_CODEX_FLAGS='--ask-for-approval=never -s read-only' run codex codex-monitor-workers.sh)" "[--ask-for-approval=never][exec][-s][read-only][--add-dir][$GD][/monitor-workers]"

echo "codex in a linked worktree whose git dir path has a space (#647)"
MAIN="$TMP/main repo"; LINKED="$TMP/linked wt"
git init -q "$MAIN"; git -C "$MAIN" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m base
git -C "$MAIN" worktree add -q "$LINKED" -b wt
LGD=$(git -C "$LINKED" rev-parse --path-format=absolute --git-common-dir)
[ "$LGD" = "$(cd "$MAIN/.git" && pwd -P)" ] || [ "$LGD" = "$MAIN/.git" ] && ok "the linked worktree's common git dir is the main repo's" || fail "unexpected common git dir '$LGD'"
run_in() {  # run_in <dir> <cli> <script> [args...]
  local dir="$1" cli="$2" script="$3"; shift 3
  rm -f "$TMP/$cli.args"
  (cd "$dir" && PATH="$TMP/bin:$PATH" bash "$REPO_ROOT/scripts/$script" "$@") >/dev/null 2>&1
  cat "$TMP/$cli.args" 2>/dev/null
}
OWN=$(git -C "$LINKED" rev-parse --absolute-git-dir)
[ "$OWN" != "$LGD" ] && ok "the linked worktree has its own git dir" || fail "own git dir is the common one: '$OWN'"
expect "shell loop grants both git dirs, each as one argument (#661)" "$(run_in "$LINKED" codex codex-autocoder.sh review-blocked)" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$LGD][--add-dir][$OWN][-C][$LINKED]"
expect "monitor in the linked worktree"  "$(run_in "$LINKED" codex codex-monitor-workers.sh)" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$LGD][--add-dir][$OWN][/monitor-workers]"

echo "file backend: the issue directory of the main checkout is granted (#652)"
issue_dir() { (cd "$TMP" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH "${@:2}" bash -c 'source "$1"; agent_issue_dir "$2"' _ "$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh" "$1"); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: want '$3', got '$2'"; fi; }
mkdir -p "$MAIN/.issues" "$TMP/shared issues"
MAIN_ISSUES=$(cd "$MAIN/.issues" && pwd -P); SHARED=$(cd "$TMP/shared issues" && pwd -P)
printf '{"issueSource":"github"}' > "$MAIN/.autocoder.json"
is "another backend adds no grant, whatever the environment says" "$(issue_dir "$LINKED" ISSUE_SOURCE=file ISSUE_DIR_PATH="$SHARED")" ""
printf '{"issueSource":"file"}' > "$MAIN/.autocoder.json"
is "a linked worktree gets the main checkout's .issues" "$(issue_dir "$LINKED")" "$MAIN_ISSUES"
is "the main checkout already holds its own" "$(issue_dir "$MAIN")" ""
expect "shell loop grants it as one argument" "$(run_in "$LINKED" codex codex-autocoder.sh review-blocked)" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$LGD][--add-dir][$OWN][--add-dir][$MAIN_ISSUES][-C]"
eval "set -- $(source "$REPO_ROOT/plugins/autocoder/scripts/worker-launch-lib.sh"; codex_launch_cmd "$LINKED")"
is "the interactive launch grants it too" "$#|$8|$9" "9|--add-dir|$MAIN_ISSUES"
printf '{"issueSource":"file","issueDir":"%s"}' "$SHARED" > "$MAIN/.autocoder.json"
is "an issueDir elsewhere is not granted on the config's word" "$(issue_dir "$LINKED" 2>/dev/null)" ""
case "$(issue_dir "$LINKED" 2>&1 >/dev/null)" in *AUTOCODER_CODEX_ISSUE_DIR*) ok "and the warning says how to allow it" ;; *) fail "no warning for a refused issueDir" ;; esac
is "the operator can allow it" "$(issue_dir "$LINKED" AUTOCODER_CODEX_ISSUE_DIR="$SHARED")" "$SHARED"
is "allowing one directory allows no other" "$(issue_dir "$LINKED" AUTOCODER_CODEX_ISSUE_DIR="$TMP" 2>/dev/null)" ""
allow() { (source "$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh"; agent_issue_dir_allow "$@"); }
allow "$MAIN" "$SHARED"; allow "$MAIN" "$SHARED"
is "a recorded approval grants it with no variable set" "$(issue_dir "$LINKED")" "$SHARED"
is "and is recorded once" "$(wc -l < "$XDG_STATE_HOME/autocoder/codex-issue-dirs" | tr -d ' ')" 1
rm "$XDG_STATE_HOME/autocoder/codex-issue-dirs"; allow "$TMP/repo" "$SHARED"
ln -s "$SHARED" "$MAIN/planted"; ln -s "$MAIN" "$TMP/alias"
allow "$MAIN" "$MAIN/planted" 2>/dev/null; allow "$MAIN" "$TMP/alias/planted" 2>/dev/null
is "a link planted in the checkout does not get its target approved" "$(issue_dir "$LINKED" 2>/dev/null)" ""
ln -s "$SHARED" "$TMP/own link"; allow "$MAIN" "$TMP/own link"
is "the operator's own link outside the checkout does" "$(issue_dir "$LINKED")" "$SHARED"
rm "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
ln -s "$MAIN/planted" "$TMP/chain"; ln -s "main repo/planted" "$TMP/rel chain"
allow "$MAIN" "$TMP/chain" 2>/dev/null; is "an operator link that resolves through a planted one is refused" "$?" 2
allow "$MAIN" "$TMP/rel chain" 2>/dev/null; is "so is a relative one" "$?" 2
is "and neither target is approved" "$(issue_dir "$LINKED" 2>/dev/null)" ""
ln -s . "$MAIN/self"; allow "$MAIN" "$MAIN/self" 2>/dev/null; is "a planted link back into the same checkout is refused" "$?" 2
# #714: `..` after a planted link is the target's parent, for cd and for the walk alike.
# The text-collapsed "$MAIN/x" does not exist, so a logical cd fell back to the physical one.
mkdir "$TMP/x"; allow "$MAIN" "$MAIN/planted/../x" 2>/dev/null; is "a planted link followed by .. is refused" "$?" 2
(cd "$MAIN" && allow "$MAIN" "planted/../x") 2>/dev/null; is "so is a relative one" "$?" 2
# A relative dir is not looked up on CDPATH: "planted/y" from $TMP is $TMP/planted/y, which
# does not exist yet and goes through no link, so that is what is approved (#715), never
# the CDPATH match $MAIN/planted/y, which resolves through the planted link.
rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
mkdir -p "$SHARED/y"; (cd "$TMP" && CDPATH="$MAIN" allow "$MAIN" "planted/y") 2>/dev/null
is "a relative dir is not looked up on CDPATH, past the walk" "$(cut -f2 "$XDG_STATE_HOME/autocoder/codex-issue-dirs" 2>/dev/null)" "$TMP/planted/y"
rmdir "$SHARED/y"; rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
rmdir "$TMP/x"
# The operator stands in a planted link and names a relative --issue-dir (#714).
rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
mkdir -p "$SHARED/x"
printf '{"issueSource":"file"}' > "$MAIN/.autocoder.json"
(cd "$MAIN/planted" && source "$REPO_ROOT/plugins/autocoder/scripts/issue-source-lib.sh" \
  && resolve_effective_issue_source file x "$MAIN" && allow "$MAIN" "$ISSUE_DIR_PATH") 2>/dev/null
is "a relative --issue-dir from inside a planted link is refused" "$?" 2
is "and nothing is recorded" "$(cat "$XDG_STATE_HOME/autocoder/codex-issue-dirs" 2>/dev/null)" ""
rmdir "$SHARED/x"
printf '{"issueSource":"file","issueDir":"%s"}' "$SHARED" > "$MAIN/.autocoder.json"
# #715: the approval is the resolution, in one pass, and creates nothing. A directory that
# does not exist yet is approved where the walk ends; one through a planted link is not made.
rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
allow "$MAIN" "$MAIN/planted/new"
is "a not-yet directory through a planted link is refused" "$?" 2
[ ! -e "$SHARED/new" ] && ok "and nothing is created at the link's target" || fail "the refusal created $SHARED/new"
allow "$MAIN" "$TMP/later/issues"; is "a directory that does not exist yet can be approved" "$?" 0
[ ! -e "$TMP/later" ] && ok "and approving it creates nothing" || fail "the approval created $TMP/later"
is "the walk's end is what is recorded" "$(cut -f2 "$XDG_STATE_HOME/autocoder/codex-issue-dirs")" "$TMP/later/issues"
rm "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
allow "$MAIN" "$TMP/own link/../own link/sub"
is "a .. after an operator link goes to the target's parent, as cd -P does" "$(cut -f2 "$XDG_STATE_HOME/autocoder/codex-issue-dirs")" "$SHARED/sub"
rm "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
# #717: the check alone, as every launch route runs it: it prints the resolved directory,
# records nothing, fails closed on a walk that cannot finish, and only a record-write
# failure is told apart (3) from a refusal.
check_dir() { (source "$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh"; agent_issue_dir_check "$@"); }
launch_check() { (source "$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh"; agent_issue_dir_launch_check "$@"); }
rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
is "the check prints the resolved directory" "$(check_dir "$MAIN" "$TMP/own link/sub")" "$SHARED/sub"
[ ! -e "$XDG_STATE_HOME/autocoder/codex-issue-dirs" ] && ok "and records nothing" || fail "the check recorded an approval"
check_dir "$MAIN" "$MAIN/planted" >/dev/null 2>&1; is "the check refuses a planted link" "$?" 2
ln -s "$TMP/loop b" "$TMP/loop a"; ln -s "$TMP/loop a" "$TMP/loop b"
check_dir "$MAIN" "$TMP/loop a/x" >/dev/null 2>&1; is "a walk that cannot finish fails closed" "$?" 1
allow "$MAIN" "$TMP/loop a/x" 2>/dev/null; is "and so does the approval" "$?" 1
launch_check "$MAIN" "$TMP/loop a/x" "a test" 2>/dev/null; is "a launch stops on it" "$?" 1
case "$(launch_check "$MAIN" "$MAIN/planted" "a test" 2>&1)" in *"Not launching"*"(from a test)"*) ok "a launch refusal names the route" ;; *) fail "no route in the refusal" ;; esac
launch_check "$MAIN" "$SHARED" "a test"; is "a launch goes ahead on a safe directory" "$?" 0
rm "$TMP/loop a" "$TMP/loop b"
REAL_STATE=$XDG_STATE_HOME; export XDG_STATE_HOME="$TMP/not a dir"; : > "$XDG_STATE_HOME"
allow "$MAIN" "$SHARED" 2>/dev/null; is "a failed record write is 3, not a refusal" "$?" 3
rm "$XDG_STATE_HOME"; export XDG_STATE_HOME="$REAL_STATE"
rm "$MAIN/planted" "$MAIN/self" "$TMP/alias" "$TMP/own link" "$TMP/chain" "$TMP/rel chain"
rm -f "$XDG_STATE_HOME/autocoder/codex-issue-dirs"; allow "$TMP/repo" "$SHARED"
is "an approval for another project does not count" "$(issue_dir "$LINKED" 2>/dev/null)" ""
rm "$XDG_STATE_HOME/autocoder/codex-issue-dirs"
printf '{"issueSource":"file","issueDir":"../shared issues"}' > "$MAIN/.autocoder.json"
is "a relative issueDir is relative to the main checkout" "$(issue_dir "$LINKED" AUTOCODER_CODEX_ISSUE_DIR="$SHARED")" "$SHARED"
printf '{"issueSource":"file","issueDir":"/"}' > "$MAIN/.autocoder.json"
is "issueDir / is not granted" "$(issue_dir "$LINKED" 2>/dev/null)" ""
printf '{"issueSource":"file"}' > "$MAIN/.autocoder.json"
rmdir "$MAIN/.issues"; ln -s "$SHARED" "$MAIN/.issues"
is "a symlinked .issues is not granted" "$(issue_dir "$LINKED" 2>/dev/null)" ""
rm "$MAIN/.issues"
is "a directory that does not exist is not" "$(issue_dir "$LINKED")" ""
mkdir "$MAIN/.issues"
printf 'open("%s", "w").close()\nfrom os import nothing\n' "$TMP/hijacked" > "$LINKED/json.py"
run_in "$LINKED" codex codex-autocoder.sh review-blocked >/dev/null
[ ! -e "$TMP/hijacked" ] && ok "a json.py in the repository is not run by the launcher" || fail "the launcher imported the repository's json.py"
rm "$LINKED/json.py" "$MAIN/.autocoder.json"
is "with no config, ISSUE_SOURCE=file and ISSUE_DIR_PATH decide" "$(issue_dir "$LINKED" ISSUE_SOURCE=file ISSUE_DIR_PATH="$MAIN_ISSUES")" "$MAIN_ISSUES"

# The Codex installer symlinks the wrappers into the target repo's scripts/.
mkdir -p "$LINKED/scripts"
for f in codex-autocoder.sh codex-monitor-workers.sh; do ln -s "$REPO_ROOT/scripts/$f" "$LINKED/scripts/$f"; done
SYM=$(rm -f "$TMP/codex.args"; (cd "$LINKED" && PATH="$TMP/bin:$PATH" bash scripts/codex-monitor-workers.sh) >/dev/null 2>&1; cat "$TMP/codex.args" 2>/dev/null)
expect "monitor run through the installer's symlink" "$SYM" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$LGD][--add-dir][$OWN][/monitor-workers]"
SYM=$(rm -f "$TMP/codex.args"; (cd "$LINKED" && PATH="$TMP/bin:$PATH" bash scripts/codex-autocoder.sh review-blocked) >/dev/null 2>&1; cat "$TMP/codex.args" 2>/dev/null)
expect "shell loop run through the installer's symlink" "$SYM" "[--ask-for-approval][never][exec][--sandbox][workspace-write][--add-dir][$LGD][--add-dir][$OWN][-C]"

echo "git without --path-format echoes the option back"
mkdir -p "$TMP/oldgit"; REAL_GIT=$(command -v git)
cat > "$TMP/oldgit/git" <<STUB
#!/bin/bash
for a in "\$@"; do [ "\$a" = --path-format=absolute ] && { echo --path-format=absolute; echo .git; exit 0; }; done
exec "$REAL_GIT" "\$@"
STUB
chmod +x "$TMP/oldgit/git"
OLD=$(cd "$LINKED" && PATH="$TMP/oldgit:$PATH" bash -c "source '$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh'; agent_common_git_dir .")
[ "$OLD" = "$(cd "$LGD" && pwd -P)" ] && ok "falls back to the plain form, made absolute" || fail "old git: got '$OLD'"
OUT=$(cd "$TMP" && PATH="$TMP/bin:$PATH" bash -c "source '$REPO_ROOT/plugins/autocoder/scripts/agent-git-dir-fns.sh'; agent_codex_exec_flags '$TMP'; printf '[%s]' \"\${CODEX_FLAGS[@]}\"" 2>&1)
case "$OUT" in *"launching codex without --add-dir"*"[workspace-write]") ok "outside a checkout: warns and leaves --add-dir out" ;; *) fail "outside a checkout: got '$OUT'" ;; esac

echo "droid"
expect "droid fix N default is --auto high" "$(run droid droid-autocoder.sh fix 42)"          "[exec][--auto][high][/fix 42]"
expect "droid fix default"                  "$(run droid droid-autocoder.sh fix)"             "[exec][--auto][high][/fix]"
expect "droid monitor via autocoder"        "$(run droid droid-autocoder.sh monitor-workers)" "[exec][--auto][high][/monitor-workers]"
expect "droid-monitor-workers default"      "$(run droid droid-monitor-workers.sh)"           "[exec][--auto][high][/monitor-workers]"
expect "droid override"  "$(AUTOCODER_DROID_FLAGS='--auto medium' run droid droid-autocoder.sh fix 7)" "[exec][--auto][medium][/fix 7]"
expect "droid empty"     "$(AUTOCODER_DROID_FLAGS='' run droid droid-monitor-workers.sh)"              "[exec][/monitor-workers]"

echo "no wrapper forces a removed or bypass flag"
for f in codex-autocoder.sh codex-monitor-workers.sh droid-autocoder.sh droid-monitor-workers.sh; do
  if grep -nE -- '--full-auto|--dangerously|--skip-permissions-unsafe' "$REPO_ROOT/scripts/$f" | grep -v '^[0-9]*:#' | grep -q .; then
    fail "$f passes --full-auto or a bypass flag"
  else
    ok "$f"
  fi
done

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS+FAIL)) total"
[ "$FAIL" -eq 0 ]
