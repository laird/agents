#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# Workers signal the manager's inbox where they stop and wait for it (#640): add-blocking-label.sh
# (`blocked`), fix.md after it opens a pull request (`finished`) and its verdict rule (`verdict-ready`).
# Runs in a private temp repo on the file backend with `gh` stubbed.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/plugins/autocoder/scripts"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/signal-callers.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR AUTOCODER_REQUIRED_LABEL
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "  ok: $1"; else FAIL=$((FAIL + 1)); printf '  FAIL: %s\n    expected [%s], got [%s]\n' "$1" "$3" "$2"; fi; }

mkdir "$TMP/bin"; printf '#!/bin/bash\n[ "$1" = label ]\n' > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"; export PATH="$TMP/bin:$PATH"
git init -q "$TMP/repo"; cd "$TMP/repo" || exit 1
git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
INBOX="$TMP/repo/.git/autocoder-manager-inbox.jsonl"
config() { printf '{"issueSource": "file", "manager": %s}\n' "$1" > .autocoder.json; rm -rf "$INBOX"*; }
signals() { [ ! -f "$INBOX" ] || jq -r '[.subject, .kind, .detail] | join("|")' "$INBOX"; }
IF() { ( source "$SRC/issue-fns.sh" >/dev/null 2>&1; "$@" ); }
new() { config "$1"; N=$(IF issue_create --title t --body b | jq -r .number); IF issue_update "$N" --add-label working >/dev/null 2>&1; }
block() { bash "${1:-$SRC}/add-blocking-label.sh" "$N" needs-clarification "Which region
do we bill from?" > "$TMP/out" 2>&1; RC=$?; }
blocked_ok() { eq "$1: exit 0, label on, claim released, usual last line" \
  "$RC:$(IF issue_get "$N" | jq -r '[.labels[] | (.name? // .)] | join(",")'):$(tail -1 "$TMP/out")" \
  "0:needs-clarification:🚫 Issue #$N blocked with label: needs-clarification"; }

echo "── add-blocking-label.sh"
new '{"eventWatch": true}'; block; blocked_ok "watch on"
eq "it sends blocked, with the label and the reason" "$(signals)" "issue-$N|blocked|needs-clarification: Which region do we bill from?"
new '{"eventWatch": true}'; bash "$SRC/add-blocking-label.sh" "$N" needs-design "Need to evaluate: [list options]" >/dev/null 2>&1
eq "a refused reason sends nothing" "$?:$(signals)" "2:"
new '{}'; block; blocked_ok "watch off"; eq "and nothing is sent" "$(signals)" ""
new '{"eventWatch": true}'; mkdir "$INBOX"; block; blocked_ok "unwritable inbox"
cp -R "$SRC" "$TMP/scripts"; rm "$TMP/scripts/manager-signal.sh"
new '{"eventWatch": true}'; block "$TMP/scripts"; blocked_ok "no signal script"

echo "── fix.md"
for f in plugins/autocoder/commands/fix.md .agent/workflows/fix.md; do
  # The pull-request hand-off, as written: from its label writes to its last message.
  sed -n '/^  issue_update "\$LAND_NUM" --remove-label "working"/,/^  echo "✅ PR created/p' "$ROOT/$f" > "$TMP/handoff.sh"
  handoff() { config "$1"; OUT=$(SCRIPT_DIR="$2" LAND_NUM=7 LAND_BRANCH=feature/issue-7 bash -euc 'issue_update() { echo "$*"; }; . "$1"' _ "$TMP/handoff.sh" 2>&1); RC=$?; }
  WANT=$'0:7 --remove-label working\n7 --add-label awaiting-integration\n✅ PR created for issue #7 — awaiting review'
  handoff '{"eventWatch": true}' "$SRC"
  eq "$f: an opened PR sends finished, after the labels" "$RC:$OUT" "$WANT"
  eq "$f: the signal names the branch" "$(signals)" "issue-7|finished|PR open for review: feature/issue-7"
  handoff '{"eventWatch": true}' /nonexistent; eq "$f: a missing script changes nothing" "$RC:$OUT" "$WANT"

  sed -n '/^ *: .*VERDICT:?/,/verdict-ready/p' "$ROOT/$f" > "$TMP/verdict.sh"
  config '{"eventWatch": true}'; SCRIPT_DIR="$SRC" ISSUE_NUM=7 VERDICT=FAIL bash "$TMP/verdict.sh"
  eq "$f: the verdict-ready block sends the verdict it was given" "$?:$(signals)" "0:issue-7|verdict-ready|pre-check FAIL"
  config '{"eventWatch": true}'; ERR=$(SCRIPT_DIR="$SRC" ISSUE_NUM=7 bash "$TMP/verdict.sh" 2>&1)
  eq "$f: with no verdict set it says so and sends nothing" "$(grep -c 'VERDICT: set it to' <<<"$ERR"):$(signals)" "1:"
done
# The Antigravity copy has never carried this rule.
eq "the rule against SendMessage still stands" "$(grep -c '^\*\*Do NOT send messages to other sessions when idle\.\*\* Do not use `SendMessage`' "$ROOT/plugins/autocoder/commands/fix.md")" 1

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
