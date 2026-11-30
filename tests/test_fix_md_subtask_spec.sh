#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_fix_md_subtask_spec.sh — the crew/fleet handoff (#148).
#
# Decomposition writes a Parent design note on the parent before any sub-task, the
# sub-task template links to it and carries an "Interfaces / constraints from
# siblings" section, and fix.md tells a sub-task worker to start from those and to
# raise needs-clarification on a spec/code conflict instead of improvising. Checks
# both the Claude and the Antigravity copies, and that the template still expands
# through bash with the parent number filled in.

PASS=0; FAIL=0
BODY_FILE=$(mktemp)
trap 'rm -f "$BODY_FILE"' EXIT
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

for pair in "plugins/autocoder/commands/fix.md:skills/autocoder/references/fix-decomposition.md" \
            ".agent/workflows/fix.md:.agent/shared/fix-decomposition.md"; do
  f="${pair%%:*}"; P="$ROOT/$f"; d="${pair#*:}"; D="$ROOT/$d"

  # The design note is posted on the parent before the first sub-task is created.
  python3 - "$D" <<'PY' && ok "$d: the Parent design note is posted before any sub-task" || bad "$d: no Parent design note ahead of the sub-tasks"
import sys
s = open(sys.argv[1]).read()
note = s.find('issue_comment "$ISSUE_NUM" --body "📐 **Parent design note**')
create = s.find("SUBTASK_RESULT=$(issue_create")
sys.exit(0 if -1 < note < create else 1)
PY
  for h in "## Decisions" "## Interfaces" "## Conventions"; do
    python3 - "$D" "$h" <<'PY' && ok "$d: the design note has $h" || bad "$d: the design note lacks $h"
import sys
s = open(sys.argv[1]).read()
i = s.index("📐 **Parent design note**")
j = s.index("SUBTASK_RESULT=$(issue_create", i)
sys.exit(0 if sys.argv[2] in s[i:j] else 1)
PY
  done

  # The design-note comment runs under bash as written: a stub issue_comment
  # captures the body, so an unescaped backtick (command substitution) shows up
  # as an error or a hole in the text.
  python3 - "$D" > "$BODY_FILE" <<'PY'
import sys
s = open(sys.argv[1]).read()
i = s.index('issue_comment "$ISSUE_NUM" --body "📐 **Parent design note**')
j = s.index('[Naming, file layout, error handling, test placement, anything siblings must match]"', i)
print(s[i:j + len('[Naming, file layout, error handling, test placement, anything siblings must match]"')])
PY
  note=$(ISSUE_NUM=4242 bash -c 'set -e; issue_comment() { printf "%s" "$3"; }; eval "$(cat)"' < "$BODY_FILE" 2>&1)
  if printf '%s' "$note" | grep -qF 'every sub-task of #4242' \
     && printf '%s' "$note" | grep -qF '`needs-clarification` on its sub-task instead of improvising'; then
    ok "$d: the design-note comment expands under bash"
  else
    bad "$d: the design-note comment did not expand: $note"
  fi

  # The sub-task template: both sections, between Touches: and Acceptance Criteria.
  python3 - "$D" <<'PY' && ok "$d: the sub-task template links the design note and lists sibling interfaces" || bad "$d: sub-task template lacks the design-note link or the interfaces section"
import sys
s = open(sys.argv[1]).read()
i = s.index('--body "$(cat <<SUBTASK_BODY')
j = s.index("\nSUBTASK_BODY\n", i)
t = s[i:j]
tl, pdn, ifc, ac = (t.find("\nTouches: "), t.find("## Parent design note"),
                    t.find("## Interfaces / constraints from siblings"), t.find("## Acceptance Criteria"))
link = "**Parent design note** comment on #${ISSUE_NUM}" in t
sys.exit(0 if (-1 < tl < pdn < ifc < ac and link) else 1)
PY

  # The template expands under bash (unquoted heredoc) and names the parent.
  python3 - "$D" > "$BODY_FILE" 2>/dev/null <<'PY' || true
import sys
s = open(sys.argv[1]).read()
i = s.index("$(cat <<SUBTASK_BODY\n") + len("$(cat <<SUBTASK_BODY\n")
j = s.index("\nSUBTASK_BODY\n", i)
print(s[i:j])
PY
  body=$(ISSUE_NUM=4242 bash -c 'eval "cat <<SUBTASK_BODY
$(cat)
SUBTASK_BODY"' < "$BODY_FILE" 2>&1)
  if printf '%s' "$body" | grep -qF 'Start from the **Parent design note** comment on #4242' \
     && printf '%s' "$body" | grep -q '^## Sub-task of #4242$'; then
    ok "$d: the sub-task body expands with the parent number"
  else
    bad "$d: the sub-task body did not expand: $body"
  fi

  # fix.md: start from the spec, and raise needs-clarification on a conflict.
  grep -q '^\*\*A sub-task starts from its spec (#148).\*\*' "$P" \
    && ok "$f: sub-task workers start from the spec" || bad "$f: no sub-task spec step"
  line=$(grep '^\*\*A sub-task starts from its spec (#148).\*\*' "$P")
  for want in 'Parent design note' 'Interfaces / constraints from siblings' \
              'add-blocking-label.sh "$ISSUE_NUM" needs-clarification "Spec conflict:' 'do not improvise' \
              'builds from its body alone' 'Keep square brackets out of the reason'; do
    printf '%s' "$line" | grep -qF "$want" && ok "$f: the spec step says '$want'" || bad "$f: the spec step lacks '$want'"
  done
done

# The Claude-plugin mirrors are byte-identical to the root reference.
for m in plugins/autocoder/skills/autocoder/references/fix-decomposition.md \
         codex-plugins/autocoder/skills/autocoder/references/fix-decomposition.md \
         .factory/skills/autocoder/references/fix-decomposition.md; do
  cmp -s "$ROOT/skills/autocoder/references/fix-decomposition.md" "$ROOT/$m" \
    && ok "$m matches the root reference" || bad "$m differs from the root reference"
done

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
