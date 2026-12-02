#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_magic_strings.sh: magic strings match only on purpose (#526).
# The ratchet (scripts/magic-strings-lint.py against tests/magic-strings-baseline.txt)
# passes on this tree, fails on a new bare-word `grep -q` in a script or a new
# unanchored negative assertion in a test, and lets a count go down. Also covers the
# marker helpers (marker-fns.sh, marker_lib.py). Fixture lines spell grep as "$G" so
# this file's own text is not counted.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LINT="$ROOT/scripts/magic-strings-lint.py"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
G=grep

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# --- the repo itself is at or under its baseline ------------------------------------
OUT=$(python3 "$LINT" 2>&1); RC=$?
if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | "$G" -q '^magic-strings-lint: OK '; then
  ok "this tree passes the ratchet"
else
  bad "this tree fails the ratchet (rc=$RC): $OUT"
fi

# --- a private tree: each case starts from an empty baseline -------------------------
fresh() {
  rm -rf "$TMP/r"; mkdir -p "$TMP/r/plugins/autocoder/scripts" "$TMP/r/tests"
  : > "$TMP/r/tests/magic-strings-baseline.txt"
}
lint() { OUT=$(python3 "$LINT" --root "$TMP/r" 2>&1); RC=$?; }
# expect RC NAME: run the lint and check its exit status.
expect() {
  lint
  if [ "$RC" -eq "$1" ]; then ok "$2"; else bad "$2 (rc=$RC, want $1): $OUT"; fi
}

S="$TMP/r/plugins/autocoder/scripts/x.sh"
fresh; printf 'if tool | %s -q "ready"; then :; fi\n' "$G" > "$S"
expect 1 "script: a bare-word grep -q on tool output fails"
printf '%s\n' "$OUT" | "$G" -qF 'plugins/autocoder/scripts/x.sh:1:' \
  && ok "script: the failure names the file and line" || bad "script: no file:line in: $OUT"
fresh; printf 'tool | %s -qiE "ready|done" && :\n' "$G" > "$S"
expect 1 "script: a bare-word alternation with -iE fails"
for badform in '--quiet "ready"' '-q "ready\|done"'; do
  fresh; printf 'tool | %s %s && :\n' "$G" "$badform" > "$S"
  expect 1 "script: grep $badform fails"
done
fresh; printf 'tool | e%s -q ready && :\n' "$G" > "$S"
expect 1 "script: egrep -q on a bare word fails"
for good in '-qx "ready"' '-q "^ready$"' '-qE "^(ready|done)"' '-qF "@@ready@@"' '-q "\[ready\]"'; do
  fresh; printf 'tool | %s %s && :\n' "$G" "$good" > "$S"
  expect 0 "script: grep $good passes"
done
fresh; printf 'tool | %s -q "ready" && :  # magic-ok: the tool prints nothing else\n' "$G" > "$S"
expect 0 "script: a line marked magic-ok is not counted"
fresh; printf '# tool | %s -q "ready"\n' "$G" > "$S"
expect 0 "script: a comment is not counted"

T="$TMP/r/tests/test_x.sh"
fresh; printf 'check "x" %s\n' "'! $G -q \"word\" \"\$F\"'" > "$T"
expect 1 "shell test: an unanchored negative grep fails"
fresh; printf '%s -qv "word" "$F" && echo y\n' "$G" > "$T"
expect 1 "shell test: -qv on a bare word fails"
for good in '-q "^word"' '-qx "word"' '-qE "word$"' '-qF "@@word@@"'; do
  fresh; printf '! %s %s "$F" && echo y\n' "$G" "$good" > "$T"
  expect 0 "shell test: negated $good passes"
done
fresh; printf '! %s -qF "^word" "$F" && echo y\n' "$G" > "$T"
expect 1 "shell test: ^ under -F is a literal, not an anchor"
fresh; printf '%s -q "word" "$F" && bad "word leaked"\n' "$G" > "$T"
expect 1 "shell test: a match followed by && bad fails"
fresh; printf '! printf x | %s -q word && echo y\n' "$G" > "$T"
expect 1 "shell test: a negated pipeline into grep -q fails"
fresh; printf '%s -q "word" "$F" && echo y\n' "$G" > "$T"
expect 0 "shell test: a positive grep is not counted"

P="$TMP/r/tests/test_x.py"
fresh; printf 'def test_x(r):\n    assert "word" not in r.stdout\n' > "$P"
expect 1 "python test: a literal not in stdout fails"
fresh; printf 'def test_x(fx):\n    assert "ok" in out and "word" not in fx.comments(7)\n' > "$P"
expect 1 "python test: a literal not in a comment body fails"
fresh; printf 'def test_x(r):\n    assert f"run {1}" not in r.stdout\n' > "$P"
expect 1 "python test: an f-string not in stdout fails"
fresh; cat > "$P" <<'PY'
def test_x(r, data, out):
    assert "word" not in r.stdout.splitlines()
    assert "\nword\n" not in out
    assert "@@word@@" not in out
    assert "key" not in data
    assert "key" not in rows_of(out)[1]
    assert "word" not in out  # magic-ok: the command prints nothing on success
