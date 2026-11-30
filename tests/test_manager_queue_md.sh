#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_manager_queue_md.sh — the manager's open and blocked queues come from
# the configured issue backend, not raw `gh` (#477).
#
# /manager-handoff Step 1 and /manager-resume Step 2 used `gh issue list` for the
# open unblocked queue and the blocked summary, which lists nothing on the file,
# Jira and Azure DevOps backends. Each doc's queue snippet is run here against a
# file backend in a private temp repo (never this checkout, whose issueSource may
# be the real tracker), and against a backend that fails.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REPO="$T/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q
printf '{"issueSource":"file"}\n' > "$REPO/.autocoder.json"
(
  cd "$REPO" || exit 1
  source "$SCRIPTS/issue-fns.sh" || exit 1
  issue_create --title "Open low" --body b --priority P3 >/dev/null || exit 1
  issue_create --title "Open high" --body b --priority P1 >/dev/null || exit 1
  issue_create --title "Stuck one" --body b --priority P2 >/dev/null || exit 1
  issue_escalate 3 --label needs-design --comment "why" >/dev/null || exit 1
) || { bad "could not seed the file backend"; exit 1; }

for f in plugins/autocoder/commands/manager-handoff.md plugins/autocoder/commands/manager-resume.md \
         .agent/workflows/manager-handoff.md .agent/workflows/manager-resume.md; do
  F="$ROOT/$f"
  if grep -q 'gh issue list --state open --json number,title,labels' "$F"; then
    bad "$f: still lists open or blocked issues with raw gh"
  else
    ok "$f: no raw gh query for the open or blocked queues"
  fi
  # The snippet: from sourcing issue-fns.sh to the first non-issue section after it.
  SNIP=$(awk '/^source "\$SCRIPT_DIR\/issue-fns.sh"/{on=1} on&&/^# (Worker topology|Worktree state)/{exit} on' "$F")
  if [ -z "$SNIP" ]; then bad "$f: no issue-queue snippet found"; continue; fi
  printf '%s\n' "$SNIP" > "$T/snip.sh"

  OUT=$(cd "$REPO" && SCRIPT_DIR="$SCRIPTS" bash "$T/snip.sh" 2>&1)
  echo "$OUT" | grep -q '^#2 .*: Open high$' && ok "$f: lists the open queue from the file backend" \
    || bad "$f: open queue missing from: $OUT"
  first=$(echo "$OUT" | grep -m1 '^#[12] ')
  case "$first" in "#2 "*) ok "$f: open queue is highest priority first" ;; *) bad "$f: first open line was '$first'" ;; esac
  if echo "$f" | grep -q handoff; then
    echo "$OUT" | grep -q '^#3 .*needs-design.*: Stuck one$' && ok "$f: lists the blocked issue" \
      || bad "$f: blocked issue missing from: $OUT"
  fi
  case "$f" in
    *handoff*) ;;
    *) if echo "$OUT" | grep -q '^#3 .*Stuck one'; then bad "$f: blocked issue appears in the open queue"
       else ok "$f: blocked issue stays out of the open queue"; fi ;;
  esac
  echo "$OUT" | grep -q 'gh pr\|gh:' && bad "$f: ran gh on a file backend: $OUT"

  # A failing backend is reported, never shown as an empty queue.
  mkdir -p "$T/fail"
  for s in "$SCRIPTS"/*; do ln -sf "$s" "$T/fail/"; done
  rm -f "$T/fail/issues-file.py"; printf '#!/bin/sh\nexit 3\n' > "$T/fail/issues-file.py"; chmod +x "$T/fail/issues-file.py"
  OUT=$(cd "$REPO" && SCRIPT_DIR="$T/fail" bash "$T/snip.sh" 2>&1)
  echo "$OUT" | grep -q 'could not list open issues from the file backend' \
    && ok "$f: a failing backend is reported for the open queue" || bad "$f: no failure report in: $OUT"
  case "$f" in
    *handoff*) echo "$OUT" | grep -q 'could not list blocked issues from the file backend' \
      && ok "$f: a failing backend is reported for the blocked list" || bad "$f: no blocked failure report in: $OUT" ;;
  esac
done

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
