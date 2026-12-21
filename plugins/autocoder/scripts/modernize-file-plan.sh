#!/bin/bash
# modernize-file-plan.sh — file a modernization plan's phases as tracked issues (#491,
# a sub-task of #483; design: docs/specs/modernize-on-autocoder.md).
#
# USAGE:
#   modernize-file-plan.sh [--plan <path>] [--dry-run]
#
#   --plan PATH   the plan to read (default: PLAN.md at the repository root)
#   --dry-run     print what would be created; call no issue verb at all
#
# It reads the PLAN.md phase block and creates one issue per phase through issue-fns.sh,
# so it works on every backend (GitHub, file, Jira, Azure DevOps).
#
# PLAN.MD PHASE BLOCK: under `## Phase Breakdown`, each phase is a
# `### Phase <N>: <Name>` heading. Inside its section, optional lines
#   Depends on: Phase <M>[, Phase <K>]   (default: the previous phase; none for Phase 0)
#   Lead: <role>                         (one of the six agent names; default migration-coordinator)
# and a `#### Exit criteria` list (or an `**Exit Criteria**:` line followed by the list),
# which becomes the issue's acceptance criteria. A phase may depend only on phases with
# a lower number, so the edges can never form a cycle. Lines inside fenced code blocks
# (``` or ~~~) are phase text, never headings or directives.
#
# EACH ISSUE: titled `Modernize phase <N>: <Name>`. Its body carries
#   <!-- modernize-phase key=<project-slug>:phase-<N> -->
#   `Depends on: #<n>` naming the issues of the phases it follows (issue-deps.sh enforces it)
#   `Agent: <role>` and a line telling the /fix worker to dispatch modernize:<role>
#   `## Acceptance Criteria` from the exit criteria
#   the rest of the phase's section, as written in the plan.
# Labels: `modernize`, `P1` for Phases 0-1 and `P2` for the rest, plus `security` on
# Phase 1 (security remediation) and `dependencies` on Phase 3 (framework and
# dependency modernization), so the security-first order (#482) ranks them first.
#
# IDEMPOTENT: an issue, open or closed, that already carries a phase's key is reused,
# never filed again. The project slug is the origin repository's name (or, without an
# origin, the checkout's directory name), lowercased.
#
# OUTPUT: one line per phase on stdout, `phase-<N><TAB><issue#><TAB>created|existing`
# (`phase-<N><TAB>-<TAB>would-create`, followed by indented detail lines, under
# --dry-run, which does not read the tracker, so it cannot tell which phases exist).
# On the GitHub backend the labels are created first when missing, as gh refuses an
# unknown label. Exit 0 when every phase has an issue; 1 on a plan that does not parse (the
# message names the line) or a tracker error (the lines already printed stand, and a
# re-run picks up where this one stopped); 2 on bad arguments.

set -u

