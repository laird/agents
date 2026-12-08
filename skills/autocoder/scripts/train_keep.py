"""keepReady (#583): does a READY still stand after master moved past the base its pre-bank ran on?

A READY names its branch tip and the base its pre-bank ran on (`on origin/master <sha>`). While the branch
waits, master moves on. This module decides when the recorded pre-bank is still valid evidence, so a lane
(`merge-train.py pick-ready`) and the queue's note can say "kept" instead of asking for a re-bank.

With B the base the READY names, M the integration tip, D the files changed in B..M, F the files the branch
changes against its merge base, S the tests the pre-bank selected for F and R the files one hop from F (its
readers and its imports), the READY is kept when all hold:

  1. D meets none of F, S or R.
  2. D touches no global path (`keepReady.globalPaths`, default GLOBAL_PATHS).
  3. B is an ancestor of M, and the READY's named tip is what the remote branch points at now.
  4. M is at most `maxBehind` commits past B and the READY is at most `maxAgeDays` old.

The branch must also still merge cleanly into M: the queue's own merge check (`_classify_merge`) decides that,
and `pick-ready` leaves it to the lane. S and R come from `hooks.selectedTests`, `hooks.readers` and
`hooks.imports` (each given F as arguments, each printing paths); with no readers/imports hook a thin
language-neutral fallback reads import / require / from lines one hop each way. A configured hook that fails
or prints nothing refuses the keep (fail closed). Off unless `keepReady` is `on`. The rule never lands
anything: the train still gates the assembled tree in full.
"""

from __future__ import annotations

import os
import posixpath
import re
import subprocess
from datetime import datetime, timezone

HOOK_TIMEOUT_S = 120

