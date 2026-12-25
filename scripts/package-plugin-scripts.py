#!/usr/bin/env python3
"""Package each platform's autocoder scripts into that platform's plugin.

WHY THIS EXISTS
---------------
Scripts lived in two places -- `scripts/` for the per-runtime loop drivers and
`plugins/autocoder/scripts/` for everything the Claude plugin ships -- and only
the second was ever packaged. `worker-launch-lib.sh` *is* packaged, and it
launches Codex and Droid workers via `$repo_root/scripts/codex-fix-loop.sh`;
under an installed plugin that path does not exist, so the launch silently did
nothing. The Codex, Droid and Gemini packages shipped no scripts at all, while
their skills told agents to run `plugins/autocoder/scripts/regression-test.sh`
-- a path that only resolves if you happen to be sitting in this checkout.

Each platform gets the scripts IT uses, not the union. The sets genuinely
differ: Gemini's loop drivers are self-contained and pull in nothing, while
Codex and Droid drag in the whole issue-backend and swarm-manifest layer.

HOW THE SET IS DERIVED
----------------------
Seeds are this file's ENTRY_POINTS plus every script name mentioned in that
platform's own commands and skills, then closed transitively over references
between scripts. Deriving beats listing: a new `source foo.sh` in a loop driver
packages foo.sh automatically, where a hand-kept list would silently miss it
and break the platform at runtime rather than in CI.

WHAT A PACKAGE MAY NOT CARRY (#648)
-----------------------------------
A script that drops out of a platform's set would otherwise stay behind in its
package, frozen at the version last copied (probe-codex-goals.sh did, in the
Gemini and Droid packages, after it became Codex-only). So a packaged file with
a script suffix that the platform's set does not include is an EXTRA: --check
reports it and fails, and a sync removes it. Exempt are the platform's "local"
scripts, the scripts it lists as "own" (package-only, with no source here), any
file without a script suffix (READMEs, notes), and a package that is itself a
source pool (the Claude package is where the scripts come from).

LOOP ADAPTERS (#654)
-------------------
worker-loop.sh sources `worker-loop-adapters/<agent>.sh` from its own
directory, and no script names that file whole, so the reference walk above
never finds it. A package that ships worker-loop.sh therefore also ships the
adapters of the agents its platform owns (an agent owns them when
OWNER_PREFIXES gives `<agent>-` to that platform: codex.sh to Codex, claude.sh
and grok.sh to Claude), plus everything those adapters reference. Without it,
an installed package had the loop but stopped at "no adapter for 'codex'".

USAGE
    python3 scripts/package-plugin-scripts.py            # sync
    python3 scripts/package-plugin-scripts.py --check    # verify, exit 1 on drift
"""

from __future__ import annotations

import filecmp
import re
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Where a script may be read from, in precedence order. A name present in both
# is taken from the plugin tree: that copy is the one the Claude plugin already
# ships, so it is the copy already under test.
SOURCE_POOLS = ("plugins/autocoder/scripts", "scripts")

# ".html" is the review page review-blocked-server.py serves from its own
# directory (#314): a package that ships the server without it serves only a
# placeholder. It is found the same way, by name, through the server's mention.
SCRIPT_SUFFIXES = (".sh", ".py", ".html")

