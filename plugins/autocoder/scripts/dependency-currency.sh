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
#   pypi  requirements*.txt  pip list --outdated --format json (pip, else pip3),
#         or pyproject.toml  kept to the packages those files name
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
# v0.16 is a minor update. A prerelease or Go pseudo-version behind a release of
# the same number (2.0.0-rc.1 -> 2.0.0) is a minor update. pip lists every
# outdated package in the environment it runs in; only the packages named in
# requirements*.txt or pyproject.toml are reported.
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
    -h|--help) sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "dependency-currency.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
done
cd "$DIR" 2>/dev/null || { echo "dependency-currency.sh: no such directory: $DIR" >&2; exit 2; }

# A tool's own error text can name a registry URL with credentials in it
# (https://user:token@host). Every reason is masked before it is cut to 200
# characters. The mask is greedy within a word, so a password containing / or @
# is covered too: it may over-mask a URL path, and never under-masks.
MASK='s#://[^[:space:]]*@#://***@#g'
# A user:password userinfo is masked to the last @ on its line, so a space in the password
# cannot split the match and leave a prefix behind (#504, as #500 for security-scan.sh).
MASK_USERINFO='s#://[^/@[:space:]]*:.*@#://***@#'
skip() {
  local why
  why=$(printf '%s' "$2" | sed -E -e "$MASK_USERINFO" -e "$MASK")
  echo "autocoder-security: skip $1: ${why:0:200}" >&2
}
# reason_of <file>: a file's text as a one-line reason. The whole file is masked
# first and cut afterwards, so no cut can split a credential from its "@". Lines are joined before
# the mask, so a newline inside a password cannot split it either (#504).
reason_of() { tr '\n' ' ' < "$1" | sed -E -e "$MASK_USERINFO" -e "$MASK" | head -c 4096; }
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
    """(major, minor, patch, is_release): a prerelease or pseudo-version sorts
    below the release of the same number."""
    m = re.match(r"\s*[v=^~]*(\d+)(?:\.(\d+))?(?:\.(\d+))?(.*)", str(v or ""))
    if not m:
        return None
    rest = m.group(4)
    if rest.startswith("-") and rest[1:]:
        return (*(int(x or 0) for x in m.groups()[:3]), 0, rest)
    return (*(int(x or 0) for x in m.groups()[:3]), 1, "")

try:
    values = json_values(raw)
except ValueError as e:
    print(f"unparseable output: {e}", file=sys.stderr)
    sys.exit(3)

pairs = []  # (package, current, latest)
for obj in values:
    # npm's failure object: {"error": {"code", "summary", "detail"}}. A dependency
    # that is itself named "error" has version fields instead, and is data.
    err = obj.get("error") if isinstance(obj, dict) else None
    # Any other "error" object is a failure too, whatever fields it carries (#496).
    if isinstance(err, dict) and not {"current", "wanted", "latest"} & set(err):
        reason = " ".join(str(err.get(k)) for k in ("code", "summary", "message", "detail") if err.get(k)).strip()
        print(f"tool error: {reason or 'unknown'}", file=sys.stderr)
        sys.exit(3)
if eco == "npm":
    for obj in values:
        for name, info in (obj or {}).items():
            for i in (info if isinstance(info, list) else [info]):
                pairs.append((name, i.get("current"), i.get("latest")))
elif eco == "cargo":
    for obj in values:
        for d in obj.get("dependencies", []):
            pairs.append((d.get("name"), d.get("project"), d.get("latest")))
elif eco == "pypi":
    def norm(n):  # PEP 503 name normalisation
        return re.sub(r"[-_.]+", "-", n).lower()
    declared = {norm(n) for n in sys.argv[4:]}
    for obj in values:
        for d in obj if isinstance(obj, list) else [obj]:
            if norm(str(d.get("name") or "")) in declared:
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

