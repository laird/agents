#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_modernize_file_plan.sh — modernize-file-plan.sh (#491) files a PLAN.md's
# phases as one issue each, with the phase-key marker, labels (modernize, P1/P2,
# security on Phase 1, dependencies on Phase 3), an Agent: line, acceptance criteria
# from the exit criteria and Depends on: edges that issue-deps.sh enforces. A re-run
# files nothing; --dry-run calls no issue verb; a malformed plan names its line.
#
# Runs the file backend inside a throwaway git repo with a poisoned `gh`, so nothing
# here can reach a real tracker.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"
MFP="$SCRIPT_DIR/modernize-file-plan.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkrepo() {  # <dir>: a repo with its own file-backend tracker and a poisoned gh
  local d="$1"
  mkdir -p "$d/.issues/open" "$d/.issues/working" "$d/.issues/blocked" "$d/.issues/closed" "$d/bin"
  git -C "$d" init -q
  git -C "$d" remote add origin "https://example.test/acme/Legacy-App.git"
  printf '{ "issueSource": "file", "issueDir": "%s" }\n' "$d/.issues" > "$d/.autocoder.json"
  cat > "$d/bin/gh" <<EOF
#!/bin/bash
echo "REAL gh INVOKED FROM TEST: \$*" >> "$d/gh-was-called"
exit 97
EOF
  chmod +x "$d/bin/gh"
}
R="$TMP/repo"; mkrepo "$R"

# A PLAN.md with phases 0-7: Phase 5 names two dependencies, Phase 7 only Phase 5,
# and a ### heading that is not a phase ends Phase 6's section.
cat > "$R/PLAN.md" <<'EOF'
# Modernization Plan

## Executive Summary
Lead: not a phase line, outside the phase block

## Phase Breakdown

### Phase 0: Discovery & Assessment
Lead: migration-coordinator
Inventory the codebase.

#### Exit criteria
- Baseline test pass rate recorded
- Dependency inventory written

### Phase 1: Security Remediation
Lead: security
Fix the CVEs.

#### Exit criteria
- [ ] No CRITICAL or HIGH vulnerabilities remain

### Phase 2: Architecture & Design
Lead: architect

#### Exit criteria
- ADRs written for each migration decision

### Phase 3: Framework & Dependency Modernization
Depends on: Phase 2
Lead: coder

#### Exit criteria
- Builds on the target framework

### Phase 4: API Modernization
Lead: coder

#### Exit criteria
- * Public API unchanged or versioned

### Phase 5: Performance Optimization
Depends on: Phase 3, Phase 4
Lead: tester

#### Exit criteria
- No regression over the baseline

### Phase 6: Documentation
Lead: documentation

#### Exit criteria
- CHANGELOG and migration guide written

### Notes on phase 6
Not a phase.

### Phase 7: Final Validation & Release
Depends on: Phase 5

#### Exit criteria
- 100% of tests pass
- Release tagged

## Timeline & Milestones
Depends on: Phase 99 (outside the phase block, ignored)
EOF

run() { (cd "$R" && PATH="$R/bin:$PATH" bash "$MFP" "$@"); }
fns() { (cd "$R" && PATH="$R/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; $1") 2>/dev/null; }
issue_json() { fns "issue_get $1"; }
labels_of() { issue_json "$1" | jq -r '[.labels[].name] | sort | join(",")'; }
body_of() { issue_json "$1" | jq -r .body; }
num_for() { printf '%s\n' "$OUT" | awk -F'\t' -v p="phase-$1" '$1 == p { print $2 }'; }

# ── dry run first: no issue verb at all ──────────────────────────────────────
OUT=$(run --dry-run 2>&1); RC=$?
check "--dry-run exits 0" '[ "$RC" -eq 0 ]'
check "--dry-run prints one would-create line per phase (8)" '[ "$(printf "%s\n" "$OUT" | grep -c "would-create")" -eq 8 ]'
check "--dry-run shows the computed edges (Phase 5 on Phases 3 and 4)" 'printf "%s\n" "$OUT" | grep -q "depends on: Phase 3, Phase 4"'
check "--dry-run creates no issue" '[ -z "$(ls "$R/.issues/open")" ]'
check "--dry-run never calls gh" '[ ! -e "$R/gh-was-called" ]'

