#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_human_hold.sh — human-hold.sh decides whether a person holds an
# issue under the `assignment` policy (#614, sub-task of #613). Hermetic: issue
# JSON fixtures, a private temp repo with its own .autocoder.json, no network
# (AUTOCODER_BOT_LOGIN is set, so gh is never asked for the swarm's login).

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HH="$ROOT/plugins/autocoder/scripts/human-hold.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP" || exit 1
git init -q -b main repo && cd repo || exit 1
unset AUTOCODER_CONFIG
export AUTOCODER_BOT_LOGIN="swarm-self"
# shellcheck source=../plugins/autocoder/scripts/human-hold.sh
source "$HH"

conf() { printf '%s\n' "$1" > .autocoder.json; }
# held <json> — prints "<rc>|<output>"
held() { local out rc; out=$(issue_held_by_human "$1" 2>/dev/null); rc=$?; echo "$rc|$out"; }

POLICY='{"assignment":{"humanHolds":["assignee","working-label-without-claim-comment","comment:/^(taking|on it)/i"],"botLogins":["my-swarm-bot"],"handoffLabel":"swarm-take"}}'

# ── No assignment block → never held ──────────────────────────────────────────
conf '{"issueSource":"file"}'
eq "no block: assigned issue not held" "1|" "$(held '{"labels":[],"assignees":[{"login":"alice"}]}')"
eq "no block: not configured" "1" "$(human_hold_configured; echo $?)"
rm -f .autocoder.json
eq "no config file: not held" "1|" "$(held '{"assignees":[{"login":"alice"}]}')"

conf "$POLICY"
eq "block present: configured" "0" "$(human_hold_configured; echo $?)"

# ── assignee ──────────────────────────────────────────────────────────────────
eq "human assignee held" "0|alice assignee" "$(held '{"labels":[],"assignees":[{"login":"alice"}]}')"
eq "string assignee held" "0|bob assignee" "$(held '{"assignees":["bob"]}')"
eq "botLogins assignee not held" "1|" "$(held '{"assignees":[{"login":"My-Swarm-Bot"}]}')"
eq "swarm's own login not held" "1|" "$(held '{"assignees":[{"login":"swarm-self"}]}')"
eq "[bot] login not held" "1|" "$(held '{"assignees":[{"login":"renovate[bot]"}]}')"
eq "bot then human: the human" "0|carol assignee" "$(held '{"assignees":[{"login":"swarm-self"},{"login":"carol"}]}')"

conf '{"assignment":{"humanHolds":["assignee"],"humanAssigneeAllowlist":["dave"]}}'
eq "allowlist: listed assignee held" "0|dave assignee" "$(held '{"assignees":[{"login":"dave"}]}')"
eq "allowlist: unlisted assignee not held" "1|" "$(held '{"assignees":[{"login":"erin"}]}')"

# ── working label without a claim record ──────────────────────────────────────
conf "$POLICY"
W_BARE='{"labels":[{"name":"working"}],"comments":[{"author":{"login":"alice"},"body":"looking at this"}]}'
W_LOCK='{"labels":[{"name":"working"}],"comments":[{"author":{"login":"swarm-self"},"body":"🔒 claim host-123 1700000000000 start=1 wt=/x"}]}'
W_AUTO='{"labels":["working"],"comments":[{"author":"swarm-self","body":"Work started [autocoder-claim] run=abc"}]}'
W_RELEASED='{"labels":[{"name":"working"}],"comments":[{"body":"🔒 claim host-1 1700000000000"},{"body":"🔓 **Releasing claim**"}]}'
W_RECLAIMED='{"labels":[{"name":"working"}],"comments":[{"body":"🔓 released"},{"body":"🔒 claim host-2 1700000000001"}]}'
eq "working, no claim comment: held" "0|- working-label-without-claim-comment" "$(held "$W_BARE")"
eq "working + 🔒 claim marker: not held" "1|" "$(held "$W_LOCK")"
eq "working + [autocoder-claim]: not held" "1|" "$(held "$W_AUTO")"
eq "claim then release: held" "0|- working-label-without-claim-comment" "$(held "$W_RELEASED")"
eq "release then re-claim: not held" "1|" "$(held "$W_RECLAIMED")"
eq "no working label: not held" "1|" "$(held '{"labels":[{"name":"bug"}],"comments":[]}')"