# run_tool <eco> <source> <cmd...> [-- <extra parser args...>]: run a read-only
# query and parse what it prints. A non-zero exit with output is not a failure
# (npm and pnpm exit 1 when something is outdated); with no output it is.
run_tool() {
  local eco="$1" source="$2"; shift 2
  local cmd=() extra=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do cmd+=("$1"); shift; done
  [ "${1:-}" = "--" ] && { shift; extra=("$@"); }
  local out="$TMP/$source.out" err="$TMP/$source.err" rc
  "${cmd[@]}" > "$out" 2> "$err" < /dev/null; rc=$?
  # Empty or whitespace only. Counted in bytes, so NUL-only output is not
  # mistaken for empty (bash drops NULs from a command substitution).
  if [ "$(tr -d '[:space:]' < "$out" | head -c1 | wc -c)" -eq 0 ]; then
    if [ -s "$err" ]; then
      skip "$source" "$(reason_of "$err")"
    elif [ "$rc" -ne 0 ]; then
      skip "$source" "exited $rc with no output"
    fi
    return 0   # empty output and exit 0: nothing is outdated
  fi
  local perr="$TMP/$source.parse"
  python3 -I -c "$PARSE" "$eco" "$source" "$out" "${extra[@]}" 2> "$perr" \
    || skip "$source" "$(reason_of "$perr")"
}

# The package names a Python project declares: requirements*.txt lines and
# pyproject.toml's [project] dependencies, optional dependencies and Poetry tables.
PY_NAMES=$(cat <<'PY'
import glob, os, re, sys
names = set()
NAME = re.compile(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)")
EGG = re.compile(r"#egg=([A-Za-z0-9][A-Za-z0-9._-]*)")
for f in sorted(glob.glob("requirements*.txt")):
    for raw in open(f, encoding="utf-8", errors="replace"):
        # pip's comment: a # at the start or after whitespace. A URL's #egg= fragment has none
        # before it, so a comment that mentions #egg= names nothing (#496).
        raw = re.sub(r"(^|\s)#.*$", "", raw.rstrip("\n"))
        egg = EGG.search(raw)
        if egg:                      # a URL or path line that names its package
            names.add(egg.group(1))
            continue
        line = raw.split("#", 1)[0].strip()
        if not line or line.startswith(("-", ".", "/")) or "://" in line.split("@", 1)[0]:
            continue                 # options, includes, bare paths and URLs name nothing
        m = NAME.match(line)
        if m:
            names.add(m.group(1))
doc = {}
if os.path.exists("pyproject.toml"):
    try:
        import tomllib
        with open("pyproject.toml", "rb") as fh:
            doc = tomllib.load(fh)
    except ImportError:
        print("pyproject.toml not read: needs Python 3.11+ (tomllib)", file=sys.stderr)
    except (OSError, ValueError) as e:
        print(f"pyproject.toml not read: {e}", file=sys.stderr)
proj = doc.get("project", {})
specs = list(proj.get("dependencies", []))
for group in proj.get("optional-dependencies", {}).values():
    specs += group
for spec in specs:
    m = NAME.match(str(spec))
    if m:
        names.add(m.group(1))
poetry = doc.get("tool", {}).get("poetry", {})
for table in [poetry.get("dependencies", {}), poetry.get("dev-dependencies", {})] + \
        [g.get("dependencies", {}) for g in poetry.get("group", {}).values()]:
    names.update(k for k in table if k.lower() != "python")
if names:
    print("\n".join(sorted(names)))
PY
)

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
  mapfile -t DECLARED < <(python3 -I -c "$PY_NAMES" 2> "$TMP/py-names.err")
  if [ "${#DECLARED[@]}" -eq 0 ]; then
    if [ -s "$TMP/py-names.err" ]; then
      skip pip "$(reason_of "$TMP/py-names.err")"
    else
      skip pip "no package names found in requirements*.txt or pyproject.toml"
    fi
  else
    # pyproject.toml could not be read while requirements*.txt still named packages: say
    # so, then check the names we have (#496).
    [ -s "$TMP/py-names.err" ] && skip pip "$(reason_of "$TMP/py-names.err")"
  fi
  if [ "${#DECLARED[@]}" -eq 0 ]; then
    :
  elif have pip; then
    run_tool pypi pip pip list --outdated --format json -- "${DECLARED[@]}"
  elif have pip3; then
    run_tool pypi pip pip3 list --outdated --format json -- "${DECLARED[@]}"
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