# --dry-run must not even load the issue layer: run it with issue-fns.sh made unreadable.
SANDBOX="$TMP/sandbox"; mkdir -p "$SANDBOX"; cp "$MFP" "$SANDBOX/"
printf 'echo "issue layer loaded" >&2; exit 99\n' > "$SANDBOX/issue-fns.sh"
DOUT=$( cd "$R" && PATH="$R/bin:$PATH" bash "$SANDBOX/modernize-file-plan.sh" --dry-run 2>&1 ); DRC=$?
check "--dry-run does not load the issue layer" '[ "$DRC" -eq 0 ] && ! printf "%s" "$DOUT" | grep -q "issue layer loaded"'

# ── first run files eight issues ─────────────────────────────────────────────
OUT=$(run 2>"$TMP/err"); RC=$?
check "first run exits 0" '[ "$RC" -eq 0 ]'
check "first run prints phase-0..7, each created" '[ "$(printf "%s\n" "$OUT" | grep -cE "^phase-[0-7]	[0-9]+	created$")" -eq 8 ]'
check "eight issues exist" '[ "$(ls "$R/.issues/open" | wc -l | tr -d " ")" -eq 8 ]'

P0=$(num_for 0); P1=$(num_for 1); P2=$(num_for 2); P3=$(num_for 3)
P4=$(num_for 4); P5=$(num_for 5); P6=$(num_for 6); P7=$(num_for 7)

check "every issue carries its phase-key marker (slug from origin)" '
  for n in 0 1 2 3 4 5 6 7; do body_of "$(num_for $n)" | grep -qx "<!-- modernize-phase key=legacy-app:phase-$n -->" || exit 1; done'
check "titles name the phase" '[ "$(issue_json "$P3" | jq -r .title)" = "Modernize phase 3: Framework & Dependency Modernization" ]'
check "Phase 0 labels: modernize, P1" '[ "$(labels_of "$P0")" = "P1,modernize" ]'
check "Phase 1 labels: modernize, P1, security" '[ "$(labels_of "$P1")" = "P1,modernize,security" ]'
check "Phase 2 labels: modernize, P2" '[ "$(labels_of "$P2")" = "P2,modernize" ]'
check "Phase 3 labels: modernize, P2, dependencies" '[ "$(labels_of "$P3")" = "P2,dependencies,modernize" ]'
check "Phases 4-7 are P2 with no tier label" '
  for n in "$P4" "$P5" "$P6" "$P7"; do [ "$(labels_of "$n")" = "P2,modernize" ] || exit 1; done'

check "Phase 0 has no Depends on line" '! body_of "$P0" | grep -q "^Depends on:"'
check "Phase 1 depends on Phase 0 by default" '[ "$(body_of "$P1" | grep "^Depends on:")" = "Depends on: #$P0" ]'
check "Phase 3 depends on Phase 2 as written" '[ "$(body_of "$P3" | grep "^Depends on:")" = "Depends on: #$P2" ]'
check "Phase 5 depends on Phases 3 and 4" '[ "$(body_of "$P5" | grep "^Depends on:")" = "Depends on: #$P3, #$P4" ]'
check "Phase 7 depends only on Phase 5, as written" '[ "$(body_of "$P7" | grep "^Depends on:")" = "Depends on: #$P5" ]'