# Per platform: the package directory that receives the scripts, the content
# directories scanned for script mentions, and the launch entry points.
PLATFORMS = {
    "claude": {
        "package": "plugins/autocoder/scripts",
        "content": ["plugins/autocoder/commands", "plugins/autocoder/skills"],
        "entry_points": [
            "start-parallel-agents.sh",
            "claude-worker-loop.sh",
            # Grok installs the Claude plugin (docs/GROK.md), so its loop ships here.
            "grok-fix-loop.sh",
            "join-parallel-agents.sh",
            "end-parallel-agents.sh",
            "add-worker.sh",
            "remove-worker.sh",
            "restart-worker.sh",
        ],
    },
    "codex": {
        "package": "codex-plugins/autocoder/scripts",
        "content": ["codex-plugins/autocoder/skills"],
        "entry_points": [
            "codex-autocoder.sh",
            "codex-fix-loop.sh",
            "codex-manage-workers-loop.sh",
            "codex-monitor-loop.sh",
            "codex-monitor-workers.sh",
            "codex-review-blocked.sh",
            "codex-start-parallel.sh",
            "start-parallel-codex.sh",
            "probe-codex-goals.sh",
        ],
    },
    "droid": {
        "package": ".factory-plugin/plugins/autocoder/scripts",
        "content": [".factory/skills/autocoder", ".factory-plugin/plugins/autocoder"],
        "entry_points": [
            "droid-autocoder.sh",
            "droid-fix-loop.sh",
            "droid-manage-workers-loop.sh",
            "droid-monitor-loop.sh",
            "droid-monitor-workers.sh",
            "droid-start-parallel.sh",
        ],
    },
    # Pi discovers project-local resources under .pi/ -- skills/, prompts/,
    # scripts/ -- so .pi/ IS the Pi package. Note that a Pi worker only reaches
    # them with `-a`: in non-interactive mode an untrusted project is silently
    # ignored, not refused. See scripts/pi-autocoder.sh.
    "pi": {
        "package": ".pi/scripts",
        "content": [".pi/skills", ".pi/prompts"],
        "entry_points": [
            "pi-autocoder.sh",
            "pi-fix-loop.sh",
            "pi-monitor-loop.sh",
            "pi-monitor-workers.sh",
            "pi-manage-workers-loop.sh",
        ],
    },
    # Antigravity reads .agent/ (workflows + rules, no marketplace), so
    # .agent/scripts IS its package. It used to be hand-synced and drifted badly
    # (#153): its issue-fns.sh predated issue_claim/issue_any_claimable, its
    # issues-file.py the bucket layout, and issues-gh.sh did not exist -- while
    # every consumer's SCRIPT_DIR resolver tries .agent/scripts FIRST, so the
    # stale copy shadowed the current one in this repo.
    #
    # Every script already in the tree is a seed too ("adopt"), so no copy that
    # also exists upstream can go stale unnoticed. The "local" scripts carry
    # deliberate Antigravity adaptations (workspace windows, GEMINI.md config)
    # and stay hand-maintained: they are their own source, never overwritten,
    # and the closure follows THEIR references, not the plugin copies'.
    "antigravity": {
        "package": ".agent/scripts",
        "content": [".agent/workflows", ".agent/rules", ".agent/shared", ".agent/protocols"],
        "adopt": True,
        "local": [
            "start-parallel-agents.sh",
            "end-parallel-agents.sh",
            "regression-test.sh",
            # Wake prompts use bare command names for every agent here
            # (.AGENT ADAPTATION #36): .agent/workflows are bare-named, so the
            # plugin copy's `autocoder:` prefix for claude would type a command
            # that does not exist. Hand-port upstream fixes (e.g. `merging`).
            "idle-sentinel.sh",
        ],
        # Package-only scripts with no source in either pool: Antigravity's own
        # /fix watchdogs (docs/ANTIGRAVITY.md). Listed so the extras check (#648)
        # keeps them; anything else here that the set does not need is removed.
        "own": [
            "watchdog-fix.sh",
            "watchdog-fix-github.sh",
            "watchdog-fix-nextgen.sh",
        ],
        "entry_points": [
            "start-parallel-agents.sh",
            "join-parallel-agents.sh",
            "end-parallel-agents.sh",
            "fetch-blocked-issues.sh",
            "add-blocking-label.sh",
            "approve-blocked-issue.sh",
            "reject-blocked-issue.sh",
            "append-to-history.sh",
            "issue-fns.sh",
        ],
    },
    # Gemini loads this repo's skills as a CLI extension, so skills/autocoder/
    # IS the Gemini package. Its scripts land inside it for that reason, and
    # they are mirrored into plugins/autocoder/skills/autocoder/scripts/ by the
    # skill packaging rule (tests/test_skill_packaging.sh compares the trees
    # byte for byte) -- four inert files in the Claude plugin is a smaller cost
    # than inventing a tree Gemini does not read.
    "gemini": {
        "package": "skills/autocoder/scripts",
        "mirror": "plugins/autocoder/skills/autocoder/scripts",
        "content": ["skills/autocoder"],
        "entry_points": [
            "gemini-autocoder.sh",
            "gemini-fix-loop.sh",
            "gemini-manage-workers-loop.sh",
            "gemini-monitor-loop.sh",
        ],
    },
}

