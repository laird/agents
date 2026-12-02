#!/usr/bin/env python3
"""magic-strings-lint.py: a ratchet on bare-word matches (#526).

Magic strings must match only on purpose (REVIEW.md, Recurring findings). This counts
three shapes that match by accident, per file, and compares the counts with
tests/magic-strings-baseline.txt:

  script-bare-grep  plugins/autocoder/scripts/*.sh: a `grep -q` whose pattern is a
                    bare word (letters, digits, spaces, `_ . - |`) with no anchor.
                    A script deciding on a word found anywhere in free text.
  test-neg-grep     tests/test_*.sh: a negative grep (`! grep -q`, `grep -qv`,
                    `! cmd | grep -q`, `grep -q word f && bad`) whose
                    pattern has no anchor (`-x`, `^`, `$`) and no delimiters.
  test-neg-in       tests/test_*.py: `"literal" not in <free text>` (stdout, a log, a
                    body, a rendered report) where the literal is neither anchored
                    (a leading or trailing newline) nor delimited.

A pattern counts as delimited when it is at least three characters long and starts
and ends with punctuation: `@@name@@`, `[name]`, `<b>`, `"kind":"tick"`.

A count above the baseline fails, and the lint prints every instance in that file so
the new one can be anchored, parsed, or switched to marker-fns.sh / marker_lib.py. A
count below the baseline passes and says to lock the drop in with --update. A line
that matches by intent carries a `magic-ok: <reason>` comment and is not counted.

Usage: magic-strings-lint.py [--root DIR] [--baseline FILE] [--update | --list]
"""

from __future__ import annotations

import argparse
import ast
import io
import re
import sys
import tokenize
from pathlib import Path

PRAGMA = "magic-ok"
DEFAULT_BASELINE = "tests/magic-strings-baseline.txt"

QUOTED = r"""'[^']*'|"(?:[^"\\]|\\.)*\""""
GREP = re.compile(
    r"(?P<neg>!\s*)?(?<![\w-])[ef]?grep(?P<flags>(?:\s+-[A-Za-z]+|\s+--[a-z-]+)*)\s+(?:--\s+)?"
    r"(?P<pat>" + QUOTED + r"|[^\s'\"|;&()<>]+)"
)
LONG_FLAGS = {"--quiet": "q", "--silent": "q", "--line-regexp": "x", "--invert-match": "v",
              "--fixed-strings": "F", "--extended-regexp": "E", "--ignore-case": "i"}
# `! cmd | grep`: the `!` negates the pipeline that ends in this grep.
NEG_PIPELINE = re.compile(r"!\s+[^;&|!]*\|\s*$")
# `grep -q word f && bad "..."`: a match is the failure.
FAIL_AFTER = re.compile(r"^[^;&|]*&&\s*(?:bad|fail|die|error)\b")
BARE_WORD = re.compile(r"(?:[A-Za-z0-9 _.|-]|\\\|)*[A-Za-z](?:[A-Za-z0-9 _.|-]|\\\|)*")
REGEX_ANCHOR = re.compile(r"(?:^|[(|])\^|(?<!\\)\$(?:$|[)|])")

# Names on the right of `not in` that hold free text rather than a parsed value.
TEXT_NAMES = {
    "stdout", "stderr", "out", "output", "text", "body", "log", "logs", "content",
    "contents", "comments", "comment", "note", "msg", "message", "report", "md",
    "html", "line", "read_text", "read", "dumps", "str", "getvalue", "returned",
}
TEXT_AFFIX = re.compile(r"^(?:out|text|log|body|stdout|stderr)_|_(?:md|text|log|out|output|body|stdout|stderr|report)$")
PARSED_START = re.compile(r"^(?:\[|\{|set\(|list\(|dict\(|tuple\(|sorted\(|frozenset\(|json\.loads|os\.environ)")
PARSED_CALLS = (".splitlines()", ".split(", ".keys()", ".values()", ".items()")


def delimited(pat: str) -> bool:
    """`@@x@@`, `[x]`, `<b>`: a form free text does not produce by accident."""
    if len(pat) < 3 or pat[0] == "$":
        return False
    return not (pat[0].isalnum() or pat[0].isspace() or pat[-1].isalnum() or pat[-1].isspace())