check "Agent: line from Lead:" '[ "$(body_of "$P1" | grep "^Agent:")" = "Agent: security" ]'
check "no Lead: means migration-coordinator" '[ "$(body_of "$P7" | grep "^Agent:")" = "Agent: migration-coordinator" ]'
check "the body tells the worker to dispatch modernize:<role>" 'body_of "$P1" | grep -q "modernize:security"'
check "exit criteria become acceptance criteria checkboxes" '
  body_of "$P0" | grep -qx "## Acceptance Criteria" &&
  body_of "$P0" | grep -qx -- "- \[ \] Baseline test pass rate recorded" &&
  body_of "$P0" | grep -qx -- "- \[ \] Dependency inventory written"'
check "a checkbox in the plan is not doubled" 'body_of "$P1" | grep -qx -- "- \[ \] No CRITICAL or HIGH vulnerabilities remain"'
check "the rest of the phase text is kept" 'body_of "$P1" | grep -qx "Fix the CVEs."'
check "a non-phase ### heading ends the phase before it" '! body_of "$P6" | grep -q "Not a phase"'
check "lines outside the phase block are ignored" '! body_of "$P7" | grep -q "Phase 99"'
check "gh was never called" '[ ! -e "$R/gh-was-called" ]'

# ── issue-deps.sh enforces the edges ─────────────────────────────────────────
check "Phase 2 is blocked while Phase 1 is open" '[ "$(fns "issue_unmet_dependencies $P2")" = "#$P1" ]'
check "the claimable queue holds Phase 0 only" '[ "$(fns "issue_list --state open" | jq -r "[.[].number] | join(\",\")")" = "$P0" ]'
fns "issue_close $P0" >/dev/null; fns "issue_close $P1" >/dev/null
check "Phase 2 is free once Phase 1 closes" 'fns "issue_unmet_dependencies $P2" >/dev/null'

# ── re-run files nothing, including for closed phases ────────────────────────
OUT2=$(run 2>&1); RC=$?
check "re-run exits 0" '[ "$RC" -eq 0 ]'
check "re-run prints existing for all eight, with the same numbers" '
  [ "$(printf "%s\n" "$OUT2" | grep -cE "	existing$")" -eq 8 ] &&
  [ "$(printf "%s\n" "$OUT2" | awk -F"\t" "\$1==\"phase-0\"{print \$2}")" = "$P0" ]'
check "re-run created no issue" '[ "$(ls "$R/.issues/open" "$R/.issues/closed" | grep -c "\.md$")" -eq 8 ]'

# A plan that gains a phase files only the new one, chained to the last.
cat >> "$R/PLAN.md" <<'EOF'
EOF
python3 - "$R/PLAN.md" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
s = s.replace("## Timeline & Milestones", "### Phase 8: Handover\n\n#### Exit criteria\n- Runbook delivered\n\n## Timeline & Milestones")
open(p, "w").write(s)
PY
OUT3=$(run 2>&1)
P8=$(printf '%s\n' "$OUT3" | awk -F'\t' '$1=="phase-8"{print $2}')
check "an added phase is filed alone" '[ "$(printf "%s\n" "$OUT3" | grep -c "	created$")" -eq 1 ] && [ -n "$P8" ]'
check "the added phase depends on the last existing one" '[ "$(body_of "$P8" | grep "^Depends on:")" = "Depends on: #$P7" ]'