# worker-loop.sh's per-agent adapters, kept in this subdirectory of the plugin
# scripts and packaged under the same relative path (#654).
ADAPTER_DIR = "worker-loop-adapters"


def adapter_source() -> Path:
    return ROOT / SOURCE_POOLS[0] / ADAPTER_DIR

SCRIPT_NAME = re.compile(r"([A-Za-z0-9][A-Za-z0-9._-]*\.(?:sh|py|html))")

# A script owned by one platform never ships to another. Without this the sets
# collapse into the union: a Claude command that documents `codex-autocoder.sh`
# drags the entire Codex loop layer into the Claude package, and every platform
# ends up carrying every other platform's drivers.
OWNER_PREFIXES = {
    "claude-": "claude",
    "codex-": "codex",
    "droid-": "droid",
    "gemini-": "gemini",
    "grok-": "claude",   # Grok has no package of its own: it installs the Claude plugin
    "pi-": "pi",
}
# Names the prefix rule cannot see.
OWNER_OVERRIDES = {
    "start-parallel-codex.sh": "codex",
    # Reachable from the shared worker-launch-lib.sh, but only down its Codex
    # branch -- which never runs on another platform.
    "probe-codex-goals.sh": "codex",
    "install-codex.sh": "codex",
    "install-droid.sh": "droid",
}


def owner_of(name: str) -> str | None:
    """The platform a script belongs to, or None when it is shared."""
    if name in OWNER_OVERRIDES:
        return OWNER_OVERRIDES[name]
    for prefix, platform in OWNER_PREFIXES.items():
        if name.startswith(prefix):
            return platform
    return None


def build_index() -> dict[str, Path]:
    """Map script name -> canonical source path."""
    index: dict[str, Path] = {}
    for pool in SOURCE_POOLS:
        directory = ROOT / pool
        if not directory.is_dir():
            continue
        for path in sorted(directory.iterdir()):
            if path.is_file() and path.suffix in SCRIPT_SUFFIXES:
                index.setdefault(path.name, path)
    # Adapters are indexed by their relative path. A script reference is a bare
    # name, so the walk never reaches one; wanted() adds them (#654).
    for path in adapters_in(adapter_source()):
        index[f"{ADAPTER_DIR}/{path.name}"] = path
    return index


def adapters_in(directory: Path) -> list[Path]:
    if not directory.is_dir():
        return []
    return sorted(p for p in directory.iterdir() if p.is_file() and p.suffix == ".sh")


def platform_adapters(platform: str) -> set[str]:
    """The adapters a platform's worker-loop.sh may load: those of the agents
    it owns, by the same prefix rule that keeps drivers apart."""
    return {f"{ADAPTER_DIR}/{p.name}" for p in adapters_in(adapter_source())
            if owner_of(f"{p.stem}-") == platform}


def mentioned_scripts(directories: list[str]) -> set[str]:
    found: set[str] = set()
    for rel in directories:
        base = ROOT / rel
        if not base.is_dir():
            continue
        for path in base.rglob("*"):
            # A shared command's copy (#150) names the scripts of the plugin it
            # comes from, often as examples to write in the project; they are not
            # this package's to ship, and a copy here would shadow their source.
            if path.relative_to(ROOT).as_posix() in SHARED_COMMANDS:
                continue
            if path.is_file() and path.suffix in (".md", ".json"):
                try:
                    found |= set(SCRIPT_NAME.findall(path.read_text(errors="ignore")))
                except OSError:
                    continue
    return found


def closure(platform: str, seeds: set[str], index: dict[str, Path]) -> set[str]:
    """Transitive closure over script references, excluding other platforms.

    The exclusion applies during traversal, not only to the result: stepping
    *through* another platform's driver is what would pull its whole dependency
    layer across.
    """
    def mine(name: str) -> bool:
        owner = owner_of(name)
        return owner is None or owner == platform

    seen: set[str] = set()
    stack = [s for s in seeds if s in index and mine(s)]
    while stack:
        name = stack.pop()
        if name in seen:
            continue
        seen.add(name)
        try:
            text = index[name].read_text(errors="ignore")
        except OSError:
            continue
        for ref in SCRIPT_NAME.findall(text):
            if ref in index and ref not in seen and mine(ref):
                stack.append(ref)
    return seen


