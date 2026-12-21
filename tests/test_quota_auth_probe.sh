#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# quota_default_auth_probe (#453): for each probe shape (codex's `login status`,
# grok's `models`, the generic `auth status`, pi's `auth check --provider|--model`) the three
# outcomes are authenticated, logged out, and a CLI without the subcommand,
# which falls back to the credential check instead of "never usable". gemini and
# droid have no such command at all, so only their credentials are checked (#671).
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
LIB="$ROOT/plugins/autocoder/scripts/quota-failover-lib.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
usable()     { if quota_default_auth_probe "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1 — expected usable"; fi; }
not_usable() { if quota_default_auth_probe "$2" >/dev/null 2>&1; then bad "$1 — expected not usable"; else ok "$1"; fi; }

# shellcheck source=plugins/autocoder/scripts/quota-failover-lib.sh
source "$LIB"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/home" "$T/cwd"
export HOME="$T/home"
unset QUOTA_REPO PI_CODING_AGENT_DIR XAI_API_KEY GROK_API_KEY CODEX_API_KEY OPENAI_API_KEY \
  GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_GENAI_API_KEY FACTORY_API_KEY
cd "$T/cwd" || exit 1

# One stub for every agent. PROBE_MODE picks the answer:
#   ok       — authenticated, exit 0
#   out      — logged out (a definite "not logged in")
#   unknown  — the CLI has no such subcommand
# pi's stub records its argv and mimics pi 1.7: `auth status` is unknown,
# `auth check` needs --provider/--model and prints ready/not_ready.
cat > "$T/bin/agent" <<'STUB'
#!/bin/bash
base=$(basename "$0")
printf '%s\n' "$*" >> "${PROBE_ARGV:-/dev/null}"
if [ "$base" = pi ]; then
  if [ "$1 $2" = "auth status" ]; then
    echo 'Error: Unknown auth command "status". Use "pi auth login", "pi auth logout", "pi auth print-api-key", "pi auth print-bearer-token", or "pi auth check".'
    exit 1
  fi
  if [ "$1 $2" = "auth check" ]; then
    case "$PROBE_MODE" in
      ok) echo ready; exit 0 ;;
      out) echo not_ready; exit 1 ;;
      unknown) echo 'Error: Unknown auth command "check".'; exit 1 ;;
    esac
  fi
  exit 0
fi
case "$PROBE_MODE" in
  ok) echo "Logged in"; exit 0 ;;
  out) echo "Not logged in"; exit 1 ;;
  unknown) echo "error: unrecognized subcommand '$*'"; exit 2 ;;
esac
STUB
chmod +x "$T/bin/agent"
for a in codex grok pi; do cp "$T/bin/agent" "$T/bin/$a"; done
export PATH="$T/bin:/usr/bin:/bin"

for agent in codex grok; do
  PROBE_MODE=ok usable "$agent: authenticated is usable" "$agent"
  PROBE_MODE=out not_usable "$agent: logged out is not usable" "$agent"
  PROBE_MODE=unknown not_usable "$agent: unknown subcommand, no credential, is not usable" "$agent"
done
mkdir -p "$HOME/.codex" "$HOME/.grok"
: > "$HOME/.codex/auth.json"; : > "$HOME/.grok/auth.json"
for agent in codex grok; do
  PROBE_MODE=unknown usable "$agent: unknown subcommand falls back to the credential file" "$agent"
  PROBE_MODE=out not_usable "$agent: logged out stays not usable with a credential file" "$agent"
done

# ── grok (#669) ─────────────────────────────────────────────────────────────
# grok 1.0 has no `auth` command: words that name no command are a prompt, which it
# answers with an agent turn and exit 0. `grok models` exits 0 logged in or not.
cp "$T/bin/grok" "$T/grok.generic"
cat > "$T/bin/grok" <<'STUB'
#!/bin/bash
if [ "$*" = models ]; then printf '%s\n\nDefault model: grok-4.7\n' "$PROBE_MSG"; exit 0; fi
printf '%s\n' "$*" >> "$PROBE_ARGV"
echo "I'll check authentication status, starting with GitHub. You are logged in."
STUB
export PROBE_ARGV="$T/turns"
PROBE_MSG='You are logged in with grok.com.' usable "grok: a grok.com login is usable" grok
PROBE_MSG='You are using XAI_API_KEY.' usable "grok: an API key is usable" grok
PROBE_MSG='You are not authenticated.' not_usable "grok: not authenticated is not usable, though it exits 0" grok
[ ! -e "$T/turns" ] && ok "grok: the probe is never taken as a prompt" || bad "grok: the probe ran an agent turn on: $(cat "$T/turns")"
unset PROBE_ARGV
mv "$T/grok.generic" "$T/bin/grok"

