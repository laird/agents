#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_modernize_retro.sh — modernize /retro wraps autocoder's retro scoped to the
# `modernize` label (#494, #483).
#
# Runs the command's own Phase 1-2 bash blocks in a private temp repo on the file backend
# (with a stubbed gh), and runs /retro-apply's routing block on the title the command's
# IMPROVEMENTS.md template starts with.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
CMD="$ROOT/plugins/modernize/commands/retro.md"
ok()    { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()   { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected '$3', got '$2'"; fi; }
has()   { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 — '$3' not in: $2"; fi; }
hasnt() { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 — '$3' found in: $2"; else ok "$1"; fi; }

# Every bash block of the command between "## Phase 1" and "## Phase 3".
blocks() { awk '/^## Phase 1/{f=1} /^## Phase 3/{f=0} f&&/^```bash/{g=1;next} g&&/^```/{g=0;next} f&&g' "$1"; }

unset ISSUE_SOURCE ISSUE_BACKEND ISSUE_DIR
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
REPO="$TMP/repo"
mkdir -p "$REPO" "$TMP/bin" "$TMP/home"
git -C "$REPO" init -q
git -C "$REPO" config user.email t@example.com; git -C "$REPO" config user.name T
ISSUES_DIR="$TMP/.issues"
mkdir -p "$ISSUES_DIR"/{open,working,blocked,closed}
printf '{ "issueSource": "file", "issueDir": "%s" }\n' "$ISSUES_DIR" > "$REPO/.autocoder.json"
printf '#!/bin/bash\necho "$*" >> "%s/gh-calls"\nexit 1\n' "$TMP" > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

issue() {  # issue <bucket> <n> <labels> <status> <body>
  printf -- '---\nnumber: %s\ntitle: %s\nlabels: [%s]\nstatus: %s\n---\n%b\n' \
    "$2" "$6" "$3" "$4" "$5" > "$ISSUES_DIR/$1/$(printf '%03d' "$2").md"
}
issue closed  1 "modernize, P1" closed \
  "<!-- modernize-phase key=app:phase-0 -->\n## Acceptance Criteria\n- [x] inventory done\n- [x] baseline green" "Modernize phase 0: Discovery"
issue blocked 2 "modernize, P1, security, needs-design" open \
  "<!-- modernize-phase key=app:phase-1 -->\n## Acceptance Criteria\n- [x] scan clean\n- [ ] no criticals" "Modernize phase 1: Security"
issue open    3 "modernize, P2" open "plain modernize issue, not a phase" "Fix flaky build"
issue open    4 "P2" open "unrelated" "Unrelated work"
# A malformed marker (no :phase-N) must not wipe out the phase listing.
issue open    5 "modernize, P2" open "<!-- modernize-phase key=broken -->" "Broken marker"

cat > "$REPO/HISTORY.md" <<'EOF'
# Project History

---

## 2026-11-01 10:00:00 - Fix #3: modernize build fix

**What Changed**: one

---

## 2026-11-02 10:00:00 - Fix #4: unrelated fix

**What Changed**: two
EOF
mkdir -p "$REPO/docs/adr"
printf '# Use PostgreSQL 16\n\n**Status**: Accepted\n' > "$REPO/docs/adr/0001-db.md"
printf '# Keep the old ORM\n\nStatus: Superseded by 0003\n' > "$REPO/docs/adr/0002-orm.md"
printf '# Use REST, not gRPC\n\n## Status\n\nDeprecated\n\n## Context\nStatus quo was SOAP.\n' > "$REPO/docs/adr/0003-api.md"
mkdir -p "$REPO/node_modules/pkg/docs/adr"
printf '# Vendored decision\n\nStatus: Accepted\n' > "$REPO/node_modules/pkg/docs/adr/0001-x.md"
(cd "$REPO" && echo x > f && git add f && git commit -qm "#3: modernize build fix" && echo y >> f && git commit -qam "#4: unrelated fix")

# The command finds autocoder's scripts and /retro under the repo, as in this checkout.
mkdir -p "$REPO/plugins/autocoder"
ln -s "$ROOT/plugins/autocoder/scripts" "$REPO/plugins/autocoder/scripts"
ln -s "$ROOT/plugins/autocoder/commands" "$REPO/plugins/autocoder/commands"

blocks "$CMD" > "$TMP/phase12.sh"
[ -s "$TMP/phase12.sh" ] && ok "the command has Phase 1-2 bash blocks" || bad "no Phase 1-2 bash blocks found"

OUT=$(cd "$REPO" && HOME="$TMP/home" bash "$TMP/phase12.sh" 2>&1)
has   "runs autocoder's retro data collection" "$OUT" "Autocoder retro data for label 'modernize'"
has   "autocoder's retro is scoped to the modernize label" "$OUT" "Scoped to label 'modernize': 4 issue(s)"
has   "the modernize issue's history entry is in" "$OUT" "Fix #3: modernize build fix"
hasnt "an unrelated issue's history entry is out" "$OUT" "Fix #4: unrelated fix"
has   "the scoped revert line covers only the modernize landing" "$OUT" "0 sentinel revert(s) / 1 landed issue(s)"
has   "ADR outcomes are listed with their status" "$OUT" "Superseded by 0003"
has   "an accepted ADR is listed" "$OUT" "Use PostgreSQL 16"
has   "a closed phase shows its gates" "$OUT" "$(printf '#1\tCLOSED\tgates 2/2\tModernize phase 0: Discovery')"
has   "a blocked phase shows its gates and blocking label" "$OUT" "$(printf '#2\tOPEN\tgates 1/2\tModernize phase 1: Security\tblocked: needs-design')"
hasnt "a modernize issue that is not a phase is not listed as one" "$OUT" "Fix flaky build"
hasnt "a malformed phase marker is skipped" "$OUT" "Broken marker"
has   "a '## Status' heading ADR reads the next line" "$OUT" "$(printf 'Deprecated\t./docs/adr/0003-api.md')"
hasnt "an ADR under node_modules is not listed" "$OUT" "Vendored decision"
hasnt "the scoped data ran cleanly (no warning)" "$OUT" "did not run cleanly"
hasnt "on the file backend the GitHub history-log block does not run" "$OUT" "No history-log issue found"
check "on the file backend gh is never called" "$(cat "$TMP/gh-calls" 2>/dev/null)" ""

# A failed tracker listing says so instead of printing an empty phase section.
if [ "$(id -u)" -ne 0 ]; then
  chmod 000 "$ISSUES_DIR/open/004.md"
  OUT=$(cd "$REPO" && HOME="$TMP/home" bash "$TMP/phase12.sh" 2>&1)
  chmod 644 "$ISSUES_DIR/open/004.md"
  has "a failed phase listing is reported" "$OUT" "(could not list the modernize phase issues)"
fi

# Without autocoder the command says so and still gathers the modernize-only evidence.
rm "$REPO/plugins/autocoder/scripts" "$REPO/plugins/autocoder/commands"
OUT=$(cd "$REPO" && HOME="$TMP/home" bash "$TMP/phase12.sh" 2>&1)
has   "without autocoder it says how to get it" "$OUT" "Install or update the autocoder plugin"
has   "without autocoder the ADRs are still read" "$OUT" "Superseded by 0003"
hasnt "without autocoder there is no scoped retro data" "$OUT" "Scoped to label"

# An autocoder /retro that predates --label is not used.
# A real scripts directory (per-file links), so ../commands is this fake plugin's, not the repo's.
mkdir -p "$REPO/plugins/autocoder/commands" "$REPO/plugins/autocoder/scripts"
for f in "$ROOT/plugins/autocoder/scripts"/*; do ln -s "$f" "$REPO/plugins/autocoder/scripts/$(basename "$f")"; done
printf '## Instructions\n```bash\necho OLD_RETRO_RAN\n```\n### Phase 2\n' > "$REPO/plugins/autocoder/commands/retro.md"
OUT=$(cd "$REPO" && HOME="$TMP/home" bash "$TMP/phase12.sh" 2>&1)
hasnt "a /retro without --label support is not run" "$OUT" "OLD_RETRO_RAN"
has   "and the command falls back with a warning" "$OUT" "with --label support was not found"

# A /retro that knows --label but whose headings moved extracts nothing: warn, do not go quiet.
printf '# retro\nRETRO_LABEL\n## Steps\n```bash\necho MOVED_RAN\n```\n' > "$REPO/plugins/autocoder/commands/retro.md"
OUT=$(cd "$REPO" && HOME="$TMP/home" bash "$TMP/phase12.sh" 2>&1)
hasnt "a /retro whose headings moved runs nothing" "$OUT" "MOVED_RAN"
has   "and the gap is reported" "$OUT" "did not run cleanly"

# No duplicate HISTORY or git analysis of its own: every bash block of the command.
ALLBASH=$(awk '/^```bash/{g=1;next} g&&/^```/{g=0;next} g' "$CMD")
hasnt "the command does not read HISTORY.md itself" "$ALLBASH" "HISTORY.md"
hasnt "the command does not run git log itself" "$ALLBASH" "git log"

# Title routing: the template's first line, run through /retro-apply's routing block.
TITLE=$(awk '/^```markdown/{g=1;next} g{print; exit}' "$CMD")
check "the IMPROVEMENTS.md template's title" "$TITLE" "# Modernize Process Improvement Recommendations"
ROUTE=$(awk '/^#### 3.1 Identify Affected Protocols/{f=1} f&&/^```bash/{g=1;next} g&&/^```/{exit} g' \
  "$ROOT/plugins/modernize/commands/retro-apply.md")
[ -n "$ROUTE" ] && ok "found /retro-apply's routing block" || bad "no routing block in retro-apply.md"
mkdir -p "$TMP/route"
printf '%s\n\nbody\n' "$TITLE" > "$TMP/route/IMPROVEMENTS.md"
OUT=$(cd "$TMP/route" && bash -c "$ROUTE")
has "/retro-apply routes the modernize title to modernize's protocols" "$OUT" "modernize: plugins/modernize/commands/"
printf '# Autocoder Process Improvement Recommendations\n' > "$TMP/route/IMPROVEMENTS.md"
OUT=$(cd "$TMP/route" && bash -c "$ROUTE")
has "(control) an autocoder title still routes to autocoder" "$OUT" "autocoder: plugins/autocoder/commands/"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
