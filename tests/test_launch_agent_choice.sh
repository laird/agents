#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# Launchers start a swarm on an agent that can run: quota_launch_agent picks the
# requested agent when it is usable, else the first agent in the preference order
# that is installed, logged in and not out of quota anywhere on this host
# (a usage limit is the account's, not the repo's). start-parallel, add-worker
# and restart-worker all ask it.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"; mkdir -p "$BIN"
for a in claude codex grok; do printf '#!/bin/sh\nexit 0\n' > "$BIN/$a"; chmod +x "$BIN/$a"; done
REPO="$TMP/repo"; mkdir -p "$REPO"
NOW=1800000000

# Run quota_launch_agent in a clean shell. Usable agents are listed in $USABLE.
choose() {  # <requested> [extra env...]; prints "agent|stderr"
  local requested="$1"; shift
  env -i HOME="$TMP/home" PATH="$BIN:/usr/bin:/bin" \
    QUOTA_FAILOVER_STATE_DIR="$TMP/state" QUOTA_NOW_EPOCH="$NOW" \
    AUTOCODER_QUOTA_AUTH_CLAUDE="case \" \$USABLE \" in *' claude '*) exit 0;; esac; exit 1" \
    AUTOCODER_QUOTA_AUTH_CODEX="case \" \$USABLE \" in *' codex '*) exit 0;; esac; exit 1" \
    AUTOCODER_QUOTA_AUTH_GROK="case \" \$USABLE \" in *' grok '*) exit 0;; esac; exit 1" \
    "$@" bash -c '
      source "$1/repo-id-fns.sh"; source "$1/quota-failover-lib.sh"
      out=$(quota_launch_agent "$2" "$3" 2>"$4/err") || out="(none)"
      printf "%s|%s" "$out" "$(cat "$4/err")"' _ "$SCRIPTS" "$requested" "$REPO" "$TMP"
}
agent() { printf '%s' "${1%%|*}"; }
note()  { printf '%s' "${1#*|}"; }

echo "── choosing with no request ──"
r=$(choose "" USABLE="claude codex grok"); check "claude first when everything can run" "$(agent "$r")" claude
r=$(choose "" USABLE="codex grok");        check "claude logged out: codex" "$(agent "$r")" codex
r=$(choose "" USABLE="grok");              check "only grok can run: grok" "$(agent "$r")" grok

echo "── a usage limit seen in another repo counts here ──"
mkdir -p "$TMP/state"
printf '{"exhausted":{"claude":{"until":%s,"reset_text":"resets 12am"}}}' $((NOW + 3600)) > "$TMP/state/other-repo-1234.json"
r=$(choose "" USABLE="claude codex grok"); check "claude out of quota in another repo: codex" "$(agent "$r")" codex
r=$(choose claude USABLE="claude codex grok")
check "--agent claude while it is out of quota: codex" "$(agent "$r")" codex
case "$(note "$r")" in *"claude is out of quota"*"starting on codex"*) ok "says why it did not start claude";; *) bad "no reason given: $(note "$r")";; esac
r=$(choose claude USABLE="claude codex grok" AUTOCODER_STRICT_AGENT=1)
check "AUTOCODER_STRICT_AGENT=1 keeps --agent claude" "$(agent "$r")" claude
printf '{"exhausted":{"claude":{"until":%s}}}' $((NOW - 60)) > "$TMP/state/other-repo-1234.json"
r=$(choose "" USABLE="claude codex grok"); check "an exhaustion that has ended is ignored" "$(agent "$r")" claude
rm -f "$TMP/state/other-repo-1234.json"

echo "── explicit requests ──"
r=$(choose codex USABLE="claude codex");  check "--agent codex that can run is kept" "$(agent "$r")" codex
[ -z "$(note "$r")" ] && ok "no warning when the request can run" || bad "unexpected warning: $(note "$r")"
r=$(choose claude USABLE="codex")
check "--agent claude, not logged in: codex" "$(agent "$r")" codex
case "$(note "$r")" in *"cannot run"*) ok "says claude cannot run";; *) bad "wrong reason: $(note "$r")";; esac
r=$(choose gemini USABLE="claude codex")
check "--agent gemini, not installed: claude" "$(agent "$r")" claude
case "$(note "$r")" in *"not installed"*) ok "says gemini is not installed";; *) bad "wrong reason: $(note "$r")";; esac
r=$(choose claude USABLE="")
check "nothing can run: keep the request" "$(agent "$r")" claude
case "$(note "$r")" in *"no other configured agent"*) ok "warns that nothing else can run";; *) bad "no warning: $(note "$r")";; esac

echo "── nothing usable, nothing requested ──"
r=$(choose "" USABLE="")
check "falls back to the first installed agent" "$(agent "$r")" claude
case "$(note "$r")" in *"first one installed"*) ok "warns about the fallback";; *) bad "no warning: $(note "$r")";; esac

echo "── the repo's agentPreference decides the order ──"
printf '{"agentPreference": ["grok", "codex", "claude"]}' > "$REPO/.autocoder.json"
r=$(choose "" USABLE="claude codex grok"); check "agentPreference grok first: grok" "$(agent "$r")" grok
r=$(choose "" USABLE="claude codex");      check "grok cannot run: the next preference, codex" "$(agent "$r")" codex
rm -f "$REPO/.autocoder.json"

echo "── every launcher asks quota_launch_agent ──"
for f in start-parallel-agents.sh add-worker.sh restart-worker.sh; do
  if grep -q 'quota_launch_agent "\$AGENT"' "$SCRIPTS/$f"; then ok "$f uses quota_launch_agent"; else bad "$f picks its agent another way"; fi
  if grep -qE 'for a in claude gemini codex|if command -v claude &> /dev/null; then' "$SCRIPTS/$f"; then bad "$f still has its own first-installed detection"; else ok "$f has no first-installed detection of its own"; fi
done

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