def unquote(pat: str) -> str:
    if len(pat) >= 2 and pat[0] == pat[-1] and pat[0] in "'\"":
        return pat[1:-1]
    return pat


def code_lines(path: Path):
    for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        if line.lstrip().startswith("#") or PRAGMA in line:
            continue
        yield n, line


def greps(line: str):
    for m in GREP.finditer(line):
        flags = "".join(LONG_FLAGS.get(f, "") if f.startswith("--") else f.lstrip("-")
                        for f in m.group("flags").split())
        yield m, flags, unquote(m.group("pat"))


def script_bare_grep(path: Path):
    for n, line in code_lines(path):
        for _m, flags, pat in greps(line):
            if "q" in flags and "x" not in flags and BARE_WORD.fullmatch(pat):
                yield n, line


def test_neg_grep(path: Path):
    for n, line in code_lines(path):
        for m, flags, pat in greps(line):
            negative = (m.group("neg") is not None or ("q" in flags and "v" in flags)
                        or NEG_PIPELINE.search(line[:m.start()]) is not None
                        or ("q" in flags and FAIL_AFTER.match(line[m.end():]) is not None))
            if not negative or "x" in flags or delimited(pat):
                continue
            if "F" not in flags and REGEX_ANCHOR.search(pat):
                continue
            yield n, line


def _literal(toks: list, i: int):
    """(value or None, index after the literal) for the string starting at toks[i]."""
    t = toks[i]
    if t.type == tokenize.STRING:
        try:
            return ast.literal_eval(t.string), i + 1
        except (ValueError, SyntaxError):
            return None, i + 1
    end = {}
    if hasattr(tokenize, "FSTRING_START"):
        end[tokenize.FSTRING_START] = tokenize.FSTRING_END
    if hasattr(tokenize, "TSTRING_START"):
        end[tokenize.TSTRING_START] = tokenize.TSTRING_END
    closer, depth, j = end[t.type], 0, i
    while j < len(toks):
        if toks[j].type == t.type:
            depth += 1
        elif toks[j].type == closer:
            depth -= 1
            if depth == 0:
                return None, j + 1
        j += 1
    return None, j


def _rhs(toks: list, i: int) -> list:
    """The tokens of the expression after `not in`, up to and/or/,/close/end of line."""
    out, depth = [], 0
    while i < len(toks):
        t = toks[i]
        if t.type in (tokenize.NEWLINE, tokenize.COMMENT, tokenize.ENDMARKER):
            break
        if t.type == tokenize.OP and t.string in "([{":
            depth += 1
        elif t.type == tokenize.OP and t.string in ")]}":
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and (t.string in ("and", "or", "if", "else", "for") or t.string == ","):
            break
        out.append(t)
        i += 1
    return out


def _free_text(rhs: list) -> bool:
    src = "".join(t.string for t in rhs)
    if PARSED_START.match(src) or any(c in src for c in PARSED_CALLS):
        return False
    # Only the outer chain decides: `fx.comments(red)` and `r.stdout` are text,
    # `rows_of(log)[1]` and `findings["out"]` are whatever rows_of / findings hold.
    names, depth = set(), 0
    for t in rhs:
        if t.type == tokenize.OP and t.string in "([{":
            depth += 1
        elif t.type == tokenize.OP and t.string in ")]}":
            depth -= 1
        elif t.type == tokenize.NAME and depth == 0:
            names.add(t.string)
    return bool(names & TEXT_NAMES) or any(TEXT_AFFIX.search(n) for n in names)


