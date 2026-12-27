#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_human_hold_policy.sh — onHumanHold `ask` and `claim-if-stale <duration>`
# (#618, sub-task of #613): human_hold_act in human-hold.sh, as the gate's pick
# and claim-issue.sh apply it. `skip` is covered by test_claim_human_hold.sh.
# Hermetic: file backend in a private temp repo with its own .autocoder.json and
# a local bare origin; AUTOCODER_BOT_LOGIN is set, so gh is never asked.
set -uo pipefail
PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
assert_has() { if printf '%s' "$3" | grep -Fq -- "$2"; then ok "$1"; else bad "$1 — '$2' not in: $3"; fi; }
assert_lacks() { if printf '%s' "$3" | grep -Fq -- "$2"; then bad "$1 — '$2' unexpectedly in: $3"; else ok "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
git init -q --bare -b master "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/main" 2>/dev/null
MAIN="$TMP/main"
cd "$MAIN" || exit 1
git config user.email test@example.com
git config user.name Test
git checkout -q -b master
echo test > README.md
git add README.md && git commit -q -m initial && git push -q origin master
git remote set-head origin master >/dev/null 2>&1 || true
ISSUES="$TMP/issues"

unset AUTOCODER_CONFIG ISSUE_DIR_PATH
export ISSUE_SOURCE=file
export AUTOCODER_BOT_LOGIN="swarm-self"
export AUTOCODER_RESUME_OWN_CLAIM=0
WORK_JSON="$TMP/work.json"

# jq, not date: BSD date (macOS) has no -d.
ago() { jq -nr --argjson d "$1" '(now | floor) - $d * 86400 | todateiso8601'; }
epoch() { jq -nr --arg t "$1" '$t | fromdateiso8601'; }

config() {  # config <onHumanHold value>
  printf '{"issueSource": "file", "issueDir": "%s", "assignment": {"humanHolds": ["assignee"], "botLogins": ["my-swarm-bot"], "handoffLabel": "swarm-take", "onHumanHold": "%s"}}\n' \
    "$ISSUES" "$1" > "$MAIN/.autocoder.json"
}

reset() {
  git -C "$MAIN" checkout -q master 2>/dev/null
  git -C "$MAIN" for-each-ref --format='%(refname:short)' refs/heads/feature/ | xargs -r git -C "$MAIN" branch -q -D
  rm -rf "$ISSUES" "$WORK_JSON"
  rm -f "$(git -C "$MAIN" rev-parse --absolute-git-dir)/autocoder-worker-state"
  mkdir -p "$ISSUES"/{open,working,blocked,closed}
}

# issue NUM PRIORITY "labels" [assignee] [assigned_at]
issue() {
  {
    printf -- '---\nnumber: %s\ntitle: Issue %s\npriority: %s\nlabels: [%s]\nstatus: open\n' "$1" "$1" "$2" "$3"
    [ -n "${4:-}" ] && printf 'assignee: %s\n' "$4"
    [ -n "${5:-}" ] && printf 'assigned_at: %s\n' "$5"
    printf -- '---\nBody %s.\n' "$1"
  } > "$ISSUES/open/$(printf '%03d' "$1").md"
}

file_of() { ls "$ISSUES"/*/"$(printf '%03d' "$1").md" 2>/dev/null | head -1; }
count() { local c; c=$(grep -cF -- "$2" "$(file_of "$1")" 2>/dev/null); echo "${c:-0}"; }

run_gate() {
  rm -f "$WORK_JSON"
  GATE_ERR=$(AUTOCODER_WORK_JSON="$WORK_JSON" bash "$SCRIPT_DIR/fix-loop-gate.sh" 2>&1 >/dev/null)
  GATE_RC=$?
  PLAN_ISSUE=$(jq -r '.issue // empty' "$WORK_JSON" 2>/dev/null)
}

run_claim() {
  local env="$TMP/claim.env"
  rm -f "$env"
  OUTPUT=$(INTEGRATION_BRANCH=master bash "$SCRIPT_DIR/claim-issue.sh" --out "$env" "$@" 2>&1)
  RC=$?
  CLAIM_STATUS="" ISSUE_NUM=""
  [ -f "$env" ] && source "$env"
}

ASK='<!-- autocoder-human-hold-ask -->'
STALE='<!-- autocoder-human-hold-stale'

# ── ask: one comment across many ticks and paths, never a claim ───────────
reset; config ask
issue 1 P1 "bug, P1" alice
for _ in 1 2 3; do run_gate; done
assert_eq "ask: every tick idle" 1 "$GATE_RC"
assert_has "ask: the hold is reported" "human-held #1: alice (assignee)" "$GATE_ERR"
assert_eq "ask: one question after three ticks" 1 "$(count 1 "$ASK")"
assert_has "ask: names the hand-off label" 'add the `swarm-take` label' "$(cat "$(file_of 1)")"
assert_has "ask: mentions the holder" "@alice" "$(cat "$(file_of 1)")"
run_claim 1
assert_eq "ask, /fix 1: refused" 1 "$RC"
run_claim
assert_eq "ask, priority pick: nothing claimed" "" "$ISSUE_NUM"
assert_eq "ask: still one question after the claim paths" 1 "$(count 1 "$ASK")"
assert_eq "ask: issue left open" "$ISSUES/open/001.md" "$(file_of 1)"

# ── claim-if-stale 7d: idle 8 days → claimed with a comment ───────────────
reset; config "claim-if-stale 7d"
issue 1 P1 "bug, P1" alice "$(ago 8)"
issue 2 P2 "bug, P2" bob "$(ago 1)"
run_gate
assert_eq "stale: the gate claims work" 0 "$GATE_RC"
assert_eq "stale: claims the 8-day-idle #1" 1 "$PLAN_ISSUE"
assert_has "stale: says why" "past 7d; claiming it" "$GATE_ERR"
assert_eq "stale: one take-over comment" 1 "$(count 1 "$STALE")"
assert_has "stale: the comment names the holder" "@alice" "$(cat "$(file_of 1)")"
assert_eq "stale: no take-over comment on the fresh #2" 0 "$(count 2 "$STALE")"

# ── claim-if-stale 7d: touched yesterday → skipped ────────────────────────
reset; config "claim-if-stale 7d"
issue 2 P2 "bug, P2" bob "$(ago 1)"
run_gate
assert_eq "fresh: idle" 1 "$GATE_RC"
assert_has "fresh: reported as held" "human-held #2: bob (assignee)" "$GATE_ERR"
assert_eq "fresh: no comment" 0 "$(count 2 "$STALE")"

# ── claim-if-stale, targeted /fix and the priority pick ───────────────────
reset; config "claim-if-stale 7d"
issue 1 P1 "bug, P1" alice "$(ago 8)"
run_claim 1
assert_eq "stale, /fix 1: claimed" 1 "$ISSUE_NUM"
reset; config "claim-if-stale 7d"
issue 1 P1 "bug, P1" alice "$(ago 1)"
issue 2 P2 "bug, P2" carol "$(ago 30)"
run_claim
assert_eq "stale, pick: skips the fresh #1, claims the stale #2" 2 "$ISSUE_NUM"

# ── claim-if-stale with no dated touch: left alone ────────────────────────
reset; config "claim-if-stale 7d"
issue 1 P1 "bug, P1" alice
run_gate
assert_eq "undated: idle" 1 "$GATE_RC"
assert_has "undated: says so" "no dated touch; not stale" "$GATE_ERR"

# ── an unparsable value falls back to skip, with a warning ────────────────
reset; config "claim-if-stale soon"
issue 1 P1 "bug, P1" alice "$(ago 30)"
run_gate
assert_eq "bad value: idle (skip)" 1 "$GATE_RC"
assert_has "bad value: warns" "reading as skip" "$GATE_ERR"
assert_eq "bad value: no comment" 0 "$(count 1 "$STALE")"

for v in "claim-if-stale 0d" "claim-if-stale 7 days" "claim-if-stale xd"; do
  reset; config "$v"
  issue 1 P1 "bug, P1" alice "$(ago 30)"
  run_gate
  assert_eq "bad value '$v': idle (skip)" 1 "$GATE_RC"
  assert_has "bad value '$v': warns" "reading as skip" "$GATE_ERR"
done
( source "$SCRIPT_DIR/human-hold.sh"
  for v in 7d 2w 0d xd "7 day" 'a[$(echo pwned >&2)]d'; do printf '%s=%s ' "$v" "$(_hh_seconds "$v" || echo no)"; done ) > "$TMP/sec.out" 2>&1
assert_eq "_hh_seconds: only <n>[smhdw], n > 0" "7d=604800 2w=1209600 0d=no xd=no 7 day=no a[\$(echo pwned >&2)]d=no " "$(cat "$TMP/sec.out")"

# ── skip: no comment of either kind ───────────────────────────────────────
reset; config skip
issue 1 P1 "bug, P1" alice "$(ago 30)"
run_gate; run_gate
assert_eq "skip: idle" 1 "$GATE_RC"
assert_eq "skip: no question" 0 "$(count 1 "$ASK")"
assert_eq "skip: no take-over comment" 0 "$(count 1 "$STALE")"

# ── the library: one take-over comment per idle spell; GitHub-shaped touches ──
reset; config "claim-if-stale 7d"
issue 1 P1 "bug, P1" alice "$(ago 9)"
(
  export AUTOCODER_CONFIG="$MAIN/.autocoder.json"
  source "$SCRIPT_DIR/issue-fns.sh"; source "$SCRIPT_DIR/human-hold.sh"
  human_hold_act 1 >/dev/null 2>&1; echo "rc=$?"
  human_hold_act 1 >/dev/null 2>&1; echo "rc=$?"
) > "$TMP/lib.out"
assert_eq "lib: stale twice → claim both times" "rc=1 rc=1" "$(tr '\n' ' ' < "$TMP/lib.out" | sed 's/ $//')"
assert_eq "lib: one take-over comment for one idle spell" 1 "$(count 1 "$STALE")"

lt() {  # lt <holder> <issue-json> → last-touch epoch or "none"
  ( export AUTOCODER_CONFIG="$MAIN/.autocoder.json"; source "$SCRIPT_DIR/human-hold.sh"
    printf '%s' "$2" | HH_HOLDER="$1" _hh_run last-touch - || echo none )
}
OLD=$(ago 10); NEW=$(ago 2)
J=$(jq -n --arg o "$OLD" --arg n "$NEW" '{comments: [
  {author: {login: "alice"}, createdAt: $o, body: "on it"},
  {author: {login: "swarm-self"}, createdAt: $n, body: "bot"},
  {author: {login: "dave"}, createdAt: $n, body: "anyone?"}]}')
assert_eq "lib: the holder's comment counts, a bot's and another person's do not" \
  "$(epoch "$OLD")" "$(lt alice "$J")"
assert_eq "lib: with no recorded holder, any person's touch counts" "$(epoch "$NEW")" "$(lt - "$J")"
J=$(jq -n --arg n "$NEW" '{events: [{event: "assigned", actor: {login: "manager"}, assignee: {login: "alice"}, createdAt: $n}]}')
assert_eq "lib: an assignment to the holder counts" "$(epoch "$NEW")" "$(lt alice "$J")"

# #740: Jira writes `.000+0000`, which `fromisoformat` refuses before Python 3.11. The stand-in refuses it too.
OLD_PY='
import datetime as _dt, re as _re
class _Old(_dt.datetime):
    @classmethod
    def fromisoformat(cls, text):
        if not _re.fullmatch(r"\d{4}-\d\d-\d\d(.\d\d:\d\d(:\d\d(\.\d{3}(\d{3})?)?)?([+-]\d\d:\d\d)?)?", text):
            raise ValueError("Invalid isoformat string: %r" % text)
        return super().fromisoformat(text)
_dt.datetime = _Old
'
lt_old() {  # lt_old <created-at> → last-touch epoch of a comment with that time, as an old Python reads it
  ( export AUTOCODER_CONFIG="$MAIN/.autocoder.json"; source "$SCRIPT_DIR/human-hold.sh"
    _HH_PY="$OLD_PY$_HH_PY"
    jq -n --arg t "$1" '{comments: [{author: {login: "alice"}, createdAt: $t, body: "on it"}]}' \
      | HH_HOLDER=alice _hh_run last-touch - || echo none )
}
assert_eq "old Python: a Jira comment time" 1767225600 "$(lt_old 2026-01-01T00:00:00.000+0000)"
assert_eq "old Python: a Jira comment time with an offset" 1767279600 "$(lt_old 2026-01-01T09:30:00.000-0530)"
assert_eq "old Python: a fraction of any length" 1767225600 "$(lt_old 2026-01-01T00:00:00.88Z)"
assert_eq "old Python: a GitHub time" 1767225600 "$(lt_old 2026-01-01T00:00:00Z)"
assert_eq "old Python: an unreadable time is no touch" none "$(lt_old yesterday)"
assert_eq "lib: nothing dated → none" none "$(lt alice '{"comments": []}')"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
