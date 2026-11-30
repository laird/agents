#!/bin/bash
# dependency-currency.sh — report dependencies that are behind their latest
# release, as finding JSON lines (#487, a sub-task of #482).
#
# Usage: dependency-currency.sh [--dir <path>]
#
# For each ecosystem whose manifest is present in <path> (default: the current
# directory) and whose tool is installed, it asks the tool what is outdated:
#
#   npm   package.json       pnpm outdated --format json (with pnpm-lock.yaml
#                            and pnpm installed), else npm outdated --json
#   cargo Cargo.toml         cargo outdated --format json (cargo-outdated)
#   pip   requirements*.txt  pip list --outdated --format json (pip, else pip3)
#         or pyproject.toml
#   go    go.mod             go list -m -u -json all (direct requirements only)
#
# Output, on stdout, one JSON object per line in the #482 finding schema:
#   - every minor and patch update of one ecosystem is grouped into a single
#     finding: key outdated:<eco>:minor-patch, severity low, update minor;
#   - each major update is its own finding: key outdated:<eco>:<pkg>:major,
#     severity medium, update major.
# A major update is a change of the first version number. For npm and cargo it is
# also, below 1.0.0, a change of the second (0.3 -> 0.4), because their caret
# ranges treat that as breaking. Go and pip have no such rule, so there v0.14 ->
# v0.16 is a minor update. pip reports every outdated package in the active
# environment, not only the project's own requirements.
#
# A missing manifest is silent. A missing tool, a tool that fails, or output that
# does not parse prints one "autocoder-security: skip <source>: <reason>" line on
# stderr and the scan carries on. The script always exits 0 after a scan (2 on a
# usage error). It never touches the issue tracker and never edits a manifest:
# security-file-findings.sh turns these lines into issues.

DIR="."
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:?--dir needs a path}"; shift 2 ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "dependency-currency.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
cd "$DIR" 2>/dev/null || { echo "dependency-currency.sh: no such directory: $DIR" >&2; exit 2; }

skip() { echo "autocoder-security: skip $1: $2" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

if ! have python3; then
  skip dependency-currency "python3 not installed"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/dep-currency.XXXXXX") || { skip dependency-currency "cannot create a temp dir"; exit 0; }
trap 'rm -rf "$TMP"' EXIT

# Turn one tool's raw output into finding lines. Parsing lives here, in one place,
# so every ecosystem gets the same grouping, keys and version rule.
PARSE=$(cat <<'PY'
import json, re, sys

eco, source, path = sys.argv[1], sys.argv[2], sys.argv[3]
raw = open(path, encoding="utf-8", errors="replace").read()

def json_values(text):
    """Every top-level JSON value in text: go and cargo print several back to back."""
    dec, i, out = json.JSONDecoder(), 0, []
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            return out
        val, i = dec.raw_decode(text, i)
        out.append(val)

def nums(v):
    m = re.match(r"\s*[v=^~]*(\d+)(?:\.(\d+))?(?:\.(\d+))?", str(v or ""))
    return tuple(int(x or 0) for x in m.groups()) if m else None

try:
    values = json_values(raw)
except ValueError as e:
    print(f"unparseable output: {e}", file=sys.stderr)
    sys.exit(3)

pairs = []  # (package, current, latest)
if eco == "npm":
    for obj in values:
        for name, info in (obj or {}).items():
            for i in (info if isinstance(info, list) else [info]):
                pairs.append((name, i.get("current"), i.get("latest")))
elif eco == "cargo":
    for obj in values:
        for d in obj.get("dependencies", []):
            pairs.append((d.get("name"), d.get("project"), d.get("latest")))
elif eco == "pip":
    for obj in values:
        for d in obj if isinstance(obj, list) else [obj]:
            pairs.append((d.get("name"), d.get("version"), d.get("latest_version")))
elif eco == "go":
    for m in values:
        if m.get("Main") or m.get("Indirect") or not m.get("Update"):
            continue
        pairs.append((m.get("Path"), m.get("Version"), m["Update"].get("Version")))

seen, minor, major = set(), [], []
for name, cur, latest in sorted(pairs, key=lambda p: str(p[0])):
    c, l = nums(cur), nums(latest)
    if not name or name in seen or c is None or l is None or l <= c:
        continue  # missing, "---"/"Removed", or not actually behind
    seen.add(name)
    breaking = l[0] != c[0] or (eco in ("npm", "cargo") and c[0] == 0 and l[1] != c[1])
    (major if breaking else minor).append((name, str(cur), str(latest)))

def finding(key, sev, update, title, detail, pkg=None, cur=None, fixed=None):
    print(json.dumps({"key": key, "source": source, "kind": "dependency",
                      "severity": sev, "package": pkg, "current": cur,
                      "fixed": fixed, "update": update, "title": title,
                      "url": None, "detail": detail}, sort_keys=False))

if minor:
    n = len(minor)
    finding(f"outdated:{eco}:minor-patch", "low", "minor",
            f"{eco}: {n} minor/patch dependency update{'s' if n != 1 else ''}",
            "; ".join(f"{p} {c} -> {l}" for p, c, l in minor))
for p, c, l in major:
    finding(f"outdated:{eco}:{p}:major", "medium", "major",
            f"{eco}: {p} {c} -> {l} (major)",
            f"{p} is at {c}; {l} is a major release and may need code changes.",
            pkg=p, cur=c, fixed=l)
PY
)

# run_tool <eco> <source> <cmd...>: run a read-only query and parse what it prints.
# Exit status is ignored on purpose: npm and pnpm exit 1 when something is outdated.
run_tool() {
  local eco="$1" source="$2"; shift 2
  local out="$TMP/$source.out" err="$TMP/$source.err"
  "$@" > "$out" 2> "$err" < /dev/null
  if [ ! -s "$out" ]; then
    if [ -s "$err" ]; then
      skip "$source" "$(head -c 200 "$err" | tr '\n' ' ')"
    fi
    return 0   # empty output with no error: nothing is outdated
  fi
  local perr="$TMP/$source.parse"
  python3 -c "$PARSE" "$eco" "$source" "$out" 2> "$perr" \
    || skip "$source" "$(head -c 200 "$perr" | tr '\n' ' ')"
}

# npm / pnpm
if [ -f package.json ]; then
  if [ -f pnpm-lock.yaml ] && have pnpm; then
    run_tool npm pnpm pnpm outdated --format json
  elif have npm; then
    run_tool npm npm npm outdated --json
  else
    skip npm "npm not installed"
  fi
fi

# cargo (cargo-outdated is a separate install)
if [ -f Cargo.toml ]; then
  if have cargo && cargo outdated --version >/dev/null 2>&1; then
    run_tool cargo cargo-outdated cargo outdated --format json
  else
    skip cargo-outdated "cargo-outdated not installed"
  fi
fi

# pip
if [ -f pyproject.toml ] || compgen -G 'requirements*.txt' >/dev/null; then
  if have pip; then
    run_tool pip pip pip list --outdated --format json
  elif have pip3; then
    run_tool pip pip pip3 list --outdated --format json
  else
    skip pip "pip not installed"
  fi
fi

# go: -mod=readonly so the query can never rewrite go.mod or go.sum
if [ -f go.mod ]; then
  if have go; then
    GOFLAGS="${GOFLAGS:+$GOFLAGS }-mod=readonly" run_tool go go go list -m -u -json all
  else
    skip go "go not installed"
  fi
fi

exit 0
