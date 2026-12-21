#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_python_isolation.sh — every inline Python call in a shipped script runs with -I (#679,
# part of #670). `python3 -c`, `python3 -`, `python3 <<` and `python3 -m` put the working directory
# first on the import path, so a json.py in the repository being worked on would be loaded in place
# of the standard library one. `python3 some-file.py` does not, and is not checked.
#
# Both plugins/autocoder/scripts and .agent/scripts are scanned: the packager leaves a few hand-synced
# scripts in .agent/scripts alone, so an unconverted call there passes test_script_packaging.sh.
#
# A call that cannot use -I needs a comment on its line, or directly above it, saying why:
#   # not isolated: <reason>
# Not seen: an interpreter named by a variable ("$PY" -c), and a program piped to a bare `python3`.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

cat > "$T/scan.py" <<'PY'
"""scan.py <dir>...: print file:line for each inline python3 call without -I. Exit 1 if there are any,
2 if a directory holds no scripts."""
import pathlib, re, sys

CALL = re.compile(r"""(?<!\w)python3?(?:\.\d+)?["'}]*(?=\s)""")
EXCUSE = re.compile(r"#.*\bnot isolated: *\w")


def unisolated(args):
    """Whether the words after `python3` start an inline program without -I before it."""
    words = iter(args.split())
    for word in words:
        if word.startswith("<<") or word.rstrip(";)") == "-":
            return True
        if re.match(r"\d*[<>]", word):          # another redirection: `2>/dev/null`, `> file`
            if re.fullmatch(r"\d*[<>]+", word):
                next(words, None)
            continue
        if not re.match(r"-[A-Za-z]", word):    # a script file, or the end of the command
            return False
        for i, flag in enumerate(word[1:], 2):  # options may be run together: -Bc
            if flag == "I":
                return False
            if flag in "cm":
                return True
            if flag in "XW":                    # takes a value, in this word or the next
                if i == len(word):
                    next(words, None)
                break
    return False


def excused(lines, n):
    if EXCUSE.search(lines[n]):
        return True
    while n and lines[n - 1].endswith("\\"):    # up to the start of a continued command
        n -= 1
    while n and lines[n - 1].lstrip().startswith("#"):
        n -= 1
        if EXCUSE.search(lines[n]):
            return True
    return False


found = 0
for top in sys.argv[1:]:
    scripts = sorted(pathlib.Path(top).rglob("*.sh"))
    if not scripts:
        print(f"no scripts under {top}")
        sys.exit(2)
    for path in scripts:
        lines = path.read_text(errors="replace").splitlines()
        for n, line in enumerate(lines):
            if line.lstrip().startswith("#"):
                continue
            text, k = line, n
            while text.endswith("\\") and k + 1 < len(lines):
                k += 1
                text = text[:-1] + " " + lines[k]
            for call in CALL.finditer(text):
                if call.start() < len(line) and unisolated(text[call.end():]) and not excused(lines, n):
                    found += 1
                    print(f"{path}:{n + 1}: {line.strip()[:100]}")
sys.exit(1 if found else 0)
PY
scan() { python3 -I "$T/scan.py" "$@"; }

# ── The check can fail, and names the file and line ──────────────────────────────────────
plant() { rm -rf "$T/planted"; mkdir -p "$T/planted/sub"; cat > "$T/planted/sub/bad.sh"; }
caught() {  # <name> <line>: the planted script is reported at that line, and only there
  local out rc; out="$(scan "$T/planted")"; rc=$?
  if [ "$rc" -eq 1 ] && [ "$(printf '%s\n' "$out" | cut -d: -f1,2)" = "$T/planted/sub/bad.sh:$2" ]; then ok "caught: $1"
  else bad "caught: $1 — exit $rc, output: $out"; fi
}
clean() {  # <name>: nothing in the planted script is reported
  local out rc; out="$(scan "$T/planted")"; rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then ok "clean: $1"; else bad "clean: $1 — exit $rc, output: $out"; fi
}

plant <<'SH'
#!/bin/bash
x=$(python3 -c 'import json')
SH
caught "python3 -c" 2
plant <<'SH'
#!/bin/bash

python3 - "$1" <<'PY'
import json
PY
SH
caught "python3 -" 3
plant <<'SH'
#!/bin/bash
python3 <<'PY'
import json
PY
SH
caught "python3 <<" 2
plant <<'SH'
#!/bin/bash
cat x | python3 -m json.tool
SH
caught "python3 -m" 2
plant <<'SH'
#!/bin/bash
python3 2>/dev/null <<PY
PY
SH
caught "a redirection before the heredoc" 2
plant <<'SH'
#!/bin/bash
PYTHONPATH="$D" /usr/bin/python3 -B -X dev -uc 'import json'
SH
caught "a path, an environment prefix and other options" 2
plant <<'SH'
#!/bin/bash
foo && python3 \
  -c 'import json'
SH
caught "an option on a continuation line" 2
plant <<'SH'
#!/bin/bash
python3 -I -c 'import json'; python3 -c 'import re'
SH
caught "a second call on an isolated line" 2
plant <<'SH'
#!/bin/bash
# not isolated:
python3 -c 'import json'
SH
caught "an exception that gives no reason" 3

plant <<'SH'
#!/bin/bash
# python3 -c in a comment, and `python3 - <<PY`
  # python3 -m json.tool
python3 -I -c 'import json'
python3 -BI - "$1" <<'PY'
PY
python3 -I <<PY
PY
python3 -I -m json.tool
python3 "$DIR/tool.py" -c x -
command -v python3 >/dev/null 2>&1 || exit 1
for t in python3 awk; do :; done
SH
clean "isolated calls, comments, script files and lookups"
plant <<'SH'
#!/bin/bash
python3 -c 'import json'  # not isolated: needs the caller's PYTHONPATH
# not isolated: needs the
# caller's PYTHONPATH
foo | \
  python3 - <<'PY'
PY
SH
clean "exceptions that say why"

mkdir "$T/empty"
scan "$T/empty" >/dev/null; [ "$?" -eq 2 ] && ok "a directory with no scripts is an error" || bad "a directory with no scripts is an error"

# ── The shipped scripts ──────────────────────────────────────────────────────────────────
for d in plugins/autocoder/scripts .agent/scripts; do
  if out="$(scan "$ROOT/$d")"; then ok "$d: every inline python3 call has -I"
  else bad "$d: inline python3 without -I (use 'python3 -I', or add '# not isolated: <reason>'):"; printf '%s\n' "$out"; fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