# ── gemini and droid (#671) ──────────────────────────────────────────────────
# Neither has an `auth` command: gemini 0.74.1's default command is `$0 [query..]`
# and droid 1.38.0's is `[prompt...]`, so words that name no command are a prompt.
for agent in gemini droid; do
  cat > "$T/bin/$agent" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$PROBE_ARGV"
echo "I'll check authentication status. You are logged in."
STUB
  chmod +x "$T/bin/$agent"
done
export PROBE_ARGV="$T/turns"
rm -f "$T/turns"
mkdir -p "$HOME/.gemini" "$HOME/.factory"
not_usable "gemini: no credential is not usable" gemini
not_usable "droid: no credential is not usable" droid
GEMINI_API_KEY=k usable "gemini: an API key is usable" gemini
FACTORY_API_KEY=k usable "droid: an API key is usable" droid
: > "$HOME/.gemini/oauth_creds.json"
usable "gemini: a Google login is usable" gemini
rm "$HOME/.gemini/oauth_creds.json"
printf '{"security":{"auth":{"selectedType":"vertex-ai"}}}\n' > "$HOME/.gemini/settings.json"
usable "gemini: a saved login method is usable" gemini
# What gemini's own logout leaves behind: no login method, an empty account list.
printf '{"security":{"auth":{}},"ui":{"theme":"dark"}}\n' > "$HOME/.gemini/settings.json"
printf '{"active":null,"old":["a@example.com"]}\n' > "$HOME/.gemini/google_accounts.json"
not_usable "gemini: logged out is not usable" gemini
printf '{"theme":"dark"}\n' > "$HOME/.factory/settings.json"
not_usable "droid: preferences alone are not a login" droid
for f in auth.v2.file auth.v2.keyring; do
  : > "$HOME/.factory/$f"
  usable "droid: a saved login ($f) is usable" droid
  rm "$HOME/.factory/$f"
done
[ ! -e "$T/turns" ] && ok "gemini, droid: the probe never runs the CLI" || bad "gemini, droid: the probe ran an agent turn on: $(cat "$T/turns")"
unset PROBE_ARGV

# ── pi ───────────────────────────────────────────────────────────────────────
mkdir -p "$HOME/.pi/agent"
printf '{"theme":"dark"}\n' > "$HOME/.pi/agent/settings.json"
PROBE_MODE=ok not_usable "pi: no default provider or model is not usable" pi

printf '{"defaultProvider":"anthropic"}\n' > "$HOME/.pi/agent/settings.json"
: > "$T/argv"
PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: ready provider is usable" pi
grep -qx 'auth check --provider anthropic' "$T/argv" \
  && ok "pi: probes auth check with the default provider" || bad "pi: probes auth check with the default provider — $(cat "$T/argv")"
grep -q 'auth status' "$T/argv" && bad "pi: never calls auth status" || ok "pi: never calls auth status"
PROBE_MODE=out not_usable "pi: not_ready provider is not usable" pi

printf '{"defaultModel":"openai/gpt-5"}\n' > "$HOME/.pi/agent/settings.json"
: > "$T/argv"
PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: default model alone is usable" pi
grep -qx 'auth check --model openai/gpt-5' "$T/argv" \
  && ok "pi: probes auth check with the default model" || bad "pi: probes auth check with the default model — $(cat "$T/argv")"

# Project settings override the agent directory, key by key. The project is
# QUOTA_REPO (callers run from cron or another cwd), else $PWD.
mkdir -p "$T/repo/.pi" "$T/cwd/.pi" "$T/altdir"
printf '{"defaultProvider":"google"}\n' > "$T/repo/.pi/settings.json"
printf '{"defaultProvider":"wrong-cwd"}\n' > "$T/cwd/.pi/settings.json"
: > "$T/argv"
QUOTA_REPO="$T/repo" PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: QUOTA_REPO project settings are read" pi
grep -qx 'auth check --provider google --model openai/gpt-5' "$T/argv" \
  && ok "pi: QUOTA_REPO provider merges with the agent-dir model, not the cwd's" \
  || bad "pi: QUOTA_REPO provider merges with the agent-dir model, not the cwd's — $(cat "$T/argv")"
