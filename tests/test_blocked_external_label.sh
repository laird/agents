#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_blocked_external_label.sh — the `blocked-external` blocking label (#518).
#
# A triage pass that decides an issue cannot start until something outside the
# repository exists (a credential, a mailbox, a grant from another team) had no
# label to say so: the issue stayed claimable and a worker claimed it minutes
# later. `blocked-external` is that label. This test checks that:
#   - the file backend treats it as blocking (not claimable, listed as blocked,
#     accepted by escalate),
#   - add-blocking-label.sh applies it, releases the lock and posts a comment
#     that names the prerequisite,
#   - every claimable filter and label list in the scripts names it, so no
#     path (gate, claim, dispatch, review page) still hands the issue out.
#
# Runs in a private temp repo on the file backend with `gh` stubbed, so nothing
# reaches a real tracker.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR AUTOCODER_REQUIRED_LABEL

# `gh` stub: add-blocking-label.sh lists and creates labels through gh even on
# the file backend. Record the calls; never reach a real repository.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<STUB
#!/bin/bash
echo "\$*" >> "$TMP/gh-calls"
case "\$1 \$2" in
  "label list") exit 0 ;;
  "label create") exit 0 ;;
esac
exit 1
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export BASH_ENV=""

git init -q "$TMP/repo"; cd "$TMP/repo" || exit 1
git config user.email t@example.com; git config user.name T
printf '{"issueSource": "file"}\n' > .autocoder.json
echo a > a; git add -A; git commit -qm base

IF() { ( source "$SCRIPTS/issue-fns.sh" >/dev/null 2>&1; "$@" ); }
new_issue() { IF issue_create --title "$1" --body "$2" | jq -r .number; }
labels_of() { IF issue_get "$1" | jq -r '[.labels[] | (.name? // .)] | sort | join(",")'; }
open_numbers()    { IF issue_list --state open    | jq -c '[.[].number] | sort'; }
blocked_numbers() { IF issue_list --state blocked | jq -c '[.[].number] | sort'; }

# ── file backend: blocked-external keeps a prioritised issue out of the queue ─
A=$(new_issue "Send invoices from billing@" "needs the billing mailbox")
IF issue_update "$A" --add-label P1 >/dev/null 2>&1
eq "a prioritised issue starts claimable" "$(open_numbers)" "[$A]"
IF issue_update "$A" --add-label blocked-external >/dev/null 2>&1
eq "blocked-external leaves the claimable list" "$(open_numbers)" "[]"
eq "blocked-external lists the issue as blocked" "$(blocked_numbers)" "[$A]"
if IF issue_any_claimable >/dev/null 2>&1; then
  bad "any-claimable is false when the only issue carries blocked-external"
else
  ok "any-claimable is false when the only issue carries blocked-external"
fi
IF issue_update "$A" --remove-label blocked-external >/dev/null 2>&1
eq "removing blocked-external makes the issue claimable again" "$(open_numbers)" "[$A]"

# escalate accepts it (the file backend refuses labels outside its blocking set)
B=$(new_issue "Call the partner API" "needs a service account")
IF issue_update "$B" --add-label P2 >/dev/null 2>&1
IF issue_claim "$B" >/dev/null 2>&1
if IF issue_escalate "$B" --label blocked-external --comment "Waits on a service account" >/dev/null 2>"$TMP/esc.err"; then
  ok "escalate --label blocked-external is accepted"
else
  bad "escalate --label blocked-external was refused: $(cat "$TMP/esc.err")"
fi
eq "escalate to blocked-external drops the working lock" "$(labels_of "$B")" "P2,blocked-external"

# ── add-blocking-label.sh: applies it, releases the lock, names the prerequisite
C=$(new_issue "Rotate the deploy key" "needs a grant from the security team")
IF issue_update "$C" --add-label P1 >/dev/null 2>&1
IF issue_claim "$C" >/dev/null 2>&1
eq "the claimed issue carries working" "$(labels_of "$C" | tr ',' '\n' | grep -c '^working$')" "1"
REASON="Waits on: write access to the deploy-keys vault. Provided by: the security team."
if bash "$SCRIPTS/add-blocking-label.sh" "$C" blocked-external "$REASON" >"$TMP/abl.out" 2>&1; then
  ok "add-blocking-label.sh accepts blocked-external"
else
  bad "add-blocking-label.sh refused blocked-external: $(cat "$TMP/abl.out")"
fi
eq "add-blocking-label.sh leaves blocked-external and drops working" "$(labels_of "$C")" "P1,blocked-external"
COMMENTS=$(IF issue_get "$C" | jq -r '[.body, (.comments[]?.body)] | join("\n")')  # the file backend appends comments to the body
case "$COMMENTS" in
  *"External Prerequisite"*"$REASON"*) ok "the blocking comment names the prerequisite and who provides it" ;;
  *) bad "blocking comment: $COMMENTS" ;;
esac
grep -q "label create blocked-external" "$TMP/gh-calls" \
  && ok "add-blocking-label.sh creates the blocked-external label when missing" \
  || bad "no 'gh label create blocked-external' call: $(cat "$TMP/gh-calls")"
eq "neither blocked issue is claimable" "$(open_numbers)" "[$A]"

# ── every claimable filter and label list names it ───────────────────────────
# A list that forgets the label hands the issue to a worker on that path.
for f in issues-gh.sh issues-jira.sh issues-ado.sh issues-file.py claim-issue.sh \
         dispatch-issue.sh fetch-blocked-issues.sh review-blocked-server.py \
         review-blocked-ui.html issue-events-lib.sh add-blocking-label.sh fix-config.sh; do
  grep -q 'blocked-external' "$SCRIPTS/$f" && ok "$f names blocked-external" || bad "$f does not name blocked-external"
done
eq "fix-loop-gate.sh names it in both its BLOCKING set and dispatch_take" \
  "$(grep -c 'blocked-external' "$SCRIPTS/fix-loop-gate.sh")" "2"
for var in BLOCKING_LABELS_JSON BLOCKED_LABELS_JSON; do
  grep "^$var=" "$SCRIPTS/issues-gh.sh" | grep -q '"blocked-external"' \
    && ok "issues-gh.sh $var includes it" || bad "issues-gh.sh $var lacks it"
done
for var in JIRA_BLOCKING_LABELS JIRA_BLOCKED_LABELS; do
  grep "^$var=" "$SCRIPTS/issues-jira.sh" | grep -qw 'blocked-external' \
    && ok "issues-jira.sh $var includes it" || bad "issues-jira.sh $var lacks it"
done
for var in ADO_BLOCKING_TAGS ADO_BLOCKED_TAGS; do
  grep "^$var=" "$SCRIPTS/issues-ado.sh" | grep -qw 'blocked-external' \
    && ok "issues-ado.sh $var includes it" || bad "issues-ado.sh $var lacks it"
done

# The /fix Blocking Labels table and /review-blocked document it, on both platforms.
for f in plugins/autocoder/commands/fix.md .agent/workflows/fix.md \
         plugins/autocoder/commands/review-blocked.md .agent/workflows/review-blocked.md; do
  grep -q '^| `blocked-external` |' "$ROOT/$f" && ok "$f documents blocked-external" || bad "$f lacks the blocked-external row"
done
grep -q 'add-blocking-label.sh.*"blocked-external"' "$ROOT/skills/autocoder/references/fix-triage.md" \
  && ok "fix-triage.md applies blocked-external through add-blocking-label.sh" \
  || bad "fix-triage.md has no add-blocking-label.sh blocked-external step"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