def platform_index(platform: str, index: dict[str, Path]) -> dict[str, Path]:
    """The index as one platform sees it: its hand-maintained ("local")
    scripts resolve to the package's own copy, so they are never overwritten
    and the closure follows what that copy actually references."""
    spec = PLATFORMS[platform]
    local = spec.get("local", [])
    if not local:
        return index
    view = dict(index)
    package = ROOT / spec["package"]
    for name in local:
        if (package / name).is_file():
            view[name] = package / name
    return view


def wanted(platform: str, index: dict[str, Path]) -> set[str]:
    spec = PLATFORMS[platform]
    seeds = set(spec["entry_points"]) | mentioned_scripts(spec["content"])
    if spec.get("adopt"):
        package = ROOT / spec["package"]
        if package.is_dir():
            seeds |= {p.name for p in package.iterdir()
                      if p.is_file() and p.suffix in SCRIPT_SUFFIXES}
    view = platform_index(platform, index)
    names = closure(platform, seeds, view)
    if "worker-loop.sh" in names:
        adapters = platform_adapters(platform)
        refs: set[str] = set()
        for name in adapters:
            refs |= set(SCRIPT_NAME.findall(view[name].read_text(errors="ignore")))
        names |= adapters | closure(platform, refs, view)
    return names


def targets(spec: dict) -> list[Path]:
    dirs = [ROOT / spec["package"]]
    if "mirror" in spec:
        dirs.append(ROOT / spec["mirror"])
    return dirs


def extras(spec: dict, directory: Path, names: set[str]) -> list[str]:
    """Scripts in a package directory that its platform's set does not need
    (#648): left there, they would keep a frozen old copy of the script.

    A source pool is never checked (its files are the sources, not copies), and
    neither are "local" or "own" scripts or files without a script suffix."""
    if not directory.is_dir() or directory.relative_to(ROOT).as_posix() in SOURCE_POOLS:
        return []
    keep = set(names) | set(spec.get("local", [])) | set(spec.get("own", []))
    found = [p.name for p in directory.iterdir()
             if p.is_file() and p.suffix in SCRIPT_SUFFIXES and p.name not in keep]
    found += [f"{ADAPTER_DIR}/{p.name}" for p in adapters_in(directory / ADAPTER_DIR)
              if f"{ADAPTER_DIR}/{p.name}" not in keep]
    return sorted(found)


# Pi's slash commands are prompt templates: one markdown file per command,
# frontmatter plus a body that becomes the prompt. The bodies are the autocoder
# command files verbatim, generated rather than hand-copied so a command edit
# cannot leave Pi running last month's protocol.
PI_PROMPTS = {
    "fix": ("plugins/autocoder/commands/fix.md", "[issue-number]"),
    "fix-loop": ("plugins/autocoder/commands/fix-loop.md", None),
    "monitor-workers": ("plugins/autocoder/commands/monitor-workers.md", None),
    "review-blocked": ("plugins/autocoder/commands/review-blocked.md", None),
    "autocoder-help": ("plugins/autocoder/commands/autocoder-help.md", None),
}
PI_PROMPT_DIR = ".pi/prompts"

# Commands both plugins ship from one source (#150): each copy is byte-identical
# to its source, so an edit to one plugin's protocol reaches the other.
SHARED_COMMANDS = {
    "plugins/autocoder/commands/retro-apply.md": "plugins/modernize/commands/retro-apply.md",
}


def _first_paragraph(text: str) -> str:
    """The command's one-line summary: the first prose line under the title."""
    lines = [line.strip() for line in text.splitlines()]
    for i, line in enumerate(lines):
        if line.startswith("# "):
            for candidate in lines[i + 1:]:
                if candidate and not candidate.startswith("#"):
                    return candidate.rstrip(".")
            break
    return "Autocoder command"