DEFAULT_MAX_BEHIND = 200
DEFAULT_MAX_AGE_DAYS = 3
# Paths whose change can break any branch: lockfiles and manifests, CI and gate configuration, test harness and
# shared fixtures, tool and version pins. A project replaces the list with `keepReady.globalPaths`.
GLOBAL_PATHS = [
    "**/package-lock.json", "**/npm-shrinkwrap.json", "**/yarn.lock", "**/pnpm-lock.yaml", "**/bun.lockb",
    "**/Cargo.lock", "**/go.sum", "**/go.mod", "**/poetry.lock", "**/uv.lock", "**/Pipfile.lock",
    "**/Gemfile.lock", "**/composer.lock", "**/package.json", "**/pyproject.toml", "**/requirements*.txt",
    ".github/**", ".gitlab-ci.yml", ".circleci/**", ".autocoder.json", ".gitattributes",
    ".tool-versions", ".nvmrc", ".node-version", ".python-version", "rust-toolchain*",
    "**/conftest.py", "**/fixtures/**", "**/jest.config.*", "**/vitest.config.*", "**/tsconfig*.json",
    "**/pytest.ini", "**/setup.cfg", "**/tox.ini", "**/Makefile", "**/*.gen.*",
]
_SPEC_RES = [
    re.compile(r"""\bfrom\s+['"]([^'"\n]+)['"]"""),                    # JS/TS import ... from 'x'
    re.compile(r"""\bimport\s*\(?\s*['"]([^'"\n]+)['"]"""),            # import 'x', import('x')
    re.compile(r"""\brequire\s*\(\s*['"]([^'"\n]+)['"]\s*\)"""),       # require('x')
    re.compile(r"""^\s*from\s+(\.*[\w.]*\s+import\s+(?:\([^)]*\)|[\w ,]+))""", re.M),  # from a import b, (c,\n d)
    re.compile(r"""^[ \t]*import[ \t]+([\w., \t]+)$""", re.M),      # Python import a.b, c as d
    re.compile(r"""^\s*#\s*include\s+"([^"\n]+)\"""", re.M),            # C include "x.h"
]
_EXTS = ["", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py", ".rs", ".go", ".rb", ".h", ".hpp", ".json"]


def parse(raw, path) -> dict:
    """`train.keepReady`: `on`/`off` (or true/false), or {mode, maxBehind, maxAgeDays, globalPaths}. Off by default."""
    if raw is None or raw is False or raw == "off":
        return {"on": False}
    obj = raw if isinstance(raw, dict) else {"mode": raw}
    mode = obj.get("mode", "on")
    if mode not in ("on", "off", True, False):
        raise SystemExit(f"merge-train: keepReady.mode in {path} must be `on` or `off`, got {mode!r}")
    try:
        behind, age = int(obj.get("maxBehind", DEFAULT_MAX_BEHIND)), float(obj.get("maxAgeDays", DEFAULT_MAX_AGE_DAYS))
    except (TypeError, ValueError):
        raise SystemExit(f"merge-train: keepReady.maxBehind and maxAgeDays in {path} must be numbers")
    paths = obj.get("globalPaths", GLOBAL_PATHS)
    if not isinstance(paths, list):
        raise SystemExit(f"merge-train: keepReady.globalPaths in {path} must be a list of globs")
    return {"on": mode in ("on", True), "max_behind": behind, "max_age_days": age, "global": [str(p) for p in paths]}


def ready_base(cfg, body):
    """The base sha a READY says its pre-bank ran on: the hex word after `on <remote>/<integration>` (or the bare
    integration name), or None."""
    names = f"(?:{re.escape(cfg.remote)}/)?{re.escape(cfg.integration)}"
    m = re.search(rf"\bon\s+`?{names}`?\s*(?:@|at|:)?\s*`?([0-9a-f]{{7,40}})\b", body or "")
    return m.group(1) if m else None


def _glob_re(glob):
    """`*` stays in one path segment, `**/` spans directories (also none), `?` is one character."""
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif glob.startswith("**", i):
            out, i = out + ".*", i + 2
        elif glob[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif glob[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(glob[i]), i + 1
    return re.compile(out + r"\Z")


def git(cfg, *args):
    """git in the repository, paths unquoted (a non-ASCII path must match its glob and reach `git show` as is).
    Standalone on purpose: train_lib loads this module by path, so it must not import train_lib back."""
    return subprocess.run(["git", "-C", str(cfg.repo), "-c", "core.quotePath=false", *args], capture_output=True, text=True,
                          errors="replace")   # a binary file in D or F is read, not raised on


def _rev(cfg, rev):
    return git(cfg, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}").stdout.strip()


def _names(cfg, *args):
    """The NUL-separated path list of `git diff -z --name-only ...`, or None when git fails."""
    r = git(cfg, "diff", "-z", "--name-only", "--no-renames", *args)
    return None if r.returncode != 0 else [p for p in r.stdout.split("\0") if p]


def _hook(cfg, name, files, env):
    """hooks.<name> given <files> as arguments: (paths, None); (None, why) when it fails or prints nothing
    (fail closed); (None, None) when no such hook is configured."""
    hook = cfg.hooks.get(name)
    if not hook:
        return None, None
    try:
        r = subprocess.run(["bash", "-c", f'{hook} "$@"', name, *files], capture_output=True, text=True,
                           cwd=str(cfg.repo), env={**os.environ, **env}, timeout=HOOK_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        return None, f"hooks.{name} ran past {HOOK_TIMEOUT_S}s"
    except OSError as e:   # an argument list too long for one exec, a missing bash
        return None, f"hooks.{name} could not run ({e.strerror or e})"
    out = [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]
    if r.returncode != 0:
        return None, f"hooks.{name} exited {r.returncode}"
    if not out:
        return None, f"hooks.{name} printed nothing"
    return set(out), None


def _specs(text):
    """Every import specifier in <text>. `from m import a, b` yields m, m.a and m.b (a name may be a submodule;
    for a relative `m` of dots only, `.a`)."""
    found = []
    for rx in _SPEC_RES:
        for m in rx.finditer(text or ""):
            spec = m.group(1)
            if re.search(r"\simport\s", spec):
                mod, names = re.split(r"\s+import\s+", spec, maxsplit=1)
                found.append(mod)
                sep = "" if mod.endswith(".") else "."
                found += [mod + sep + n.split()[0] for n in names.strip("()").split(",") if n.split()]
            else:
                found += [s.split()[0] for s in spec.split(",") if s.split()]   # `import a as b` is a
    return found


def _resolves(spec, src, targets):
    """The paths of <targets> the import <spec> in file <src> can name: relative paths (`./x`, `../x`, Python's
    leading dots), root-relative paths and dotted Python modules, with the common extensions and index files."""
    d = posixpath.dirname(src)
    bases = []
    if spec.startswith("."):
        dots = len(spec) - len(spec.lstrip("."))
        if "/" in spec:                     # JS ./x ../x
            bases.append(posixpath.normpath(posixpath.join(d, spec)))
        else:                               # Python .mod ..pkg.mod
            up = d
            for _ in range(dots - 1):
                up = posixpath.dirname(up)
            rest = spec[dots:].replace(".", "/")
            bases.append(posixpath.normpath(posixpath.join(up, rest)) if rest else up)
    else:
        bases += [spec, spec.replace(".", "/"), posixpath.normpath(posixpath.join(d, spec))]
    hits = set()
    for b in bases:
        for cand in [b + e for e in _EXTS] + [f"{b}/index{e}" for e in _EXTS[1:]] + [f"{b}/__init__.py", f"{b}/mod.rs"]:
            if cand in targets:
                hits.add(cand)
    return hits


def _fallback_touch(cfg, F, D, tip, head):
    """The files of D one hop from F by the generic import walk: files of D (at <head>) that import a file of F,
    and files of D that a file of F (at <tip>) imports."""
    hit = set()
    for d in D:
        text = git(cfg, "show", f"{head}:{d}").stdout
        if any(_resolves(s, d, F) for s in _specs(text)):
            hit.add(d)
    for f in F:
        text = git(cfg, "show", f"{tip}:{f}").stdout
        for s in _specs(text):
            hit |= _resolves(s, f, D)
    return hit


def verdict(cfg, picked, now=None):
    """(kept, base, note) for one picked READY. kept is None when keepReady is off or the READY names no base
    (nothing to say), else True or False with the note that says why."""
    rule = getattr(cfg, "keep_ready", None) or {}
    branch = (picked or {}).get("branch")
    base = ready_base(cfg, (picked or {}).get("body")) if branch else None
    if not rule.get("on") or not base:
        return None, base, ""

    def refuse(why):
        return False, base, f"READY base `{base[:10]}` not kept: {why}"
    B, M, tip = _rev(cfg, base), _rev(cfg, cfg.ref), _rev(cfg, cfg.remote_ref(branch))
    if not B:
        return refuse("this clone cannot resolve the base")
    if not M or not tip:
        return refuse(f"this clone cannot resolve {cfg.integration} or the branch")
    if git(cfg, "merge-base", "--is-ancestor", B, M).returncode != 0:
        return refuse(f"the base is not in {cfg.integration}'s history (rewritten)")
    named = picked.get("named")
    named_full = _rev(cfg, named) if named else ""
    if not named_full:
        return refuse("the READY names no tip this clone can resolve")
    if named_full != tip:
        return refuse(f"the branch no longer points at the named tip `{named_full[:10]}`")
    counted = git(cfg, "rev-list", "--count", f"{B}..{M}")
    if counted.returncode != 0 or not counted.stdout.strip().isdigit():
        return refuse(f"git could not count the commits from the base to {cfg.integration}")
    behind = int(counted.stdout.strip())
    if behind > rule["max_behind"]:
        return refuse(f"{behind} commits behind the cap of {rule['max_behind']}")
    created = picked.get("createdAt")
    if not created:
        return refuse("the READY carries no time")
    try:
        age = ((now or datetime.now(timezone.utc)) - datetime.fromisoformat(str(created).replace("Z", "+00:00"))).total_seconds() / 86400
    except (TypeError, ValueError):
        return refuse(f"the READY's time `{created}` does not parse")
    if age > rule["max_age_days"]:
        return refuse(f"the READY is {age:.1f} days old, past the cap of {rule['max_age_days']:g}")
    if behind == 0:
        return True, base, f"READY base `{base[:10]}` kept: it is the {cfg.integration} tip"
    D = _names(cfg, B, M)
    F = _names(cfg, f"{B}...{tip}")
    if D is None or F is None:
        return refuse("git could not list the changed files")
    D, F = set(D), set(F)
    globs = [_glob_re(g) for g in rule["global"]]
    glob_hit = sorted(p for p in D if any(g.match(p) for g in globs))
    if glob_hit:
        return refuse(f"{cfg.integration} changed a global path ({', '.join(glob_hit[:3])})")
    if D & F:
        return refuse(f"{cfg.integration} changed the branch's own file(s) ({', '.join(sorted(D & F)[:3])})")
    env = {"AUTOCODER_TRAIN_BASE": B, "AUTOCODER_TRAIN_HEAD": M, "AUTOCODER_TRAIN_TIP": tip}
    inputs = ["files"]
    for name, what in (("selectedTests", "tests"), ("readers", "readers"), ("imports", "imports")):
        got, why = _hook(cfg, name, sorted(F), env)
        if why:
            return refuse(why)
        if got is not None:
            inputs.append(what)
            if D & got:
                return refuse(f"{cfg.integration} changed the branch's {what} ({', '.join(sorted(D & got)[:3])})")
    if not (cfg.hooks.get("readers") or cfg.hooks.get("imports")):
        near = _fallback_touch(cfg, F, D, tip, M)
        inputs.append("imports one hop (generic walk)")
        if near:
            return refuse(f"{cfg.integration} changed a file one import away ({', '.join(sorted(near)[:3])})")
    return True, base, (f"READY base `{base[:10]}` kept: {behind} {cfg.integration} commit(s) touch none of the branch's "
                        f"files, tests or readers (inputs: {', '.join(inputs)})")