# issue_working_without_claim is policy-free (the sweep uses it with no block)
rm -f .autocoder.json
eq "helper, no config: bare working" "0" "$(issue_working_without_claim "$W_BARE"; echo $?)"
eq "helper, no config: claimed" "1" "$(issue_working_without_claim "$W_LOCK"; echo $?)"
# #617: a worker that claims through start-issue-work.sh leaves only its work-started comment.
for t in "🤖 **Automated Fix Started**" "🚀 **Enhancement Implementation Started**" "🤖 **Implementation Started**"; do
  W_START=$(jq -cn --arg b "$t"$'\n\n**Branch**: `feature/issue-9`' '{labels:["working"],comments:[{body:$b}]}')
  eq "helper: work-started comment ($t) is a claim record" "1" "$(issue_working_without_claim "$W_START"; echo $?)"
done
W_QUOTE=$(jq -cn '{labels:["working"],comments:[{body:"I saw **Automated Fix Started** earlier; taking this"}]}')
eq "helper: quoting a start title is not a claim record" "0" "$(issue_working_without_claim "$W_QUOTE"; echo $?)"
W_WORD=$(jq -cn '{labels:["working"],comments:[{body:"ok **Implementation Started**"}]}')
eq "helper: a word before the title is not a claim record" "0" "$(issue_working_without_claim "$W_WORD"; echo $?)"
W_STARTREL=$(jq -cn '{labels:["working"],comments:[{body:"🤖 **Automated Fix Started**"},{body:"🔓 **Releasing claim**"}]}')
eq "helper: a release ends a work-started claim" "0" "$(issue_working_without_claim "$W_STARTREL"; echo $?)"
eq "helper reads stdin with -" "0" "$(printf '%s' "$W_BARE" | issue_working_without_claim -; echo $?)"
eq "helper, bad JSON: exit 2" "2" "$(issue_working_without_claim 'not json' 2>/dev/null; echo $?)"
conf "$POLICY"

# ── comment regex ─────────────────────────────────────────────────────────────
C_HUMAN='{"labels":[],"comments":[{"author":{"login":"frank"},"body":"Taking this one"}]}'
C_BOT='{"labels":[],"comments":[{"author":{"login":"my-swarm-bot"},"body":"taking this"}]}'
C_MID='{"labels":[],"comments":[{"author":{"login":"frank"},"body":"I am not taking it"}]}'
eq "comment regex by human: held" "0|frank comment:/^(taking|on it)/i" "$(held "$C_HUMAN")"
eq "comment regex by bot: not held" "1|" "$(held "$C_BOT")"
eq "comment regex anchored: no match" "1|" "$(held "$C_MID")"
conf '{"assignment":{"humanHolds":["comment:/taking/"]}}'
eq "no i flag: case matters" "1|" "$(held "$C_HUMAN")"
conf '{"assignment":{"humanHolds":["comment:/(unclosed/i","comment:nope","bogus-signal","assignee"]}}'
OUT=$(issue_held_by_human '{"assignees":["gina"],"comments":[{"author":"h","body":"x"}]}' 2>"$TMP/err"); RC=$?
eq "bad signals skipped, valid one still checked" "0|gina assignee" "$RC|$OUT"
if grep -q "bad regex" "$TMP/err" && grep -q "want comment:/regex/flags" "$TMP/err" && grep -q "unknown signal" "$TMP/err"; then
  ok "bad signals each warn on stderr"; else bad "bad signals each warn on stderr — got: $(cat "$TMP/err")"; fi

# ── long issues: the JSON goes on stdin, not the environment (~128 KB cap) ────
BIG=$(python3 -c 'import json; print(json.dumps({"labels":["working"],"assignees":["lee"],"comments":[{"author":"lee","body":"x"*200000}]}))')
eq "200 KB issue: held, exit 0" "0|lee assignee" "$(held "$BIG")"
eq "200 KB issue: working helper exit 0" "0" "$(issue_working_without_claim "$BIG"; echo $?)"
eq "singular assignee field held" "0|mo assignee" "$(held '{"assignee":"mo"}')"

# ── open PR by a human ────────────────────────────────────────────────────────
conf '{"assignment":{"humanHolds":["open-pr-by-human"],"botLogins":["my-swarm-bot"]}}'
eq "open human PR: held" "0|hank open-pr-by-human" "$(held '{"linkedPullRequests":[{"state":"OPEN","author":{"login":"hank"}}]}')"
eq "closed human PR: not held" "1|" "$(held '{"linkedPullRequests":[{"state":"MERGED","author":{"login":"hank"}}]}')"
eq "open bot PR: not held" "1|" "$(held '{"closedByPullRequestsReferences":[{"state":"OPEN","author":{"login":"my-swarm-bot"}}]}')"
eq "human branch: held" "0|ivy open-pr-by-human" "$(held '{"linkedBranches":[{"name":"ivy/fix","author":{"login":"ivy"}}]}')"
eq "no PR fields: not held" "1|" "$(held '{"labels":[]}')"