# ── malformed plans name the line and create nothing ─────────────────────────
bad_plan() {  # <name> <plan text> <expected message fragment>
  local d="$TMP/bad-$1"; mkrepo "$d"
  printf '%s\n' "$2" > "$d/PLAN.md"
  local out rc
  out=$( cd "$d" && PATH="$d/bin:$PATH" bash "$MFP" 2>&1 ); rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF "$3" && [ -z "$(ls "$d/.issues/open")" ]; then
    ok "malformed plan ($1) exits non-zero naming the problem"
  else
    bad "malformed plan ($1): rc=$rc out=$out"
  fi
}
bad_plan heading $'## Phase Breakdown\n\n### Phase one: Setup\n\n#### Exit criteria\n- x' "PLAN.md:3: phase heading must read"
bad_plan forward-dep $'## Phase Breakdown\n\n### Phase 0: A\nDepends on: Phase 1\n\n#### Exit criteria\n- x\n\n### Phase 1: B\n\n#### Exit criteria\n- y' "PLAN.md:4: Phase 0 may depend only on an earlier phase"
bad_plan missing-dep $'## Phase Breakdown\n\n### Phase 0: A\n\n#### Exit criteria\n- x\n\n### Phase 2: C\nDepends on: Phase 1\n\n#### Exit criteria\n- y' "Phase 2 depends on Phase 1, which the plan does not define"
bad_plan bad-lead $'## Phase Breakdown\n\n### Phase 0: A\nLead: wizard\n\n#### Exit criteria\n- x' "PLAN.md:4: 'Lead:' must be one of"
bad_plan bad-depends $'## Phase Breakdown\n\n### Phase 0: A\n\n#### Exit criteria\n- x\n\n### Phase 1: B\nDepends on: the first one\n\n#### Exit criteria\n- y' "PLAN.md:9: 'Depends on:' must list"
bad_plan no-criteria $'## Phase Breakdown\n\n### Phase 0: A\nJust text.' "PLAN.md:3: Phase 0 has no '#### Exit criteria' list"
bad_plan duplicate $'## Phase Breakdown\n\n### Phase 0: A\n\n#### Exit criteria\n- x\n\n### Phase 0: B\n\n#### Exit criteria\n- y' "PLAN.md:8: Phase 0 appears twice"
bad_plan no-section $'# Plan\n\nNothing here.' "no '## Phase Breakdown' section"
bad_plan no-phases $'## Phase Breakdown\n\nTBD.' "has no '### Phase <N>: <Name>' headings"

NOPLAN="$TMP/noplan"; mkrepo "$NOPLAN"
( cd "$NOPLAN" && PATH="$NOPLAN/bin:$PATH" bash "$MFP" ) >/dev/null 2>&1; RC=$?
check "no PLAN.md: exit 1" '[ "$RC" -eq 1 ]'
( cd "$R" && bash "$MFP" --bogus ) >/dev/null 2>&1; RC=$?
check "an unknown argument: exit 2" '[ "$RC" -eq 2 ]'
OUT4=$( cd "$NOPLAN" && PATH="$NOPLAN/bin:$PATH" bash "$MFP" --plan "$R/PLAN.md" --dry-run 2>&1 ); RC=$?
check "--plan reads another path" '[ "$RC" -eq 0 ] && printf "%s" "$OUT4" | grep -q "phase-8	-	would-create"'

# ── a tracker that fails stops the run with nothing half-done hidden ─────────
FAILR="$TMP/failing"; mkrepo "$FAILR"; cp "$R/PLAN.md" "$FAILR/PLAN.md"
chmod 0555 "$FAILR/.issues/open"
( cd "$FAILR" && PATH="$FAILR/bin:$PATH" bash "$MFP" ) >/dev/null 2>"$TMP/ferr"; RC=$?
chmod 0755 "$FAILR/.issues/open"
if [ "$(id -u)" -ne 0 ]; then
  check "a failing create exits non-zero and says to re-run" '[ "$RC" -ne 0 ] && grep -q "re-run to continue" "$TMP/ferr"'
else
  ok "a failing create (skipped as root: permissions do not bind)"
fi

# ── fenced code blocks hold phase text, never headings or directives ─────────
FR="$TMP/fenced"; mkrepo "$FR"
cat > "$FR/PLAN.md" <<'PLAN'
## Phase Breakdown

### Phase 0: Setup
Config example:
```yaml
## a yaml comment that is not a section heading
### Phase 9: not a phase either
Depends on: Phase 7
```

**Exit Criteria**:
- Config committed

### Phase 1: Harden
~~~
## still code
~~~

