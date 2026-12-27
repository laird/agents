#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# tests/test_agent_start_parallel_issue_source.sh — Antigravity's swarm launcher
# (.agent/scripts/start-parallel-agents.sh) must honour the same issue-source
# contract as the plugin copy (#88).
#
# The two copies legitimately differ (Antigravity launch mechanics, ANTIGRAVITY_*
# env names), so the packager keeps the .agent copy hand-maintained (`local`,
# #153) and a byte comparison would fail forever. What must match is behaviour:
# the same --issue-source CLI surface (and no --issue-dir, #727), the dispatcher resolving the
# backend once, and the result reaching EVERY pane it launches, on every
# multiplexer. Each is a separate way to be half-wired, so each is asserted.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
PLUGIN="$ROOT/plugins/autocoder/scripts/start-parallel-agents.sh"
AGENT="$ROOT/.agent/scripts/start-parallel-agents.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# --help exits during argument parsing, before any multiplexer or worktree is
# touched, so running it is hermetic. Real output beats grepping the source: a
# flag can be documented in a comment and still not be parsed.
# issueDir in .autocoder.json is the only route to a custom file-backend
# directory now (#718/#727): neither copy takes --issue-dir any more.
for side in "plugin:$PLUGIN" "agent:$AGENT"; do
  label="${side%%:*}"; f="${side#*:}"
  help_out=$(bash "$f" --help 2>&1) || true
  echo "$help_out" | grep -qF -- --issue-source && ok "$label --help documents --issue-source" || bad "$label --help lacks --issue-source"
  echo "$help_out" | grep -qF -- --issue-dir && bad "$label --help still documents --issue-dir" || ok "$label --help no longer documents --issue-dir"  # magic-ok: checking free-form --help text for the absence of a removed flag
done

# Parsed, resolved, exported.
for needle in 'source "$SCRIPT_DIR/issue-source-lib.sh"' '--issue-source)' \
              'resolve_effective_issue_source "$CLI_ISSUE_SOURCE"' 'issue_env_exports'; do
  grep -qF -- "$needle" "$AGENT" && ok "agent copy has: $needle" || bad "agent copy is missing: $needle"
done
# magic-ok: checking the source for the absence of the removed flag's parse arm, not a delimited marker
grep -qF -- '--issue-dir)' "$AGENT" && bad "agent copy still parses --issue-dir" || ok "agent copy no longer parses --issue-dir"
[ -f "$ROOT/.agent/scripts/issue-source-lib.sh" ] && ok ".agent/scripts ships issue-source-lib.sh" || bad ".agent/scripts/issue-source-lib.sh missing"

# Every multiplexer branch propagates the env. Split the script at its MUX
# branches and require at least one send_issue_env_* call in each.
branch_has_env() { # branch_has_env <mux>
  awk -v mux="$1" '
    /^(if|elif) \[ "\$MUX" = "/ { inb = ($0 ~ "\"" mux "\"") ; next }
    /^(else|fi)$/ { inb = 0 }
    inb && /send_issue_env_/ { found = 1 }
    END { exit found ? 0 : 1 }' "$AGENT"
}
for mux in tmux cmux herdr; do
  branch_has_env "$mux" && ok "agent copy: the $mux branch sends the issue env" || bad "agent copy: the $mux branch never sends the issue env"
done

# Workers AND managers on every multiplexer: assert each launch target by name,
# so dropping any single send (e.g. only the herdr worker one) fails here.
need() { # need <min-count> <exact call>
  local n; n=$(grep -cF -- "$2" "$AGENT")
  [ "$n" -ge "$1" ] && ok "agent copy: $2 (x$n)" || bad "agent copy: expected $2 at least $1x, found $n"
}
need 2 'send_issue_env_tmux "$PANE_ID"'          # first worker + each further worker
need 2 'send_issue_env_tmux "$MANAGER_PANE"'     # manager-only pane + manager
need 1 'send_issue_env_cmux "$WS_REF"'           # cmux workers
need 1 'send_issue_env_cmux "$REVIEW_WS_REF"'    # cmux manager
need 1 'send_issue_env_herdr "$PANE_ID"'         # herdr workers
need 1 'send_issue_env_herdr "$MANAGER_PANE_ID"' # herdr manager
awk '/Creating manager-only tmux session/{m=1} m&&/send_issue_env_tmux/{f=1} m&&/write_launch_manifest/{exit} END{exit f?0:1}' "$AGENT" \
  && ok "agent copy: the manager-only pane gets the env" || bad "agent copy: the manager-only pane does not get the env"

# #717: an issue dir through a link planted in the checkout stops the agent copy's launch
# too, before any worktree is made or anything is written through the link. Refused right
# after the issue source resolves, so no multiplexer is reached.
PT=$(cd "$(mktemp -d)" && pwd -P)
mkdir -p "$PT/repo" "$PT/elsewhere"; git -C "$PT/repo" init -q -b main . && git -C "$PT/repo" commit -q --allow-empty -m init
ln -s "$PT/elsewhere" "$PT/repo/link"; printf '{"issueSource":"file","issueDir":"link/issues"}' > "$PT/repo/.autocoder.json"
# Stub CLIs: the launcher looks for a multiplexer and an agent before it resolves the issue
# source, and CI has no agent installed (#719).
mkdir "$PT/bin"; printf '#!/bin/sh\nexit 0\n' | tee "$PT/bin/claude" > "$PT/bin/tmux"; chmod +x "$PT/bin/claude" "$PT/bin/tmux"
P_OUT=$(cd "$PT/repo" && env -u ISSUE_SOURCE -u ISSUE_DIR_PATH PATH="$PT/bin:$PATH" bash "$AGENT" 1 --mux tmux 2>&1 </dev/null) && P_RC=0 || P_RC=$?
[ "$P_RC" -ne 0 ] && ok "agent copy: a planted issueDir link stops the launch" || bad "agent copy: launched through a planted issueDir link"
case "$P_OUT" in *"Not launching"*"configured issue source"*) ok "agent copy: and names the route" ;; *) bad "agent copy: no reason given: $(tail -3 <<< "$P_OUT")" ;; esac
[ ! -e "$PT/repo-wt-1" ] && [ -z "$(ls -A "$PT/elsewhere")" ] && ok "agent copy: and makes nothing" || bad "agent copy: a worktree or issue dir was made"
rm -rf "$PT"

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
