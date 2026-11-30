#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_merge_scoped_regate_select.sh — an overlapping re-sync re-gates only the tests its
# incoming files reach (#459), through the project's selection (AUTOCODER_GATE_SELECT_CMD) and
# the retest contract (AUTOCODER_GATE_RETEST_FILES), and runs the full gate whenever any incoming
# file cannot be mapped:
#   - every incoming code file maps: one scoped run of the selected tests, logged `scoped`,
#     published as basis scoped (closes the issue), documents left out of the selection;
#   - a file with no rule, a global path, no selection command, an empty selection: full gate,
#     and the log says why;
#   - a scoped run that fails is judged by a full run;
#   - a disjoint delta and a documents-only delta behave as before, logged as such.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"
MTI="$SCRIPT_DIR/merge-to-integration.sh"
ISSUE=19459

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export ISSUE_SOURCE=file
export AUTOCODER_TMP="$TMP/tmp"; mkdir -p "$AUTOCODER_TMP"
export ISSUE_DIR_PATH="$TMP/issues"
export AUTOCODER_GATE_CACHE_DIR="$TMP/gate-cache"
unset AUTOCODER_MERGE_ON_RED_BASE AUTOCODER_GATE_GLOBAL_PATHS AUTOCODER_SCOPED_REGATE AUTOCODER_GREEN_REF \
  AUTOCODER_DOCS_PATHS AUTOCODER_DOCS_CODE_PATHS AUTOCODER_DOCS_RESYNC_CMD AUTOCODER_GATE_SELECT_CMD AUTOCODER_GATE_RETEST_FILES

# A project selection: src/<x> -> tests/test_<x>; anything else has no rule. It records the
# paths it was given, so a test can see that documents were left out.
cat > "$TMP/select.sh" <<SEL
while IFS= read -r f; do
  echo "\$f" >> "$TMP/selected-input"
  case "\$f" in
    src/*) echo "tests/test_\${f##*/}" ;;
    *) echo "no rule for \$f" >&2; exit 1 ;;
  esac
done
SEL
SELECT="bash $TMP/select.sh"

# Origin with master-green (scoped mode on); worker on feature/code, which edits src/lib.sh
# line 1; a sibling clone on master.
setup() {
  rm -rf "$TMP/origin.git" "$TMP/worker" "$TMP/sibling" "$TMP/gate-cache" "$TMP/gate-runs" "$TMP/raced" "$TMP/issues" "$TMP/selected-input"
  mkdir -p "$TMP/issues/open" "$TMP/issues/working" "$TMP/issues/blocked" "$TMP/issues/closed"
  printf -- '---\nnumber: %s\ntitle: Scoped selection\npriority: P2\nlabels: [bug]\nstatus: open\n---\nBody.\n' "$ISSUE" > "$TMP/issues/open/${ISSUE}.md"
  git init --bare -q "$TMP/origin.git"
  git init -q "$TMP/worker"
  cd "$TMP/worker" || exit 1
  git config user.email t@example.com; git config user.name T
  git remote add origin "$TMP/origin.git"
  mkdir -p src docs; seq -f 'lib %g' 1 10 > src/lib.sh; echo other > src/other.sh
  seq -f 'line %g' 1 10 > README.md; echo guide > docs/guide.md
  git add -A; git commit -q -m init; git branch -M master; git push -q origin master
  git push -q origin master:master-green
  git fetch -q origin
  git checkout -q -b feature/code master
  sed -i '1s/.*/lib 1 (fixed)/' src/lib.sh
  git add -A; git commit -q -m "fix"
  git clone -q "$TMP/origin.git" "$TMP/sibling"
  git -C "$TMP/sibling" config user.email s@example.com; git -C "$TMP/sibling" config user.name S
}

gate_runs() { if [ -f "$TMP/gate-runs" ]; then wc -l < "$TMP/gate-runs"; else echo 0; fi; }
run_line()  { sed -n "${1}p" "$TMP/gate-runs"; }   # "<tree> rt=<retest list>"
issue_closed() { [ -f "$TMP/issues/closed/${ISSUE}.md" ]; }