PLAN="" DRY_RUN=false
while [ $# -gt 0 ]; do
  case "$1" in
    --plan)
      [ $# -ge 2 ] || { echo "modernize-file-plan.sh: --plan needs a path" >&2; exit 2; }
      PLAN="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "modernize-file-plan.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

TOP=$(git rev-parse --show-toplevel 2>/dev/null) || TOP="$PWD"
PLAN="${PLAN:-$TOP/PLAN.md}"
[ -f "$PLAN" ] || { echo "modernize-file-plan.sh: no plan at $PLAN" >&2; exit 1; }

# Project slug: the origin repository's name, else the checkout directory's name.
SLUG=$(git -C "$TOP" config --get remote.origin.url 2>/dev/null | sed -E 's#\.git$##; s#/+$##; s#.*[/:]##')
[ -n "$SLUG" ] || SLUG=$(basename "$TOP")
SLUG=$(printf '%s' "$SLUG" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+|-+$//g')
[ -n "$SLUG" ] || SLUG=project

# ── Parse the plan into one JSON object per phase ────────────────────────────
PHASES=$(python3 -I - "$PLAN" "$SLUG" <<'PY'
import json, re, sys

path, slug = sys.argv[1], sys.argv[2]
ROLES = ["architect", "coder", "documentation", "migration-coordinator", "security", "tester"]
lines = open(path, encoding="utf-8").read().splitlines()

def fail(lineno, msg):
    print(f"modernize-file-plan.sh: {path}:{lineno}: {msg}", file=sys.stderr)
    sys.exit(1)

# Which lines sit inside a fenced code block (``` or ~~~): never headings or directives.
FENCE = re.compile(r"^\s*(```|~~~)")
in_code, fence = [], None
for l in lines:
    m = FENCE.match(l)
    if fence is None:
        in_code.append(bool(m))
        if m:
            fence = m.group(1)
    else:
        in_code.append(True)
        if m and m.group(1) == fence:
            fence = None

start = next((i for i, l in enumerate(lines)
              if not in_code[i] and re.match(r"^##\s+Phase Breakdown\s*$", l)), None)
if start is None:
    print(f"modernize-file-plan.sh: {path}: no '## Phase Breakdown' section", file=sys.stderr)
    sys.exit(1)
end = next((i for i in range(start + 1, len(lines))
            if not in_code[i] and re.match(r"^##\s", lines[i])), len(lines))

phases, cur = [], None
for i in range(start + 1, end):
    line, no = lines[i], i + 1
    if in_code[i]:
        if cur is not None:
            cur["in_exit"] = False
            cur["text"].append(line)
        continue
    if re.match(r"^###\s", line):
        m = re.match(r"^###\s+Phase\s+(\d+)\s*:\s*(\S.*?)\s*$", line)
        if not m:
            if re.match(r"^###\s+Phase\b", line, re.I):
                fail(no, f"phase heading must read '### Phase <N>: <Name>': {line.strip()}")
            cur = None  # some other ### heading: not a phase, and ends the one before it
            continue
        cur = {"n": int(m.group(1)), "name": m.group(2), "line": no, "deps": None, "lead": None,
               "criteria": [], "text": [], "in_exit": False}
        if any(p["n"] == cur["n"] for p in phases):
            fail(no, f"Phase {cur['n']} appears twice")
        phases.append(cur)
        continue
    if cur is None:
        continue
    dm = re.match(r"^\s*(?:[-*]\s+)?\**Depends on\**\s*:\s*(.*)$", line, re.I)
    lm = re.match(r"^\s*(?:[-*]\s+)?\**Lead\**\s*:\s*(.*)$", line, re.I)
    if dm and not cur["in_exit"]:
        refs = dm.group(1).strip()
        if refs.lower() in ("", "none", "-"):
            cur["deps"] = []
            continue
        nums = []
        for part in re.split(r"\s*,\s*", refs):
            pm = re.fullmatch(r"Phase\s+(\d+)", part.strip(), re.I)
            if not pm:
                fail(no, f"'Depends on:' must list 'Phase <M>' entries separated by commas: {line.strip()}")
            nums.append(int(pm.group(1)))
        for d in nums:
            if d >= cur["n"]:
                fail(no, f"Phase {cur['n']} may depend only on an earlier phase, not Phase {d}")
        cur["deps"] = sorted(set(nums))
        continue
    if lm and not cur["in_exit"]:
        role = lm.group(1).strip().strip("`").lower()
        if role.startswith("modernize:"):
            role = role[len("modernize:"):]
        if role not in ROLES:
            fail(no, f"'Lead:' must be one of {', '.join(ROLES)}: {line.strip()}")
        cur["lead"] = role
        continue
    if re.match(r"^(?:####\s+Exit criteria\s*:?|\*\*Exit criteria\*\*\s*:?|\*\*Exit criteria:\*\*)\s*$", line, re.I):
        cur["in_exit"] = True
        continue
    if re.match(r"^####\s", line):
        cur["in_exit"] = False
    if cur["in_exit"]:
        im = re.match(r"^\s*[-*]\s+(?:\[[ xX]\]\s+)?(.*\S)\s*$", line)
        if im:
            cur["criteria"].append(im.group(1))
            continue
        if line.strip():
            cur["in_exit"] = False
    cur["text"].append(line)

if not phases:
    fail(start + 1, "'## Phase Breakdown' has no '### Phase <N>: <Name>' headings")
phases.sort(key=lambda p: p["n"])
known = {p["n"] for p in phases}
for idx, p in enumerate(phases):
    if p["deps"] is None:  # default: the phase before it in the plan, none for the first
        p["deps"] = [phases[idx - 1]["n"]] if idx > 0 else []
    for d in p["deps"]:
        if d not in known:
            fail(p["line"], f"Phase {p['n']} depends on Phase {d}, which the plan does not define")
    if not p["criteria"]:
        fail(p["line"], f"Phase {p['n']} has no '#### Exit criteria' list")

out = []
for p in phases:
    n, lead = p["n"], p["lead"] or "migration-coordinator"
    labels = ["modernize", "P1" if n <= 1 else "P2"]
    if n == 1:
        labels.append("security")
    if n == 3:
        labels.append("dependencies")
    text = "\n".join(p["text"]).strip("\n")
    body = "\n".join([
        f"<!-- modernize-phase key={slug}:phase-{n} -->",
        f"Modernization Phase {n}: {p['name']}, filed from the plan by modernize-file-plan.sh.",
        "",
        "@@DEPENDS@@",
        f"Agent: {lead}",
        "",
        f"Lead this phase with the `modernize:{lead}` agent when it is installed; otherwise "
        "work it as any other issue.",
        "",
        "## Acceptance Criteria",
        *[f"- [ ] {c}" for c in p["criteria"]],
        *(["", "## Phase plan", text] if text.strip() else []),
    ])
    out.append({"n": n, "title": f"Modernize phase {n}: {p['name']}",
                "key": f"{slug}:phase-{n}", "labels": labels, "deps": p["deps"],
                "lead": lead, "body": body})
print(json.dumps(out))
PY
) || exit 1

COUNT=$(printf '%s' "$PHASES" | jq 'length')

if [ "$DRY_RUN" = true ]; then
  for i in $(seq 0 $((COUNT - 1))); do
    printf '%s' "$PHASES" | jq -r --argjson i "$i" '.[$i] |
      "phase-\(.n)\t-\twould-create",
      "  title: \(.title)",
      "  key: \(.key)",
      "  labels: \(.labels | join(", "))",
      "  depends on: \(if (.deps | length) == 0 then "nothing" else (.deps | map("Phase \(.)") | join(", ")) end)",
      "  agent: \(.lead)"'
  done
  exit 0
fi

# ── File the phases ──────────────────────────────────────────────────────────
_MFP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=issue-fns.sh
source "${_MFP_DIR}/issue-fns.sh" || { echo "modernize-file-plan.sh: cannot load issue-fns.sh" >&2; exit 1; }

# gh refuses an unknown label, and nothing else creates these: make any that are missing.
if [ "${ISSUE_SOURCE:-}" = "github" ]; then
  HAVE=$(gh label list --limit 1000 --json name --jq '.[].name' 2>/dev/null || true)
  for spec in "modernize:Modernization phase (modernize-file-plan.sh):1d76db" \
              "security:Security finding or remediation:b60205" \
              "dependencies:Dependency update or currency:0366d6" \
              "P1:Priority 1:d93f0b" "P2:Priority 2:fbca04"; do
    IFS=':' read -r name desc color <<< "$spec"
    printf '%s\n' "$HAVE" | grep -qFx "$name" \
      || gh label create "$name" --description "$desc" --color "$color" >/dev/null 2>&1 || true
  done
fi

# Every issue, open or closed, that already carries a phase key: "<key> <number>" lines.
EXISTING_JSON=$(issue_list --state all --label modernize --limit "${AUTOCODER_LABEL_LIST_LIMIT:-1000}") \
  || { echo "modernize-file-plan.sh: could not list the tracker's modernize issues" >&2; exit 1; }
EXISTING=$(printf '%s' "$EXISTING_JSON" | jq -r '
  if type == "array" then .[] else error("not a list") end
  | .number as $n | (.body // "") | capture("<!-- modernize-phase key=(?<k>[^ ]+) -->")? // empty
  | "\(.k) \($n)"' 2>/dev/null) \
  || { echo "modernize-file-plan.sh: the tracker's issue list is not a JSON array" >&2; exit 1; }

declare -A NUM_OF   # phase number -> issue number
for i in $(seq 0 $((COUNT - 1))); do
  P=$(printf '%s' "$PHASES" | jq -c --argjson i "$i" '.[$i]')
  n=$(printf '%s' "$P" | jq -r .n)
  key=$(printf '%s' "$P" | jq -r .key)
  found=$(printf '%s\n' "$EXISTING" | awk -v k="$key" '$1 == k { print $2; exit }')
  if [ -n "$found" ]; then
    NUM_OF[$n]=$found
    printf 'phase-%s\t%s\texisting\n' "$n" "$found"
    continue
  fi
  deps=""
  for d in $(printf '%s' "$P" | jq -r '.deps[]'); do
    [ -n "${NUM_OF[$d]:-}" ] || { echo "modernize-file-plan.sh: Phase $n depends on Phase $d, which has no issue" >&2; exit 1; }
    deps="${deps:+$deps, }#${NUM_OF[$d]}"
  done
  depline=""
  [ -n "$deps" ] && depline="Depends on: $deps"
  body=$(printf '%s' "$P" | jq -r --arg d "$depline" '.body | sub("@@DEPENDS@@\n"; (if $d == "" then "" else $d + "\n" end))')
  title=$(printf '%s' "$P" | jq -r .title)
  label_args=()
  while IFS= read -r l; do label_args+=(--label "$l"); done < <(printf '%s' "$P" | jq -r '.labels[]')
  res=$(issue_create --title "$title" --body "$body" "${label_args[@]}") \
    || { echo "modernize-file-plan.sh: creating the Phase $n issue failed; re-run to continue" >&2; exit 1; }
  num=$(printf '%s' "$res" | jq -r '.number // empty' 2>/dev/null)
  [ -n "$num" ] || { echo "modernize-file-plan.sh: the tracker returned no number for Phase $n: $res" >&2; exit 1; }
  NUM_OF[$n]=$num
  printf 'phase-%s\t%s\tcreated\n' "$n" "$num"
done
exit 0