#### Exit criteria
- Hardened
PLAN
FOUT=$( cd "$FR" && PATH="$FR/bin:$PATH" bash "$MFP" 2>&1 ); RC=$?
check "a ## or ### line inside a fence neither ends the block nor adds a phase" '[ "$RC" -eq 0 ] && [ "$(printf "%s\n" "$FOUT" | grep -c "	created$")" -eq 2 ]'
FP0=$(printf '%s\n' "$FOUT" | awk -F'\t' '$1=="phase-0"{print $2}')
fr_body() { (cd "$FR" && PATH="$FR/bin:$PATH" bash -c "source '$SCRIPT_DIR/issue-fns.sh'; issue_get $1") 2>/dev/null | jq -r .body; }
check "the fenced lines stay in the phase text" 'fr_body "$FP0" | grep -qx "## a yaml comment that is not a section heading"'
check "the template's **Exit Criteria**: form is read as exit criteria" 'fr_body "$FP0" | grep -qx -- "- \[ \] Config committed"'

# ── GitHub backend: gh refuses unknown labels, so the script makes them first ──
GR="$TMP/gh"; mkdir -p "$GR/bin" "$GR/state"; git -C "$GR" init -q
git -C "$GR" remote add origin "https://github.com/acme/widget.git"
printf '{ "issueSource": "github" }\n' > "$GR/.autocoder.json"
printf '## Phase Breakdown\n\n### Phase 0: A\n\n#### Exit criteria\n- x\n\n### Phase 1: B\n\n#### Exit criteria\n- y\n' > "$GR/PLAN.md"
cat > "$GR/bin/gh" <<STUB
#!/usr/bin/env python3
# A stand-in for gh: labels must exist before an issue may carry them, as on GitHub.
import json, os, sys
st = "$GR/state"
def load(n, d):
    p = os.path.join(st, n)
    return json.load(open(p)) if os.path.exists(p) else d
def save(n, v): json.dump(v, open(os.path.join(st, n), "w"))
a = sys.argv[1:]
labels, issues = load("labels.json", []), load("issues.json", [])
def opt(name):
    return [a[i + 1] for i, x in enumerate(a) if x == name]
if a[:2] == ["label", "list"]:
    print("\n".join(labels)); sys.exit(0)
if a[:2] == ["label", "create"]:
    if a[2] not in labels: labels.append(a[2]); save("labels.json", labels)
    sys.exit(0)
if a[:2] == ["issue", "create"]:
    for l in opt("--label"):
        if l not in labels:
            print(f"could not add label: '{l}' not found", file=sys.stderr); sys.exit(1)
    n = len(issues) + 1
    issues.append({"number": n, "title": opt("--title")[0], "body": opt("--body")[0],
                   "labels": [{"name": l} for l in opt("--label")], "state": "OPEN"})
    save("issues.json", issues)
    print(f"https://github.com/acme/widget/issues/{n}"); sys.exit(0)
if a[:2] == ["issue", "list"]:
    want = opt("--label")
    print(json.dumps([i for i in issues if not want or want[0] in [l["name"] for l in i["labels"]]]))
    sys.exit(0)
print("stub gh: unhandled " + " ".join(a), file=sys.stderr); sys.exit(1)
STUB
chmod +x "$GR/bin/gh"
GOUT=$( cd "$GR" && PATH="$GR/bin:$PATH" bash "$MFP" 2>&1 ); RC=$?
check "GitHub backend: missing labels are created, so filing succeeds" '[ "$RC" -eq 0 ] && [ "$(printf "%s\n" "$GOUT" | grep -c "	created$")" -eq 2 ]'
check "GitHub backend: modernize, security, dependencies, P1, P2 now exist" 'for l in modernize security dependencies P1 P2; do grep -q "\"$l\"" "$GR/state/labels.json" || exit 1; done'
GOUT2=$( cd "$GR" && PATH="$GR/bin:$PATH" bash "$MFP" 2>&1 ); RC=$?
check "GitHub backend: a re-run finds both phases" '[ "$RC" -eq 0 ] && [ "$(printf "%s\n" "$GOUT2" | grep -c "	existing$")" -eq 2 ]'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