# The gate records its tree and retest list. On its first run the sibling lands $1, so the
# first push is rejected and the job re-syncs. $2 is the verdict (default true).
racing_gate() {
  printf '%s\n' "$1" > "$TMP/sib-action.sh"
  printf '%s\n' 'echo "$(git rev-parse HEAD^{tree}) rt=${AUTOCODER_GATE_RETEST_FILES:-}" >> '"$TMP"'/gate-runs' \
    'if [ ! -f '"$TMP"'/raced ]; then touch '"$TMP"'/raced' \
    "  (cd $TMP/sibling && bash $TMP/sib-action.sh && git add -A && git commit -q -m sib && git push -q origin master)" \
    'fi' "${2:-true}"
}
SIB_LIB='sed -i "10s/.*/lib 10 (sibling)/" src/lib.sh'

mti() { bash "$MTI" --feature feature/code --issue $ISSUE --integration master --own-issue --test-cmd "$1" 2>&1; }

# ── (1) every incoming code file maps: one scoped run, logged, closes ──────
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate "$SIB_LIB; sed -i '2s/.*/line 2 (sib)/' README.md")"); RC=$?
[ "$RC" -eq 0 ] && ok "(1) scoped re-sync merges" || bad "(1) rc=$RC: $OUT"
[ "$(gate_runs)" -eq 2 ] && ok "(1) one full run, then one re-gate" || bad "(1) gate ran $(gate_runs) time(s); want 2"
[ "$(run_line 1 | cut -d' ' -f2)" = "rt=" ] && ok "(1) the first run is the full gate" || bad "(1) first run: $(run_line 1)"
[ "$(run_line 2 | cut -d' ' -f2-)" = "rt=tests/test_lib.sh" ] && ok "(1) the re-gate ran only the incoming file's tests" || bad "(1) re-gate run: $(run_line 2)"
echo "$OUT" | grep -qF "🧪 Re-gate: scoped: 1 files -> tests/test_lib.sh" && ok "(1) the log says scoped, with files and tests" || bad "(1) no scoped log line: $OUT"
[ "$(cat "$TMP/selected-input")" = "src/lib.sh" ] && ok "(1) documents are left out of the selection" || bad "(1) selection was given: $(cat "$TMP/selected-input")"
echo "$OUT" | grep -q "re-gated on the tests its incoming files reach (tests/test_lib.sh)" && ok "(1) success line names the scoped basis" || bad "(1) success line wrong: $OUT"
echo "$OUT" | grep -q "verified: tests passed on the published tree" && bad "(1) a scoped pass was called fully verified" || ok "(1) never claims a full verification"
[ "$(run_line 2 | cut -d' ' -f1)" = "$(git --git-dir="$TMP/origin.git" rev-parse 'master^{tree}')" ] && ok "(1) published tree is the scoped-gated tree" || bad "(1) published tree is not the re-gated one"
issue_closed && ok "(1) basis scoped closes the issue" || bad "(1) issue not closed: $(ls "$TMP"/issues/*/)"

# ── (2) an incoming file with no rule: full gate, and why ──────────────────
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate "$SIB_LIB; mkdir -p tools; echo x > tools/x.py")"); RC=$?
[ "$RC" -eq 0 ] && ok "(2) merges" || bad "(2) rc=$RC: $OUT"
[ "$(gate_runs)" -eq 2 ] && [ "$(run_line 2 | cut -d' ' -f2-)" = "rt=" ] && ok "(2) an unmapped file runs the full gate" || bad "(2) runs: $(cat "$TMP/gate-runs")"
echo "$OUT" | grep -q "🧪 Re-gate: full — the selection maps no tests for an incoming file (exit 1: no rule for tools/x.py)" && ok "(2) the log says why" || bad "(2) reason not logged: $OUT"
echo "$OUT" | grep -q "verified: tests passed on the published tree" && ok "(2) a full re-gate publishes a verified tree" || bad "(2) success line wrong: $OUT"

# ── (3) a global path among the incoming files: full, never asks the selection ─
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate "$SIB_LIB; echo '{}' > package.json")"); RC=$?
[ "$(gate_runs)" -eq 2 ] && [ "$(run_line 2 | cut -d' ' -f2-)" = "rt=" ] && ok "(3) a global path runs the full gate" || bad "(3) runs: $(cat "$TMP/gate-runs")"
echo "$OUT" | grep -q "🧪 Re-gate: full — package.json is a global path, which no test selection covers" && ok "(3) the log names the global path" || bad "(3) reason not logged: $OUT"

