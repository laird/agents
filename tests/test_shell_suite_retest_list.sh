#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_shell_suite_retest_list.sh — run-shell-suite.sh honours the merge gate's
# retest list (#698): AUTOCODER_GATE_RETEST_FILES, for the directory named by
# AUTOCODER_GATE_RETEST_DIR (#530). It used to ignore both and re-run all ~270 files.
#
# Runs a copy of the runner in a private root with its own tests/ directory, so it
# never runs the real suite.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
SANDBOX="$TMP/repo"; OTHER="$TMP/other"; SEEN="$TMP/seen"
mkdir -p "$SANDBOX/tests/lib" "$OTHER" "$SEEN"
cp "$ROOT/tests/run-shell-suite.sh" "$SANDBOX/tests/"
cp "$ROOT/tests/lib/merge-job-env.sh" "$ROOT/tests/lib/no-real-herdr.sh" "$SANDBOX/tests/lib/"
git -C "$SANDBOX" init -q
# Each stub test records that it ran, and what it saw of the two variables.
for n in a b c; do
  cat > "$SANDBOX/tests/test_${n}.sh" <<STUB
#!/bin/bash
echo "files=\${AUTOCODER_GATE_RETEST_FILES-unset} dir=\${AUTOCODER_GATE_RETEST_DIR-unset}" > "$SEEN/${n}"
STUB
done

run() {  # <files> <dir>: run the sandbox suite with the retest list set
  rm -f "$SEEN"/*
  AUTOCODER_PYTEST=none AUTOCODER_GATE_RETEST_FILES="$1" AUTOCODER_GATE_RETEST_DIR="$2" \
    bash "$SANDBOX/tests/run-shell-suite.sh" 2>&1
}
ran() { (cd "$SEEN" && ls | paste -sd' ' -); }

echo "=== the list, for this root: only the listed files run ==="
out=$(run "test_b.sh tests/test_c.sh" "$SANDBOX")
[ "$(ran)" = "b c" ] && ok "ran only test_b and test_c" || bad "ran: $(ran); output: $out"
grep -q '^Tests: 0 failed, 2 passed, 2 total$' <<<"$out" && ok "summary counts the listed files" || bad "summary: $out"

echo "=== the list, for this root through a symlink: still honoured ==="
ln -s "$SANDBOX" "$TMP/link"
run "test_a.sh" "$TMP/link" >/dev/null
[ "$(ran)" = "a" ] && ok "symlinked root honoured" || bad "ran: $(ran)"

echo "=== the list, for another directory: the full suite runs ==="
out=$(run "test_b.sh" "$OTHER")
[ "$(ran)" = "a b c" ] && ok "full suite for another root" || bad "ran: $(ran)"
grep -q '^Tests: 0 failed, 3 passed, 3 total$' <<<"$out" && ok "full summary" || bad "summary: $out"

echo "=== the list with no directory: the full suite runs ==="
run "test_b.sh" "" >/dev/null
[ "$(ran)" = "a b c" ] && ok "full suite without AUTOCODER_GATE_RETEST_DIR" || bad "ran: $(ran)"

echo "=== a non-test entry (a suite-wide check): the full suite runs ==="
run "test_b.sh state-isolation" "$SANDBOX" >/dev/null
[ "$(ran)" = "a b c" ] && ok "full suite for a list naming a suite-wide check" || bad "ran: $(ran)"

echo "=== a listed file missing from this tree is skipped, not failed ==="
out=$(run "test_b.sh test_new.sh" "$SANDBOX")
[ "$(ran)" = "b" ] && ok "ran the listed file that exists" || bad "ran: $(ran)"
grep -q '^Tests: 0 failed, 1 passed, 1 total$' <<<"$out" && ok "missing file not counted as a failure" || bad "summary: $out"

echo "=== only missing files listed: the full suite runs ==="
run "test_new.sh" "$SANDBOX" >/dev/null
[ "$(ran)" = "a b c" ] && ok "full suite when no listed file exists" || bad "ran: $(ran)"

echo "=== a glob in the list is not expanded ==="
run 'test_*.sh' "$SANDBOX" >/dev/null
[ "$(ran)" = "a b c" ] && ok "literal glob runs the full suite" || bad "ran: $(ran)"

echo "=== explicit arguments win over the list ==="
rm -f "$SEEN"/*
AUTOCODER_PYTEST=none AUTOCODER_GATE_RETEST_FILES="test_b.sh" AUTOCODER_GATE_RETEST_DIR="$SANDBOX" \
  bash "$SANDBOX/tests/run-shell-suite.sh" test_a.sh >/dev/null 2>&1
[ "$(ran)" = "a" ] && ok "arguments win" || bad "ran: $(ran)"

echo "=== no test sees either variable ==="
run "test_a.sh test_b.sh test_c.sh" "$SANDBOX" >/dev/null
seen=$(cat "$SEEN"/* | sort -u)
[ "$seen" = "files=unset dir=unset" ] && ok "both unset inside every test" || bad "a test saw: $seen"

echo "=== the banner names the list once, so the gate's leak check (#530) stays quiet ==="
out=$(run "test_b.sh" "$SANDBOX")
n=$(grep -vE '^[[:space:]]*(PASS|ok)' <<<"$out" | grep -cE 'AUTOCODER_GATE_RETEST_FILES([^=A-Za-z0-9_]|$)')
[ "$n" = 1 ] && ok "one banner line" || bad "$n lines name the list: $out"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