: > "$T/argv"
PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: \$PWD project settings are read without QUOTA_REPO" pi
grep -qx 'auth check --provider wrong-cwd --model openai/gpt-5' "$T/argv" \
  && ok "pi: falls back to \$PWD for the project" || bad "pi: falls back to \$PWD for the project — $(cat "$T/argv")"
printf '{"defaultProvider":"  ","defaultModel":""}\n' > "$T/repo/.pi/settings.json"
: > "$T/argv"
QUOTA_REPO="$T/repo" PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: blank project values do not override" pi
grep -qx 'auth check --model openai/gpt-5' "$T/argv" \
  && ok "pi: blank project values keep the agent-dir default" || bad "pi: blank project values keep the agent-dir default — $(cat "$T/argv")"
rm -rf "$T/cwd/.pi" "$T/repo/.pi"
printf '{"defaultProvider":"xai"}\n' > "$T/altdir/settings.json"
: > "$T/argv"
PI_CODING_AGENT_DIR="$T/altdir" PROBE_ARGV="$T/argv" PROBE_MODE=ok usable "pi: PI_CODING_AGENT_DIR is honoured" pi
grep -qx 'auth check --provider xai' "$T/argv" \
  && ok "pi: reads settings from PI_CODING_AGENT_DIR" || bad "pi: reads settings from PI_CODING_AGENT_DIR — $(cat "$T/argv")"

# An older pi without `auth check` degrades to the credential check.
printf '{"defaultProvider":"anthropic"}\n' > "$HOME/.pi/agent/settings.json"
: > "$HOME/.pi/agent/auth.json"
PROBE_MODE=unknown usable "pi: unknown auth command falls back to the credential file" pi

# The real probe's fallback recognises each wording: a grok whose CLI prints it
# (and has a credential file) is usable; the same CLI saying "not logged in" is not.
cat > "$T/bin/grok" <<'STUB'
#!/bin/bash
printf '%s\n' "$PROBE_MSG"
exit 1
STUB
chmod +x "$T/bin/grok"
for msg in 'Error: Unknown auth command "status".' 'error: unknown subcommand: status' \
           "error: unrecognized subcommand 'status'" 'Unknown command: auth' 'Error: no such subcommand "status"'; do
  PROBE_MSG="$msg" usable "fallback to the credential file on: $msg" grok
done
PROBE_MSG='Error: not logged in' not_usable "no fallback on: not logged in" grok

# ── run from a terminal (#630) ───────────────────────────────────────────────
# timeout(1) puts the probe in a background process group, where a CLI that
# touches the terminal is stopped: GNU timeout then reports 124 and uutils'
# hangs. claude reads stdin; grok opens /dev/tty itself, so an empty stdin alone
# does not help it. Each stub answers only when it cannot reach the terminal.
cat > "$T/bin/claude" <<'STUB'
#!/bin/bash
read -r _
echo '{"loggedIn": true}'
STUB
cat > "$T/bin/grok" <<'STUB'
#!/bin/bash
{ read -r _ < /dev/tty; } 2>/dev/null
echo 'Logged in'
STUB
chmod +x "$T/bin/claude" "$T/bin/grok"
cat > "$T/on-pty.py" <<'PY'
"""on-pty.py <seconds> <cmd...>: run cmd with a pty as its controlling terminal.
Exits with cmd's status, or 99 after killing it at the limit."""
import os, pty, select, signal, sys, time
limit, cmd = float(sys.argv[1]), sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
deadline = time.monotonic() + limit
while time.monotonic() < deadline:
    if select.select([fd], [], [], 0.1)[0]:
        try:
            os.read(fd, 4096)
        except OSError:
            pass  # the child closed its side; waitpid below reaps it
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 98)
os.kill(pid, signal.SIGKILL)  # the session leader; closing the pty hangs up the rest
os.close(fd)
os.waitpid(pid, 0)
sys.exit(99)
PY
for agent in claude grok; do
  rc=0
  python3 "$T/on-pty.py" 25 /bin/bash -c 'source "$1"; quota_default_auth_probe "$2"' _ "$LIB" "$agent" || rc=$?
  if [ "$rc" -eq 0 ]; then ok "terminal: $agent's probe cannot reach the tty"
  else bad "terminal: $agent's probe cannot reach the tty — rc=$rc (99 = hung)"; fi
done