# ── default humanHolds and handoffLabel ───────────────────────────────────────
conf '{"assignment":{}}'
eq "default holds include assignee" "0|jo assignee" "$(held '{"assignees":["jo"]}')"
eq "default holds include working-without-claim" "0|- working-label-without-claim-comment" "$(held "$W_BARE")"
eq "default holds exclude comments" "1|" "$(held "$C_HUMAN")"

conf "$POLICY"
HANDOFF='{"labels":[{"name":"working"},{"name":"swarm-take"}],"assignees":[{"login":"alice"}],"comments":[{"author":{"login":"frank"},"body":"taking it"}]}'
eq "handoff label overrides every signal" "1|" "$(held "$HANDOFF")"

# ── accessors ─────────────────────────────────────────────────────────────────
eq "onHumanHold default skip" "skip" "$(human_hold_on_hold)"
eq "handoffLabel read" "swarm-take" "$(human_hold_handoff_label)"
eq "sweepReleasesHumanClaims default false" "false" "$(human_hold_sweep_releases)"
conf '{"assignment":{"onHumanHold":"claim-if-stale 7d","sweepReleasesHumanClaims":true}}'
eq "onHumanHold claim-if-stale" "claim-if-stale 7d" "$(human_hold_on_hold)"
eq "sweepReleasesHumanClaims true" "true" "$(human_hold_sweep_releases)"
eq "handoffLabel unset is empty" "" "$(human_hold_handoff_label)"
conf '{"assignment":{"onHumanHold":"grab"}}'
eq "onHumanHold unknown reads as skip" "skip" "$(human_hold_on_hold 2>/dev/null)"
conf '{"assignment":{"onHumanHold":"ask"}}'
eq "onHumanHold ask" "ask" "$(human_hold_on_hold)"

# ── config resolution and errors ──────────────────────────────────────────────
printf '%s\n' '{"assignment":{"humanHolds":["assignee"]}}' > "$TMP/other.json"
conf '{"issueSource":"file"}'
eq "AUTOCODER_CONFIG wins" "0|kim assignee" "$(AUTOCODER_CONFIG="$TMP/other.json" held '{"assignees":["kim"]}')"
conf '{bad json'
eq "unreadable config: exit 2" "2" "$(issue_held_by_human '{"assignees":["kim"]}' 2>/dev/null; echo $?)"

# No network: with AUTOCODER_BOT_LOGIN unset and no policy, gh is never called.
conf '{"issueSource":"file"}'
mkdir -p "$TMP/bin"; printf '#!/bin/sh\necho called >> "%s/gh-calls"\necho ghuser\n' "$TMP" > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
( unset AUTOCODER_BOT_LOGIN; PATH="$TMP/bin:$PATH"; issue_held_by_human '{"assignees":["x"]}' >/dev/null )
eq "no policy: gh not asked for a login" "no" "$([ -f "$TMP/gh-calls" ] && echo yes || echo no)"
conf '{"assignment":{"humanHolds":["assignee"]}}'
OUT=$( unset AUTOCODER_BOT_LOGIN; PATH="$TMP/bin:$PATH"; issue_held_by_human '{"assignees":["ghuser"]}'; echo "rc=$?"
       issue_held_by_human '{"assignees":["ghuser"]}'; echo "rc=$?" )
eq "gh login is the swarm's own login" "rc=1 rc=1" "$(echo $OUT)"
eq "gh asked once per shell" "1" "$(wc -l < "$TMP/gh-calls" | tr -d ' ')"
rm -f "$TMP/gh-calls"; printf '#!/bin/sh\necho called >> "%s/gh-calls"\nexit 1\n' "$TMP" > "$TMP/bin/gh"
( unset AUTOCODER_BOT_LOGIN; PATH="$TMP/bin:$PATH"; issue_held_by_human '{"assignees":["x"]}' >/dev/null; issue_held_by_human '{"assignees":["x"]}' >/dev/null )
eq "failed gh lookup is retried, not cached" "2" "$(wc -l < "$TMP/gh-calls" | tr -d ' ')"

echo ""
echo "human-hold: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
