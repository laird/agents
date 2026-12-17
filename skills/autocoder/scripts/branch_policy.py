#!/usr/bin/env python3
"""branch_policy.py: the one branch-naming resolver (#620, sub-task of #612).

Every script that cuts a branch for an issue, or reads an issue number back out
of a branch name, asks this module. The convention is configuration in the
consumer's `.autocoder.json`, so it survives plugin updates and the readers
cannot drift from the writer:

  {"branch": {
     "pattern": "feature/issue-{issue}",
     "enhancementPattern": "enhancement/issue-{issue}-auto",
     "accept": ["^(?:feature|fix|enhancement)/issue-(?<issue>[0-9]+)", "^[^/]+/(?<issue>[0-9]+)-"]
  }}

Placeholders: `{issue}` (required), `{slug}` (the title, kebab-cased, at most
40 characters) and `{kind}` (`bug` for a fix, `enhancement` for an enhancement).
With no `branch` block the defaults are today's names, so nothing changes.

The writer's own patterns are always accepted: each is compiled into an anchored
regex and tried before the `accept` list, so a consumer cannot configure a name
its own readers reject. `accept` entries may spell the named group `(?<issue>...)`
or `(?P<issue>...)`.

An invalid block is refused, never replaced by the defaults: the CLI exits 2 and
names the key (`branch.accept[1]: no named group "issue"`).

Config file: `AUTOCODER_CONFIG` when set; else the checkout's own
`.autocoder.json`; else the main worktree's (first entry of
`git worktree list --porcelain`).

Python: `load(config_path=None) -> Policy`; `Policy.name(issue, kind="fix",
title=None)`, `Policy.issue_of(branch)`, `Policy.claim_issues(branch)`,
`Policy.glob(kind="fix")`; `PolicyError` carries the key.

CLI (exit 0 ok, 1 no match for issue-of, 2 configuration error, 64 usage):
  branch_policy.py [--config FILE] name <issue> [fix|enhance] [title]
  branch_policy.py [--config FILE] issue-of <branch>
  branch_policy.py [--config FILE] glob [fix|enhance]
  branch_policy.py [--config FILE] check
  branch_policy.py [--config FILE] scan [--claims]   (branch names on stdin;
      prints "<issue> <branch>" for each one that names an issue, #622)
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys

DEFAULT_PATTERN = "feature/issue-{issue}"
DEFAULT_ENHANCEMENT_PATTERN = "enhancement/issue-{issue}-auto"
DEFAULT_ACCEPT = (
    r"^(?:feature|fix|enhancement)/issue-(?P<issue>[0-9]+)(?:-auto)?$",
    r"^[^/]+/(?P<issue>[0-9]+)-",
)

KINDS = {"fix": "bug", "enhance": "enhancement"}
KNOWN_KEYS = ("pattern", "enhancementPattern", "accept")
SLUG_MAX = 40
BRANCH_PREFIXES = ("refs/heads/", "refs/remotes/origin/", "remotes/origin/", "origin/")

# The claim readers' rules from before #612, kept beside the policy so a
# branch cut under the old names stays a claim lock after a `branch` block is
# added: `issue-<N>` anywhere in the name, and a hotfix lane's `hotfix/<N>`.
_LEGACY_CLAIM = (re.compile(r"issue-([0-9]+)"), re.compile(r"(?:^|/)hotfix/([0-9]+)(?:[-/]|$)"))
_PLACEHOLDER = re.compile(r"\{([^{}]*)\}")
_PCRE_GROUP = re.compile(r"\(\?<([A-Za-z_][A-Za-z0-9_]*)>")


class PolicyError(Exception):
    """An invalid `branch` block (or an impossible request). `key` names the setting."""

    def __init__(self, key: str, message: str):
        super().__init__(f"{key}: {message}")
        self.key = key
        self.message = message


def slugify(title: str) -> str:
    """The title lowercased, non-[a-z0-9] runs collapsed to '-', trimmed, cut to 40."""
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")
    return slug[:SLUG_MAX].strip("-")


def _pieces(pattern: str, key: str):
    """Split a pattern into ('lit', text) and ('ph', name) pieces, validating it."""
    if not isinstance(pattern, str) or not pattern:
        raise PolicyError(key, "must be a non-empty string")
    pieces, pos = [], 0
    for m in _PLACEHOLDER.finditer(pattern):
        pieces.append(("lit", pattern[pos:m.start()]))
        name = m.group(1)
        if name not in ("issue", "slug", "kind"):
            raise PolicyError(key, f"unknown placeholder {{{name}}} (known: {{issue}}, {{slug}}, {{kind}})")
        pieces.append(("ph", name))
        pos = m.end()
    pieces.append(("lit", pattern[pos:]))
    for kind, text in pieces:
        if kind == "lit" and ("{" in text or "}" in text):
            raise PolicyError(key, "unbalanced '{' or '}'")
    if ("ph", "issue") not in pieces:
        raise PolicyError(key, "has no {issue} placeholder")
    return [p for p in pieces if p != ("lit", "")]


def _writer_regex(pieces) -> re.Pattern:
    """The anchored regex that recognises every name a pattern can produce."""
    out, seen_issue = ["^"], False
    for kind, text in pieces:
        if kind == "lit":
            out.append(re.escape(text))
        elif text == "issue":
            out.append("(?P=issue)" if seen_issue else "(?P<issue>[0-9]+)")
            seen_issue = True
        elif text == "slug":
            out.append("[a-z0-9]+(?:-[a-z0-9]+)*")
        else:  # kind
            out.append("(?:bug|enhancement)")
    out.append("$")
    return re.compile("".join(out))


def _accept_regex(entry, key: str) -> re.Pattern:
    if not isinstance(entry, str) or not entry:
        raise PolicyError(key, "must be a non-empty string")
    source = _PCRE_GROUP.sub(r"(?P<\1>", entry)
    try:
        rx = re.compile(source)
    except re.error as exc:
        raise PolicyError(key, f"does not compile: {exc}") from None
    if "issue" not in rx.groupindex:
        raise PolicyError(key, 'no named group "issue"')
    return rx


class Policy:
    def __init__(self, block=None):
        if block is None:
            block = {}
        if not isinstance(block, dict):
            raise PolicyError("branch", "must be an object")
        for k in block:
            if k not in KNOWN_KEYS:
                raise PolicyError(f"branch.{k}", f"unknown key (known: {', '.join(KNOWN_KEYS)})")
        self.patterns = {
            "fix": block.get("pattern", DEFAULT_PATTERN),
            "enhance": block.get("enhancementPattern", DEFAULT_ENHANCEMENT_PATTERN),
        }
        self._pieces = {
            "fix": _pieces(self.patterns["fix"], "branch.pattern"),
            "enhance": _pieces(self.patterns["enhance"], "branch.enhancementPattern"),
        }
        if "accept" in block:
            accept = block["accept"]
            if not isinstance(accept, list):
                raise PolicyError("branch.accept", "must be a list of regexes")
            accepted = [_accept_regex(e, f"branch.accept[{i}]") for i, e in enumerate(accept)]
        else:
            accepted = [re.compile(e) for e in DEFAULT_ACCEPT]
        # The writer's own patterns first, so they always win and always match.
        writers = [_writer_regex(self._pieces["fix"]), _writer_regex(self._pieces["enhance"])]
        self.regexes = writers + accepted
        # The claim readers (#622) use only what the consumer wrote: the writer
        # patterns, plus `accept` when it is configured. The default accept's
        # `<word>/<digits>-` shape would turn release/2024-q1 into a lock on #2024
        # for a consumer that never asked for it.
        self.claim_regexes = writers + (accepted if "accept" in block else [])

    @staticmethod
    def _kind(kind):
        kind = kind or "fix"
        if kind not in KINDS:
            raise PolicyError("kind", f"'{kind}' is not fix or enhance")
        return kind

    def name(self, issue, kind="fix", title=None) -> str:
        kind = self._kind(kind)
        issue = str(issue)
        if not re.fullmatch(r"[0-9]+", issue):
            raise PolicyError("issue", f"'{issue}' is not an issue number")
        issue = str(int(issue))  # 012 -> 12, so issue_of(name(n)) == n
        out = []
        for piece, text in self._pieces[kind]:
            if piece == "lit":
                out.append(text)
            elif text == "issue":
                out.append(issue)
            elif text == "kind":
                out.append(KINDS[kind])
            else:
                if not title:
                    key = "branch.pattern" if kind == "fix" else "branch.enhancementPattern"
                    raise PolicyError(key, "uses {slug} but no title was given")
                slug = slugify(title)
                if not slug:
                    raise PolicyError("title", f"'{title}' has no letters or digits to make a {{slug}}")
                out.append(slug)
        return "".join(out)

    def issue_of(self, branch):
        """The issue a branch names, or None. First matching regex wins."""
        return self._match(self.regexes, branch)

    @staticmethod
    def _match(regexes, branch):
        branch = (branch or "").strip()
        for prefix in BRANCH_PREFIXES:
            if branch.startswith(prefix):
                branch = branch[len(prefix):]
                break
        for rx in regexes:
            m = rx.search(branch)
            if m and m.group("issue"):
                issue = m.group("issue")
                return str(int(issue)) if re.fullmatch(r"[0-9]+", issue) else issue
        return None

    def claim_issues(self, branch):
        """Every issue a branch is claim evidence for: the writer patterns and a
        configured `accept` (not the default accept), plus the legacy claim rules. Over-counting a claim only keeps an issue out of the pick;
        under-counting lets two workers take it, so the readers take the union."""
        found = []
        issue = self._match(self.claim_regexes, branch)
        if issue is not None:
            found.append(issue)
        for rx in _LEGACY_CLAIM:
            for m in rx.finditer((branch or "").strip()):
                n = str(int(m.group(1)))
                if n not in found:
                    found.append(n)
        return found

    def glob(self, kind="fix") -> str:
        kind = self._kind(kind)
        return "".join(text if piece == "lit" else "*" for piece, text in self._pieces[kind])


def config_path() -> str | None:
    """AUTOCODER_CONFIG, else the checkout's .autocoder.json, else the main worktree's."""
    env = os.environ.get("AUTOCODER_CONFIG")
    if env:
        return env

    def git(*args):
        try:
            r = subprocess.run(["git", *args], capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return ""
        return r.stdout if r.returncode == 0 else ""

    top = git("rev-parse", "--show-toplevel").strip()
    own = os.path.join(top or ".", ".autocoder.json")
    if os.path.isfile(own):
        return own
    first = git("worktree", "list", "--porcelain").splitlines()[:1]
    if first and first[0].startswith("worktree "):
        main = os.path.join(first[0][len("worktree "):], ".autocoder.json")
        if os.path.isfile(main):
            return main
    return None


def load(config_path_arg=None) -> Policy:
    explicit = config_path_arg or os.environ.get("AUTOCODER_CONFIG")
    path = config_path_arg or config_path()
    if explicit and not os.path.exists(explicit):
        # A named file that is missing is a typo, not "no config": never fall back.
        raise PolicyError(explicit, "config file does not exist")
    if not path or not os.path.exists(path):
        return Policy()
    try:
        with open(path, encoding="utf-8") as fh:
            config = json.load(fh)
    except (OSError, ValueError) as exc:
        raise PolicyError(path, f"cannot read the config: {exc}") from None
    if not isinstance(config, dict):
        raise PolicyError(path, "is not a JSON object")
    return Policy(config.get("branch"))


def main(argv) -> int:
    args = list(argv)
    path = None
    if args[:1] == ["--config"]:
        if len(args) < 2:
            print("branch_policy: --config needs a file", file=sys.stderr)
            return 64
        path, args = args[1], args[2:]
    usage = ("usage: branch_policy.py [--config FILE] name <issue> [fix|enhance] [title]"
             " | issue-of <branch> | glob [fix|enhance] | check | scan [--claims]")
    if not args or args[0] not in ("name", "issue-of", "glob", "check", "scan"):
        print(usage, file=sys.stderr)
        return 64
    cmd, rest = args[0], args[1:]
    limits = {"name": (1, 3), "issue-of": (1, 1), "glob": (0, 1), "check": (0, 0), "scan": (0, 1)}
    lo, hi = limits[cmd]
    if not lo <= len(rest) <= hi or (cmd == "scan" and rest not in ([], ["--claims"])):
        print(usage, file=sys.stderr)
        return 64
    try:
        policy = load(path)
        if cmd == "check":
            return 0
        if cmd == "name":
            print(policy.name(rest[0], rest[1] if len(rest) > 1 else "fix",
                              rest[2] if len(rest) > 2 else None))
            return 0
        if cmd == "scan":
            for line in sys.stdin:
                branch = line.strip()
                if not branch:
                    continue
                found = policy.claim_issues(branch) if rest else [policy.issue_of(branch)]
                for issue in found:
                    if issue is not None:
                        print(f"{issue} {branch}")
            return 0
        if cmd == "glob":
            print(policy.glob(rest[0] if rest else "fix"))
            return 0
        issue = policy.issue_of(rest[0])
        if issue is None:
            return 1
        print(issue)
        return 0
    except PolicyError as exc:
        print(f"branch_policy: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
