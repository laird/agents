#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_suite_merge_root_isolation.sh — the suite keeps away from the live merge
# state root it inherits (#520):
#   - the pytest half (and everything else) runs with a private AUTOCODER_TMP, never
#     the inherited one;
#   - a quiet inherited root is byte-identical after a clean run;
#   - a test that writes into it, or removes it, fails the run;
#   - a root with a live merge job (whose contents legitimately change) is checked
#     only for removal, so a neighbour's writes never fail the suite.
#
# Runs a copy of the runner and prelude over throwaway tests, as
# test_suite_state_isolation.sh does.

PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d)
SLEEPER=""
trap '[ -n "$SLEEPER" ] && kill "$SLEEPER" 2>/dev/null; rm -rf "$TMP"' EXIT

LIVE="$TMP/live-merge-root"
populate() {
  rm -rf "$LIVE"; mkdir -m 700 "$LIVE"
  echo 999999999 > "$LIVE/autocoder-merge-repo-1-7.pid"
  printf '#!/bin/bash\necho job\n' > "$LIVE/autocoder-merge-repo-1-7.run.sh"
  echo "gate running" > "$LIVE/autocoder-merge-repo-1-7.log"
  mkdir "$LIVE/autocoder-merge-repo-1-7.scripts.abc123"; echo x > "$LIVE/autocoder-merge-repo-1-7.scripts.abc123/m.sh"
}
snapshot() { (cd "$LIVE" && find . | LC_ALL=C sort && find . -type f | LC_ALL=C sort | while read -r f; do printf '== %s\n' "$f"; cat "$f"; done); }

mkroot() {
  local r="$TMP/$1"; shift
  rm -rf "$r"; mkdir -p "$r/tests/lib"
  cp "$ROOT/tests/run-shell-suite.sh" "$r/tests/"
  cp "$ROOT"/tests/lib/*.sh "$r/tests/lib/"
  echo "$r"
}
add_test() {  # add_test <root> <name> <body>
  printf '#!/bin/bash\nsource "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"\n%s\n' "$3" > "$1/tests/$2"
}
# The live root reaches a test only by its literal path, here LEAK_TARGET.
suite() { (cd "$1" && AUTOCODER_TMP="$LIVE" LEAK_TARGET="$LIVE" TMPDIR="$TMP" "${@:2}" bash tests/run-shell-suite.sh 2>&1); }

echo "=== a clean run, pytest half included, leaves a quiet inherited root untouched ==="
populate; BEFORE=$(snapshot)
R=$(mkroot clean)
add_test "$R" test_clean.sh '[ "$AUTOCODER_TMP" != "$LEAK_TARGET" ] || { echo "inherited the live root"; exit 1; }'
: > "$R/tests/test_fake.py"
# A stand-in pytest: records what AUTOCODER_TMP the python half gets.
printf '#!/bin/bash\nprintf "%%s\\n" "$AUTOCODER_TMP" > "%s/py-tmp.txt"\n' "$TMP" > "$TMP/fake-pytest"
OUT=$(suite "$R" env AUTOCODER_PYTEST="bash $TMP/fake-pytest"); RC=$?
[ "$RC" -eq 0 ] && ok "clean suite exits 0" || bad "clean suite rc=$RC: $OUT"
echo "$OUT" | grep -q "Tests: 0 failed, 2 passed, 2 total" && ok "clean summary" || bad "clean summary: $OUT"
PYTMP=$(cat "$TMP/py-tmp.txt" 2>/dev/null)
case "$PYTMP" in
  "$LIVE"|"") bad "the pytest half got AUTOCODER_TMP='$PYTMP'" ;;
  "$TMP"/suite-autocoder-tmp.*) ok "the pytest half gets the suite's private AUTOCODER_TMP" ;;
  *) bad "unexpected pytest-half AUTOCODER_TMP: $PYTMP" ;;
esac
[ "$(snapshot)" = "$BEFORE" ] && ok "inherited root byte-identical, canary removed" || bad "inherited root changed: $(diff <(echo "$BEFORE") <(snapshot))"
[ -z "$(find "$TMP" -maxdepth 1 -name 'suite-autocoder-tmp.*' -o -maxdepth 1 -name 'suite-merge-root-snaps.*' | head -1)" ] \
  && ok "the suite's private root and snapshots are removed" || bad "left behind: $(ls "$TMP")"

echo "=== a test that writes into the inherited root fails the run ==="
populate
R=$(mkroot writes)
add_test "$R" test_writes.sh 'echo 4242 > "$LEAK_TARGET/autocoder-merge-test-1.pid"'
OUT=$(suite "$R"); RC=$?
[ "$RC" -ne 0 ] && ok "leaky suite exits non-zero" || bad "leaky suite passed: $OUT"
echo "$OUT" | grep -q "FAIL  merge state isolation: $LIVE" && ok "failure names the root" || bad "no isolation line: $OUT"
echo "$OUT" | grep -qF "+ ./autocoder-merge-test-1.pid" && ok "failure names the leaked file" || bad "leaked file not named: $OUT"
echo "$OUT" | grep -q "Tests: 1 failed, 1 passed, 2 total" && ok "the leak counts in the summary" || bad "leaky summary: $OUT"

echo "=== with a live job in the root, a neighbour's write passes but a sweep still fails ==="
populate
sleep 300 & SLEEPER=$!
echo "$SLEEPER" > "$LIVE/autocoder-merge-repo-1-7.pid"
R=$(mkroot neighbour)
add_test "$R" test_neighbour.sh 'echo more >> "$LEAK_TARGET/autocoder-merge-repo-1-7.log"; echo 1 > "$LEAK_TARGET/autocoder-merge-repo-2-9.pid"'
OUT=$(suite "$R"); RC=$?
[ "$RC" -eq 0 ] && ok "writes into a live root do not fail the run" || bad "live-root writes failed the run: $OUT"
R=$(mkroot sweep)
add_test "$R" test_sweep.sh 'rm -rf "$LEAK_TARGET"'
OUT=$(suite "$R"); RC=$?
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "FAIL  merge state isolation: $LIVE the suite's canary" \
  && ok "removing the live root fails the run" || bad "removal not caught (rc=$RC): $OUT"
kill "$SLEEPER" 2>/dev/null; SLEEPER=""

echo "=== with no AUTOCODER_TMP, the default root is canary-checked ==="
FAKEHOME="$TMP/home"; DEF="$FAKEHOME/.local/state/autocoder/merge"
mkdir -p "$DEF"; chmod 700 "$DEF"; echo keep > "$DEF/autocoder-merge-x-1.log"
R=$(mkroot default)
add_test "$R" test_default.sh 'rm -f "$LEAK_TARGET"/.run-shell-suite-canary.*'
OUT=$(cd "$R" && env -u AUTOCODER_TMP -u XDG_STATE_HOME HOME="$FAKEHOME" AUTOCODER_TMP_BASE="$TMP" LEAK_TARGET="$DEF" TMPDIR="$TMP" bash tests/run-shell-suite.sh 2>&1); RC=$?
[ "$RC" -ne 0 ] && echo "$OUT" | grep -q "FAIL  merge state isolation: $DEF" \
  && ok "a sweep of the default root is caught" || bad "default-root sweep not caught (rc=$RC): $OUT"
[ "$(cat "$DEF/autocoder-merge-x-1.log")" = keep ] && [ -z "$(ls -A "$DEF" | grep canary)" ] \
  && ok "default root keeps its files, no canary left" || bad "default root: $(ls -A "$DEF")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