def test_neg_in(path: Path):
    text = path.read_text(errors="replace")
    lines = text.splitlines()
    try:
        toks = [t for t in tokenize.generate_tokens(io.StringIO(text).readline)
                if t.type not in (tokenize.NL, tokenize.INDENT, tokenize.DEDENT)]
    except (tokenize.TokenError, SyntaxError) as e:
        sys.exit(f"magic-strings-lint: cannot tokenize {path}: {e}")
    starts = {tokenize.STRING} | (
        {tokenize.FSTRING_START} if hasattr(tokenize, "FSTRING_START") else set()) | (
        {tokenize.TSTRING_START} if hasattr(tokenize, "TSTRING_START") else set())
    i = 0
    while i < len(toks):
        if toks[i].type not in starts:
            i += 1
            continue
        row = toks[i].start[0]
        value, j = _literal(toks, i)
        if (j + 1 < len(toks) and toks[j].string == "not" and toks[j + 1].string == "in"
                and PRAGMA not in lines[row - 1]):
            anchored = isinstance(value, str) and (
                value.startswith("\n") or value.endswith("\n") or delimited(value))
            if not anchored and _free_text(_rhs(toks, j + 2)):
                yield row, lines[row - 1]
        i = j


CHECKS = [
    ("script-bare-grep", "plugins/autocoder/scripts", "*.sh", script_bare_grep),
    ("test-neg-grep", "tests", "test_*.sh", test_neg_grep),
    ("test-neg-in", "tests", "test_*.py", test_neg_in),
]


def scan(root: Path) -> dict:
    """{(category, relpath): [(line_no, line), ...]} for every file with a finding."""
    found = {}
    for cat, sub, glob, check in CHECKS:
        for path in sorted((root / sub).glob(glob)):
            hits = list(check(path))
            if hits:
                found[(cat, path.relative_to(root).as_posix())] = hits
    return found


def read_baseline(path: Path) -> dict:
    base = {}
    if not path.exists():
        return base
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 3 or not parts[2].isdigit():
            sys.exit(f"magic-strings-lint: {path}:{n}: expected '<category> <path> <count>', got: {line}")
        base[(parts[0], parts[1])] = int(parts[2])
    return base


def write_baseline(path: Path, found: dict) -> None:
    rows = [f"{cat} {rel} {len(hits)}" for (cat, rel), hits in sorted(found.items())]
    path.write_text(
        "# Ratchet for scripts/magic-strings-lint.py (#526): '<category> <path> <count>'.\n"
        "# A count may only go down. After lowering one, regenerate this file with:\n"
        "#   python3 scripts/magic-strings-lint.py --update\n"
        + "".join(r + "\n" for r in rows))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--baseline", help=f"default: <root>/{DEFAULT_BASELINE}")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--update", action="store_true", help="rewrite the baseline to today's counts")
    mode.add_argument("--list", action="store_true", help="print every instance and exit 0")
    a = ap.parse_args()
    root = Path(a.root).resolve()
    baseline = Path(a.baseline) if a.baseline else root / DEFAULT_BASELINE
    found = scan(root)

    if a.list:
        for (cat, rel), hits in sorted(found.items()):
            for n, line in hits:
                print(f"{cat} {rel}:{n}: {line.strip()}")
        return 0
    if a.update:
        write_baseline(baseline, found)
        print(f"magic-strings-lint: wrote {baseline} ({sum(map(len, found.values()))} instances)")
        return 0

    base = read_baseline(baseline)
    raised, lowered = [], []
    for key in sorted(set(found) | set(base)):
        have, allowed = len(found.get(key, [])), base.get(key, 0)
        if have > allowed:
            raised.append((key, have, allowed))
        elif have < allowed:
            lowered.append((key, have, allowed))
    for (cat, rel), have, allowed in lowered:
        print(f"magic-strings-lint: {cat} {rel}: {have} (baseline {allowed}); lock the drop in with --update")
    for (cat, rel), have, allowed in raised:
        print(f"magic-strings-lint: FAIL {cat} {rel}: {have} instances, baseline allows {allowed}")
        for n, line in found[(cat, rel)]:
            print(f"    {rel}:{n}: {line.strip()}")
    if raised:
        print("Anchor the match (-x, ^, $), match a delimited marker (marker-fns.sh / marker_lib.py),\n"
              "parse the text first, or mark an intended match with a 'magic-ok: <reason>' comment.\n"
              "Rule: REVIEW.md, Recurring findings.")
        return 1
    total = sum(map(len, found.values()))
    print(f"magic-strings-lint: OK ({total} instances, none above the baseline)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