# ── (4) no selection command: full gate, as before ─────────────────────────
setup
OUT=$(mti "$(racing_gate "$SIB_LIB")"); RC=$?
[ "$(gate_runs)" -eq 2 ] && [ "$(run_line 2 | cut -d' ' -f2-)" = "rt=" ] && ok "(4) without a selection the overlap re-gates in full" || bad "(4) runs: $(cat "$TMP/gate-runs")"
echo "$OUT" | grep -q "🧪 Re-gate: full — no AUTOCODER_GATE_SELECT_CMD" && ok "(4) the log says no selection is set" || bad "(4) reason not logged: $OUT"

# ── (5) a selection that names nothing: full ───────────────────────────────
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="cat >/dev/null" mti "$(racing_gate "$SIB_LIB")"); RC=$?
[ "$(gate_runs)" -eq 2 ] && [ "$(run_line 2 | cut -d' ' -f2-)" = "rt=" ] && echo "$OUT" | grep -q "🧪 Re-gate: full — the selection named no tests" \
  && ok "(5) an empty selection runs the full gate" || bad "(5) runs: $(cat "$TMP/gate-runs"): $OUT"

# ── (6) the scoped run fails: a full run judges it ─────────────────────────
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate "$SIB_LIB" '[ -z "${AUTOCODER_GATE_RETEST_FILES:-}" ]')"); RC=$?
[ "$RC" -eq 0 ] && ok "(6) merges once the full gate passes" || bad "(6) rc=$RC: $OUT"
[ "$(gate_runs)" -eq 3 ] && [ "$(run_line 3 | cut -d' ' -f2-)" = "rt=" ] && ok "(6) a failed scoped run is followed by a full run" || bad "(6) runs: $(cat "$TMP/gate-runs")"
echo "$OUT" | grep -q "🧪 Re-gate: full — the scoped re-gate failed" && ok "(6) the log says the scoped run failed" || bad "(6) not logged: $OUT"
echo "$OUT" | grep -q "verified: tests passed on the published tree" && ok "(6) the full pass publishes as tested" || bad "(6) success line wrong: $OUT"

# ── (7) disjoint and documents-only deltas behave as before ────────────────
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate 'echo s > src/other.sh')"); RC=$?
[ "$(gate_runs)" -eq 1 ] && echo "$OUT" | grep -q "🧪 Re-gate: disjoint — 1 incoming files" && echo "$OUT" | grep -q "disjoint re-sync; gated tree" \
  && ok "(7) a disjoint delta is pushed without a re-gate" || bad "(7) disjoint: $(gate_runs) runs: $OUT"
[ -f "$TMP/selected-input" ] && bad "(7) the selection ran for a disjoint delta" || ok "(7) the selection is not asked about a disjoint delta"
setup
OUT=$(AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate 'echo more >> docs/guide.md')"); RC=$?
[ "$(gate_runs)" -eq 1 ] && echo "$OUT" | grep -q "🧪 Re-gate: docs-resync — 1 incoming files, all documents" && issue_closed \
  && ok "(7) a documents-only delta is pushed as docs-resync and closes" || bad "(7) docs-resync: $(gate_runs) runs: $OUT"

# ── (8) strict mode is untouched: AUTOCODER_SCOPED_REGATE=0 re-gates in full ─
setup
OUT=$(AUTOCODER_SCOPED_REGATE=0 AUTOCODER_GATE_SELECT_CMD="$SELECT" mti "$(racing_gate "$SIB_LIB")"); RC=$?
[ "$(gate_runs)" -eq 2 ] && [ "$(run_line 2 | cut -d' ' -f2-)" = "rt=" ] && echo "$OUT" | grep -q "🧪 Re-gate: full — the scoped re-gate is off" \
  && ok "(8) strict mode re-gates in full whatever the selection" || bad "(8) runs: $(cat "$TMP/gate-runs"): $OUT"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