def rendered_prompt(source: Path, hint: str | None) -> str:
    body = source.read_text()
    description = _first_paragraph(body).replace('"', "'")
    front = [f"description: {description}"]
    if hint:
        front.append(f'argument-hint: "{hint}"')
    generated = f"<!-- Generated from {source.relative_to(ROOT)} by scripts/package-plugin-scripts.py. Edit the source. -->"
    # Pi runs from the project and ships its scripts in .pi/scripts; the resolver
    # copied from the Claude command never looked there (#201).
    body = body.replace('  for d in "$(pwd)/.agent/scripts" \\\n',
                        '  for d in "$(pwd)/.pi/scripts" \\\n           "$(pwd)/.agent/scripts" \\\n')
    # `autocoder:references/<file>.md` is a Claude Code plugin path; on Pi the
    # references ship beside the skill in .pi/skills/autocoder-references/ (#240).
    body = body.replace("autocoder:references/", f"{PI_SKILL_DIR}/autocoder-references/")
    rendered = "---\n" + "\n".join(front) + "\n---\n" + generated + "\n\n" + body
    if hint:
        # Pi drops trailing words unless the template consumes them: `/fix 42`
        # with no `$@` anywhere expands to the protocol alone and the 42 is
        # gone, so the worker silently picks its own issue instead of the one
        # it was told to work. Verified against pi 0.84.4. The section goes
        # last because that is where the concrete request belongs -- after the
        # protocol it is asking to have applied.
        rendered += (
            "\n\n## This invocation\n\n"
            f"Arguments given: $@\n\n"
            "If an issue number appears above, work THAT issue and do not select"
            " one from the queue. If the line is empty, select work as the"
            " protocol above describes.\n"
        )
    return rendered


# Pi discovers a skill as ONE markdown file (frontmatter `name` + `description`
# plus a body), not a directory with a SKILL.md inside it. The repo's skills are
# directories with a references/ subtree, so packaging flattens: the SKILL.md
# body becomes <name>.md and its references land beside it in
# <name>-references/, with the relative links rewritten to match. A link that
# still said references/foo.md would resolve to nothing on Pi.
PI_SKILLS = {"autocoder": "skills/autocoder", "modernize": "skills/modernize"}
PI_SKILL_DIR = ".pi/skills"


def rendered_skill(source_dir: Path, name: str) -> str:
    body = (source_dir / "SKILL.md").read_text()
    return body.replace("(references/", f"({name}-references/")


def sync_skills(check_only: bool = False) -> int:
    problems = 0
    directory = ROOT / PI_SKILL_DIR
    if not check_only:
        directory.mkdir(parents=True, exist_ok=True)

    for name, rel in PI_SKILLS.items():
        source_dir = ROOT / rel
        skill_md = source_dir / "SKILL.md"
        if not skill_md.is_file():
            print(f"MISSING SOURCE  {rel}/SKILL.md (pi skill {name})")
            problems += 1
            continue

        want = rendered_skill(source_dir, name)
        dst = directory / f"{name}.md"
        if check_only:
            if not dst.exists():
                print(f"MISSING  {PI_SKILL_DIR}/{name}.md")
                problems += 1
            elif dst.read_text() != want:
                print(f"STALE    {PI_SKILL_DIR}/{name}.md  differs from {rel}/SKILL.md")
                problems += 1
        elif not dst.exists() or dst.read_text() != want:
            dst.write_text(want)

        refs = source_dir / "references"
        if not refs.is_dir():
            continue
        ref_dst = directory / f"{name}-references"
        if not check_only:
            ref_dst.mkdir(parents=True, exist_ok=True)
        for ref in sorted(refs.iterdir()):
            if not ref.is_file():
                continue
            target = ref_dst / ref.name
            if check_only:
                if not target.exists():
                    print(f"MISSING  {PI_SKILL_DIR}/{name}-references/{ref.name}")
                    problems += 1
                elif not filecmp.cmp(ref, target, shallow=False):
                    print(f"STALE    {PI_SKILL_DIR}/{name}-references/{ref.name}")
                    problems += 1
            elif not target.exists() or not filecmp.cmp(ref, target, shallow=False):
                shutil.copy2(ref, target)

    if not check_only:
        print(f"pi       {len(PI_SKILLS):3d} skills  -> {PI_SKILL_DIR}")
    return problems


