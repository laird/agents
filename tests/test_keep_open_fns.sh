#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_keep_open_fns.sh — keep-open-fns.sh (#532): which configured
# keepOpenOnLandLabels an issue carries, and the return codes the close-outs act on:
# 0 matched, 1 none (or nothing configured, with no tracker read), 2 unreadable
# (a caller must not close on a guess). Labels may contain spaces.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# shellcheck source=../plugins/autocoder/scripts/keep-open-fns.sh
source "$ROOT/plugins/autocoder/scripts/keep-open-fns.sh"

git init -q "$TMP/repo"
READS="$TMP/reads"; : > "$READS"
issue_get() {   # a stub tracker: issue 1 labelled, 2 unlabelled, 3 unreadable, 4 garbage
  echo "$1" >> "$READS"
  case "$1" in
    1) echo '{"labels":[{"name":"P2"},{"name":"needs azure"},{"name":"needs-approval"}]}' ;;
    2) echo '{"labels":[]}' ;;
    3) return 1 ;;
    4) echo 'not json' ;;
  esac
}

out=$(keep_open_labels_on 1 "$TMP/repo"); rc=$?
[ "$rc" -eq 1 ] && [ ! -s "$READS" ] && ok "no .autocoder.json: none, and no tracker read" || bad "unconfigured rc=$rc reads=$(cat "$READS")"

printf '{"keepOpenOnLandLabels":["needs azure","needs-approval","future"]}\n' > "$TMP/repo/.autocoder.json"
out=$(keep_open_labels_on 1 "$TMP/repo"); rc=$?
[ "$rc" -eq 0 ] && [ "$out" = $'needs azure\nneeds-approval' ] && ok "matched labels, one per line, a space kept inside a label" || bad "match rc=$rc out=[$out]"
[ "$(keep_open_note "$out")" = 'Kept open: `needs azure`, `needs-approval` (`keepOpenOnLandLabels`); close it when that half is done.' ] \
  && ok "the note names each label once" || bad "note: $(keep_open_note "$out")"
keep_open_labels_on 2 "$TMP/repo" >/dev/null; rc=$?
[ "$rc" -eq 1 ] && ok "an issue with no labels: none" || bad "unlabelled rc=$rc"
keep_open_labels_on 3 "$TMP/repo" >/dev/null; rc=$?
[ "$rc" -eq 2 ] && ok "an unreadable issue: 2, never a silent none" || bad "unreadable rc=$rc"
keep_open_labels_on 4 "$TMP/repo" >/dev/null; rc=$?
[ "$rc" -eq 2 ] && ok "an unparseable answer: 2" || bad "garbage rc=$rc"

TOTAL=$((PASS + FAIL))
echo "$PASS passed / $FAIL failed / $TOTAL total"
[ "$FAIL" -eq 0 ]
