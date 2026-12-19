#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_git_net_timeout.sh — worker-path git network calls are bounded (#220).
#
# A stalled HTTPS connection left resolve_feature_sha's `git fetch` (merge-launch.sh)
# hanging for minutes, so the worker never returned and the issue sat under `working`.
# Now a stall turns into a fast, clean refusal; claimed-issue-numbers.sh fails open.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

command -v timeout >/dev/null || { echo "SKIP: no coreutils timeout"; echo "Tests: 0 failed, 0 passed, 0 total"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REAL_GIT=$(command -v git)

# A git that hangs on any network verb, like a stalled connection; everything else is real.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/git" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in fetch|ls-remote) exec sleep 300 ;; esac; done
exec "$REAL_GIT" "\$@"
STUB
chmod +x "$TMP/bin/git"

git init --bare -q "$TMP/origin.git"
git init -q "$TMP/w"; cd "$TMP/w" || exit 1
git config user.email t@example.com; git config user.name T
git remote add origin "$TMP/origin.git"
git commit -q --allow-empty -m base; git branch -M master
git checkout -q -b feature/issue-22001; git commit -q --allow-empty -m fix

# ── resolve_feature_sha: a stalled fetch refuses fast instead of hanging ────
START=$SECONDS
OUT=$(PATH="$TMP/bin:$PATH" AUTOCODER_GIT_TIMEOUT=2 bash -c \
  "source '$S/feature-ref-fns.sh'; resolve_feature_sha '$TMP/w' feature/issue-22001" 2>&1); RC=$?
ELAPSED=$((SECONDS - START))
eq "stalled fetch: resolve refuses (exit 1)" "1" "$RC"
[ "$ELAPSED" -lt 20 ] && ok "returned in ${ELAPSED}s, not hung" || bad "took ${ELAPSED}s"
echo "$OUT" | grep -q "not falling back to the local branch" && ok "refusal says why" || bad "output: $OUT"
echo "$OUT" | grep -q "timed out" && ok "a timed-out fetch refuses at once (no second stalled ls-remote)" || bad "no timeout message: $OUT"
[ "$ELAPSED" -lt 6 ] && ok "one deadline, not two (${ELAPSED}s)" || bad "took ${ELAPSED}s: fetch and ls-remote both waited"

# Healthy remote: unchanged behaviour (fetch succeeds through git_net).
git push -q origin feature/issue-22001
SHA=$(AUTOCODER_GIT_TIMEOUT=10 bash -c "source '$S/feature-ref-fns.sh'; resolve_feature_sha '$TMP/w' feature/issue-22001" 2>/dev/null)
eq "healthy remote: resolves to the pushed sha" "$(git rev-parse HEAD)" "$SHA"

# ── claimed-issue-numbers.sh: a stall fails open fast ──────────────────────
START=$SECONDS
OUT=$(PATH="$TMP/bin:$PATH" AUTOCODER_GIT_TIMEOUT=2 bash "$S/claimed-issue-numbers.sh" origin 2>/dev/null); RC=$?
ELAPSED=$((SECONDS - START))
eq "stalled ls-remote: fails open with []" "0 []" "$RC $OUT"
[ "$ELAPSED" -lt 20 ] && ok "claim scan returned in ${ELAPSED}s" || bad "claim scan took ${ELAPSED}s"

# ── git_net itself ──────────────────────────────────────────────────────────
# shellcheck source=../plugins/autocoder/scripts/git-net-fns.sh
source "$S/git-net-fns.sh"
eq "git_net passes through a normal command" "$(git rev-parse HEAD)" "$(git_net rev-parse HEAD)"
AUTOCODER_GIT_TIMEOUT=bogus git_net rev-parse HEAD >/dev/null 2>&1 && ok "a bad AUTOCODER_GIT_TIMEOUT falls back to the default" || bad "bad timeout value broke git_net"

# ── ssh's own prompts: no terminal under the limit (#631) ───────────────────
# ssh opens /dev/tty for a passphrase or a host key. timeout(1) puts git in a background
# process group, where that read stopped ssh until the limit. Run on a real pty.
cat > "$TMP/ssh" <<STUB
#!/bin/bash
[ -z "\${SSH_STALL:-}" ] || { echo \$\$ > "$TMP/ssh.pid"; sleep 300; exit 1; }
if read -r answer 2>/dev/null </dev/tty; then echo "read '\$answer'"; else echo "no terminal"; fi >> "$TMP/ssh.log"
echo "\${SSH_ASKPASS_REQUIRE:-unset}" > "$TMP/askpass"
exit 255
STUB
chmod +x "$TMP/ssh"
cat > "$TMP/on_pty.py" <<'PY'
import os, pty, signal, sys
pid, fd = pty.fork()          # the child leads a session whose terminal is the pty
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
signal.alarm(60)              # a hang must fail the test, not stall the suite
try:
    while os.read(fd, 4096):
        pass
except OSError:               # EIO: every holder of the pty has gone
    pass
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
# on_pty <bash flag> <path>: git_net over the stub ssh, its status in $TMP/rc
on_pty() {
  rm -f "$TMP/rc" "$TMP/ssh.log"
  PATH="$2" GIT_SSH_COMMAND="$TMP/ssh" AUTOCODER_GIT_TIMEOUT=8 "$PY" "$TMP/on_pty.py" "$BASH" "$1" -c \
    "source '$S/git-net-fns.sh'; git_net ls-remote ssh://host.invalid/r; echo \$? > '$TMP/rc'" >/dev/null 2>&1
}
if ! PY=$(command -v python3); then
  echo "SKIP: no python3, so no pty for the ssh prompt tests"
else
  START=$SECONDS
  on_pty +m "$PATH"
  ELAPSED=$((SECONDS - START))
  eq "ssh prompt on a terminal: git_net fails with git's own status, not the limit" "128" "$(cat "$TMP/rc" 2>/dev/null)"
  eq "ssh finds no terminal to prompt on" "no terminal" "$(cat "$TMP/ssh.log" 2>/dev/null)"
  [ "$ELAPSED" -lt 6 ] && ok "and returns at once (${ELAPSED}s)" || bad "took ${ELAPSED}s: stopped until the limit"
  # Without a terminal, a desktop's ssh would ask in a window and wait there until the limit.
  eq "and is told not to ask in a window instead" "never" "$(cat "$TMP/askpass" 2>/dev/null)"
  SSH_ASKPASS_REQUIRE=force on_pty +m "$PATH"
  eq "a caller's own SSH_ASKPASS_REQUIRE is kept" "force" "$(cat "$TMP/askpass" 2>/dev/null)"
  "$PY" -c 'import subprocess, sys; subprocess.run(sys.argv[1:], start_new_session=True)' \
    env -u SSH_ASKPASS_REQUIRE GIT_SSH_COMMAND="$TMP/ssh" "$BASH" -c \
    "source '$S/git-net-fns.sh'; git_net ls-remote ssh://host.invalid/r" >/dev/null 2>&1
  eq "a caller with no terminal keeps its askpass helper" "unset" "$(cat "$TMP/askpass" 2>/dev/null)"
  OUT=$("$PY" -c 'import subprocess, sys; subprocess.run(sys.argv[1:], start_new_session=True)' \
    env POSIXLY_CORRECT=1 "$BASH" -c "source '$S/git-net-fns.sh'; git_net rev-parse HEAD" 2>&1)
  eq "posix mode with no terminal still runs git" "$(git rev-parse HEAD)" "$OUT"

  # Under job control the command leads its process group, where a bare setsid(1) forks and
  # reports 0 at once: a failed fetch would look like a success.
  on_pty -m "$PATH"
  eq "job control on: the failure is still reported" "128" "$(cat "$TMP/rc" 2>/dev/null)"

  if command -v perl >/dev/null; then
    # macOS: timeout from coreutils, no setsid(1).
    mkdir -p "$TMP/nosetsid"
    for t in git timeout perl bash sleep; do ln -sf "$(command -v "$t")" "$TMP/nosetsid/$t"; done
    on_pty +m "$TMP/nosetsid"
    eq "no setsid(1): perl gives git its own session" "128 no terminal" "$(cat "$TMP/rc" "$TMP/ssh.log" 2>/dev/null | paste -sd' ' -)"
  fi
fi

# The limit still ends ssh too, not only git.
SSH_STALL=1 GIT_SSH_COMMAND="$TMP/ssh" AUTOCODER_GIT_TIMEOUT=2 git_net ls-remote ssh://host.invalid/r >/dev/null 2>&1
eq "a stalled ssh: times out" "124" "$?"
SSH_PID=$(cat "$TMP/ssh.pid" 2>/dev/null)
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$SSH_PID" 2>/dev/null || break; sleep 0.2; done
if [ -n "$SSH_PID" ] && ! kill -0 "$SSH_PID" 2>/dev/null; then ok "the limit ended ssh as well as git"; else bad "ssh (pid '$SSH_PID') outlived the limit"; fi

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