def sync_prompts(check_only: bool = False) -> int:
    problems = 0
    directory = ROOT / PI_PROMPT_DIR
    if not check_only:
        directory.mkdir(parents=True, exist_ok=True)
    for name, (rel, hint) in PI_PROMPTS.items():
        source = ROOT / rel
        if not source.is_file():
            print(f"MISSING SOURCE  {rel} (pi prompt /{name})")
            problems += 1
            continue
        want = rendered_prompt(source, hint)
        dst = directory / f"{name}.md"
        if check_only:
            if not dst.exists():
                print(f"MISSING  {PI_PROMPT_DIR}/{name}.md")
                problems += 1
            elif dst.read_text() != want:
                print(f"STALE    {PI_PROMPT_DIR}/{name}.md  differs from {rel}")
                problems += 1
        elif not dst.exists() or dst.read_text() != want:
            dst.write_text(want)
    if not check_only:
        print(f"pi       {len(PI_PROMPTS):3d} prompts -> {PI_PROMPT_DIR}")
    return problems


def sync_shared_commands(check_only: bool = False) -> int:
    problems = 0
    for copy_rel, source_rel in SHARED_COMMANDS.items():
        source, copy = ROOT / source_rel, ROOT / copy_rel
        if not source.is_file():
            print(f"MISSING SOURCE  {source_rel} (shared command {copy_rel})")
            problems += 1
        elif check_only:
            if not copy.exists():
                print(f"MISSING  {copy_rel}  (copy of {source_rel})")
                problems += 1
            elif not filecmp.cmp(source, copy, shallow=False):
                print(f"STALE    {copy_rel}  differs from {source_rel}")
                problems += 1
        elif not copy.exists() or not filecmp.cmp(source, copy, shallow=False):
            shutil.copy2(source, copy)
    if not check_only:
        print(f"shared   {len(SHARED_COMMANDS):3d} command(s) copied between plugins")
    return problems


def sync() -> int:
    # Skills and prompts first: they are content the script closure reads its
    # seeds from, so generating them afterwards would need a second pass to
    # converge -- and a single sync would leave --check reporting drift.
    sync_shared_commands()
    sync_skills()
    sync_prompts()
    index = build_index()
    for platform, spec in PLATFORMS.items():
        names = sorted(wanted(platform, index))
        view = platform_index(platform, index)
        for directory in targets(spec):
            directory.mkdir(parents=True, exist_ok=True)
            copied = 0
            for name in names:
                src = view[name]
                dst = directory / name
                # Never copy a file onto itself (claude's package IS a source).
                if src.resolve() == dst.resolve():
                    continue
                if not dst.exists() or not filecmp.cmp(src, dst, shallow=False):
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(src, dst)
                    copied += 1
            removed = extras(spec, directory, set(names))
            for name in removed:
                (directory / name).unlink()
            print(f"{platform:8s} {len(names):3d} scripts -> {directory.relative_to(ROOT)}"
                  f"  ({copied} written, {len(removed)} removed)")
    return 0


def check() -> int:
    index = build_index()
    problems = 0
    for platform, spec in PLATFORMS.items():
        names = sorted(wanted(platform, index))
        view = platform_index(platform, index)
        for directory in targets(spec):
            rel = directory.relative_to(ROOT)
            for name in names:
                src = view[name]
                dst = directory / name
                if src.resolve() == dst.resolve():
                    continue
                if not dst.exists():
                    print(f"MISSING  {rel}/{name}  ({platform} needs it)")
                    problems += 1
                elif not filecmp.cmp(src, dst, shallow=False):
                    print(f"STALE    {rel}/{name}  differs from {src.relative_to(ROOT)}")
                    problems += 1
            for name in extras(spec, directory, set(names)):
                print(f"EXTRA    {rel}/{name}  ({platform} does not need it; a sync removes it,"
                      f" or list it under \"own\" if it is package-only)")
                problems += 1
            print(f"{'OK' if not problems else '--':8s} {platform:8s} {len(names):3d} scripts in {rel}")
    problems += sync_shared_commands(check_only=True)
    problems += sync_skills(check_only=True)
    problems += sync_prompts(check_only=True)
    if problems:
        print(f"\n{problems} problem(s). Run: python3 scripts/package-plugin-scripts.py")
        return 1
    print("\nEvery platform package carries the scripts it uses.")
    return 0


if __name__ == "__main__":
    sys.exit(check() if "--check" in sys.argv[1:] else sync())