PY
expect 0 "python test: parsed, anchored, delimited, non-text and marked forms pass"

# --- the ratchet: counts may go down, never up ---------------------------------------
fresh
printf 'a | %s -q "one" && :\nb | %s -q "two" && :\n' "$G" "$G" > "$S"
python3 "$LINT" --root "$TMP/r" --update >/dev/null 2>&1
if "$G" -qxF 'script-bare-grep plugins/autocoder/scripts/x.sh 2' "$TMP/r/tests/magic-strings-baseline.txt"; then
  ok "ratchet: --update records today's count"
else
  bad "ratchet: baseline is $(cat "$TMP/r/tests/magic-strings-baseline.txt")"
fi
expect 0 "ratchet: passes at the baseline"
printf 'c | %s -q "three" && :\n' "$G" >> "$S"
expect 1 "ratchet: one more instance than the baseline fails"
printf 'a | %s -q "one" && :\n' "$G" > "$S"
expect 0 "ratchet: fewer instances than the baseline pass"
printf '%s\n' "$OUT" | "$G" -qF 'x.sh: 1 (baseline 2); lock the drop in with --update' \
  && ok "ratchet: a drop says to run --update" || bad "ratchet: no --update hint in: $OUT"
printf 'script-bare-grep x.sh\n' > "$TMP/r/tests/magic-strings-baseline.txt"
expect 1 "ratchet: a malformed baseline line is an error, not a pass"

# --- the marker helpers ---------------------------------------------------------------
# shellcheck source=../plugins/autocoder/scripts/marker-fns.sh
source "$ROOT/plugins/autocoder/scripts/marker-fns.sh"
[ "$(marker_line DONE)" = "@@DONE@@" ] && [ "$(marker_line DONE run-7.a)" = "@@DONE:run-7.a@@" ] \
  && ok "marker_line: @@name@@ and @@name:nonce@@" || bad "marker_line: $(marker_line DONE) / $(marker_line DONE run-7.a)"
L="$TMP/log"
printf 'the job is DONE\nsee @@DONE@@ below\n' > "$L"
marker_grep DONE "$L"; rc=$?
[ "$rc" -eq 1 ] && ok "marker_grep: a line that mentions the marker is not the marker" || bad "marker_grep: matched free text (rc=$rc)"
marker_line DONE >> "$L"
marker_grep DONE "$L" && ok "marker_grep: finds the marker line" || bad "marker_grep: missed the marker line"
marker_grep DONE "$L" run-1; rc=$?
[ "$rc" -eq 1 ] && ok "marker_grep: another nonce does not match" || bad "marker_grep: nonce ignored (rc=$rc)"
marker_line DONE run-1 | marker_grep DONE - run-1 && ok "marker_grep: reads stdin with -" || bad "marker_grep: stdin"
marker_line 'DONE x' >/dev/null 2>&1; rc1=$?
marker_grep 'a.*' "$L" 2>/dev/null; rc2=$?
marker_grep DONE "$TMP/missing" 2>/dev/null; rc3=$?
[ "$rc1" -eq 2 ] && [ "$rc2" -eq 2 ] && [ "$rc3" -eq 2 ] \
  && ok "marker helpers: a bad name or an unreadable file is 2, not a miss" || bad "marker helpers: rc $rc1 $rc2 $rc3"

PYOUT=$(PYTHONPATH="$ROOT/plugins/autocoder/scripts" python3 - <<'PY' 2>&1
from marker_lib import marker, has_marker
assert marker("DONE") == "@@DONE@@" and marker("DONE", "r1") == "@@DONE:r1@@"
assert not has_marker("job DONE\nsee @@DONE@@ here\n", "DONE")
assert has_marker("x\n@@DONE@@\ny\n", "DONE")
assert not has_marker("@@DONE@@  \n", "DONE") and not has_marker("@@DONE@@\r\n", "DONE")
assert not has_marker("@@DONE:r1@@\n", "DONE", "r2")
for bad_args in (("a b",), ("a.*",), ("x", "n n")):
    try:
        marker(*bad_args)
    except ValueError:
        continue
    raise SystemExit(f"no ValueError for {bad_args}")
print("python-ok")
PY
)
[ "$PYOUT" = "python-ok" ] && ok "marker_lib: marker and has_marker match whole lines only" || bad "marker_lib: $PYOUT"

# --- the rule is written down where reviewers read it --------------------------------
"$G" -qF '**Magic strings match only on purpose**' "$ROOT/REVIEW.md" \
  && ok "REVIEW.md carries the magic-strings rule" || bad "REVIEW.md has no magic-strings rule"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
