"""train_run_attribution.py -- the merge train runner's who a red names: the evidence ladder (hook, direct hit, path scan), suspects gated alone, bisection.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

import train_lib as T
from train_run_core import ERROR_LINE_RE, _one_line, changed_files, remote_tip


HOOK_NAMED = "named by the project's attribute hook"   # a hook's verdict is believed, never re-tested as a suspect
# The gate's per-file retest verdicts (#298): each file that failed on the integrated tree, re-run on the
# integration branch alone. "fails ... too" is the base's red; the other two wordings are the change's.
RETEST_RED_RE = re.compile(r"^\s+(\S+): fails on origin/\S+ too \(red base, not this change's\)\s*$", re.M)
RETEST_OWN_RE = re.compile(r"^\s+(\S+): (?:passes on origin/\S+ \(this change's\)|not named on origin/\S+, whose run failed without naming a test file)\s*$", re.M)
RED_BASE_IN_RE = re.compile(r"\bin ((?:\S+ )*\S+): red \S+, not this change's\.")


def retest_red_base(text):
    """The files the gate's retest proved red on the integration branch alone, when EVERY retested file is;
    empty when any retested file is the change's, or no retest ran. #7130: train 253 returned its member for
    a failure the retest had proved was master's, because the gate's own comparison of the two runs'
    named failures differed only by a wall time; a failure the retest proves is the base's is nobody's."""
    red = RETEST_RED_RE.findall(text)
    return [] if not red or RETEST_OWN_RE.search(text) else list(dict.fromkeys(red))


def red_base_files(text):
    """Every file a gate log names as red on the base: the retest's lines and the RED-BASE line's `in ...` list."""
    files = list(dict.fromkeys(RETEST_RED_RE.findall(text)))
    m = RED_BASE_IN_RE.search(text)
    for f in (m.group(1).split() if m else []):
        if f not in files:
            files.append(f)
    return files
PATH_TOKEN_RE = re.compile(r"[A-Za-z0-9_./@-]+\.[A-Za-z0-9]+")
# A test file's name: a test/spec word in its stem (`x.test.ts`, `test_x.py`, `x_spec.rb`) or a tests directory.
TEST_STEM_RE = re.compile(r"(^|[._-])(test|tests|spec)([._-]|$)", re.I)
TEST_DIRS = {"test", "tests", "__tests__", "spec"}
# A relative import specifier in a test file (`from '../scripts/x'`, `require("./x")`), extension optional.
REL_SPEC_RE = re.compile(r"""['"](\.{1,2}/[^'"\s]+)['"]""")
# Stems too generic to tie a test to a source by name alone.
GENERIC_STEMS = {"index", "main", "util", "utils", "lib", "mod", "init", "__init__", "helpers", "common", "conftest"}
# A source file a test can be named after: code, never docs or data (`docs/config.md` is not `test_config.py`'s source).
CODE_EXTS = {"py", "sh", "bash", "ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts", "rb", "go", "rs", "java", "kt",
             "swift", "c", "cc", "cpp", "h", "hpp", "cs", "php", "lua", "pl", "ex", "exs", "scala", "vue", "svelte"}
# The lines a test imports on: import/from/require/source/. and their kin; comment lines never count.
IMPORT_LINE_RE = re.compile(r"^\s*(import\b|from\s|export\s.*\sfrom\s|source\s|\.\s|use\s|require\b|load\s|#include\b)|\brequire(_relative)?\s*\(|\bimport\s*\(")
COMMENT_LINE_RE = re.compile(r"^\s*(#(?!include)|//|/\*|\*|--\s)")


def is_test_path(path):
    parts = path.split("/")
    return any(p in TEST_DIRS for p in parts[:-1]) or bool(TEST_STEM_RE.search(parts[-1].rsplit(".", 1)[0]))


def failing_test_files(text):
    """The test files a red names as failing (#451): the gate's retest lines for the files that are this
    change's (#298), else the test-named paths on the red's own ::error:: / ❌ lines."""
    own = list(dict.fromkeys(RETEST_OWN_RE.findall(text)))
    if own:
        return own
    out = []
    for ln in text.splitlines():
        if ERROR_LINE_RE.match(ln):
            for t in PATH_TOKEN_RE.findall(ln):
                t = t.lstrip("./")
                if "/" in t and is_test_path(t) and t not in out:
                    out.append(t)
    return out


def _source_stem(path):
    """`tests/scripts/health-full-status.test.ts` -> `health-full-status`; `tests/test_merge_train.py` -> `merge_train`."""
    stem = path.rsplit("/", 1)[-1].split(".", 1)[0]
    return re.sub(r"^(test|spec)[_-]+|[_-]+(test|spec)$", "", stem, flags=re.I)


def _strip_ext(path):
    head, _, base = path.rpartition("/")
    return (head + "/" if head else "") + base.split(".", 1)[0]


def test_file_refs(test_path, content):
    """What a test file imports one level down (#451): the paths on its import / source / require lines (never
    a comment, a string in an assertion or a fixture), resolved against its own directory. Each is
    (path, suffix_ok): suffix_ok when the reference was rooted in a variable (`$SCRIPTS/x.sh`), so only its
    tail is known."""
    refs = []
    here = os.path.dirname(test_path)
    for line in content.splitlines():
        if COMMENT_LINE_RE.match(line) or not IMPORT_LINE_RE.search(line):
            continue
        for spec in REL_SPEC_RE.findall(line):
            refs.append((os.path.normpath(os.path.join(here, spec)), False))
        for mt in PATH_TOKEN_RE.finditer(line):
            tok = mt.group(0)
            if mt.start() and line[mt.start() - 1] in "${" and "/" in tok:
                # `$ROOT/scripts/x.sh`, `${SCRIPTS}/x.sh`: the first segment is the variable's name, not a directory
                tok = tok.split("/", 1)[1].lstrip("}")
                refs.append((tok, True))
                continue
            if tok.startswith("."):
                refs.append((os.path.normpath(os.path.join(here, tok)), False))
            elif tok.startswith("/"):
                refs.append((tok.lstrip("/"), True))
            elif "/" in tok:
                refs.append((tok, True))
    return [(p, s) for p, s in dict.fromkeys(refs) if p and not p.startswith("..")]


def direct_hit(test_path, refs, changed):
    """How a member whose diff is `changed` reaches the failing test file, as (rank, why), or None (#451).
    Rank 1: the diff changes the test itself, or the source it tests by name (a code file with the test's
    stem). Rank 2: the diff changes a file the test imports, which a shared helper can make several members do."""
    if test_path in changed:
        return 1, "the diff changes it"
    stem = _source_stem(test_path)
    if stem and stem.lower() not in GENERIC_STEMS:
        for f in sorted(changed):
            if (f != test_path and not is_test_path(f) and f.rsplit(".", 1)[-1].lower() in CODE_EXTS
                    and _source_stem(f) == stem):
                return 1, f"the diff changes `{f}`, the source it tests"
    for f in sorted(changed):
        for ref, suffix_ok in refs:
            if f == ref or _strip_ext(f) == ref or (suffix_ok and (f.endswith("/" + ref) or _strip_ext(f).endswith("/" + ref))):
                return 2, f"the diff changes `{f}`, which it imports"
    return None


class Attribution:
    """Cycle's who a red names (a mixin of train_run_cycle.Cycle; `self` is the Cycle)."""

    # ----- a red: attribute, then re-gate the remaining members, else bisect -----
    def named_members(self, base, members, text):
        """Members the failure names (see attribute); the members only."""
        return self.attribute(base, members, text)[0]

    def _test_file_content(self, path, revs):
        for rev in revs:
            r = T.git(self.cfg.repo, "show", f"{rev}:{path}")
            if r.returncode == 0:
                return r.stdout
        return ""

    def attribute(self, base, members, text):
        """The members a red names, and for each the evidence that named it, strongest evidence first (#451):

        1. the project's `attribute` hook, when set: it gets the text on stdin and the members as
           `issue<TAB>tip` rows in AUTOCODER_TRAIN_MEMBERS, and prints one issue per line; a member it names
           is believed;
        2. direct hit: the red names its failing test file(s) (the gate's retest lines, else a test path on an
           ::error:: line) and a member's diff contains that file or the source it tests by name
           (`x.test.ts` -> `x.ts`, `test_x.py` -> `x.py`); failing that, a file the test imports one level down.
           When any member is a direct hit, only the direct hits are returned, whatever else the text names;
        3. the path scan: members whose diff touches any path the text names. Used only when nothing above
           named anyone, and said so in the evidence.

        Direct or scan evidence that names every member of a set of two or more names nobody (a lockfile, a
        shared helper): it does not tell the members apart, so the next rung, and finally bisection, decides.

        #538: with a hook set, the plugin's own match (rungs 2 and 3) is computed as well. A hook that exits
        non-zero, prints nothing or names no member is logged with its exit code, stdout and stderr, and the
        plugin's own match decides; a hook that names fewer members than that match is believed, and the
        members it left out are logged. Each such line is also kept in `attribution_notes` for the cycle report."""
        self.attribution_notes = []
        hook = self.rc.hooks.get("attribute")
        if not hook:
            return self._default_attribute(base, members, text)
        rows = "\n".join(f"{m['issue']}\t{m['tip']}" for m in members)
        r = subprocess.run(["bash", "-c", hook], input=text, capture_output=True, text=True, cwd=str(self.cfg.repo),
                           env={**os.environ, "AUTOCODER_TRAIN_MEMBERS": rows, "AUTOCODER_TRAIN_BASE": base,
                                **self.cycle_env(), **self.red_env()})
        named = set(r.stdout.split()) if r.returncode == 0 else set()
        hits = [m for m in members if m["issue"] in named]
        own, own_why = self._default_attribute(base, members, text)
        if hits:
            missed = [m for m in own if m not in hits]
            if missed:
                self._attribution_note(
                    f"attribute hook named {' '.join('#' + m['issue'] for m in hits)}; the plugin's own match also names "
                    + ", ".join(f"#{m['issue']} ({own_why[m['issue']].split(':')[0]})" for m in missed)
                    + " (not returned)")
            return hits, {m["issue"]: HOOK_NAMED for m in hits}
        # The hook named nobody: fall through rather than bisect at once. A walker test names the offending file
        # in its assertion, never in its own path, so a hook that maps test files to their sources misses it while
        # the text itself names the member. A hook that failed under the daemon must say so (#538).
        said = ("exited " + str(r.returncode) if r.returncode != 0 else "printed nothing" if not r.stdout.strip()
                else "named no member of this set")
        self._attribution_note(
            f"attribute hook {said} (stdout `{_one_line(r.stdout)}`; stderr `{_one_line(r.stderr)}`); "
            + (f"the plugin's own match names {' '.join('#' + m['issue'] for m in own)}" if own
               else "the plugin's own match names nobody either"))
        return own, own_why

    def _attribution_note(self, line):
        self.attribution_notes.append(line)
        self.log(line)

    def _default_attribute(self, base, members, text):
        """Rungs 2 and 3 of attribute(): the direct hit on the failing file, else the path scan."""
        def discriminates(hits):
            return bool(hits) and (len(hits) < len(members) or len(members) == 1)

        changed = {m["issue"]: changed_files(self.cfg, base, m["tip"]) for m in members}
        failing = failing_test_files(text)
        reached = False
        if failing:
            found = {}   # issue -> (rank, why)
            for f in failing:
                refs = test_file_refs(f, self._test_file_content(f, [m["tip"] for m in members] + [base]))
                for m in members:
                    hit = direct_hit(f, refs, changed[m["issue"]])
                    if hit and (m["issue"] not in found or hit[0] < found[m["issue"]][0]):
                        found[m["issue"]] = (hit[0], f"direct hit: the failing file `{f}`; {hit[1]}")
            reached = bool(found)
            for rank in (1, 2):
                hits = [m for m in members if found.get(m["issue"], (0,))[0] == rank]
                if discriminates(hits):
                    return hits, {m["issue"]: found[m["issue"]][1] for m in hits}
        tokens = {t.lstrip("./") for t in PATH_TOKEN_RE.findall(text)}
        hits, why = [], {}
        files = ", ".join("`" + f + "`" for f in failing)
        note = (f"; every member's diff reaches the failing file {files}, so it does not tell them apart" if reached
                else f"; no member's diff reaches the failing file {files}" if failing else "")
        for m in members:
            shared = sorted(changed[m["issue"]] & tokens)
            if shared:
                hits.append(m)
                why[m["issue"]] = f"path scan, not the failing file: the diff shares `{shared[0]}` with the failure text{note}"
        return (hits, why) if discriminates(hits) else ([], {})

    def bisect_or_attribute(self, members):
        red = self.record["lastRed"]
        text = Path(red["log"]).read_text(errors="replace")
        base = T.git(self.cfg.repo, "rev-parse", self.cfg.ref).stdout.strip()
        named, why = self.attribute(base, members, text) if len(members) > 1 else ([], {})
        if len(members) > 1:
            self._log_attribution(red, members, named, why)
        if len(named) > 1 and not all(why[m["issue"]] == HOOK_NAMED for m in named):
            # #527: more than one member named by the failure text is a suspect list, not a verdict: a test that
            # walks a registry or prints a tree names many paths, and one combination defect once returned six of
            # eight members. Each suspect is gated alone; only the one that reproduces is returned.
            self.isolate_suspects(named, why, [m for m in members if m not in named])
            return
        if named:
            for m in named:
                # #450: a member the path scan alone named is not dropped at its tip the first time: the next train
                # offers it again. A second path-scan return at the same tip drops it, so a member the scan named
                # rightly cannot fail one train per cycle forever.
                scan = why[m["issue"]].startswith("path scan")
                spare = scan and not self.state.told("scan-returned", m["issue"], m["tip"][:10])
                if spare:
                    self.state.tell("scan-returned", m["issue"], m["tip"][:10])
                self._return_to_owner(m, f"the gate failed and this branch is the one the failure names ({why[m['issue']]}): `{red['line'][:200]}`.",
                                      cause="defect", log_path=red["log"], drop=not spare)
            rest = [m for m in members if m not in named]
            self.log(f"returned {', '.join('#' + m['issue'] + ' (' + why[m['issue']] + ')' for m in named)}; re-gating the remaining {len(rest)} as a new set")
            if rest and self.budget():
                if self.gate_set(rest, replan=True) == "red":
                    self.bisect_or_attribute(self.still_in(rest))
            return
        self.bisect(members)

    def _log_attribution(self, red, members, named, why):
        """#538: the attribution decision, in the cycle log either way; a hook's failure or narrowing also goes to
        the cycle report, so the choice is reviewable without the daemon log."""
        if named:
            kinds = []
            for m in named:
                w = why[m["issue"]]
                k = "the attribute hook" if w == HOOK_NAMED else "direct hit on the failing file" if w.startswith("direct hit") else "path scan"
                if k not in kinds:
                    kinds.append(k)
            self.log(f"attribution named {len(named)} of {len(members)} ({', '.join(kinds)}): {' '.join('#' + m['issue'] for m in named)}")
        else:
            self.log(f"attribution named nobody; bisecting the {len(members)} members")
        notes = self.attribution_notes
        if notes:
            self.say.report(f"{red.get('train', 'train')}: " + "; ".join(notes))

    def isolate_suspects(self, suspects, why, rest):
        """#527: gate each suspect alone, in plan order (attribute() names members of one evidence rank only).
        A suspect green alone lands. The first one red alone is the one returned; the suspects not yet gated and the members nobody named are then gated as
        one set (attributed again if red). A defect only a combination shows resolves the same way: the first
        member of the pair lands, and the second then fails alone on the integration branch that holds it, so it
        alone is returned and told which members landed before it. Suspects left when the budget runs out, or the
        cycle ends (an infrastructure, flaky or abandoned gate), stay in the queue unfaulted."""
        order = list(suspects)
        self.log(f"the failure names {len(order)} members, so they are suspects, not culprits; gating each alone, in this order: "
                 + "; ".join(f"#{m['issue']} ({why[m['issue']]})" for m in order)
                 + (f"; not named: {' '.join('#' + m['issue'] for m in rest)}" if rest else ""))
        landed = []
        for i, m in enumerate(order):
            if not self.budget():
                return
            v = self.gate_set([m], replan=True, tips=True)
            if v == "red":
                before = f" It failed on `{self.cfg.ref}` after {', '.join('#' + x['issue'] for x in landed)} landed alone ahead of it, so the defect may be the combination with them; the fix belongs on this branch." if landed else ""
                self._return_to_owner(m, f"the gate failed and the failure named this branch among {len(order)} suspects ({why[m['issue']]}); gated alone, this branch reproduces it: `{self.record['lastRed']['line'][:200]}`.{before}",
                                      cause="defect", log_path=self.record["lastRed"]["log"])
                left = self.drop_moved(order[i + 1:]) + rest
                self.log(f"#{m['issue']} reproduces the red alone and is returned; " + (f"re-gating the remaining {len(left)} as a new set" if left else "nothing left to gate"))
                if left and self.budget() and self.gate_set(left, replan=True) == "red":
                    self.bisect_or_attribute(self.still_in(left))
                return
            if v in ("green", "empty"):
                landed.append(m)
                continue
            if v in ("conflicted", "withdrawn"):
                continue   # returned for a conflict at its assembly (#522), held or withdrawn since (#524), or moved (#636)
            return         # infra / flaky / red-base / regen / abandoned: the cycle ends, the rest stay queued
        self.log(f"no suspect reproduces the red alone ({len(landed)} landed)" + (f"; gating the {len(rest)} member(s) nobody named" if rest else ""))
        if rest and self.budget() and self.gate_set(rest, replan=True) == "red":
            self.bisect_or_attribute(self.still_in(rest))

    def budget(self):
        if self.abandoned:
            return False   # #523: an abandoned gate ends the cycle; no further set is gated
        if self.gates >= self.rc.max_gates + 1:
            self.log(f"gate budget ({self.rc.max_gates} after the first) spent: the undecided members stay in the queue, unfaulted")
            return False
        return True

    def drop_moved(self, members):
        """#636: the suspects of a red whose branch still stands at the train's tip. The branches are fetched and
        read again before each gate of a bisection and each suspect gated alone: an owner who diagnosed the red
        pushes the fix while the daemon is still proving it, and every further gate at the planned tip repeats a red
        that is already gone. A member whose tip moved is logged, marked `moved` and left with no `launched` marker;
        it is not returned, dropped or told anything, and the next plan reads its branch by the queue's own rules.
        When the fetch fails nobody is taken to have moved."""
        if not members:
            return []
        f = T.git(self.cfg.repo, "fetch", "-q", self.cfg.remote)
        if f.returncode != 0:
            self.log(f"member tips not re-read ({(f.stderr.strip().splitlines() or ['git fetch failed'])[-1][:200]}); gating them as planned")
            return list(members)
        kept, gone = [], []
        for m in members:
            now = remote_tip(self.cfg, m["branch"])
            if now and not now.startswith(m["tip"]):
                gone.append(m)
                self.log(f"#{m['issue']} tip moved {m['tip'][:10]} -> {now[:10]}: re-queued, not bisected")
            else:
                kept.append(m)
        if gone:
            self._set_status(gone, "moved", "its branch moved during the cycle")
            self.state.unlaunch(gone)
        return kept

    def bisect(self, members):
        """members is known red. Never lands untested work: a half is gated, or red by inference."""
        still = self.drop_moved(members)
        if len(still) < len(members):
            # #636: the red may have been a moved member's, so the others are no longer known red: they are gated as
            # one re-planned set (holds and READYs re-read too; a green lands them all), and only a red of their own is attributed or bisected again.
            if still:
                self.log(f"gating the remaining {len(still)} without the moved member(s): {' '.join('#' + m['issue'] for m in still)}")
                if self.budget() and self.gate_set(still, replan=True, tips=True) == "red":
                    self.bisect_or_attribute(self.still_in(still))
            return
        if len(members) == 1:
            m = members[0]
            red = self.record["lastRed"]
            self._return_to_owner(m, f"the gate failed with this branch in the set and passed without it (found by elimination or alone): `{red['line'][:200]}`.", cause="defect", log_path=red["log"])
            return
        half = (len(members) + 1) // 2
        a, b = members[:half], members[half:]
        if not self.budget():
            return
        va = self.gate_set(a, tips=True)
        if va in ("green", "empty", "conflicted", "withdrawn") and len(self.still_in(a)) < len(a):
            # #528: a member of `a` conflicted at its assembly and was returned, or its branch moved (#636), so `a` was
            # never gated as it stood in the red set: the red may have been that member's. `b` is gated on its own instead of being red by
            # inference (a green `b` lands; a red one is bisected).
            self.log(f"half {' '.join('#' + m['issue'] for m in a)} lost member(s) to a conflict at assembly or a moved tip: gating "
                     f"{' '.join('#' + m['issue'] for m in b)} on its own rather than inferring it red")
            if self.budget() and self.gate_set(b, tips=True) == "red":
                self.bisect(self.still_in(b))
        elif va in ("green", "empty"):
            self.bisect(b)          # b is red by inference (an empty half carried none of the set's change)
        elif va == "red":
            self.bisect(self.still_in(a))
            if self.budget():
                vb = self.gate_set(b, tips=True)
                if vb == "red":
                    self.bisect(self.still_in(b))
