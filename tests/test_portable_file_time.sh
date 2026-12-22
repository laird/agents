#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_portable_file_time.sh — tests set file times the same way on Linux and macOS (#694).
# BSD touch -d takes only an ISO timestamp; `@epoch` and relative text ("2 days ago") are GNU-only.
# tests/lib/file-time.sh (touch_at, touch_ago) is the portable way; this pins it and keeps the
# GNU-only forms out of the tests.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib/file-time.sh"
PASS=0; FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
mtime() { python3 -I -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

touch_at 1700000000 "$T/a" "$T/b"
[ "$(mtime "$T/a") $(mtime "$T/b")" = "1700000000 1700000000" ] && pass "touch_at sets every file's time" \
  || fail "touch_at: $(mtime "$T/a") $(mtime "$T/b")"

now=$(date +%s); touch_ago 7200 "$T/c"
age=$(( now - $(mtime "$T/c") ))
[ "$age" -ge 7195 ] && [ "$age" -le 7205 ] && pass "touch_ago sets a time that many seconds ago (missing file created)" \
  || fail "touch_ago 7200: age $age"

# A touch -d whose argument is not an ISO timestamp (YYYY-MM-DD...) fails on macOS.
# This file is left out: its own messages quote the pattern.
files=(); for f in "$HERE"/test_*.sh; do [ "$f" = "$HERE/test_portable_file_time.sh" ] || files+=("$f"); done
bad=$(grep -nE 'touch[[:space:]]+(-[a-z]*d|--date)([[:space:]=]|["'\''@0-9])' "${files[@]}" \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' \
  | grep -vE 'touch[[:space:]]+(-[a-z]*d|--date)[[:space:]=]*["'\'']?[0-9]{4}-[0-9]{2}-[0-9]{2}' || true)
[ -z "$bad" ] && pass "no test passes touch -d a GNU-only time (use touch_at / touch_ago)" \
  || fail "GNU-only touch -d in: $bad"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