# The limit holds without timeout(1), and takes the CLI's own children with it:
# one left alive would keep the command substitution waiting.
SECONDS=0; rc=0
out=$(quota_probe_run 1 /bin/sh -c 'echo started; sleep 30 & wait') || rc=$?
[ "$rc:$out" = "124:started" ] && [ "$SECONDS" -lt 20 ] \
  && ok "the probe is cut off at its limit, children included" \
  || bad "the probe is cut off at its limit, children included — rc=$rc out=$out after ${SECONDS}s"
rc=0; out=$(quota_probe_run 5 /bin/sh -c 'echo to-stderr >&2; exit 3') || rc=$?
[ "$rc:$out" = "3:to-stderr" ] && ok "the CLI's status and stderr come through" || bad "the CLI's status and stderr come through — rc=$rc out=$out"

# ── leftover edge cases (#633) ───────────────────────────────────────────────
# A CLI that exits 0 but leaves a child holding its output does not hold up the
# caller, and that child (an updater, say) is left alone.
SECONDS=0; rc=0
out=$(quota_probe_run 15 /bin/sh -c 'sleep 20 & echo $! > "$1"; echo "Logged in"' _ "$T/bg.pid") || rc=$?
[ "$rc:$out" = "0:Logged in" ] && [ "$SECONDS" -lt 10 ] \
  && ok "a background child does not hold up the caller" \
  || bad "a background child does not hold up the caller — rc=$rc out=$out after ${SECONDS}s"
kill "$(cat "$T/bg.pid")" 2>/dev/null && ok "the background child is left running" || bad "the background child is left running"

# gone <pid>: wait up to 5 s for it to exit. A zombie counts as gone.
gone() {
  local i
  for i in $(seq 50); do
    case "$(ps -o stat= -p "$1" 2>/dev/null)" in ""|Z*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}
# interrupt <signal> <launcher...>: signal the probe's wrapper while its CLI
# hangs. Sets HUNG to the CLI's pid and WRAPPER to the wrapper's.
interrupt() {
  local sig="$1" i; shift
  rm -f "$T/hung.pid"
  "$@" /bin/bash -c 'source "$1"; quota_probe_run 60 /bin/sh -c "echo \$\$ \$PPID > \"\$1\"; exec sleep 60" _ "$2"' \
    _ "$LIB" "$T/hung.pid" >/dev/null 2>&1 &
  for i in $(seq 100); do [ -s "$T/hung.pid" ] && break; sleep 0.1; done
  read -r HUNG WRAPPER < "$T/hung.pid"
  kill "-$sig" "$WRAPPER"
}
# The suite itself may run with hangups ignored (nohup), which bash cannot undo.
hup_default=(python3 -c 'import os, signal, sys
signal.signal(signal.SIGHUP, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])')
for sig in TERM HUP; do
  interrupt "$sig" "${hup_default[@]}"
  if gone "$HUNG"; then ok "SIG$sig takes the hung CLI with the probe"
  else bad "SIG$sig takes the hung CLI with the probe — still running"; kill -9 "$HUNG"; fi
  wait
done
# Under nohup the hangup is ignored, and stays ignored.
interrupt HUP nohup
sleep 1
kill -0 "$HUNG" 2>/dev/null && ok "nohup: SIGHUP does not end the probe" || bad "nohup: SIGHUP does not end the probe"
kill -TERM "$WRAPPER" 2>/dev/null
gone "$HUNG" && ok "nohup: SIGTERM still ends it" || { bad "nohup: SIGTERM still ends it"; kill -9 "$HUNG"; }
wait

# Without python3 no probe can run: the launcher says so, not "not logged in".
mkdir -p "$T/nopy"
for c in bash sh cat awk sed grep tr date dirname basename git head env mkdir; do
  p=$(command -v "$c") && ln -s "$p" "$T/nopy/$c"
done
cp "$T/bin/agent" "$T/nopy/codex"
launch() { PROBE_MODE=ok PATH="$1" AUTOCODER_STRICT_AGENT=0 /bin/bash -c 'source "$1"; quota_launch_agent "$2" "$3"' _ "$LIB" "${2:-}" "$T/cwd" 2>&1; }
out=$(launch "$T/nopy" codex)
case "$out" in
  *"not logged in"*) bad "no python3: the warning does not blame the login — $out" ;;
  *"codex cannot be checked (python3 is not installed"*) ok "no python3: the warning names it" ;;
  *) bad "no python3: the warning names it — $out" ;;
esac
out=$(launch "$T/nopy")
case "$out" in *"python3 is not installed"*) ok "no python3, no agent asked for: the warning names it" ;; *) bad "no python3, no agent asked for: the warning names it — $out" ;; esac

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
