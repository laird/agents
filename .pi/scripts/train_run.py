"""train_run.py -- train assembly, the gate, publish and the red-batch rules (CLI: merge-train-run.py).

Slice 2 of the merge train (slice 1, train_lib.py, reads the READY queue and plans the members).
One CYCLE: take the lease, run the project's preflight, plan up to `limit` members, assemble them
as ONE tree on a train branch, gate that tree through merge-to-integration.sh (its contract is
unchanged: exit 0 and a `merged into` line mean the branch landed), publish and close out with a
comment per member, and apply the red-batch rules.

Red-batch rules (every one learned from a measured miss):

  * A red that names members (a path in the failure that only some members' diffs touch) returns
    those members to their owners and RE-GATES THE REMAINING members as a new set: a hold-out never
    lets the rest land untested, and never leaves them behind unjudged.
  * A red that names nobody bisects. The first half is gated; a green half lands at once and the
    other half is red by inference (the batch failed and this half passed), so it splits without
    spending a gate on itself; a red half is split again and the other half, still unjudged, is
    gated. A single member left red is returned to its owner with the log. One bad member of eight
    costs at most three further gates while seven land.
  * An INFRASTRUCTURE red (a line `::error::<stage>: INFRASTRUCTURE ...`, which the stage prints
    when the host, not the tree, failed) re-gates the same set once and never drops, holds out or
    bisects anyone. A second one ends the cycle with everyone back in the queue, unfaulted.
  * An EMPTY landing (the gate's rebase dropped every commit as already upstream: the set changed
    only regenerated files, which the regeneration put back, or work already on the integration
    branch) is a terminal verdict, not a red: every member is marked `landed nothing`, told so once,
    dropped at that tip, and nobody is bisected or re-gated. Measured: a train of two such members
    bisected (held one out, re-gated the other alone) until it was killed by hand.
  * A candidate the queue reads as `regenerate-only` (train_lib: every changed path carries one of
    `regeneratedMergeDrivers`) is never planned; the cycle tells its issue ONCE per tip which files
    and why, so it costs no train slot and no second comment.
  * The plan reads each branch's CURRENT remote tip, fetched again right before planning (the
    preflight can take minutes). With `readyTip: named` (the default) a tip other than the sha its
    READY names is taken when it carries the same patches (a rebase onto the moved integration
    branch, a merge of it into the branch), told once per tip, and refused as `tip-moved` when it
    carries other work, told once per tip, until a READY names it. Measured on one project: a worker
    who rebased after a sibling landed waited a cycle, or a hand nudge, for a new READY to be read.
  * A RED-BASE refusal (merge-to-integration.sh's `merge-to-integration: RED-BASE -- ...` line:
    the files that failed on the integrated tree fail on the integration branch alone too, and
    landing on a red base is off) is the integration branch's red, nobody's to own: the cycle ends
    with everyone back in the queue unfaulted and the report names the integration branch; a
    re-gate on the same base would fail the same way. A landing on a red base (the default once
    a sentinel proved green) publishes as usual and the report says the red is the branch's.
  * Member accounting is in git and in `cycle.json`, never in the tracker: a failed tracker call
    is queued in `pending` and retried, and cannot change who is in a set, who landed or who was
    returned. A landing is proven by the member's commits being in the integration branch.

Adaptive batch size: the limit starts at `batchStart` (8), grows by one after a green first gate
(ceiling `batchMax`) and halves after a red one (floor `batchMin`); kept in `batch.json`.

Project tuning is only the `train` object of `.autocoder.json` (keys below), never code here.
"""

from __future__ import annotations

import fcntl
import fnmatch
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4

import train_lib as T
import train_depbot as D  # the dependency-bot pass (the daemon's tick) and its landing close-out

SCRIPTS = T.SCRIPTS
LANDED_RE = re.compile(r"✅ Issue #\d+ merged into ")
ERROR_LINE_RE = re.compile(r"^(::error::|❌)")
# #517: the gate's own rejection, the last thing it writes before it stops without pushing. A waiter killed by a
# signal is judged from the gate's own log only when that log has one (or a landing, an INFRASTRUCTURE line, an
# empty, flaky or red-base line): an ❌ line written before the gate decided (`Tests fail ...`, then a base run
# the kill cut short) is not its verdict.
GATE_REFUSED_RE = re.compile(r"^❌ .*NOT (pushing|closing)\.?\s*$", re.M)
# A consumer gate wrapper's launch line, naming the log of the detached gate it waits on.
GATE_LAUNCHED_RE = re.compile(r"gate launched:.*\blog [`'\"]?([^\s`'\"]+)")
# How long a member a cycle left undecided is watched for a late landing (#517): a detached gate that outlived
# its killed waiter lands within its own run; a day bounds the watch, never the gate.
LATE_LANDING_WATCH_S = 24 * 3600
INFRA_RE_DEFAULT = r"^::error::[A-Za-z0-9_-]+: INFRASTRUCTURE"
# merge-to-integration.sh's lines for a rebase that left nothing to land (every commit dropped as
# already upstream), matched at the start of a line with the gate's own marker, never a test's quote
# of them; a gate that prints one and did not push landed nothing, whatever its exit code.
EMPTY_RE_DEFAULT = (r"^(❌|ℹ️) +Rebasing \S+ \(\w+\) .*(dropped every commit as already upstream|left nothing to land)"
                    r"|^ℹ️ +\S+ \(\w+\) is already on origin/\S+ as patch-equivalent commits .*nothing to land\.$")
HOOK_NAMED = "named by the project's attribute hook"   # a hook's verdict is believed, never re-tested as a suspect


_SECRET_RES = [
    (re.compile(r"(?i)\b(bearer|token|basic)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 [redacted]"),
    (re.compile(r"(?i)\b([A-Za-z0-9_]{0,40}(?:token|secret|password|passwd|api_?key|auth)[A-Za-z0-9_]{0,40})\s*[=:]\s*(?:'[^']*'|\"[^\"]*\"|\S+)"), r"\1=[redacted]"),
    (re.compile(r"://[^/\s:@]+:[^/\s@]+@"), "://[redacted]@"),
    (re.compile(r"\b(?:gh[pousr]_|github_pat_|glpat-|xox[abpr]-|sk-|AKIA)[A-Za-z0-9_-]{8,}"), "[redacted]"),
]


def _one_line(s, limit=200):
    """A hook's output for a log line and a tracker comment (#538): credential-looking text redacted, backticks
    and mention/reference markers neutralised so it cannot break the code span or ping anyone, whitespace
    collapsed, trimmed to `limit` characters."""
    s = " ".join(str(s)[:limit * 10].split())   # bounded before the regexes: hook output can be any size
    for rx, sub in _SECRET_RES:
        s = rx.sub(sub, s)
    s = s.replace("`", "'").replace("@", "@\u200b").replace("#", "#\u200b")
    return s if len(s) <= limit else s[:limit - 1] + "…"
NOTHING_LANDED = "landed nothing (regenerate-only or already on the integration branch)"
# #547: a regeneration's output that says a lockfile does not match its manifest (npm's "not in sync" / "Missing: ... from lock
# file", pnpm's ERR_PNPM_OUTDATED_LOCKFILE, cargo's "Cargo.lock needs to be updated", and "lockfile is out of date"-style
# wording). Error words only, never command-line flags (`--frozen-lockfile` echoed in a command line is not a sync error).
LOCKFILE_SYNC_RE = re.compile(r"(are not in sync|Missing: \S+ from lock ?file|lock ?file\b.*\b(is out of date|is outdated|is not up to date|needs to be updated|"
                              r"is not in sync)|ERR_PNPM_OUTDATED_LOCKFILE|Cargo\.lock needs to be updated)", re.I)
LOCKFILE_CHECK_TIMEOUT = 300   # seconds; a check that runs longer is not the cheap check it is meant to be: the member is admitted
RED_BASE_RE = re.compile(r"^merge-to-integration: RED-BASE -- .*$", re.M)
# The gate re-ran the failing files on the same tree and they passed: the red did not reproduce (nobody's).
FLAKY_RE = re.compile(r"^merge-to-integration: FLAKY -- .*$", re.M)
# The cause the train's batch row carries for each non-green verdict. landing-timings.py refuses a non-green
# row with no cause, or a cause outside its CAUSES, and timing() discards the refusal, so a verdict missing
# here, or a typo, loses the row silently (#502: `flaky` was refused and a plain red passed no cause).
# `red` is `defect`, the cause the gate writes on the same batch id.
BATCH_CAUSES = {"red": "defect", "infra": "infra", "empty": "other", "red-base": "red-integration", "flaky": "flaky",
                "abandoned": "other"}
# The verdict the train's batch row carries for each verdict judge() returns.
BATCH_VERDICTS = {"green": "green", "red": "red", "infra": "infra", "empty": "aborted", "red-base": "red", "flaky": "aborted",
                  "abandoned": "aborted"}
# #523: `stop-gate` writes this file in the state dir before it stops the running gate, so the judge has a positive
# signal that the gate was stopped from outside, not only the absence of a verdict; the gate's pid is in GATE_PID.
GATE_STOP = "gate.stop"
GATE_PID = "gate.pid"


class FollowerStopped(BaseException):
    """#558: the daemon got SIGTERM or SIGINT. Raised from its signal handler so the cycle stops following its gate
    without ending it: the gate runs on in its own process group and records its own verdict, and the cycle record
    keeps the `gate` entry (State.save_cycle) that a later daemon uses to find it. A BaseException, so no
    `except Exception` on the way out reads it as a failed tick."""

    def __init__(self, signum):
        super().__init__(signum)
        self.signum = signum
        try:
            self.name = signal.Signals(signum).name
        except ValueError:
            self.name = f"signal {signum}"


# #558 review: while a gate is being launched and recorded, the daemon's handler only notes a stop (a signal mask
# would be inherited by the gate); it is raised once the record names the gate, or at the daemon's next check.
_SIGNALS = {"defer": 0, "pending": None}


def _on_stop_signal(signum, _frame):
    if _SIGNALS["defer"]:
        _SIGNALS["pending"] = _SIGNALS["pending"] or signum
        return
    raise FollowerStopped(signum)


def _raise_pending_stop():
    """Raise FollowerStopped for a stop that arrived while deferred (a no-op otherwise)."""
    if not _SIGNALS["defer"] and _SIGNALS["pending"]:
        signum, _SIGNALS["pending"] = _SIGNALS["pending"], None
        raise FollowerStopped(signum)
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


IDENT = ["-c", "user.name=autocoder-train", "-c", "user.email=autocoder-train@localhost"]


def _lifted_shas(rows):
    """The shas a `redHold.releaseOn: landed` queue has already lifted, in first-seen order."""
    out = []
    for r in rows:
        for sha in r.get("lifted") or []:
            if sha not in out:
                out.append(sha)
    return out


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# ── configuration ───────────────────────────────────────────────────────────────────────
@dataclass
class RunConfig:
    cfg: T.Config
    gate: str = ""                 # command template; {train} {sha} {issue} {integration} {test_cmd} are shell-quoted
    gate_issue: str = "0"          # the issue id the gate runs under (names its lock and log)
    test_cmd: str = ""
    batch_start: int = 8
    batch_min: int = 2
    batch_max: int = 16
    max_gates: int = 16            # gates one cycle may spend after its first (a safety bound, never an SLA)
    infra_regates: int = 1
    flaky_regates: int = 1         # a FLAKY verdict (the failure did not reproduce on the same tree) re-gates the same set this many times
    infra_pattern: str = INFRA_RE_DEFAULT
    empty_pattern: str = EMPTY_RE_DEFAULT   # the gate's "nothing to land" line: terminal, never bisected
    report_issue: str = ""         # where batch-level notes go; empty = member issues only
    swarm: str = "merge-train"     # every tracker write starts with this
    timings_cmd: str = ""          # default: landing-timings.py beside this file, when present
    hooks: dict = field(default_factory=dict)   # preflight, regenerate, attribute, landed (plus slice 1's)
    attribute_search: str = "halving"   # #557: how a regeneration failure that names nobody is attributed: halving | serial
    attribute_parallel: int = 1    # #561: serial: members tried alone at once, each in its own scratch
    attribute_max_load: float = 0  # #561: at or above this 1-minute load the serial search runs one at a time (0: no cap)
    regen_paths: list = field(default_factory=list)   # #561: globs of generator / generated paths whose members go first
    gate_log_dir: Path = None
    tick_cmd: str = ""             # a project command the daemon runs on a tick (a queue pass: bot PRs, a lane), never fatal
    tick_cmd_every: int = 900      # seconds between two runs of tick_cmd (a tick is 60 s; a queue pass is minutes)
    tick_cmd_timeout: int = 3600   # a generous bound, never an SLA: a pass that hangs is killed and logged
    fill_cmd: str = ""             # #555: prints the pre-checks in flight on the host, one per line, `<issue> <state> ...`
    fill_wait: int = 0             # #555: the most seconds a short batch waits for them before the plan (0: off)
    fill_poll: int = 30            # #555: seconds between two runs of fill_cmd while waiting
    nudge: str = "conflict"        # #564: which told holds nudge the owner's pane: conflict | off
    nudge_text: str = ""           # #564: the nudge's text; {issue} {branch} {tip} {integration} {files}; empty: the default
    nudge_cmd: str = ""            # #564: the nudge script; default worker-nudge.sh beside this file


ATTRIBUTE_SEARCHES = ("halving", "serial")


NUDGES = ("conflict", "off")
NUDGE_TEXT_DEFAULT = ("Merge train: #{issue} `{branch}` @ `{tip}` conflicts with `{integration}` in {files}, so no train takes it. "
                      "Rebase onto `{integration}`, push with lease, and post READY at the new tip.")


def issue_event(rc, event, issue, branch="", **fields):
    """One row in the lifecycle ledger (issue-events-lib.sh's issue_event) under the train's swarm name, naming the
    issue's branch when given. Best effort, bounded."""
    lib = SCRIPTS / "issue-events-lib.sh"
    if not lib.is_file():
        return
    env = {**os.environ, "AUTOCODER_WORKER": rc.swarm, **({"AUTOCODER_EVENT_BRANCH": branch} if branch else {})}
    try:
        subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && shift 3 && issue_event "$@"',
                        "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(rc.cfg.repo), event, str(issue),
                        *[f"{k}={v}" for k, v in fields.items()]],
                       capture_output=True, text=True, env=env, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        pass


def nudge_text(rc, row, log):
    """The text a `conflict` hold sends to the owner's pane (#564): `train.nudgeText` with its fields filled in, or the
    default. A template that does not fill (any error: `{issue.x}` raises AttributeError), that starts with `-` (tmux
    send-keys would read it as a flag), or that is empty or one word (a bare key name such as `Enter`), falls back
    to the default, logged."""
    m = re.search(r"conflicts in ([^;)]+)", row.get("note") or "")
    fields = {"issue": row["issue"], "branch": row.get("branch") or "", "tip": row.get("tip") or "",
              "integration": rc.cfg.integration, "files": ", ".join(f for f in (m.group(1).split(",") if m else []) if f) or "?"}
    if rc.nudge_text:
        try:
            text = " ".join(rc.nudge_text.format(**fields).split())
            if text.startswith("-"):
                log("train.nudgeText starts with `-`, which tmux would read as a flag; the default nudge text is sent")
            elif len(text.split()) < 2:
                log(f"train.nudgeText fills to `{text}`, empty or one word (tmux may send it as a key); the default nudge text is sent")
            else:
                return text
        except Exception as e:   # an operator's template must never stop a tick
            log(f"train.nudgeText does not fill ({type(e).__name__}: {e}); the default nudge text is sent")
    return NUDGE_TEXT_DEFAULT.format(**fields)


def nudge_conflicts(rc, state, rows, log, only=None):
    """#564: a told `conflict` hold nudges the owner's pane with worker-nudge.sh, once per (issue, tip). A busy pane
    (exit 1) is retried on a later call (the daemon calls once per tick); a sent nudge, a missing worktree or pane
    (exit 2) or a withheld or failed send (exit 3) is final for that tip and recorded in `nudged.tsv`. `only` limits
    the pass to the issues just told. Nothing here posts a comment or changes a label; `train.nudge: off` sends
    nothing. `train-conflict` nudges nobody: the owner has nothing to do until the train resolves."""
    if rc.nudge == "off":
        return
    cmd = rc.nudge_cmd or str(SCRIPTS / "worker-nudge.sh")
    for r in rows:
        issue, tip = str(r["issue"]), r.get("tip")
        if r["state"] != "conflict" or not tip or (only is not None and issue not in only):
            continue
        if not state.told("conflict", issue, tip) or state.told("nudged", issue, tip):
            continue
        if rc.nudge not in NUDGES:
            log(f"train.nudge `{rc.nudge}` is not one of {', '.join(NUDGES)}; read as `conflict`")
        try:
            _nudge_one(rc, state, r, issue, tip, cmd, log)
        except Exception as e:   # a nudge is best effort: it never fails a cycle or a tick
            log(f"#{issue} conflict nudge failed ({type(e).__name__}: {str(e)[:200]}); retried next tick")


def _nudge_one(rc, state, r, issue, tip, cmd, log):
    """One worker-nudge.sh call for a told `conflict` row; records a final result in `nudged.tsv`."""
    try:
        p = subprocess.run(["bash", cmd, "--issue", issue, "--text", nudge_text(rc, r, log), "--repo", str(rc.cfg.repo)],
                           capture_output=True, text=True, timeout=120)
        code, said = p.returncode, " ".join((p.stdout + p.stderr).split())[:200]
    except (OSError, subprocess.TimeoutExpired) as e:
        code, said = 1, f"{type(e).__name__}: {e}"
    if code == 1:
        log(f"#{issue} ({r.get('branch')} @ {tip}) conflict nudge not sent, the pane is busy or unprobed ({said}); retried next tick")
        return
    result = {0: "sent", 2: "no-pane"}.get(code, "withheld")
    state.tell("nudged", issue, tip, result)
    log(f"#{issue} ({r.get('branch')} @ {tip}) conflict nudge {result} (exit {code}): {said}; not sent again for this tip")


class _ToolchainBroken(Exception):
    """#557: prepareScratch failed during an attribution pass; the attribution stops and names nobody."""


def _number_setting(raw, key, default, kind, floor):
    """#561: a numeric `train` key, at least `floor`; a value that is not a number is warned about and read as the default."""
    try:
        return max(floor, kind(raw.get(key) or default))
    except (TypeError, ValueError):
        print(f"merge-train-run: train.{key} must be a number, not {raw.get(key)!r}; using {default}", file=sys.stderr)
        return default


def load_run_config(repo, config_file=None, env=None) -> RunConfig:
    """Slice 1's Config plus the keys this slice reads from the same `train` object:
    gate, gateIssue, testCmd, batchStart, batchMin, batchMax, maxGates, infraRegates, flakyRegates, infraPattern,
    emptyPattern, reportIssue, swarm, timingsCmd, gateLogDir, tickCmd, tickCmdEverySeconds, tickCmdTimeoutSeconds,
    fillCmd, fillWaitSeconds, fillPollSeconds, attributeSearch, attributeParallel, attributeMaxLoad, regenPaths,
    nudge, nudgeText, hooks.{preflight, regenerate, attribute, landed}."""
    env = os.environ if env is None else env
    cfg = T.load_config(repo, config_file, env)
    path = Path(config_file) if config_file else T._main_worktree(cfg.repo) / ".autocoder.json"
    raw = {}
    if path.is_file():
        raw = (json.loads(path.read_text()) or {}).get("train") or {}
    rc = RunConfig(
        cfg=cfg,
        gate=raw.get("gate") or "",
        gate_issue=str(env.get("AUTOCODER_TRAIN_GATE_ISSUE") or raw.get("gateIssue") or "0"),
        test_cmd=raw.get("testCmd") or "",
        batch_start=int(raw.get("batchStart") or 8),
        batch_min=int(raw.get("batchMin") or 2),
        batch_max=int(raw.get("batchMax") or 16),
        max_gates=int(raw.get("maxGates") or 16),
        infra_regates=int(raw.get("infraRegates") if raw.get("infraRegates") is not None else 1),
        flaky_regates=int(raw.get("flakyRegates") if raw.get("flakyRegates") is not None else 1),
        infra_pattern=raw.get("infraPattern") or INFRA_RE_DEFAULT,
        empty_pattern=raw.get("emptyPattern") or EMPTY_RE_DEFAULT,
        report_issue=str(raw.get("reportIssue") or ""),
        swarm=raw.get("swarm") or "merge-train",
        timings_cmd=env.get("AUTOCODER_TRAIN_TIMINGS_CMD") or raw.get("timingsCmd") or "",
        hooks=dict(raw.get("hooks") or {}),
        attribute_search=str(raw.get("attributeSearch") or "halving").strip().lower(),
        attribute_parallel=_number_setting(raw, "attributeParallel", 1, int, 1),
        attribute_max_load=_number_setting(raw, "attributeMaxLoad", 0.0, float, 0.0),
        regen_paths=[str(g) for g in ([raw["regenPaths"]] if isinstance(raw.get("regenPaths"), str) else raw.get("regenPaths") or [])],
        gate_log_dir=Path(env.get("AUTOCODER_TRAIN_LOG_DIR") or raw.get("gateLogDir") or cfg.state_dir / "logs"),
        tick_cmd=env.get("AUTOCODER_TRAIN_TICK_CMD") or raw.get("tickCmd") or "",
        tick_cmd_every=int(raw.get("tickCmdEverySeconds") if raw.get("tickCmdEverySeconds") is not None else 900),
        tick_cmd_timeout=int(raw.get("tickCmdTimeoutSeconds") if raw.get("tickCmdTimeoutSeconds") is not None else 3600),
        fill_cmd=env.get("AUTOCODER_TRAIN_FILL_CMD") or raw.get("fillCmd") or "",
        fill_wait=max(0, int(raw.get("fillWaitSeconds") or 0)),
        fill_poll=max(1, int(raw.get("fillPollSeconds") or 30)),
        nudge=str(raw.get("nudge") or "conflict").strip().lower(),
        nudge_text=str(raw.get("nudgeText") or ""),
        nudge_cmd=env.get("AUTOCODER_TRAIN_NUDGE_CMD") or "",
    )
    if rc.attribute_search not in ATTRIBUTE_SEARCHES:
        # a warning, not an error: the same config serves --status, --stop and --pause, which a typo must not block
        print(f"merge-train-run: train.attributeSearch must be one of {', '.join(ATTRIBUTE_SEARCHES)}, not "
              f"{rc.attribute_search!r}; using {ATTRIBUTE_SEARCHES[0]}", file=sys.stderr)
        rc.attribute_search = ATTRIBUTE_SEARCHES[0]
    rc.batch_min = max(1, rc.batch_min)
    rc.batch_max = max(rc.batch_min, rc.batch_max)
    rc.batch_start = min(max(rc.batch_start, rc.batch_min), rc.batch_max)
    return rc


# ── state: the batch limit, the cycle record, the dropped list, pending tracker writes ──
def _read_json(path, default):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return default


def _write_json(path, data):
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_suffix(p.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=1, sort_keys=True))
    os.replace(tmp, p)


class State:
    """Everything a cycle remembers, under cfg.state_dir. Written after every transition, so a
    dead process leaves a record `reconcile()` can read against git."""

    def __init__(self, rc: RunConfig):
        self.rc = rc
        self.dir = rc.cfg.state_dir
        self.dir.mkdir(parents=True, exist_ok=True)

    # the adaptive limit
    def batch(self):
        b = _read_json(self.dir / "batch.json", {})
        b.setdefault("limit", self.rc.batch_start)
        b.setdefault("history", [])
        b["limit"] = min(max(int(b["limit"]), self.rc.batch_min), self.rc.batch_max)
        return b

    def limit(self):
        return self.batch()["limit"]

    def record_batch(self, size, verdict):
        b = self.batch()
        cur = b["limit"]
        if verdict == "green":
            nxt = min(self.rc.batch_max, cur + 1)
        elif verdict == "red":
            nxt = max(self.rc.batch_min, cur // 2)
        else:
            nxt = cur   # an infrastructure red or an abort says nothing about the batch size
        b["history"] = (b["history"] + [{"ts": now_iso(), "size": size, "verdict": verdict, "limit": cur, "limit_after": nxt}])[-50:]
        b["limit"] = nxt
        _write_json(self.dir / "batch.json", b)
        return cur, nxt

    # the cycle record
    @property
    def cycle_path(self):
        return self.dir / "cycle.json"

    def cycle(self):
        return _read_json(self.cycle_path, {})

    def save_cycle(self, c):
        """Write the cycle record (cycle.json). Keys: `started`, `limit`, `members` (issue, branch, tip, status, note),
        `sets`, `skips`, `listing`, `trainBranches`, and while a gate runs, `gate` (#558):

          gate.pid          the gate's process-group leader (also in the `gate.pid` file)
          gate.start        that process's start time (_proc_start): with the pid it names one process, never a reused pid
          gate.pidfile      the path of the `gate.pid` file
          gate.log          the path of the gate's log (the cycle's own log of the gate command)
          gate.train        the train branch it gates; gate.sha the commit; gate.tag the log tag (g1, g2, ...)
          gate.members      the issues of the set it gates
          gate.startedAt    when it was launched (UTC, ISO 8601)
          gate.followerStopped  present only when the daemon stopped following it on a signal and left it running:
                            {"ts": ..., "signal": "SIGTERM"}

        The entry is written when the gate is launched and removed when the cycle has its verdict. A record that
        still holds it after its process ended names a gate whose follower died; `live_gate` says whether it runs."""
        _write_json(self.cycle_path, c)
        # slice 1's queue reads current.tsv for `in-train`
        rows = [f"{m['issue']}\t{m['branch']}\t{m['tip']}" for m in c.get("members", []) if m["status"] in ("planned", "assembled", "gating")]
        cur = self.dir / "current.tsv"
        if rows:
            cur.write_text("\n".join(rows) + "\n")
        elif cur.exists():
            cur.unlink()

    def save_plan(self, p):
        """The last plan's rows and skips (`plan.json`), kept across cycles: a cycle that planned nothing leaves no
        cycle.json, and the question after a silent drop is what the plan saw."""
        _write_json(self.dir / "plan.json", p)

    def plan(self):
        return _read_json(self.dir / "plan.json", {})

    # members a cycle left undecided (#517): a gate whose waiter was killed may still land them
    @property
    def undecided_path(self):
        return self.dir / "undecided.json"

    def undecided(self):
        return _read_json(self.undecided_path, [])

    def save_undecided(self, rows):
        if rows:
            _write_json(self.undecided_path, rows)
        else:
            self.undecided_path.unlink(missing_ok=True)

    def clear_cycle(self):
        self.cycle_path.unlink(missing_ok=True)
        (self.dir / "current.tsv").unlink(missing_ok=True)

    def drop(self, issue, tip, reason, files=()):
        """One drop row: issue, tip, time, reason, and the test files the failure named (#516), which a later
        red-base gate or red-integration issue can put on the base to re-offer the tip without a re-bank."""
        reason = " ".join(str(reason).split())
        with open(self.dir / "dropped.tsv", "a") as f:
            f.write(f"{issue}\t{tip}\t{now_iso()}\t{reason}\t{' '.join(files)}\n")

    # queue verdicts told once per (issue, tip): regenerate-only.tsv, tip-moved.tsv, followed-tip.tsv
    # train-conflict.tsv (#562) adds a third key, the blocking members: issue, tip, members, time
    def told(self, kind, issue, tip, key=None):
        want = [str(issue), tip] + ([key] if key is not None else [])
        return any(row[:len(want)] == want for row in T.read_rows(self.dir / f"{kind}.tsv"))

    def tell(self, kind, issue, tip, key=None):
        with open(self.dir / f"{kind}.tsv", "a") as f:
            f.write(f"{issue}\t{tip}\t" + (f"{key}\t" if key is not None else "") + f"{now_iso()}\n")

    def launched(self, issue, tip):
        """One `launched` row per issue and tip (#450): a re-gate at the same tip replaces the row, never adds one."""
        p = self.rc.cfg.launched
        p.parent.mkdir(parents=True, exist_ok=True)
        T.clear_launched(self.rc.cfg, [(issue, tip)])
        with open(p, "a") as f:
            f.write(f"{issue} {tip}\n")

    def unlaunch(self, members):
        """Clear the `launched` rows of members a cycle never decided (#450): an infrastructure end, a red base, an
        abandoned cycle leave them in the queue unfaulted, and a marker left behind reads as `awaiting its gate`."""
        return T.clear_launched(self.rc.cfg, [(m["issue"], m["tip"][:10]) for m in members])

    # tracker writes that failed
    def pending(self):
        return _read_json(self.dir / "pending.json", [])

    def save_pending(self, rows):
        _write_json(self.dir / "pending.json", rows)


def _group_alive(pgid):
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _proc_start(pid):
    """The process's start time as the kernel reports it (/proc/<pid>/stat field 22, else `ps -o lstart=`), or ''.
    With the pid it identifies one process: a pid reused later has another start time."""
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
        return stat.rsplit(")", 1)[1].split()[19]
    except (OSError, IndexError):
        pass
    try:
        r = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True, timeout=10)
        return "_".join(r.stdout.split()) if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def _read_gate_pid(pidfile):
    try:
        parts = pidfile.read_text().split()
        return int(parts[0]), (parts[1] if len(parts) > 1 else "")
    except (OSError, ValueError, IndexError):
        return None, ""


def stop_gate(state, reason="", grace=10.0):
    """#523: stop the running train gate on purpose. Writes the `gate.stop` marker (with the reason) FIRST, so the
    judge reads the stop as `abandoned` (nobody blamed, returned, bisected or re-gated) rather than as a red, then
    sends SIGTERM to the gate's process group (gate.pid) and SIGKILL after `grace` seconds if any of it is left.
    The pid is signalled only while it is the process gate.pid recorded (same start time), so a pidfile a killed
    daemon left behind never reaches a process that reused the pid. Returns (0, message) when a gate was stopped,
    (1, message) otherwise (no marker is left then)."""
    pidfile = state.dir / GATE_PID
    marker = state.dir / GATE_STOP
    pid, start = _read_gate_pid(pidfile)
    if pid is None:
        return 1, f"no train gate is running ({pidfile} missing or unreadable)"
    if not start or _proc_start(pid) != start:
        return 1, f"pid {pid} in {pidfile} is not the gate it recorded (ended, or the pid was reused); nothing stopped"
    try:
        if os.getpgid(pid) != pid:
            return 1, f"pid {pid} in {pidfile} is not a gate's process group leader; nothing stopped"
    except ProcessLookupError:
        return 1, f"the gate in {pidfile} (pid {pid}) has already ended"
    _write_json(marker, {"reason": reason.strip(), "ts": now_iso(), "pid": pid})
    # the gate may have ended, and the next one started, between the read and the marker: the marker must judge
    # only the gate it was written for
    if _read_gate_pid(pidfile) != (pid, start):
        marker.unlink(missing_ok=True)
        return 1, f"the gate (pid {pid}) ended while stopping it; nothing stopped"
    try:
        os.killpg(pid, 15)
    except ProcessLookupError:
        return 0, f"marked the gate (pid {pid}) stopped; it had already ended"
    except OSError as e:
        marker.unlink(missing_ok=True)
        return 1, f"cannot signal the gate's process group {pid}: {e}"
    deadline = time.time() + grace
    while time.time() < deadline and _group_alive(pid):
        time.sleep(0.2)
    if _group_alive(pid):
        try:
            os.killpg(pid, 9)
        except OSError:
            pass
        return 0, f"stopped the gate (process group {pid}) with SIGKILL after {grace:g}s; the cycle judges it abandoned"
    return 0, f"stopped the gate (process group {pid}); the cycle judges it abandoned"


def _iso_age(ts):
    """Seconds since an ISO 8601 UTC stamp (now_iso's form), or None."""
    try:
        t = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None
    return max(0, int((datetime.now(timezone.utc) - t).total_seconds()))


def gate_alive(gate):
    """True while the process a cycle record's `gate` entry names still runs: its leader (the waiter the cycle
    launched) with the recorded start time. Only that pair counts: a process group alone could be a reused pid's or
    a stray grandchild's, and would hold every later cycle off for as long as it lived (#558 review)."""
    if not isinstance(gate, dict):
        return False
    try:
        pid = int(gate.get("pid"))
    except (TypeError, ValueError):
        return False
    start = str(gate.get("start") or "")
    return bool(start) and _proc_start(pid) == start


def live_gate(state):
    """The cycle record's `gate` entry when that gate still runs, else None (#558)."""
    gate = state.cycle().get("gate")
    return gate if gate_alive(gate) else None


def describe_gate(gate):
    """One line naming a gate: its train branch, members, pid, elapsed time and log."""
    age = _iso_age(gate.get("startedAt"))
    ran = f"{age // 60}m{age % 60:02d}s" if age is not None else "an unknown time"
    who = " ".join(f"#{i}" for i in gate.get("members") or [])
    return (f"gate {gate.get('tag') or '?'} of {gate.get('train') or '?'}" + (f" ({who})" if who else "")
            + f", pid {gate.get('pid')}, running {ran}, log {gate.get('log') or '?'}")


# ── the lease: one train at a time per repo and integration branch ──────────────────────
class Lease:
    """An flock on a file in the state dir, held for the life of the process (the OS releases it when
    the process dies, so there is no stale lease to sweep). The holder is written into the file."""

    def __init__(self, state: State):
        self.path = state.dir / "lease.lock"
        self.fd = None

    def acquire(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            holder = os.pread(self.fd, 200, 0).decode(errors="replace").strip()
            os.close(self.fd)
            self.fd = None
            return False, holder or "unknown holder"
        os.ftruncate(self.fd, 0)
        os.pwrite(self.fd, f"pid {os.getpid()} since {now_iso()}\n".encode(), 0)
        return True, ""

    def release(self):
        if self.fd is not None:
            try:
                os.ftruncate(self.fd, 0)
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None


# ── tracker writes that never change the member set ─────────────────────────────────────
POSTED_CHECKS = 30   # reads of a write the tracker accepted but does not show, before it is no longer checked (#529)


class Reporter:
    """Comments and closes on the tracker. A write is read back after it is made; one that failed, or that the
    tracker does not show (a call that exited 0 and posted nothing), is queued in pending.json and retried by
    `flush()`, which runs at the start and end of every cycle and on every daemon tick (#529). A write counts as
    shown only when the issue holds more comments carrying its text than it did just before the first attempt,
    so an identical comment from an earlier cycle never stands in for it. A retry reads the issue first, so a
    write that did land is dropped rather than posted twice, and a write whose call once succeeded is only read
    again, never re-posted. It never raises and never touches membership."""

    def __init__(self, rc: RunConfig, state: State, log):
        self.rc, self.state, self.log = rc, state, log

    def _do(self, row):
        c = self.rc.cfg
        body = f"{self.rc.swarm}: {row['body']}"
        if row.get("close"):
            T.tracker(c, "issue_close", str(row["issue"]), "--comment", body)
        else:
            T.tracker(c, "issue_comment", str(row["issue"]), "--body", body)

    def _read(self, row):
        """(comments carrying the row's text, closed) as the tracker shows them now, or None when unreadable."""
        r = T.tracker(self.rc.cfg, "issue_get", str(row["issue"]), check=False)
        if r.returncode != 0:
            return None
        try:
            data = json.loads(r.stdout)
        except ValueError:
            return None
        if not isinstance(data, dict):
            return None
        want = " ".join(f"{self.rc.swarm}: {row['body']}".split())[:300]
        count = sum(want in " ".join(c["body"].split()) for c in T.ready_comments(data))
        return count, str(data.get("state", "OPEN")).upper() != "OPEN"

    def shown(self, row):
        """True when the tracker shows the write, False when it does not, None when the issue cannot be read."""
        now = self._read(row)
        if now is None:
            return None
        count, closed = now
        if row.get("close") and not closed:
            return False
        if row.get("before") is None:
            return False   # the count before the write is unknown: an earlier identical comment proves nothing
        return count > row["before"]

    def say(self, issue, body, close=False):
        """True when the tracker accepted the write (a caller may treat it as done); a write it accepted but does
        not show is still queued, to be read again."""
        row = {"issue": str(issue), "body": body, "close": bool(close)}
        before = self._read(row)
        row["before"] = before[0] if before else None
        try:
            self._do(row)
        except RuntimeError as e:
            self.log(f"tracker write to #{issue} failed ({e}); queued for retry, the member set is unchanged")
            self.state.save_pending(self.state.pending() + [row])
            return False
        if self.shown(row) is not True:
            # Accepted, but not (yet) shown: queued to be read again, never posted again, so a tracker that rewrites
            # comment text (markup conversion) costs a log line per tick, not a comment per tick.
            self.log(f"tracker write to #{issue} was accepted but the issue does not show it; queued to be checked again")
            self.state.save_pending(self.state.pending() + [{**row, "posted": True}])
        return True

    def report(self, body):
        if self.rc.report_issue:
            self.say(self.rc.report_issue, body)

    def flush(self):
        """Retry every queued write; returns the issues whose write is still queued. A row whose write the issue
        already shows is dropped without posting again; one posted once already is only read again. When the
        tracker cannot be read, the flush stops there and keeps the rest as they are (each read of an unreachable
        tracker waits out its transport retries)."""
        rows = self.state.pending()
        if not rows:
            return []
        left = []
        for i, row in enumerate(rows):
            seen = self.shown(row)
            if seen:
                continue
            if seen is None:
                left.extend(rows[i:])
                break
            if row.get("posted"):
                checks = row.get("checks", 0) + 1
                if checks >= POSTED_CHECKS:
                    self.log(f"tracker write to #{row['issue']} was accepted {checks} reads ago and the issue still does not show it "
                             f"(a tracker that rewrites comment text?); no longer checked")
                    continue
                left.append({**row, "checks": checks})
                continue
            if row.get("before") is None:
                # The count before the first attempt is unknown (the tracker was unreadable then, or the row predates
                # the count): post it now against today's count. A write that did land unseen may show twice; a
                # failed one is never dropped unsent because an earlier identical comment matched.
                now = self._read(row)
                if now is None:
                    left.extend(rows[i:])
                    break
                row = {**row, "before": now[0]}
            try:
                self._do(row)
            except RuntimeError:
                left.append(row)
                continue
            if self.shown(row) is not True:
                left.append({**row, "posted": True})
        self.state.save_pending(left)
        done = len(rows) - len(left)
        if done:
            self.log(f"{done} queued tracker write(s) now on the tracker")
        if left:
            self.log(f"{len(left)} tracker write(s) still queued, for " + " ".join(sorted({'#' + r['issue'] for r in left})))
        return [r["issue"] for r in left]


# ── git helpers ─────────────────────────────────────────────────────────────────────────
def tip_landed(cfg: T.Config, tip, ref=None):
    """A member is landed when the integration branch carries its work: an ancestor, every commit
    patch-equivalent to one already there (the gate lands by rebase), or the content itself (the gate
    squashes a branch with merge commits, so a train lands as ONE commit). See T.landing_proof."""
    return bool(T.landing_proof(cfg, tip, ref))


def changed_files(cfg: T.Config, base, tip):
    mb = T.git(cfg.repo, "merge-base", base, tip).stdout.strip() or base
    return set(T.git(cfg.repo, "diff", "--name-only", "--no-renames", mb, tip).stdout.split())


def remote_tip(cfg: T.Config, branch):
    r = T.git(cfg.repo, "rev-parse", "--verify", "--quiet", cfg.remote_ref(branch) + "^{commit}")
    return r.stdout.strip() if r.returncode == 0 else ""


# ── the cycle ───────────────────────────────────────────────────────────────────────────
def tell_queue_verdicts(rc, state, say, log, rows):
    """Six queue verdicts are told to the issue ONCE per tip (a `<kind>.tsv` record in the state dir), so
    the owner learns them without a train slot and never twice:
      regenerate-only  which files it changes and why no train takes it; never planned at that tip
      tip-moved        the tip carries work the READY did not name; not READY until one names it
      foreign-branch   the READY names a branch that does not belong to the issue; never planned at that tip
      conflict         the tip conflicts with the integration branch before any train (the merge-tree
                       prefilter); never planned at that tip; a rebased tip is judged, and told, afresh
      followed         a rebased or fast-forwarded tip was taken in the named sha's place (same patches)
      no-branch        the READY names no branch on the remote (#531); it has no tip, so once per READY
    `held` (a red master) and `dep-held` (an open dependency, #458) are told once per tip and red or
    dependency set.
    The queue state keeps the first four out of the plan; the record only stops a second comment.
    Every tell writes a `hold-told` lifecycle event (#564), and a `conflict` tell nudges the owner's pane
    (nudge_conflicts; the daemon's tick retries a busy pane).
    A cycle tells them before it plans; a daemon tick with nothing launchable tells them before it idles (#575),
    so a lone hold (a `conflict` with nothing else READY) is told without waiting for another branch."""
    told_conflict = set()
    for r in rows:
        issue, tip = r["issue"], r["tip"]
        if r["state"] == "foreign-branch" and not state.told("foreign-branch", issue, tip):
            say.say(issue, f"not trained, `foreign-branch`: {r['note']}.")
            _tell_hold(rc, state, "foreign-branch", issue, tip, branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}) is foreign-branch: told once, never planned at this tip")
        elif r["state"] == "no-branch" and not state.told("no-branch", issue, r.get("readyAt") or "-"):
            # #531: no tip to key on, so once per READY (its time): a new READY that still names nothing is told again.
            say.say(issue, f"not trained, `no-branch`: no branch the READY names exists on the remote ({r['note']}).")
            _tell_hold(rc, state, "no-branch", issue, r.get("readyAt") or "-", branch=r.get("branch") or "")
            log(f"#{issue} is no-branch: told once for this READY, not planned until a READY names a branch on the remote")
        elif r["state"] == "regenerate-only" and not state.told("regenerate-only", issue, tip):
            say.say(issue, f"not trained, `regenerate-only`: `{r['branch']}` @ `{tip}` {r['note']} "
                         f"No train takes this tip; a tip that also changes a source rejoins the queue with a new READY.")
            _tell_hold(rc, state, "regenerate-only", issue, tip, branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}) is regenerate-only: told once, never planned at this tip")
        elif r["state"] == "tip-moved" and not state.told("tip-moved", issue, tip):
            say.say(issue, f"not trained, `tip-moved`: `{r['branch']}` @ `{tip}`: {r['note']}.")
            _tell_hold(rc, state, "tip-moved", issue, tip, branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}) is tip-moved: told once, not READY until a READY names this tip")
        elif r["state"] == "conflict" and not state.told("conflict", issue, tip):
            say.say(issue, f"not trained, `conflict`: `{r['branch']}` @ `{tip}` {r['note']}. "
                         f"Rebase onto the integration branch, push with lease, post READY at the new tip; "
                         f"it rejoins the next train there.")
            _tell_hold(rc, state, "conflict", issue, tip, branch=r.get("branch") or "")
            told_conflict.add(str(issue))
            log(f"#{issue} ({r['branch']} @ {tip}) is conflict: told once, never planned at this tip")
        elif r["state"] == "held" and not state.told(f"held-{'-'.join(str(n) for n in r.get('red') or [])}", issue, tip):
            # #7179: once per tip AND red set, so a later red tells the same tip again and a closed red costs no comment.
            say.say(issue, f"held: red master {', '.join('#' + str(n) for n in r.get('red') or [])}: `{r['branch']}` @ `{tip}` {r['note']}.")
            _tell_hold(rc, state, f"held-{'-'.join(str(n) for n in r.get('red') or [])}", issue, tip, event="held", branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}) is held: told once, not planned while the red is open")
        elif r["state"] == "dep-held" and not state.told(dep_key := (
                f"dep-held-{'-'.join(str(n) for n in r.get('deps') or [])}"
                # #544: a hold on an unreadable dependency is told apart, so the hold that follows once the
                # tracker reads it again (open) is told too.
                + ("-unreadable" if "state unreadable" in (r.get("note") or "") else "")), issue, tip):
            # #458: once per tip AND dependency set, like `held`: a READY with an open dependency is listed, never planned.
            say.say(issue, f"held: `{r['branch']}` @ `{tip}` {r['note']}.")
            _tell_hold(rc, state, dep_key, issue, tip, event="dep-held", branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}) is dep-held: told once, not planned while its dependency is open or unreadable")
        elif r.get("followed") and not state.told("followed-tip", issue, tip):
            say.say(issue, f"`{r['branch']}`: {r['followed']}. No new READY is needed for a rebase or fast-forward of the same work.")
            _tell_hold(rc, state, "followed-tip", issue, tip, event="followed", branch=r.get("branch") or "")
            log(f"#{issue} ({r['branch']} @ {tip}): {r['followed']}")
    if told_conflict:
        nudge_conflicts(rc, state, rows, log, only=told_conflict)


def _tell_hold(rc, state, kind, issue, tip, key=None, event=None, branch=""):
    """Record a told hold (State.tell) and write its `hold-told` lifecycle event (#564): `kind` (the record's,
    or `event` where the record's name carries a key) and the tip, plus the blocking members of a train-conflict,
    so a report can count holds by kind."""
    state.tell(kind, issue, tip, key)
    issue_event(rc, "hold-told", issue, branch=branch, kind=event or kind, tip=tip, **({"members": key} if key else {}))


class Cycle:
    def __init__(self, rc: RunConfig, log=None):
        self.rc, self.cfg = rc, rc.cfg
        self.state = State(rc)
        self.log = log or (lambda m: print(f"{now_iso()} merge-train-run: {m}", flush=True))
        self.say = Reporter(rc, self.state, self.log)
        self.regen_returned = []      # #546: members a failed assembled regeneration returned (fail alone)
        self._prepare_each_pass = False   # #557: prepareScratch leaves what a pass's reset undoes
        self._attribution_passes = 0
        self._last_regen_out = ""     # #547: the last attribution pass's hook output, for the lockfile-sync test
        self.lockfile_synced = set()  # #547: issues whose tree alone failed the regeneration on a lockfile-sync error
        self.lockfile_ok = set()      # #547: (tip, base) pairs whose lockfile checks passed: a bisection's re-assembly skips them
        self.attribution_notes = []   # #538: what the last attribute() said about the hook, for the cycle report
        self.gates = 0
        self.abandoned = ""   # #523: the line of a gate this cycle abandoned; it ends the cycle
        self.orphan_gate = False   # #558: reconcile found a live gate a stopped follower left; nothing else may land
        self.reattached = None     # #559: the record's `gate` entry this cycle re-attached to instead of planning
        self.sleep = time.sleep    # #559: the wait between looks at a re-attached gate (tests pass their own)
        self.reattach_poll = 5.0
        self.clock = time.time     # #555: the fill wait's clock (tests pass their own with self.sleep)
        self.fill = None           # #555: the fill wait before this cycle's plan, for its record and first batch row
        self.fill_row = []         # #555: the batch-row arguments of that wait, written once, on the first gate's row
        self.seq = 0
        self.record = {}
        self.landed_total, self.returned_total = [], []
        self.repo_id = T.repo_id(rc.cfg)   # every ledger row names the repository (landing-timings.py --repo)
        self.depbot = D.settings(rc.cfg)   # the dependency-bot pass's settings: a landed tracking issue closes its PR

    # ----- timings (wqb's writer; best effort, never fails the cycle) -----
    def _ledger_env(self):
        env = dict(os.environ)
        if self.repo_id and not env.get("AUTOCODER_LANDING_REPO"):
            env["AUTOCODER_LANDING_REPO"] = self.repo_id
        return env

    def timing(self, *args):
        cmd = self.rc.timings_cmd
        if not cmd:
            w = SCRIPTS / "landing-timings.py"
            if not w.is_file():
                return
            cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(w))}"
        try:
            r = subprocess.run(["bash", "-c", f'{cmd} "$@"', "_", *map(str, args)], capture_output=True, text=True, env=self._ledger_env())
        except OSError as e:
            self.log(f"timings row not written: {' '.join(map(str, args))[:200]}: {e}")
            return
        # Best-effort, never fatal, but never silent (#505): a refused row names itself and the writer's reason.
        if r.returncode != 0:
            why = " ".join((r.stderr or r.stdout or "").split())[:300] or "no output"
            self.log(f"timings row refused (exit {r.returncode}): {' '.join(map(str, args))[:200]}: {why}")

    def note_readys(self, rows):
        """The queue's READYs reach the ledger as `ready` rows once each, stamped with the comment's time
        (train_lib.note_readys), so the report measures the wait after READY from the worker's post."""
        done = T.note_readys(self.cfg, rows, lambda issue, ts: self.timing("change", "--issue", issue, "--event", "ready", "--ts", ts))
        if done:
            self.log(f"{len(done)} READY row(s) recorded in the landing ledger: " + " ".join(f"#{i}" for i in done))

    def gate_end_event(self, since_iso, train, gate_s, reason):
        """A gate the host killed outright (an OOM kill of its whole scope, SIGKILL) runs no EXIT trap, so
        its lifecycle ledger has a `gate-start` and no `gate-end`; a gate that ended on a catchable signal
        wrote its own `aborted`. When no `gate-end` for the gate issue follows this gate's start, the train
        writes one: `aborted`, with the seconds and the line that decided the verdict. Best effort."""
        lib = SCRIPTS / "issue-events-lib.sh"
        if not lib.is_file():
            return
        path = Path(os.environ.get("AUTOCODER_ISSUE_EVENTS") or Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state") / "autocoder" / "issue-events.jsonl")
        issue = int(self.rc.gate_issue) if str(self.rc.gate_issue).isdigit() else None
        if path.is_file():
            for ln in reversed(path.read_text(errors="replace").splitlines()):
                try:
                    ev = json.loads(ln)
                except ValueError:
                    continue
                if ev.get("event") == "gate-end" and ev.get("issue") == issue and (ev.get("ts") or "") >= since_iso:
                    return   # the gate recorded its own end
        env = {**os.environ, "AUTOCODER_WORKER": self.rc.swarm, "AUTOCODER_EVENT_BRANCH": train}
        try:
            subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && issue_event gate-end "$4" outcome=aborted duration_s="$5" reason="$6"',
                            "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(self.cfg.repo), str(self.rc.gate_issue), str(int(gate_s)), reason],
                           capture_output=True, text=True, env=env)
        except OSError:
            pass

    # ----- the publisher's batch marker: while a cycle is live the fast lane rides in its next publish -----
    def drain_lane(self):
        """Land the documents fast lane now, under the publisher's leases. Called between gate passes and at
        the cycle's end: an empty lane costs nothing (drain takes no lease then), and a documents-only landing
        moves the integration tip without re-gating anyone (the gate's documents-only re-sync rule)."""
        self.publisher("drain", "--branch", self.cfg.integration)

    def publisher(self, *args):
        pub = os.environ.get("AUTOCODER_TRAIN_PUBLISHER") or str(SCRIPTS / "publisher.sh")
        if not Path(pub).is_file():
            return
        try:
            r = subprocess.run(["bash", pub, *args, "--repo", str(self.cfg.repo), "--remote", self.cfg.remote],
                               capture_output=True, text=True)
            if r.returncode != 0:
                self.log(f"publisher.sh {args[0]} exited {r.returncode}: {(r.stdout + r.stderr).strip()[:200]}")
        except OSError as e:
            self.log(f"publisher.sh {args[0]} could not run: {e}")

    # ----- member records -----
    def _set_status(self, members, status, note=""):
        for m in self.record["members"]:
            if any(m["issue"] == x["issue"] for x in members):
                m["status"] = status
                if note:
                    m["note"] = note
        self.state.save_cycle(self.record)

    # ----- the cycle -----
    def plan_dropped_event(self, issue, state, reason, cycle, previous_cycle):
        """A `plan-dropped` row in the lifecycle ledger for a candidate the plan could not judge (its READY unread,
        its listing lost, or launchable at the tick and not in this plan), with the state and the reason, so the trace
        loop sees a dropped candidate as a step and can classify it. Best effort."""
        lib = SCRIPTS / "issue-events-lib.sh"
        if not lib.is_file():
            return
        env = {**os.environ, "AUTOCODER_WORKER": self.rc.swarm}
        try:
            subprocess.run(["bash", "-c", 'source "$1" && { [ ! -f "$2" ] || source "$2"; } && cd "$3" && issue_event plan-dropped "$4" state="$5" reason="$6" cycle="$7" previous_cycle="$8"',
                            "_", str(lib), str(SCRIPTS / "repo-id-fns.sh"), str(self.cfg.repo), str(issue), str(state), str(reason)[:300], cycle, previous_cycle or ""],
                           capture_output=True, text=True, env=env)
        except OSError:
            pass

    def compare_launchable(self, rows, launchable, planned, cycle, previous_cycle):
        """The plan's rows against the tick's launchable list: every difference is logged (launchable then and not in
        this plan, with the row's state; in this plan and not launchable then), and every candidate the plan could
        not judge or hold back gets a `plan-dropped` ledger row unless the train actually takes it. Returns
        the dropped issues."""
        by = {int(r["issue"]): r for r in rows}
        dropped = []
        if launchable is not None:
            tick = {int(x) for x in launchable}
            plan = {i for i, r in by.items() if r["state"] == "queue"} | planned
            gone, new = sorted(tick - plan), sorted(plan - tick)
            if gone:
                self.log("launchable at the tick but not launchable in this plan: "
                         + " ".join(f"#{i} ({by[i]['state'] if i in by else 'missing from the listing'})" for i in gone))
            if new:
                self.log("launchable in this plan but not at the tick: " + " ".join(f"#{i} ({by[i]['note'][:80]})" for i in new))
            for i in gone:
                r = by.get(i)
                self.plan_dropped_event(i, r["state"] if r else "missing", r["note"] if r else "not in the plan's listing and no row", cycle, previous_cycle)
                dropped.append(i)
        for i, r in by.items():
            if r["state"] in (*T.SKIP_ROW_STATES, "held", "dep-held") and i not in dropped:
                self.plan_dropped_event(i, r["state"], r["note"], cycle, previous_cycle)
                dropped.append(i)
        return dropped

    def run(self, size=None, launchable=None):
        """Returns (exit_code, summary lines). 0 = a cycle ran (landed or returned or empty); 1 = refused;
        2 = a planner or scratch fault (nobody blamed); 3 = a tracker or environment error."""
        lease = Lease(self.state)
        ok, holder = lease.acquire()
        if not ok:
            self.log(f"ABORT: a train is live ({holder}); one train at a time per repo and integration branch")
            return 1, []
        self.publisher("batch-begin", "--pid", str(os.getpid()))
        stopped = False
        try:
            return self._run_locked(size, launchable)
        except FollowerStopped:
            stopped = True   # #558: the daemon is going down; its gate runs on, so nothing more is started here
            raise
        finally:
            # #529: a write this cycle queued (a return comment that failed) is retried before the cycle lets go;
            # the cycle's log names every issue whose write is still queued. Nothing it raises may keep the lease.
            try:
                self.say.flush()
            except Exception as e:   # noqa: BLE001 - the batch end, the lane drain and the release must still run
                self.log(f"retrying queued tracker writes failed ({e}); they stay queued")
            self.publisher("batch-end", "--force")
            # The fast lane rides behind the batch: an entry enqueued while this cycle was live waited for
            # it, and no other writer is due, so this cycle lands the lane now, under the publisher's
            # leases, whatever its own verdict. An empty lane costs nothing (drain takes no lease then).
            if not stopped and not self.orphan_gate:   # a live gate left by a stopped follower still gates this tip
                self.drain_lane()
            lease.release()

    def _run_locked(self, size, launchable=None):
        c = self.cfg
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"ABORT: git fetch {c.remote} failed in {c.repo}: {f.stderr.strip()}")
            return 3, []
        gate = live_gate(self.state)
        if gate:
            return self.reattach(gate)
        if not self.reconcile():
            return 1, []
        late = self.close_late_landings()
        if late and launchable is not None:
            launchable = [x for x in launchable if str(x) not in late]
        self.say.flush()
        # #555: the fill wait comes before the preflight, so the plan never runs on a preflight a long wait made stale
        limit = size or self.state.limit()
        self.fill = self.fill_wait(launchable, limit)
        if self.fill:
            self.fill_row = ["--fill-wait-s", self.fill["seconds"], "--fill-for", ",".join(map(str, self.fill["for"]))]
        pre = self.preflight()
        if pre:
            self.log(f"ABORT: the launch preflight failed; nothing was cut or planned:\n{pre}")
            return 1, []
        t_plan = time.time()
        # Fetch again right before the plan (and after a fill wait): the preflight can take minutes, and a tip pushed meanwhile (a
        # rebase after a sibling landed) is the tip the plan should classify, not the one the cycle opened on.
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"ABORT: git fetch {c.remote} failed in {c.repo} before the plan: {f.stderr.strip()}")
            return 3, []
        # `launchable` is the tick's list (the daemon passes it): the plan lists again, so every item listed then
        # and missing now gets an `unlisted` row, and the differences are logged; each row the plan could not
        # judge is logged by the planner (the `plan:` lines) and kept in the plan record.
        listing = {}   # each ready state's listing counts (#452): kept in the plan and cycle records
        rows = T.plan_queue(c, expected=launchable, log=lambda line: self.log(f"plan: {line}"), listing=listing)
        for state, rec in listing.items():
            self.log(f"plan: listing {state}: {rec['listed']} listed ({'agreed' if rec['agreed'] else 'never agreed'}; listings {rec['listings']})")
        for sha in _lifted_shas(rows):
            line = _lift_pending_line(c, sha)
            if line:
                self.log(line)
        cycle = uuid4().hex
        previous_cycle = self.state.plan().get("cycle")
        self.note_readys(rows)
        self.tell_queue_verdicts(rows)
        # One `plan` timing row per candidate judged (seconds, verdict): the planning time of a cycle is their
        # sum, beside the gate time in the landing report. The merges run hooks off; the project's
        # regeneration runs once, on the assembled tree (assemble -> regenerate).
        out, fault = T.plan_train(c, rows, limit, on_candidate=lambda i, k, s: self.timing("plan", "--issue", i, "--verdict", k, "--seconds", f"{s:.1f}"))
        plan_s = int(time.time() - t_plan)
        # Every skip row of the plan is kept (the plan record beside cycle.json, and the cycle's own record when
        # there is one) and written to the log: the next silent drop names its path in one line.
        skips = [dict(zip(("issue", "branch", "reason"), ln.split("\t", 3)[1:])) for ln in out if ln.startswith("skip\t")]
        for sk in skips:
            self.log(f"plan skip: #{sk['issue']} {sk['branch']}: {sk['reason']}")
        # Persist the link before emitting any drop. A process killed mid-write
        # leaves a gap in the ledger instead of joining across a partial cycle.
        self.state.save_plan({"ts": now_iso(), "cycle": cycle, "limit": limit, "launchable_at_tick": [int(x) for x in launchable] if launchable is not None else None, "listing": listing,
                              "fill": self.fill, "rows": [{k: r.get(k) for k in ("issue", "state", "branch", "tip", "note")} for r in rows], "skips": skips})
        decisions = {int(parts[1]): parts for ln in out if (parts := ln.split("\t", 4))[0] in ("train", "skip", "drop")}
        planned = {issue for issue, decision in decisions.items() if decision[0] == "train" and not fault}
        dropped = self.compare_launchable(rows, launchable, planned, cycle, previous_cycle)
        for row in rows:
            issue = int(row["issue"])
            if row["state"] != "queue" or issue in dropped:
                continue
            decision = decisions.get(issue)
            if decision and decision[0] == "skip":
                reason = "\t".join(decision[3:])
            elif decision and decision[0] == "drop":
                reason = decision[4]
            elif fault:
                reason = f"planner stopped: {fault}"
            elif issue in planned:
                continue
            else:
                reason = f"batch limit ({limit}) reached"
            self.log(f"plan not taking #{issue}: {reason}")
            self.plan_dropped_event(issue, "skip", reason, cycle, previous_cycle)
        for ln in out:
            if ln.startswith("drop\t"):
                _, issue, branch, tip, reason = ln.split("\t", 4)
                self.state.drop(issue, tip, f"planning: {reason}")
                self.say.say(issue, f"dropped at planning: `{branch}` @ `{tip}`: {reason}. Fix, push, post READY; it rejoins the next plan at its new tip.")
        if fault:
            self.log(f"planner fault, nobody is blamed: {fault}")
            return 2, []
        members = []
        for ln in out:
            if ln.startswith("train\t"):
                _, issue, branch, tip, note = (ln.split("\t", 4) + [""])[:5]
                members.append({"issue": issue, "branch": branch, "tip": self._full(tip, branch), "status": "planned", "note": note})
        self.tell_train_conflicts(rows, skips, members)
        if not members:
            self.log(f"no clean READY branch to train (planning took {plan_s}s)")
            return 0, []
        self.record = {"started": now_iso(), "limit": limit, "members": members, "sets": [], "skips": skips, "listing": listing,
                       **({"fill": self.fill} if self.fill else {})}
        self.state.save_cycle(self.record)
        # One `launched` row per member at the moment a cycle took it: the report's READY-to-launch gap
        # (the time a READY waited for someone, or the daemon, to launch a train) reads from it.
        for m in members:
            self.timing("change", "--issue", m["issue"], "--event", "launched")
        self.log(f"planned {len(members)} member(s) (limit {limit}) in {plan_s}s: " + " ".join(f"#{m['issue']}" for m in members))
        first = self.gate_set(members, first=True)
        # #519, #521, #524: a member withdrawn or held before the first gate, or returned for a conflict at its
        # assembly, is out of the cycle: never bisected, blamed again or counted. What is left is the set the first
        # gate gated.
        self.finish(first, self.still_in(members))
        return 0, []

    def prechecks_in_flight(self):
        """#555: the issues `train.fillCmd` names as pre-checks in flight, one per line, the issue number first. A line
        whose first field is not a number is ignored; a command that fails or hangs names none (logged)."""
        try:
            r = subprocess.run(["bash", "-c", self.rc.fill_cmd], cwd=str(self.cfg.repo), capture_output=True, text=True,
                               timeout=max(30, self.rc.fill_poll))
        except subprocess.TimeoutExpired:
            self.log(f"fill command killed after {max(30, self.rc.fill_poll)}s; nothing is waited for: {self.rc.fill_cmd[:120]}")
            return set()
        except OSError as e:
            self.log(f"fill command could not run ({e}); nothing is waited for")
            return set()
        if r.returncode != 0:
            last = (r.stderr.strip().splitlines() or r.stdout.strip().splitlines() or [""])[-1]
            self.log(f"fill command exited {r.returncode}; nothing is waited for: {last[:200]}")
            return set()
        found = set()
        for line in r.stdout.splitlines():
            first = (line.split() or [""])[0].lstrip("#")
            if first.isdigit():
                found.add(int(first))
        return found

    def fill_wait(self, launchable, limit):
        """#555: before the plan, a batch shorter than the limit waits up to `train.fillWaitSeconds` for the pre-checks
        in flight (`train.fillCmd`) of issues the tick's launchable list does not carry, polling every
        `train.fillPollSeconds`, so a change minutes from READY rides this train instead of the next. Only a daemon
        cycle waits (it passes the tick's list); a full list, an unset command or a zero bound waits for nothing.
        Returns None when it did not wait, else {"for": [issues], "seconds": S, "end": "clear"|"bound"|"stop"}."""
        rc = self.rc
        if not rc.fill_cmd or rc.fill_wait <= 0 or launchable is None or len(launchable) >= limit:
            return None
        have = {int(x) for x in launchable}
        stop, pause = self.state.dir / "daemon.stop", self.state.dir / "daemon.pause"
        t0 = self.clock()
        waited_for = set()
        while True:
            inflight = self.prechecks_in_flight() - have
            if not inflight:
                end = "clear"
                break
            if not waited_for:
                self.log(f"fill: {len(have)} launchable of a batch limit of {limit}; waiting up to {rc.fill_wait}s for the "
                         "pre-check(s) in flight of " + " ".join(f"#{i}" for i in sorted(inflight)))
            waited_for |= inflight
            left = rc.fill_wait - (self.clock() - t0)
            if left <= 0:
                end = "bound"
                break
            if stop.exists() or pause.exists():
                end = "stop"   # the daemon is asked to stop or pause: no longer held up for a fuller batch
                break
            self.sleep(min(rc.fill_poll, left))
        if not waited_for:
            return None
        fill = {"for": sorted(waited_for), "seconds": int(self.clock() - t0), "end": end}
        still = f"; still in flight: {' '.join(f'#{i}' for i in sorted(inflight))}" if end != "clear" else ""
        self.log(f"fill: waited {fill['seconds']}s for " + " ".join(f"#{i}" for i in fill["for"]) + f" ({end}){still}; planning")
        return fill

    def finish(self, first, members, count=True):
        """The cycle's end after its first gate (or the gate it re-attached to, #559): bisect or attribute a red, log
        the verdict, move the batch limit (`count`), requeue every member left undecided, and clear the record."""
        twice = "" if self.reattached else " twice"
        if first == "red":
            self.bisect_or_attribute(members)
        elif first == "infra":
            self.log(f"infrastructure red{twice}: the cycle ends, every member stays in the queue unfaulted")
        elif first == "flaky":
            self.log(f"flaky red{twice}: the cycle ends, every member stays in the queue unfaulted; the flaky files are on the report issue")
        elif first == "red-base":
            self.log(f"red {self.cfg.integration}: the cycle ends, every member stays in the queue unfaulted")
        elif first == "regen" and self.regen_returned:
            # The second gate's verdict is the cycle's: a landing there counts for pacing and the batch limit.
            first = self.continue_after_regen_return(members) or first
        elif first == "regen":
            self.log("the assembled tree could not be regenerated: the cycle ends, nobody blamed")
        elif first == "conflicted":
            self.log("every planned member conflicted at assembly and was returned: nothing gated")
        elif first == "withdrawn":
            self.log("every planned member was held or withdrawn between list and launch: nothing gated")
        elif first == "abandoned":
            self.log("the gate was abandoned (stopped from outside, or no verdict of its own): the cycle ends, every member stays in the queue unfaulted")
        elif first == "empty":
            self.log("nothing to land: the gate's rebase dropped every commit as already upstream; every member is marked landed nothing, no bisection")
        verdict = {"green": "green", "red": "red"}.get(first, first)
        self.first_verdict = verdict
        # #7130: the history keeps the verdict's own word (red-base, infra, regen, empty): only green and red move the limit.
        if count:
            cur, nxt = self.state.record_batch(len(members), verdict)
            self.log(f"batch limit {cur} -> {nxt} (first gate {verdict}); landed {len(self.landed_total)}, returned {len(self.returned_total)}")
        else:
            self.log(f"batch limit unchanged (a re-attached gate after the first, {verdict}); landed {len(self.landed_total)}, returned {len(self.returned_total)}")
        left = [m for m in self.record["members"] if m["status"] in ("planned", "assembled", "gating")]
        self.remember_undecided(left, verdict)
        if left:
            self._set_status(left, "requeued", "left in the queue, unfaulted")
            if self.state.unlaunch(left):
                self.log(f"cleared the launched marker(s) of {' '.join('#' + m['issue'] for m in left)}: never decided, offered again")
        self.state.clear_cycle()

    def reattach(self, gate):
        """#559: the cycle record names a gate that still runs (a daemon stopped or restarted mid-gate left it, #558).
        Follow it to its verdict and close the cycle out as the daemon that launched it would have: land, return or
        bisect its members, once. Nothing is planned and the same set is never gated again (an infra or flaky verdict
        ends the cycle instead of re-gating it). The gate is not this process's child, so its exit code is lost: a
        landing is read from git and the gate's `merged into` line, every other verdict from its log."""
        self.record = self.state.cycle()
        self.reattached = gate
        ids = {str(i) for i in gate.get("members") or []}
        members = [m for m in self.record.get("members", []) if str(m["issue"]) in ids]
        train, sha, tag = gate.get("train") or "?", gate.get("sha") or "", str(gate.get("tag") or "g1")
        log_path = Path(gate.get("log") or "")
        self.log(f"re-attaching to the {describe_gate(gate)}: following it to its verdict; its members are not re-planned or re-gated")
        try:
            self.gates = max(self.gates, int(tag.lstrip("g")))
        except ValueError:
            self.gates = max(self.gates, 1)
        started = gate.get("startedAt")
        age = _iso_age(started)
        self.gate_t0 = time.time() - age if age is not None else 0.0   # a stop marker written since the gate began judges it
        self.gate_ident = (train, sha)
        # any way out of the wait but the gate's end leaves it live: run()'s lane drain must not land beside it (a
        # Ctrl-C of a hand `run` is a KeyboardInterrupt, not FollowerStopped)
        self.orphan_gate = True
        try:
            while gate_alive(gate):
                self.sleep(self.reattach_poll)
        except FollowerStopped as e:
            self.record.setdefault("gate", gate)["followerStopped"] = {"ts": now_iso(), "signal": e.name}
            self.state.save_cycle(self.record)
            self.log(f"{e.name}: stopped following the re-attached gate and left it running ({describe_gate(gate)})")
            raise
        self.orphan_gate = False
        pidfile = self.state.dir / GATE_PID
        if _read_gate_pid(pidfile) == (gate.get("pid"), str(gate.get("start") or "")):
            pidfile.unlink(missing_ok=True)
        self.record.pop("gate", None)
        self.state.save_cycle(self.record)
        gate_s = _iso_age(started) or 0
        if not gate.get("log") or not log_path.is_file():
            # the log is gone (a cleanup ran under the gate): a log saying so is judged instead (no verdict line of
            # its own: abandoned, nobody blamed), so the close-out, which keeps the log, runs as for any gate
            missing = gate.get("log") or "(none recorded)"
            self.rc.gate_log_dir.mkdir(parents=True, exist_ok=True)
            log_path = self.rc.gate_log_dir / f"{train.replace('/', '-')}-{tag}-reattached.log"
            log_path.write_text(f"merge-train-run: the re-attached gate's log {missing} is missing\n")
        code = 0 if LANDED_RE.search(log_path.read_text(errors="replace")) else 1
        verdict, line = self.judge(code, log_path, members)
        # the batch limit moves for a cycle's first set only (as finish() counts it): the gated set is every member
        # of the record, none decided yet; a bisection's gate is not
        first_set = ids == {str(m["issue"]) for m in self.record.get("members", [])} and not any(
            m.get("status") in ("landed", "returned", "nothing") for m in self.record.get("members", []))
        fill = self.record.get("fill") if first_set else None
        if fill:   # #555: the wait before this cycle's plan belongs on its first set's row, whoever follows the gate
            self.fill_row = ["--fill-wait-s", fill["seconds"], "--fill-for", ",".join(map(str, fill["for"]))]
        verdict = self.settle(train, members, verdict, line, log_path, gate_s, started or now_iso(), 0, {"infra": 0, "flaky": 0})
        self.log(f"the re-attached gate's verdict: {verdict}")
        self.finish(verdict, self.still_in(members), count=first_set)
        return 0, []

    def remember_undecided(self, left, verdict):
        """#517: the members this cycle left undecided are kept (`undecided.json`) so the next cycle can find a late
        landing: a gate whose waiter was killed may push minutes after the cycle filed it `infra`. A member this
        cycle decided (landed, returned, landed nothing) leaves the list."""
        mine = {m["issue"] for m in self.record.get("members", [])}
        train = (self.record.get("trainBranches") or ["?"])[-1]
        rows = [r for r in self.state.undecided() if r["issue"] not in mine]
        rows += [{"issue": m["issue"], "branch": m["branch"], "tip": m["tip"], "train": train, "verdict": verdict, "ts": time.time()} for m in left]
        self.state.save_undecided(rows)

    def close_late_landings(self):
        """#517: before planning, each member an earlier cycle left undecided whose tip is now on the integration
        branch (the gate landed it after its waiter was killed) is closed out with the commit that landed it,
        instead of being planned again. Returns the issues found landed. Rows older than LATE_LANDING_WATCH_S are
        forgotten; the rest are kept until a cycle decides them."""
        rows = self.state.undecided()
        if not rows:
            return set()
        keep, done = [], set()
        rows = [r for r in rows if isinstance(r, dict) and r.get("tip") and r.get("issue") and r.get("branch")]
        saved, self.record = self.record, {"members": []}
        try:
            for i, r in enumerate(rows):
                try:
                    if time.time() - float(r.get("ts") or 0) > LATE_LANDING_WATCH_S:
                        continue
                except (TypeError, ValueError):
                    continue
                proof = T.landing_proof(self.cfg, r["tip"])
                if not proof:
                    keep.append(r)
                    continue
                done.add(str(r["issue"]))
                try:
                    closed = json.loads(T.tracker(self.cfg, "issue_get", str(r["issue"])).stdout or "{}").get("state") == "CLOSED"
                except (RuntimeError, ValueError):
                    closed = False
                if closed:
                    self.log(f"#{r['issue']} ({r['branch']} @ {r['tip'][:10]}), left undecided by {r.get('train')}, is on {self.cfg.ref} and already closed")
                    continue
                landed, exact = self.landing_commit(r["tip"])
                m = {"issue": r["issue"], "branch": r["branch"], "tip": r["tip"], "status": "gating"}
                self.record["members"].append(m)
                self.log(f"#{r['issue']} ({r['branch']} @ {r['tip'][:10]}) landed after {r.get('train')} was filed {r.get('verdict')}: "
                         f"on {self.cfg.ref} as {landed[:10]} ({proof}); closed out, not planned again")
                try:
                    self._close_out(m, landed, r.get("train") or "?", proof=f"{proof}, found after that cycle ended {r.get('verdict')}", landed_is_this=exact)
                except Exception as e:   # an unexpected failure keeps this row and the rest for the next tick
                    self.log(f"late close-out of #{r['issue']} failed ({type(e).__name__}: {str(e)[:160]}); kept for the next tick")
                    done.discard(str(r["issue"]))
                    keep.extend(rows[i:])
                    break
        finally:
            self.record = saved
            self.state.clear_cycle()   # _close_out's status writes went to a scratch record, not a live cycle
            self.state.save_undecided(keep)
        return done

    def landing_commit(self, tip):
        """(sha, exact): the integration branch's commit that landed <tip>: tip itself when it is in the first-parent
        history (a fast-forward), the first-parent commit that merged it in, or the oldest of the branch's last 50
        first-parent commits still carrying it (a rebase or squash landing); else the branch's head, inexact."""
        c = self.cfg
        head = T.git(c.repo, "rev-parse", c.ref).stdout.strip()
        if T.git(c.repo, "merge-base", "--is-ancestor", tip, c.ref).returncode == 0:
            if tip in T.git(c.repo, "rev-list", "--first-parent", c.ref).stdout.split():
                return tip, True
            path = T.git(c.repo, "rev-list", "--reverse", "--first-parent", "--ancestry-path", f"{tip}..{c.ref}").stdout.split()
            return (path[0], True) if path else (head, False)
        chain = T.git(c.repo, "rev-list", "--first-parent", "-n", "50", c.ref).stdout.split()
        found = ""
        for sha in chain:
            if not T.landing_proof(c, tip, sha):
                break
            found = sha
        if found and found != chain[-1]:
            return found, True
        return head, False

    def _full(self, tip, branch):
        r = T.git(self.cfg.repo, "rev-parse", "--verify", "--quiet", self.cfg.remote_ref(branch) + "^{commit}")
        full = r.stdout.strip()
        return full if full.startswith(tip) else (full or tip)

    def tell_queue_verdicts(self, rows):
        tell_queue_verdicts(self.rc, self.state, self.say, self.log, rows)

    def _tell(self, kind, issue, tip, key=None, event=None, branch=""):
        _tell_hold(self.rc, self.state, kind, issue, tip, key, event, branch)

    def tell_train_conflicts(self, rows, skips, members):
        """A candidate the plan skipped because it conflicts with the integration branch plus the train so far
        (judge_candidate's merge-tree prefilter) is told ONCE per (issue, tip, blocking members) as `train-conflict`
        (#562): the files, the members whose candidate merges touched them, the train, and the exit. A new tip or a
        different set of blocking members tells again. A skip naming no member (the integration branch alone) is the
        queue's `conflict`, told by tell_queue_verdicts."""
        tips = {str(r["issue"]): r["tip"] for r in rows}
        train = " ".join(f"#{m['issue']}" for m in members)
        for sk in skips:
            parsed = T.conflict_skip(sk.get("reason"))
            issue, tip = str(sk["issue"]), tips.get(str(sk["issue"]))
            if not parsed or not parsed[1] or not tip:
                continue
            files, blocking = parsed
            key = "-".join(sorted(blocking, key=int))
            if self.state.told("train-conflict", issue, tip, key):
                continue
            named = ", ".join(f"`{x}`" for x in files)
            by = ", ".join(f"#{n}" for n in blocking)
            self.say.say(issue, f"not trained, `train-conflict`: `{sk['branch']}` @ `{tip}` conflicts in {named} with {by}, "
                         f"already on this cycle's train ({train}). Nothing to do until that train resolves. If it lands, "
                         f"this tip conflicts with `{self.cfg.integration}` in the same files: rebase onto it, push with lease, "
                         f"post READY at the new tip (the queue will say `conflict` until then). If the train returns, "
                         f"this tip is judged again at the next plan.")
            self._tell("train-conflict", issue, tip, key, branch=sk.get("branch") or "")
            self.log(f"#{issue} ({sk['branch']} @ {tip}) is train-conflict with {by} in {', '.join(files)}: told once for this tip and these members")

    # ----- preflight and reconcile -----
    def preflight(self):
        hook = self.rc.hooks.get("preflight")
        if not hook:
            return ""
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo))
        return "" if r.returncode == 0 else ((r.stdout + r.stderr).strip() or f"preflight hook exited {r.returncode}")

    def reconcile(self):
        """A record left by a dead process: the members git proves landed are closed out (the tracker
        is told, retried if it fails); the rest go back to the queue; the train branch is deleted."""
        old = self.state.cycle()
        if not old:
            return True
        gate = old.get("gate")
        if gate_alive(gate):
            # #558: a daemon stopped on a signal left this gate running. Reconciling now would delete its train
            # branch and plan its members into a second gate beside it; nothing is planned until it ends. (#559: a
            # cycle re-attaches to a live gate before it reconciles, so only a gate started since then lands here.)
            self.log(f"ABORT: a gate left running by a stopped follower is still live ({describe_gate(gate)}); "
                     f"nothing is planned until it ends (stop-gate ends it)")
            self.orphan_gate = True
            return False
        if isinstance(gate, dict):
            pidfile = self.state.dir / GATE_PID
            if _read_gate_pid(pidfile) == (gate.get("pid"), str(gate.get("start") or "")):
                pidfile.unlink(missing_ok=True)   # the ended gate's, kept when its follower stopped
        self.log(f"reconciling a cycle left by a dead process (started {old.get('started')})")
        self.record = old
        for m in old.get("members", []):
            if m["status"] in ("landed", "returned", "nothing"):
                continue
            proof = T.landing_proof(self.cfg, m["tip"])
            if proof:
                # The branch's tip now is not necessarily the commit this member landed in (another landing may have
                # moved it since the process died), so the ledger row names no commit rather than the wrong one.
                self._close_out(m, landed=T.git(self.cfg.repo, "rev-parse", self.cfg.ref).stdout.strip(), train=old.get("train", "?"), proof=proof, landed_is_this=False)
            else:
                m["status"] = "requeued"
        for br in old.get("trainBranches", []):
            T.git(self.cfg.repo, "push", "-q", self.cfg.remote, "--delete", br)
        self.state.clear_cycle()
        return True

    # ----- assembly -----
    def assemble(self, members):
        """ONE tree: the integration branch plus each member's RECORDED tip, regenerated and pushed as a
        train branch. Returns (train_branch, sha, assembled, conflicted)."""
        c = self.cfg
        T.git(c.repo, "fetch", c.remote, "-q")
        scratch = T.scratch_prepare(c)
        ok, why = T.prepare_toolchain(c, scratch)
        if not ok:
            raise FaultError(f"the scratch toolchain is not working ({why}); fix the scratch at {scratch}")
        base = T.git(c.repo, "rev-parse", c.ref, check=True).stdout.strip()
        self.record["base"] = base
        members = self.check_lockfiles(scratch, base, members)
        self.seq += 1
        train = f"train/{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{self.seq}"
        assembled, conflicted = [], []
        for m in members:
            if not T.git(scratch, "cat-file", "-e", m["tip"] + "^{commit}").returncode == 0:
                T.git(scratch, "fetch", "-q", c.remote, m["branch"])
            now_tip = remote_tip(c, m["branch"])
            if T.git(scratch, "merge-base", "--is-ancestor", m["tip"], "HEAD").returncode == 0:
                assembled.append(m)   # a stack's lower slice carried by an earlier member
                continue
            verdict, detail = T.merge_into(c, scratch, m["tip"], message=f"member #{m['issue']}", phase="assemble")
            if verdict == "clean":
                assembled.append(m)
                if now_tip and now_tip != m["tip"]:
                    self.say.say(m["issue"], f"`{m['branch']}` moved on origin to `{now_tip[:10]}` after the plan; the train carries `{m['tip'][:10]}` as planned and the newer tip is not in it. Post a new READY if it adds work.")
            else:
                conflicted.append((m, f"{verdict}: {detail}"))
        for m, why in conflicted:
            self._return_to_owner(m, f"conflicts with the integration branch plus the earlier members when the train is assembled ({why}). Rebase onto `{c.ref}`, push with lease, post READY; it rejoins the next train at its new tip.", cause="conflict", log_path=None,
                                  note=self.bot_note(m, "conflict"))
        if not assembled:
            return None, None, [], conflicted
        self.regenerate(scratch, base, assembled)
        r = T.git(scratch, "push", "-q", c.remote, f"HEAD:refs/heads/{train}")
        if r.returncode != 0:
            raise FaultError(f"push of {train} to {c.remote} failed: {r.stderr.strip()}")
        sha = T.git(scratch, "rev-parse", "HEAD").stdout.strip()
        self.record.setdefault("trainBranches", []).append(train)
        return train, sha, assembled, [m for m, _ in conflicted]

    def lockfile_paths(self, base, m, names):
        """The paths among <m>'s changes whose basename is one of <names> (a lockfile)."""
        if T.git(self.cfg.repo, "cat-file", "-e", m["tip"] + "^{commit}").returncode != 0:
            T.git(self.cfg.repo, "fetch", "-q", self.cfg.remote, m["branch"])
        return sorted(p for p in changed_files(self.cfg, base, m["tip"]) if Path(p).name in names)

    def check_lockfiles(self, scratch, base, members):
        """#547: before assembly, each member whose diff changes a lockfile with a `lockfileChecks` entry is merged onto
        the base ALONE and that check is run in the lockfile's directory (npm: `npm ci --ignore-scripts --dry-run`,
        seconds, writes nothing). A failure returns the member with the check's own words (the missing packages) before
        the others are merged, so it never costs them an assembled regeneration and a solo attribution pass each. A
        member that does not merge alone, a check that is not installed (exit 127) or runs past LOCKFILE_CHECK_TIMEOUT
        is admitted as before. Returns the members admitted; the scratch is left at the base."""
        checks = self.cfg.lockfile_checks
        if not checks:
            return members
        kept, ran = [], False
        for m in members:
            paths = [] if (m["tip"], base) in self.lockfile_ok else self.lockfile_paths(base, m, checks)
            if not paths:
                kept.append(m)
                continue
            ran = True
            T.scratch_prepare(self.cfg, base)
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise FaultError(f"the scratch toolchain is not working for the lockfile checks ({why}); fix the scratch at {scratch}")
            verdict, _ = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']} alone", phase="attribute")
            failure = None
            for p in paths if verdict == "clean" else []:
                if not (scratch / p).is_file():
                    continue   # the member deletes this lockfile
                failure = self._run_lockfile_check(scratch, m, p, checks[Path(p).name])
                if failure:
                    break
            if not failure:
                self.lockfile_ok.add((m["tip"], base))
            if failure:
                self._return_to_owner(m, failure, cause="regen", log_path=None, note=self.bot_note(m, "lockfile"))   # a regeneration-class defect (landing-timings CAUSES)
            else:
                kept.append(m)
        if ran:
            T.scratch_prepare(self.cfg, base)
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise FaultError(f"the scratch toolchain is not working after the lockfile checks ({why}); fix the scratch at {scratch}")
        return kept

    def _run_lockfile_check(self, scratch, m, path, cmd):
        """One check of one lockfile; the return sentence when it fails, else None."""
        d = str(Path(path).parent)
        cwd = scratch / d
        t0 = time.time()
        p = subprocess.Popen(["bash", "-c", cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=str(cwd),
                             env={**os.environ, "AUTOCODER_TRAIN_SCRATCH": str(scratch)}, start_new_session=True)
        try:
            out, err = p.communicate(timeout=LOCKFILE_CHECK_TIMEOUT)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(p.pid, signal.SIGKILL)   # the whole group: a check's children must not hold the pipes open
            except ProcessLookupError:
                pass
            p.communicate()
            self.log(f"lockfile check: `{cmd}` for #{m['issue']}'s {path} ran past {LOCKFILE_CHECK_TIMEOUT}s; admitted unchecked")
            return None
        took = int(time.time() - t0)
        if p.returncode == 127:
            self.log(f"lockfile check: `{cmd}` is not available here (exit 127); #{m['issue']}'s {path} admitted unchecked")
            return None
        lines = [ln.strip() for ln in (out + "\n" + err).splitlines() if ln.strip()]
        said = [ln for ln in lines if LOCKFILE_SYNC_RE.search(ln)]
        self.log(f"lockfile check: #{m['issue']} alone, {path}: `{cmd}` {'passes' if p.returncode == 0 else 'fails' if said else 'fails, not on a lockfile-sync error'} ({took}s)"
                 + (f": {_one_line(lines[-1], 160)}" if p.returncode and not said and lines else ""))
        if p.returncode == 0 or not said:
            return None   # a failure that does not say the lockfile is out of sync (no registry, auth, engines) is not the member's
        said += [ln for ln in lines if ln not in said and re.search(r"\bMissing:", ln)]
        detail = "; ".join(_one_line(ln, 160) for ln in said[:6])
        path, d = _one_line(path, 160), _one_line(d, 160)
        where = f" in `{d}`" if d != "." else ""
        return (f"its lockfile `{path}` does not install the tree it makes when merged onto `{self.cfg.ref}` alone: "
                f"`{cmd}`{where} exited {p.returncode}: {detail}. Returned before the train was assembled, so no other member paid for it.")

    def bot_note(self, m, kind):
        """#547: a dependency-bot branch's return says whether the bot's own recreate can fix it. A stale tip (a conflict)
        it can; a lockfile the bot regenerates from the registry cannot be fixed by regenerating it again. "" for any
        other branch, and when the depbot pass is off (no tracker read)."""
        if not self.depbot.enabled:
            return ""
        pr = D.tracked_pr(self.cfg, m["issue"])
        if not pr:
            return ""
        if kind == "lockfile":
            return (f" This is dependency-bot PR #{pr}: a recreate of the PR regenerates the same lockfile and cannot fix this. "
                    "It needs a hand re-bank (the lockfile regenerated by hand on the branch, pushed, READY posted) or a manifest change.")
        return (f" This is dependency-bot PR #{pr} at a stale tip: a recreate of the PR rebases it onto `{self.cfg.ref}`, "
                "and the dependency-bot pass posts READY at the new tip.")

    def _run_regenerate_hook(self, hook, scratch, base):
        env = {**os.environ, "AUTOCODER_TRAIN_BASE": base, "AUTOCODER_TRAIN_SCRATCH": str(scratch)}
        return subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(scratch), env=env)

    def attribute_regeneration(self, hook, scratch, base, members, first=()):
        """The members whose tree ALONE fails the regeneration. A member is blamed only once its own tree,
        merged onto the base by itself (a chain merge under the train switch, in the scratch the failed
        assembly no longer needs), has been seen to fail the hook. A member that does not merge alone is not
        this failure's. A broken regeneration names nobody (as a path every member touches names nobody in
        named_members): `serial` sees it as every member failing alone, `halving` as the base failing alone. The rare path (#364): the per-candidate generation the planner used to pay for a
        `generator-failed` verdict on every plan is gone, so the verdict is found here, once, only when an
        assembled regeneration fails.

        #557: the toolchain is prepared once per attribution, not once per pass: every pass starts from the same
        base, so it needs the same toolchain, and each pass only resets the scratch to the base and merges onto it.
        That reset (`git clean -fd`) keeps ignored files but removes untracked ones, so when `prepareScratch`
        leaves files git neither tracks nor ignores (or edits tracked ones), every pass prepares it again. The
        search is `attributeSearch`: `halving` (the default) regenerates half the suspects assembled and
        follows the half that fails, about log2(N) + 2 regenerations for one culprit among N; `serial`
        regenerates every member alone, N regenerations, and returns every member that fails alone. Every
        pass logs its elapsed time and the attribution logs its total.

        #547: the members in <first> (the lockfile-changing ones, when the failure is a lockfile-sync error) are
        tried alone before the search. When one fails alone on a lockfile-sync error and the base alone passes,
        the members that failed alone are returned and the search is not run, so the common case costs a
        regeneration per lockfile member plus one for the base rather than a search over every member.

        #561: the search takes the likeliest culprits first (a diff that touches a lockfile, a generator, a
        generated path or a `regenPaths` glob): halving then finds such a culprit in the first half, which it
        knows fails, and skips the pass that confirms a culprit found in a second half. `serial` tries
        `attributeParallel` members at a time, each in its own scratch (`<scratch>-attrN`, its toolchain prepared
        once), one at a time while the host's 1-minute load is at `attributeMaxLoad` or above."""
        started = time.monotonic()
        self._attribution_passes = 0
        self._passes_lock = threading.Lock()
        self._worker_ready = set()
        members, likely = self.likely_culprits_first(base, members)
        if likely and len(likely) < len(members):
            self.log("regeneration attribution: searching first the member(s) whose diff touches a lockfile, a generator "
                     "or a generated path: " + " ".join("#" + m["issue"] for m in likely))
        T.scratch_prepare(self.cfg, base)
        ok, why = T.prepare_toolchain(self.cfg, scratch)
        if not ok:
            self.log(f"regeneration attribution stopped: the scratch toolchain is not working ({why})")
            return []
        left = T.git(scratch, "status", "--porcelain").stdout.strip()
        self._prepare_each_pass = bool(left)
        if left:
            self.log("regeneration attribution: prepareScratch leaves changes a reset undoes "
                     f"({_one_line(left, 120)}); preparing the toolchain for every pass")
        search = self.rc.attribute_search
        self.lockfile_synced = set()
        try:
            failed = self._attribute_lockfile_first(hook, scratch, base, [m for m in members if m in first]) if first else []
            if failed is None:
                search, failed = "lockfile-first", []   # the base alone fails too: the regeneration's own failure
            elif failed:
                search = "lockfile-first"
            elif search == "serial":
                failed = self._attribute_serial(hook, scratch, base, members)
            else:
                failed = self._attribute_halving(hook, scratch, base, members)
        except _ToolchainBroken as e:
            # never read as a member that does not merge: that would skew the serial all-fail rule
            self.log(f"regeneration attribution stopped: the scratch toolchain is not working ({e}); naming nobody")
            failed = []
        finally:
            self.log(f"regeneration attribution ({search}) took {time.monotonic() - started:.0f}s over "
                     f"{self._attribution_passes} regeneration(s) for {len(members)} member(s); returned "
                     + (" ".join("#" + m["issue"] for m in failed) or "nobody"))
        return failed

    def _regeneration_pass(self, hook, scratch, base, subset):
        """One attribution pass: the scratch reset to the base, `subset` merged onto it in the order the attribution
        searches them (#561: likeliest culprit first; none: the base alone), the hook run. Returns (fails, None),
        or (None, why) when the subset does not merge."""
        started = time.monotonic()
        T.scratch_prepare(self.cfg, base, scratch)
        if self._prepare_each_pass:
            ok, why = T.prepare_toolchain(self.cfg, scratch)
            if not ok:
                raise _ToolchainBroken(why)
        alone = len(subset) == 1
        for m in subset:
            verdict, detail = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']}{' alone' if alone else ''}", phase="attribute")
            if verdict != "clean":
                return None, f"#{m['issue']}: {verdict}: {detail[:120]}"
        r = self._run_regenerate_hook(hook, scratch, base)
        with self._passes_lock:
            self._last_regen_out = r.stdout + r.stderr
            self._attribution_passes += 1
        what = (f"#{subset[0]['issue']} alone" if alone else
                " ".join("#" + m["issue"] for m in subset) + " together" if subset else "the base alone")
        self.log(f"regeneration attribution: {what} {'fails' if r.returncode else 'passes'} the regeneration "
                 f"({time.monotonic() - started:.0f}s)")
        return r.returncode != 0, None

    def _attribute_lockfile_first(self, hook, scratch, base, lead):
        """#547: each lockfile member alone. The members that failed alone when one of them failed on a lockfile-sync
        error and the base alone passes (all of them, if all failed: the base passing shows the regeneration works);
        None when the base alone fails too (nobody is named); else [] (the search then runs over every member)."""
        failed, synced = [], False
        for m in lead:
            fails, why = self._regeneration_pass(hook, scratch, base, [m])
            if fails is None:
                self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({why.split(': ', 1)[1]}); not this failure's")
            elif fails:
                failed.append(m)
                if LOCKFILE_SYNC_RE.search(self._last_regen_out):
                    synced = True
                    self.lockfile_synced.add(m["issue"])
        if not synced:
            return []
        base_fails, _ = self._regeneration_pass(hook, scratch, base, [])
        if base_fails:
            self.log("regeneration attribution: the base alone fails the regeneration too; naming nobody")
            return None
        self.log(f"regeneration attribution: a lockfile-sync failure, {' '.join('#' + m['issue'] for m in failed)} "
                 f"fail(s) it alone and the base alone passes; the other members are not searched")
        return failed

    def _attribute_serial(self, hook, scratch, base, members):
        """Each member merged onto the base by itself and regenerated; every member that fails alone, unless
        they all do. #561: `attributeParallel` members at a time, each in its own scratch."""
        failed, i = [], 0
        while i < len(members):
            batch = members[i:i + self.attribution_width(len(members) - i)]
            i += len(batch)
            for m, (fails, why) in zip(batch, self._passes_alone(hook, scratch, base, batch)):
                if fails is None:
                    self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({why.split(': ', 1)[1]}); not this failure's")
                elif fails:
                    failed.append(m)
        return failed if len(failed) < len(members) else []

    # #561: the files a member's diff touches that most often break a regeneration on their own: lockfiles, the
    # generators and their output. `train.regenPaths` adds the project's own globs.
    REGEN_LIKELY_NAMES = {"package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb",
                          "Cargo.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock", "go.sum",
                          "composer.lock", "flake.lock"}
    REGEN_LIKELY_RE = re.compile(r"(^|/)(generated|gen|codegen|__generated__)(/|$)|(^|/)(generate|codegen)[^/]*$", re.I)

    def regen_likely(self, path):
        name = path.rsplit("/", 1)[-1]
        return (name in self.REGEN_LIKELY_NAMES or bool(self.REGEN_LIKELY_RE.search(path))
                or any(fnmatch.fnmatch(path, g) for g in self.rc.regen_paths))

    def likely_culprits_first(self, base, members):
        """#561: the members whose diff touches a lockfile, a generator or a generated path first, each group in
        plan order. Returns (ordered members, the likely ones)."""
        likely = [m for m in members if any(self.regen_likely(f) for f in changed_files(self.cfg, base, m["tip"]))]
        return likely + [m for m in members if m not in likely], likely

    def attribution_width(self, n):
        """#561: how many members the serial search tries alone at once: `train.attributeParallel`, one when the
        host's 1-minute load is at `train.attributeMaxLoad` or above, never more than the members left."""
        width = min(self.rc.attribute_parallel, n)
        if width > 1 and self.rc.attribute_max_load:
            try:
                load = os.getloadavg()[0]
            except OSError:
                load = 0.0
            if load >= self.rc.attribute_max_load:
                self.log(f"regeneration attribution: host load {load:.1f} is at the cap ({self.rc.attribute_max_load:g}); one member at a time")
                return 1
        return max(1, width)

    def attribution_scratch(self, i):
        """The scratch of attribution worker `i`: the train's own for the first, a sibling worktree for each other."""
        return self.cfg.scratch if i == 0 else Path(f"{self.cfg.scratch}-attr{i}")

    def _passes_alone(self, hook, scratch, base, batch):
        """#561: each member of `batch` regenerated alone, at once, worker j in its own scratch; the results in order.
        A worker scratch is created and its toolchain prepared once per attribution, one at a time (`git worktree
        add` is not run concurrently). A stop or a failed pass cancels the members not yet started and waits for the
        hooks already running (at most one regeneration), so no hook outlives the attribution in a scratch the
        next pass or the next cycle resets."""
        if len(batch) == 1:
            return [self._regeneration_pass(hook, scratch, base, batch)]
        for j in range(1, len(batch)):
            path = self.attribution_scratch(j)
            if path in self._worker_ready:
                continue
            T.scratch_prepare(self.cfg, base, path)
            ok, why = T.prepare_toolchain(self.cfg, path)
            if not ok:
                raise _ToolchainBroken(why)
            self._worker_ready.add(path)
        pool = ThreadPoolExecutor(max_workers=len(batch))
        try:
            return list(pool.map(lambda jm: self._regeneration_pass(hook, self.attribution_scratch(jm[0]), base, [jm[1]]),
                                 enumerate(batch)))
        finally:
            pool.shutdown(wait=True, cancel_futures=True)

    def _attribute_halving(self, hook, scratch, base, members):
        """One member whose tree fails alone, found by halving. The suspects are the members that merge alone
        (a merge, no regeneration, each). The assembled set is known to fail; its first half is regenerated
        assembled: when it fails the search follows it, otherwise the culprit is in the second half or the
        failure is an interaction, so the search follows the second half without assuming it fails. A single
        suspect is blamed only when its own tree has been seen to fail; a search that ends on one that passes
        alone names nobody. A culprit found is then checked against the base alone: a base that fails too is the
        regeneration's own failure, and nobody is named.

        One culprit per attribution: a second one stays in the set #546 re-gates, whose regeneration then fails
        again and ends the cycle with them in the queue; the next cycle attributes again. `serial` returns
        every member that fails alone at the cost of a regeneration per member."""
        suspects = []
        for m in members:
            T.scratch_prepare(self.cfg, base)
            verdict, detail = T.merge_into(self.cfg, scratch, m["tip"], message=f"member #{m['issue']} alone", phase="attribute")
            if verdict == "clean":
                suspects.append(m)
            else:
                self.log(f"regeneration attribution: #{m['issue']} does not merge alone ({verdict}: {detail[:120]}); not this failure's")
        known = len(suspects) == len(members)   # the same set, merged in the same order, as the failed assembly
        while len(suspects) > 1:
            half = suspects[:len(suspects) // 2]
            fails, why = self._regeneration_pass(hook, scratch, base, half)
            if fails is None:
                # a half that does not merge together cannot be judged; the culprit may be in it, so the
                # remaining suspects are each tried alone rather than the half being passed over
                self.log(f"regeneration attribution: {' '.join('#' + m['issue'] for m in half)} do not merge together "
                         f"(at {why}); trying the remaining {len(suspects)} alone")
                return self._attribute_serial(hook, scratch, base, suspects)
            if fails:
                suspects, known = half, True
            else:
                suspects, known = suspects[len(suspects) // 2:], False
        if not suspects:
            return []
        if not known:
            fails, _ = self._regeneration_pass(hook, scratch, base, suspects)
            if not fails:
                self.log("regeneration attribution: no member's tree reproduces the failure alone (an interaction between members); naming nobody")
                return []
        base_fails, _ = self._regeneration_pass(hook, scratch, base, [])
        if base_fails:
            self.log("regeneration attribution: the base alone fails the regeneration too; naming nobody")
            return []
        return suspects

    def continue_after_regen_return(self, members):
        """#546: the assembled regeneration failed, and the members whose tree fails it ALONE were returned. Every
        other member passed it alone, so this cycle re-assembles them without the returned ones and gates them now,
        rather than ending and leaving them to a re-plan on the next tick. A second regeneration failure on that
        set (an interaction between members) ends the cycle as before; a red gate is attributed or bisected.
        Returns the gate's verdict (None when nothing was gated), which then stands as the cycle's first verdict."""
        returned = self.regen_returned
        self.regen_returned = []
        rest = self.still_in(members)
        if not rest:
            return None
        self.log(f"regeneration returned {' '.join('#' + m['issue'] for m in returned)}; gating the remaining {len(rest)} in this cycle: "
                 + " ".join("#" + m["issue"] for m in rest))
        if not self.budget():
            return None
        v = self.gate_set(rest, replan=True)
        if v == "red":
            self.bisect_or_attribute(self.still_in(rest))
        elif v == "regen":
            self.regen_returned = []
            self.log("the re-assembled set could not be assembled or regenerated: the cycle ends, the rest stay in the queue")
        elif v not in ("green", "empty"):
            self.log(f"the re-assembled set's gate ended {v}: the cycle ends, the rest stay in the queue")
        return v

    def regenerate(self, scratch, base, assembled):
        """The project's regeneration on the ASSEMBLED tree, committed, so the tree the gate records is the
        tree it publishes. A failure names the members whose diff touches the files its output names; when
        it names nobody and the set has more than one member, each member is tried alone
        (attribute_regeneration) and the members whose own tree fails are returned to their owners; the cycle
        then re-assembles and gates the rest at once (#546, see continue_after_regen_return). A failure no member's tree reproduces is the train's own (a FaultError):
        the cycle ends, no member is blamed."""
        hook = self.rc.hooks.get("regenerate")
        if not hook:
            return
        r = self._run_regenerate_hook(hook, scratch, base)
        if r.returncode != 0:
            tail = (r.stdout + r.stderr).strip()
            last = tail.splitlines()[-1][:200] if tail else "(no output)"
            blamed = self.named_members(base, assembled, tail)
            if not blamed and len(assembled) > 1:
                sync = bool(LOCKFILE_SYNC_RE.search(tail))
                names = set(T.LOCKFILE_NAMES) | set(self.cfg.lockfile_checks)
                first = [m for m in assembled if self.lockfile_paths(base, m, names)] if sync else []
                alone = self.attribute_regeneration(hook, scratch, base, assembled, first=first)
                if alone:
                    for m in alone:
                        self._return_to_owner(m, f"the regeneration on the assembled tree failed (exit {r.returncode}: {last}), and it fails on this member's tree alone (merged onto `{self.cfg.ref}` by itself, then regenerated)", cause="regen", log_path=None,
                                              note=self.bot_note(m, "lockfile") if m["issue"] in self.lockfile_synced else "")
                    self.regen_returned = list(alone)   # #546: the cycle goes on with the members that passed alone
                    raise FaultError(f"regeneration failed (exit {r.returncode}): {last}; it fails alone for {', '.join('#' + m['issue'] for m in alone)}, returned to their owners; the rest are gated without them")
            raise FaultError(f"regeneration failed (exit {r.returncode}): {last}"
                             + (f"; members whose diff touches the files it names: {', '.join('#' + m['issue'] for m in blamed)}" if blamed else ""))
        if T.git(scratch, "status", "--porcelain").stdout.strip():
            T.git(scratch, "add", "-A", check=True)
            T.git(scratch, *IDENT, "commit", "-q", "-m", "regenerate on the assembled tree", check=True)

    # ----- the gate -----
    def gate_command(self, train, sha):
        q = shlex.quote
        c = self.cfg
        if self.rc.gate:
            return self.rc.gate.format(train=q(train), sha=q(sha), issue=q(self.rc.gate_issue), integration=q(c.integration), test_cmd=q(self.rc.test_cmd))
        cmd = (f"bash {q(str(SCRIPTS / 'merge-to-integration.sh'))} --feature {q(train)} --feature-sha {q(sha)} "
               f"--issue {q(self.rc.gate_issue)} --integration {q(c.integration)}")
        return cmd + (f" --test-cmd {q(self.rc.test_cmd)}" if self.rc.test_cmd else "")

    def run_gate(self, train, sha, tag, members=()):
        self.rc.gate_log_dir.mkdir(parents=True, exist_ok=True)
        log_path = self.rc.gate_log_dir / f"{train.replace('/', '-')}-{tag}.log"
        t0 = time.time()
        # The gate learns whose batch it is: merge-to-integration.sh then writes its landing-timings batch row
        # under the train's id with these members (stage seconds, discarded gate time, re-syncs), instead of
        # a solo batch of the gate issue beside the train's own row, which counted every gate twice. The
        # members are the SET BEING GATED, passed in: the record's `gating` status is not reset on the half a
        # bisection holds out, so reading it named siblings the gate never saw.
        env = {**self._ledger_env(), "AUTOCODER_LANDING_BATCH": train.replace("/", "-"),
               "AUTOCODER_LANDING_MEMBERS": ",".join(str(m["issue"]) for m in members)}
        self.gate_t0 = t0   # the gate's own log, read when its waiter dies by signal (#517), is this gate's only if written since
        self.gate_ident = (train, sha)   # ... and only if it names this gate's train branch or sha (#517 review)
        # #523: the gate runs in a process group of its own, named in gate.pid, so `stop-gate` can stop all of it
        # (and only it) after writing its marker. A marker left from an earlier gate never judges this one.
        self.state.dir.mkdir(parents=True, exist_ok=True)
        (self.state.dir / GATE_STOP).unlink(missing_ok=True)
        pidfile = self.state.dir / GATE_PID
        keep_pidfile = False
        with open(log_path, "w") as lf:
            # #558 review: a stop that lands between the launch and the record is held until the record names the gate
            _SIGNALS["defer"] += 1
            deferred = True
            try:
                proc = subprocess.Popen(["bash", "-c", self.gate_command(train, sha)], stdout=lf, stderr=subprocess.STDOUT,
                                        cwd=str(self.cfg.repo), env=env, start_new_session=True)
            except BaseException:
                _SIGNALS["defer"] -= 1
                raise
            try:
                # the start time beside the pid: stop_gate signals only this process, never one reusing a pid left
                # in a pidfile that a killed daemon could not remove (#523 review)
                start = _proc_start(proc.pid)
                pidfile.write_text(f"{proc.pid} {start}\n")
                # #558: the cycle record names the live gate, so a daemon stopped mid-gate leaves enough to find it
                if self.record:
                    self.record["gate"] = {"pid": proc.pid, "start": start, "pidfile": str(pidfile), "log": str(log_path),
                                           "train": train, "sha": sha, "tag": tag, "startedAt": now_iso(),
                                           "members": [str(m["issue"]) for m in members]}
                    self.state.save_cycle(self.record)
                deferred = False          # first: a signal between the two must not decrement twice in finally
                _SIGNALS["defer"] -= 1
                _raise_pending_stop()   # a stop that arrived meanwhile ends the follower here, the gate recorded
                code = proc.wait()
            except FollowerStopped as e:
                # #558: the daemon got SIGTERM or SIGINT. The gate is not ended: it runs on in its own process group,
                # records its own verdict, and gate.pid and the record's `gate` entry still name it. No batch row is
                # written for it here (the exception skips judge and the timing row), so it is never `aborted`.
                keep_pidfile = True
                if self.record.get("gate"):
                    self.record["gate"]["followerStopped"] = {"ts": now_iso(), "signal": e.name}
                    self.state.save_cycle(self.record)
                self.log(f"{e.name}: stopped following the gate and left it running ({describe_gate(self.record.get('gate') or {'pid': proc.pid, 'tag': tag, 'train': train, 'log': str(log_path)})})")
                raise
            except BaseException:
                # anything else that ends the waiter (a Ctrl-C of a hand `run`): take the gate's group with it, as
                # subprocess.run took the gate
                try:
                    os.killpg(proc.pid, 9)
                except OSError:
                    pass
                proc.wait()
                raise
            finally:
                if deferred:
                    _SIGNALS["defer"] -= 1   # a stop still pending is raised at the daemon's next check
                if not keep_pidfile:
                    pidfile.unlink(missing_ok=True)
                    if self.record.pop("gate", None) is not None:
                        self.state.save_cycle(self.record)
        self.gates += 1
        return code, log_path, int(time.time() - t0)

    def judge(self, rc_code, log_path, members):
        """'green' | 'empty' | 'infra' | 'flaky' | 'red-base' | 'red' | 'abandoned' from the exit code, the log and
        git (a gate that pushed landed the members whatever it printed afterwards; a gate whose rebase left
        nothing to land is `empty`, a terminal verdict that blames nobody and is never bisected). #523: a gate
        stopped from outside (`stop-gate`'s marker), or one that ended with no verdict line of its own, is
        `abandoned`: nobody blamed, returned, bisected or re-gated."""
        text = Path(log_path).read_text(errors="replace")
        T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
        verdict, line = self._classify(rc_code, text, members)
        if verdict != "green":
            stopped = self.take_stop_marker()
            if stopped is not None:
                return "abandoned", f"stopped from outside: {stopped}" if stopped else "stopped from outside"
        if verdict != "signal":
            return verdict, line
        # #517: the waiter died by signal (a host sweep killed it), so its relay stopped short; the gate itself may
        # have decided, or may still be running and land. Its own log is judged with the same rules, after a fresh
        # fetch (a gate child that outlived the waiter may have pushed since).
        own = self.gate_own_log(text)
        if own:
            T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
            verdict, line = self._classify(rc_code, text + "\n" + own.read_text(errors="replace"), members, own=True)
            if verdict != "signal":
                self.log(f"the gate's waiter ended by signal (exit {rc_code}) before relaying the verdict; the gate's own log {own} has it: {verdict}")
                return verdict, line
        return "abandoned", f"the gate ended by signal (exit {rc_code}) with no verdict"

    def take_stop_marker(self):
        """The reason `stop-gate` wrote for this gate ('' when it gave none), consumed; None when nobody stopped it.
        A marker older than this gate's start is an earlier gate's and is removed unread."""
        p = self.state.dir / GATE_STOP
        try:
            mtime = p.stat().st_mtime
        except OSError:
            return None
        since = getattr(self, "gate_t0", None)
        try:
            reason = (_read_json(p, {}) or {}).get("reason", "") if since is not None and mtime >= since - 1 else None
        finally:
            p.unlink(missing_ok=True)
        return reason

    def gate_own_log(self, text):
        """The detached gate's own log (#517): the path a consumer gate wrapper names in its `gate launched: ... log
        <path>` line, else merge-launch.sh's `autocoder-merge-<repo-id>-<issue>.log` (or a project launcher's
        `autocoder-merge-<issue>.log`) for the gate issue in the gate dirs, written since this gate started."""
        named = GATE_LAUNCHED_RE.findall(text)
        if named and Path(named[-1]).is_file():
            return Path(named[-1])
        since = getattr(self, "gate_t0", None)
        if since is None:
            return None   # no gate of this cycle's started: a log found by name could be any earlier gate's
        names = [f"autocoder-merge-{self.repo_id}-{self.rc.gate_issue}.log"] if self.repo_id else []
        names.append(f"autocoder-merge-{self.rc.gate_issue}.log")
        found = []
        for d in T.default_gate_dirs():
            for n in names:
                p = d / n
                try:
                    if p.is_file() and p.stat().st_mtime >= since - 1 and self._names_this_gate(p):
                        found.append(p)
                except OSError:
                    continue
        return max(found, key=lambda p: p.stat().st_mtime) if found else None

    def _names_this_gate(self, path):
        """A log found by name is shared by every gate of the gate issue on the repo: it is this gate's only when it
        names this gate's train branch or the sha it gated (merge-to-integration.sh prints both). A prior gate that
        outlived its own killed waiter keeps writing the same file, and its refusal must never return these members."""
        train, sha = getattr(self, "gate_ident", ("", ""))
        if not train and not sha:
            return False
        text = path.read_text(errors="replace")
        return bool(train and train in text) or bool(sha and len(sha) >= 7 and sha[:10] in text)

    def _classify(self, rc_code, text, members, own=False):
        """judge()'s rules over one text. `signal`: ended by a signal with no verdict line of its own (with `own`,
        the text includes the gate's own log, whose red counts only once the gate wrote its refusal)."""
        if rc_code == 0 and LANDED_RE.search(text):
            return "green", ""
        if members and all(tip_landed(self.cfg, m["tip"]) for m in members):
            return "green", ""
        empty = re.compile(self.rc.empty_pattern, re.M).search(text)
        if empty:
            return "empty", empty.group(0)[:300]
        infra = re.compile(self.rc.infra_pattern, re.M).search(text)
        if infra:
            return "infra", infra.group(0)[:300]
        flaky = FLAKY_RE.search(text)
        if flaky:
            return "flaky", flaky.group(0)[:300]
        red_base = RED_BASE_RE.search(text)
        if red_base:
            return "red-base", red_base.group(0)[:300]
        red_files = retest_red_base(text)
        if red_files:
            return "red-base", f"red base: {' '.join(red_files)} (the gate's retest: fails on origin/{self.cfg.integration} too)"[:300]
        first = next((ln for ln in text.splitlines() if ERROR_LINE_RE.match(ln)), "")
        if (rc_code < 0 or rc_code > 128) and (not first or (own and not GATE_REFUSED_RE.search(text))):
            # Ended by a signal (a memory-cap kill, a host shutdown) with no verdict line of its own: the
            # host, not the tree, stopped it; nobody is blamed, bisected or held out.
            return "signal", ""
        if not first:
            # #523: no verdict line of its own (no `::error::`, no `❌`, no landing) is no verdict: a runner stopped
            # from outside, or one that died before deciding. Judging it red blamed the newest members, returned
            # them and re-trained the rest on a set nobody chose.
            return "abandoned", f"the gate exited {rc_code} with no verdict line"
        return "red", first[:300]

    def gate_set(self, members, first=False, replan=False):
        """Assemble and gate one set. Lands it on green. Returns 'green', 'red', 'infra', 'flaky', 'red-base', 'regen',
        'empty' (nothing to land: the members are marked landed nothing and dropped at their tips), 'conflicted'
        (every member conflicted at assembly and was returned; nothing gated, #522), 'withdrawn' (a first or re-planned
        set only: every member was held or withdrawn before its gate, #519, #524) or 'abandoned' (#523: stopped from
        outside or no verdict of its own; the cycle ends with every member in the queue)."""
        regates = {"infra": self.rc.infra_regates, "flaky": self.rc.flaky_regates}
        while True:
            if first or replan:
                # #519, #524: the first set is the plan's, listed minutes ago, and a re-planned set (the rest after a
                # return, a suspect gated alone) reuses the plan's members; before each assembly, including an infra
                # or flaky re-gate, the overrides and each member's labels are read again. A bisection's sets are
                # not re-read: a member leaving one would break the red-by-inference step.
                members = self.refresh_members(members)
                if not members:
                    return "withdrawn"
            t_asm = time.time()
            try:
                train, sha, assembled, _ = self.assemble(members)
            except FaultError as e:
                self.log(f"planner/scratch fault, nobody is blamed: {e}")
                self.say.report(f"train not gated: {e}")
                return "regen"
            if not assembled:
                return "conflicted"   # everything conflicted and was returned; nothing gated (#522: not a green batch)
            members = assembled
            self._set_status(members, "gating")
            for m in members:
                self.state.launched(m["issue"], m["tip"][:10])
            batch_id = train.replace("/", "-")
            assembly_s = int(time.time() - t_asm)
            for m in members:
                self.timing("change", "--issue", m["issue"], "--event", "batched", "--batch", batch_id)
            gate_since = now_iso()
            code, log_path, gate_s = self.run_gate(train, sha, f"g{self.gates + 1}", members)
            verdict, line = self.judge(code, log_path, members)
            verdict = self.settle(train, members, verdict, line, log_path, gate_s, gate_since, assembly_s, regates)
            if verdict != "regate":
                return verdict

    def settle(self, train, members, verdict, line, log_path, gate_s, gate_since, assembly_s, regates):
        """Act on one gate's verdict (gate_set's, or a re-attached gate's, #559): the log line, the batch row, the
        landing, the report, the train branch. Returns the verdict, or `regate` while `regates` (`infra`, `flaky`:
        the re-gates left, decremented here) allows the same set again."""
        self.log(f"{train} ({' '.join('#' + m['issue'] for m in members)}): gate {verdict}" + (f" ({line})" if line else ""))
        batch_id = train.replace("/", "-")
        member_ids = ",".join(m["issue"] for m in members)
        # The train's batch row: assembly and gate seconds and the verdict it judged. The gate wrote the same
        # id with the seconds it measured and its stages; the report merges the two. A green batch gets a second
        # row with the publish seconds once the close-out is done.
        self.timing("batch", "--batch", batch_id, "--members", member_ids, "--assembly-s", assembly_s, "--gate-s", gate_s,
                    "--verdict", BATCH_VERDICTS[verdict],
                    *(["--cause", BATCH_CAUSES[verdict]] if verdict in BATCH_CAUSES else []), *self.fill_row)
        self.fill_row = []   # #555: the wait was before the first set; a re-gate or a bisection's set waited for nothing
        if verdict in ("infra", "abandoned"):
            self.gate_end_event(gate_since, train, gate_s, line)
        if verdict == "green":
            landed = T.git(self.cfg.repo, "rev-parse", self.cfg.ref).stdout.strip()
            t_pub = time.time()
            self.publish(train, members, landed, log_path)
            self.timing("batch", "--batch", batch_id, "--members", member_ids, "--publish-s", int(time.time() - t_pub), "--verdict", "green")
            return "green"
        T.git(self.cfg.repo, "push", "-q", self.cfg.remote, "--delete", train)
        if verdict == "empty":
            self.land_nothing(train, members, line, log_path)
            return "empty"
        kept = self.keep_log(log_path, train)
        # A pass that did not land ends with the fast lane drained: a documents-only commit never re-gates
        # anyone, so it lands between two gate passes instead of waiting for the whole cycle (a bisecting
        # cycle runs for hours; the lane starved behind it, laird/agents#379).
        self.drain_lane()
        if verdict == "abandoned":
            # #523: stopped from outside, or no verdict of its own: it says nothing about the members. Nobody
            # is blamed, returned, bisected or re-gated, and the cycle ends here (budget() refuses the rest).
            self.abandoned = line
            self.log(f"gate abandoned ({line}): the cycle ends; nobody blamed, returned, bisected or re-gated; every member stays in the queue at its tip")
            self.say.report(f"{train}: gate abandoned (`{line[:200]}`, log `{kept}`): it was stopped from outside or ended with no verdict line of its own, so it says nothing about its members. Nobody is blamed, returned, bisected or re-gated; every member stays in the queue at its tip.")
            return "abandoned"
        # Only a red that can be attributed is the red a bisection cites: an infrastructure refusal or a
        # flake says nothing about the members and must not overwrite the line a later return names
        # (a member was once returned "by elimination" citing an INFRASTRUCTURE line, laird/agents#382).
        if verdict not in ("infra", "flaky"):
            self.record["lastRed"] = {"train": train, "line": line, "log": str(kept)}
        if verdict == "infra":
            if regates["infra"] > 0:
                regates["infra"] -= 1
                self.log(f"infrastructure red: re-gating the same {len(members)} member(s) once; nobody is dropped, held out or bisected")
                self.say.report(f"{train}: infrastructure red (`{line[:200]}`); re-gating the same members once.")
                return "regate"
            return "infra"
        if verdict == "flaky":
            # The gate re-ran the failing files on the same tree and they passed: the failure did not
            # reproduce, so it is nobody's. The same set is re-gated once (never bisected, nobody returned);
            # a second flaky verdict ends the cycle with everyone in the queue, and the report names the
            # flaky files so the flake is filed rather than landed over (laird/agents#378).
            if regates["flaky"] > 0:
                regates["flaky"] -= 1
                self.log(f"flaky red: the failing files passed on a second run of the same tree; re-gating the same {len(members)} member(s) once; nobody is dropped, held out or bisected")
                self.say.report(f"{train}: flaky red (`{line[:200]}`): the failing files passed on a second run of the same tree; re-gating the same members once. File the flake; it is never landed over.")
                return "regate"
            self.say.report(f"{train}: flaky red twice (`{line[:200]}`): the cycle ends with every member in the queue, unfaulted; file the flake.")
            return "flaky"
        if verdict == "red-base":
            base_red = red_base_files(log_path.read_text(errors="replace"))
            self.red_base_hook(train, line, kept, base_red)
            self.reoffer_on_red_base(base_red)
            self.log(f"red {self.cfg.integration}, not a member's: the gate re-ran the failing file(s) on {self.cfg.ref} alone and they fail there too; nobody is dropped, held out, bisected or re-gated")
            self.say.report(f"{train}: red `{self.cfg.integration}`, not a member's (`{line[:200]}`). The gate re-ran the file(s) that failed on the integrated tree on `{self.cfg.ref}` alone and they fail there too, so no member owns this red: nobody dropped, held out or re-gated (it would fail the same way on the same base); every member stays in the queue as it is. Open or cite the issue for red `{self.cfg.integration}` and fix it forward; the next train takes them.")
            return "red-base"
        return "red"

    @staticmethod
    def still_in(members):
        """The members a re-planned gate did not leave out (#524 review): one it held, found withdrawn or returned for
        a conflict at its assembly is not bisected or attributed afterwards, as the first set's are not."""
        return [m for m in members if m["status"] not in ("withdrawn", "held", "returned")]

    def refresh_members(self, members):
        """#524: the members still to gate, read again right before an assembly: one `hold` row in the overrides file
        now names is left out (logged `held during the cycle`, marked `held`, its launched marker cleared, so it
        waits in the queue at its tip), one withdrawn is left out as drop_withdrawn says, and a `first` row added
        since the plan moves its member to the front."""
        ov = T.Overrides.read(self.cfg.overrides)
        held = [m for m in members if m["issue"] in ov.hold]
        for m in held:
            self.log(f"#{m['issue']} {m['branch']}: held during the cycle ({ov.hold[m['issue']] or 'no reason given'}); not gated")
        if held:
            self._set_status(held, "held", "held during the cycle")
            self.state.unlaunch(held)
        kept = self.drop_withdrawn([m for m in members if m not in held])
        return sorted(kept, key=lambda m: ov.first_rank(m["issue"]))   # stable: plan order among equals

    def drop_withdrawn(self, members):
        """The members still READY, each re-read on its own (#519). A withdrawn one is logged, marked `withdrawn`
        in the cycle record and left with no `launched` marker, so a later READY at the same tip is taken as new;
        it is neither dropped nor told anything: whoever withdrew it already knows."""
        kept, gone = [], []
        for m in members:
            why = T.withdrawn(self.cfg, m["issue"])
            if why:
                gone.append(m)
                self.log(f"#{m['issue']} {m['branch']}: withdrawn between list and launch ({why}); not gated")
            else:
                kept.append(m)
        if gone:
            self._set_status(gone, "withdrawn", "withdrawn between list and launch")
            self.state.unlaunch(gone)
        return kept

    def land_nothing(self, train, members, line, log_path):
        """The gate's rebase dropped every commit as already upstream: the set's net change against the
        integration branch is nothing (regenerated files put back by the regeneration, or work already
        there). Terminal: every member is marked `landed nothing`, told once, dropped at its tip (the queue
        reads `train-dropped` and never plans that tip again); nothing is closed, nobody is bisected."""
        kept = self.keep_log(log_path, train)
        c = self.cfg
        for m in members:   # dropped FIRST: a death between the two must not offer the tip again
            self.state.drop(m["issue"], m["tip"][:10], NOTHING_LANDED)
        self._set_status(members, "nothing", NOTHING_LANDED)
        for m in members:
            self.timing("change", "--issue", m["issue"], "--event", "returned", "--cause", "other")
            self.say.say(m["issue"], f"{NOTHING_LANDED}: `{m['branch']}` @ `{m['tip'][:10]}` was in **{train}**, whose landing "
                         f"left nothing to land (`{line[:160]}`). The train's net change against `{c.ref}` is empty: a change to a "
                         f"regenerated file is put back by the regeneration, and work already on `{c.integration}` adds nothing. "
                         f"Not closed, not bisected; no train takes this tip again. If the branch should change a source, "
                         f"change it and post a new READY; otherwise close this issue by hand. Gate log: `{kept}` on the gate host.")
        self.say.report(f"{train}: nothing to land ({' '.join('#' + m['issue'] for m in members)}; `{line[:160]}`): "
                        f"every member marked landed nothing and dropped at its tip; no bisection.")
        self.log(f"{train}: nothing to land; {len(members)} member(s) marked landed nothing, no bisection")
        self.drain_lane()

    def keep_log(self, log_path, train):
        dest = self.rc.cfg.state_dir / "logs" / f"{train.replace('/', '-')}.red.log"
        dest.parent.mkdir(parents=True, exist_ok=True)
        if Path(log_path) != dest:
            shutil.copy(log_path, dest)
        return dest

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
                           env={**os.environ, "AUTOCODER_TRAIN_MEMBERS": rows, "AUTOCODER_TRAIN_BASE": base})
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
            v = self.gate_set([m], replan=True)
            if v == "red":
                before = f" It failed on `{self.cfg.ref}` after {', '.join('#' + x['issue'] for x in landed)} landed alone ahead of it, so the defect may be the combination with them; the fix belongs on this branch." if landed else ""
                self._return_to_owner(m, f"the gate failed and the failure named this branch among {len(order)} suspects ({why[m['issue']]}); gated alone, this branch reproduces it: `{self.record['lastRed']['line'][:200]}`.{before}",
                                      cause="defect", log_path=self.record["lastRed"]["log"])
                left = order[i + 1:] + rest
                self.log(f"#{m['issue']} reproduces the red alone and is returned; " + (f"re-gating the remaining {len(left)} as a new set" if left else "nothing left to gate"))
                if left and self.budget() and self.gate_set(left, replan=True) == "red":
                    self.bisect_or_attribute(self.still_in(left))
                return
            if v in ("green", "empty"):
                landed.append(m)
                continue
            if v in ("conflicted", "withdrawn"):
                continue   # returned for a conflict at its assembly (#522), or held or withdrawn since (#524)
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

    def bisect(self, members):
        """members is known red. Never lands untested work: a half is gated, or red by inference."""
        if len(members) == 1:
            m = members[0]
            red = self.record["lastRed"]
            self._return_to_owner(m, f"the gate failed with this branch in the set and passed without it (found by elimination or alone): `{red['line'][:200]}`.", cause="defect", log_path=red["log"])
            return
        half = (len(members) + 1) // 2
        a, b = members[:half], members[half:]
        if not self.budget():
            return
        va = self.gate_set(a)
        if va in ("green", "empty", "conflicted") and len(self.still_in(a)) < len(a):
            # #528: a member of `a` conflicted at its assembly and was returned, so `a` was never gated as it stood
            # in the red set: the red may have been that member's. `b` is gated on its own instead of being red by
            # inference (a green `b` lands; a red one is bisected).
            self.log(f"half {' '.join('#' + m['issue'] for m in a)} lost member(s) to a conflict at assembly: gating "
                     f"{' '.join('#' + m['issue'] for m in b)} on its own rather than inferring it red")
            if self.budget() and self.gate_set(b) == "red":
                self.bisect(self.still_in(b))
        elif va in ("green", "empty"):
            self.bisect(b)          # b is red by inference (an empty half carried none of the set's change)
        elif va == "red":
            self.bisect(self.still_in(a))
            if self.budget():
                vb = self.gate_set(b)
                if vb == "red":
                    self.bisect(self.still_in(b))
        # infra / flaky / regen / abandoned: the cycle ends with everything undecided left in the queue

    # ----- publish and close-out -----
    def publish(self, train, members, landed, log_path):
        """Each member is proven against the LANDED commit (not the moving integration branch), closed out
        with the proof that applied, and only then the project's `landed` hook runs, once per landing."""
        c = self.cfg
        T.git(c.repo, "fetch", c.remote, "-q")
        red_base = RED_BASE_RE.search(Path(log_path).read_text(errors="replace")) if log_path else None
        if red_base:
            self.log(f"{train} landed on a red {c.integration}: {red_base.group(0)[:200]}")
            self.say.report(f"{train}: landed on a RED `{c.integration}` (`{red_base.group(0)[:200]}`): the file(s) that failed on the integrated tree fail on `{c.ref}` alone too, so that red is the integration branch's, not this train's; it was red before this landing and is red after it. Open or cite its issue and fix it forward.")
        proofs = {m["issue"]: T.landing_proof(c, m["tip"], landed) for m in members}
        unlanded = [m for m in members if not proofs[m["issue"]]]
        for m in members:
            if m in unlanded:
                continue
            self._close_out(m, landed, train, proofs[m["issue"]])
        if unlanded:
            named = []
            for m in unlanded:
                gap = T.landing_gap(c, m["tip"], landed)
                named.append(f"#{m['issue']}" + (f" ({gap})" if gap else ""))
            missing = ", ".join(named)
            self.log(f"{train}: the gate says landed but {missing} is not in {c.ref}: not closed, left in the queue")
            self._set_status(unlanded, "requeued", "not found in the integration branch after the gate; nothing closed")
            self.say.report(f"{train}: landed `{landed[:10]}` but {missing} is not in the integration branch; nothing closed for them.")
        else:
            self.say.report(f"{train}: landed `{landed[:10]}`: {' '.join('#' + m['issue'] for m in members)}")
        T.git(c.repo, "push", "-q", c.remote, "--delete", train)
        self.landed_hook(train, [m for m in members if m not in unlanded], unlanded, landed)

    def reoffer_on_red_base(self, base_red):
        """#516: a member dropped for failing files this gate proved red on the base alone was returned for the
        integration branch's red, not its own: re-offer it at the tip it has, with a note, without a re-bank."""
        red = set(base_red)
        why = f"re-offered: a later gate proved the failing file(s) red on `{self.cfg.integration}` alone"
        for issue, tip in T.reoffer_drops(self.cfg, lambda files, at: set(files) <= red, why):
            self.log(f"re-offered #{issue} @ {tip}: its drop's failing files are red on {self.cfg.ref} alone")
            self.say.say(issue, f"re-offered at `{tip}`: the failure it was returned for is red on `{self.cfg.integration}` alone "
                                f"(a later gate's retest), so it was not this branch's. The next train offers it as it is; no re-bank needed.")

    def red_base_hook(self, train, line, log_path, files):
        """The project's red-base close-out (#7130): file or reuse its red-integration issue, name the files. Run in
        the repo with the train, the base, the files and the kept log in its environment. It cannot change the
        verdict: a failure is logged and reported, the members stay in the queue unfaulted."""
        hook = self.rc.hooks.get("redBase")
        if not hook:
            return
        env = {**os.environ, "AUTOCODER_TRAIN_BRANCH": train, "AUTOCODER_TRAIN_BASE": self.record.get("base", ""),
               "AUTOCODER_TRAIN_INTEGRATION": self.cfg.integration, "AUTOCODER_RED_BASE_FILES": "\n".join(files),
               "AUTOCODER_RED_BASE_LINE": line, "AUTOCODER_RED_BASE_LOG": str(log_path or "")}
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo), env=env)
        if r.returncode != 0:
            tail = ((r.stdout + r.stderr).strip().splitlines() or ["(no output)"])[-1][:200]
            self.log(f"redBase hook exited {r.returncode} for {train} (the members stay in the queue unfaulted): {tail}")
            self.say.report(f"{train}: the `redBase` hook exited {r.returncode} (`{tail}`); file or cite the issue for red `{self.cfg.integration}` by hand.")

    def landed_hook(self, train, members, unlanded, landed):
        """The project's close-out after a landing (an upstream sync, a drift check, a deploy note), run in
        the repo with the landing in its environment: the integration branch moved, whether or not every
        member was proven in it. It cannot unland anything: a failure is logged and reported, the members
        stay closed."""
        hook = self.rc.hooks.get("landed")
        if not hook:
            return
        rows = lambda ms: "\n".join(f"{m['issue']}\t{m['tip']}\t{m['branch']}" for m in ms)
        env = {**os.environ, "AUTOCODER_TRAIN_LANDED": landed, "AUTOCODER_TRAIN_BASE": self.record.get("base", ""),
               "AUTOCODER_TRAIN_BRANCH": train, "AUTOCODER_TRAIN_INTEGRATION": self.cfg.integration,
               "AUTOCODER_TRAIN_MEMBERS": rows(members), "AUTOCODER_TRAIN_UNLANDED": rows(unlanded)}
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(self.cfg.repo), env=env)
        if r.returncode != 0:
            tail = ((r.stdout + r.stderr).strip().splitlines() or ["(no output)"])[-1][:200]
            self.log(f"landed hook exited {r.returncode} after {train} landed as {landed[:10]} (the landing stands): {tail}")
            self.say.report(f"{train}: the `landed` hook exited {r.returncode} after `{landed[:10]}` landed (`{tail}`); the landing stands, run the hook by hand.")

    def _close_out(self, m, landed, train, proof="ancestor", landed_is_this=True):
        c = self.cfg
        cur = remote_tip(c, m["branch"])
        kept = bool(cur) and not T.landing_proof(c, cur, landed)
        self._set_status([m], "landed", landed[:10])
        self.landed_total.append(m["issue"])
        self.timing("change", "--issue", m["issue"], "--event", "landed", "--batch", train.replace("/", "-"), *(["--sha", landed] if landed_is_this else []))
        # A member labelled with a `keepOpenOnLandLabels` entry has a second half after the landing (#532): the
        # landing comment is posted, the issue is parked under `awaiting-integration` (out of the queue; the
        # sentinels leave it alone) and a person closes it when that half is done.
        hold = T.kept_open_by(c, m["issue"])
        note = (f" Kept open: {', '.join(f'`{lb}`' for lb in hold)}; close it when that half is done." if hold
                else " Kept open: its labels could not be read to check `keepOpenOnLandLabels`; close it by hand if no second half is pending." if hold is None else "")
        hold = hold is None or bool(hold)
        self.say.say(m["issue"], f"landed on `{c.integration}` as `{landed[:10]}` in **{train}** (the tested tree is the published tree; landing proof: {proof}). Branch `{m['branch']}` @ `{m['tip'][:10]}` merged"
                     + (f"; origin/{m['branch']} kept at `{cur[:10]}` (moved after the plan, not in the train: re-bank it if it adds work)." if kept else " and deleted.")
                     + note, close=not hold)
        if hold:
            self._park_kept_open(m["issue"])
        try:
            T.reopen_if_newer_ready(c, m["issue"], m["branch"], landed, who=self.rc.swarm, kept_open=hold)   # the train's prefix, so the queue never reads it as a READY
        except RuntimeError as e:
            self.log(f"could not check #{m['issue']} for a newer READY ({e}); reopen it by hand if its newest READY names another branch")
        # A dependency-bot tracking issue (train_depbot): its PR is closed naming the landed sha BEFORE the branch goes, so
        # the PR reads closed-by-the-train, never closed-because-the-branch-vanished. A branch kept (moved after the plan)
        # keeps its PR open too: the next pass sees an open PR on a closed tracking issue and says so for a person.
        if not kept:
            D.close_landed_pr(c, self.depbot, m["issue"], landed, m["branch"], train=train, log=self.log)
        if cur and not kept:
            T.git(c.repo, "push", "-q", c.remote, "--delete", m["branch"], f"--force-with-lease=refs/heads/{m['branch']}:{cur}")

    def _park_kept_open(self, issue):
        """Landed but kept open (#532): out of the queue (no ready labels, no claim label) and parked under
        `awaiting-integration`, so no worker claims landed work. A refused label write is logged, never fatal."""
        for args in [("--add-label", "awaiting-integration")] + [("--remove-label", lb) for lb in [*self.cfg.ready_labels, "working", "merging"]]:
            r = T.tracker(self.cfg, "issue_update", str(issue), *args, check=False)
            if r.returncode != 0 and args[0] == "--add-label":
                self.log(f"could not park kept-open #{issue} under awaiting-integration; label it by hand so no worker claims it")

    def _return_to_owner(self, m, why, cause, log_path, drop=True, note=""):
        self._set_status([m], "returned", why[:200])
        self.returned_total.append(m["issue"])
        if drop:
            files = failing_test_files(Path(log_path).read_text(errors="replace")) if log_path and Path(log_path).is_file() else []
            self.state.drop(m["issue"], m["tip"][:10], why[:200], files)
        else:
            self.state.unlaunch([m])   # not dropped, and never left `awaiting its gate`
        self.timing("change", "--issue", m["issue"], "--event", "returned", "--cause", cause)
        keep = f" The gate log is kept at `{log_path}` on the gate host." if log_path else ""
        then = (f" Reproduce on the branch merged with `{self.cfg.ref}`, fix, push with lease, post READY; the next train takes it at its new tip." if drop else
                " Named by the path scan only, so it is not dropped at this tip: the next train offers it once more as it is. If the "
                "failure is this branch's, fix, push with lease and post READY; a second path-scan return at this tip drops it.")
        self.say.say(m["issue"], f"returned: `{m['branch']}` @ `{m['tip'][:10]}`: {why}{keep}{then}{note}")
        self.log(f"returned #{m['issue']} ({m['branch']} @ {m['tip'][:10]}): {why[:160]}")


class FaultError(Exception):
    """The train's own machinery failed (scratch, toolchain, regeneration, push): no member is to blame."""


# ── the daemon: launch a cycle whenever the queue has a launchable item ──────────────────
def _lift_pending_line(cfg, sha) -> str:
    """The #428 lift line, unless the CI watch has already judged this sha (then the watch's own line stands)."""
    rec = T.ci_watch_read(cfg).get(sha)
    if isinstance(rec, dict) and rec.get("conclusion"):
        return ""
    return f"hold lifted: fix landed {sha} (CI verdict pending)"


def _runs_from_gh(payload):
    try:
        data = json.loads(payload or "[]")
    except json.JSONDecodeError:
        return None
    if isinstance(data, dict):
        data = data.get("workflow_runs") or data.get("jobs") or []
    return data if isinstance(data, list) else None


def _gh(repo, args, timeout=30):
    """One `gh` invocation. (stdout, None) or (None, error). A missing `gh` is 'no gh', not a failure of the tip."""
    try:
        r = subprocess.run(["gh", *args], cwd=str(repo), capture_output=True, text=True, timeout=timeout)
    except FileNotFoundError:
        return None, "no gh"
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, str(e)
    if r.returncode != 0:
        return None, (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[-1][:300]
    return r.stdout, None


def _run_jobs(repo, run):
    """Jobs of one run: the list payload's `jobs` when it carries them, else `gh run view`."""
    if isinstance(run.get("jobs"), list):
        return run["jobs"], None
    run_id = run.get("databaseId") or run.get("id")
    if not run_id:
        return [], None
    out, err = _gh(repo, ["run", "view", str(run_id), "--json", "jobs"])
    if err:
        return None, err
    jobs = _runs_from_gh(out)
    if jobs is None:
        return None, "unreadable jobs JSON"
    return jobs, None


def _on_branch(run, integration):
    branch = run.get("headBranch") or run.get("head_branch")
    return not (integration and branch and branch != integration)


def _clean_ci_label(value) -> str:
    """Workflow and job names are chosen by whoever can edit the workflow file. Strip what would leave
    a code span, mention someone, or add a new line, the same way ci-watch.sh does, before a comment."""
    return re.sub(r"[`@\[\]<>\r\n\t]", " ", str(value or ""))[:100].strip()


def query_ci(repo, integration, sha, jobs=()) -> dict | None:
    """The CI verdict of `sha` on `integration`, or None when there is no verdict yet (no runs, still
    running, `gh` missing, or the forge could not be read). `jobs` (the ones the red named) judges only
    those jobs, so a different red job does not put the hold back (#429).

    A completed red wins even when another run is still in progress: waiting out that run would leave
    the queue launching onto a tip CI has already failed. Green requires every named job to have
    finished successfully. With no named job, every run must have finished and at least one be a
    success; a skipped or cancelled sibling is not a red.

    Returns {conclusion, run_id, run_name, job}. `conclusion` is `success` or a member of
    `RED_CI_CONCLUSIONS`. Cancelled-only runs are not a verdict. `run_name` and `job` are cleaned."""
    # `jobs` is not a `run list` field (gh rejects the query). A named job is read with `run view`,
    # unless the payload already carries `jobs` (a fixture).
    out, err = _gh(repo, ["run", "list", "--commit", sha, "--branch", integration, "--limit", "100",
                          "--json", "databaseId,conclusion,name,status,headBranch"])
    if err or out is None:
        return None
    runs = _runs_from_gh(out)
    if runs is None:
        return None
    runs = [r for r in runs if isinstance(r, dict) and _on_branch(r, integration)]
    if not runs:
        return None
    if jobs:
        verdict = _judge_named_jobs(repo, runs, list(jobs))
    else:
        verdict = _judge_runs(runs)
    if not verdict:
        return None
    verdict["run_name"] = _clean_ci_label(verdict.get("run_name"))
    verdict["job"] = _clean_ci_label(verdict.get("job"))
    return verdict


def _judge_runs(runs):
    """Commit-level verdict. A completed red is a verdict even if a sibling run has not finished.

    Green is one completed success and no red, once every run has finished. A skipped or cancelled
    sibling judged nothing (ci-watch.sh, landing-report.judge_runs). All skipped or cancelled is no verdict."""
    red = [r for r in runs if (r.get("status") or "") == "completed" and (r.get("conclusion") or "") in T.RED_CI_CONCLUSIONS]
    if red:
        return _ci_record(red[0], red[0].get("conclusion"), "")
    if any((r.get("status") or "") != "completed" for r in runs):
        return None
    green = [r for r in runs if (r.get("conclusion") or "") == "success"]
    if green:
        return _ci_record(green[-1], "success", "")
    return None


def _ci_record(run, conclusion, job):
    return {"conclusion": conclusion, "run_id": str(run.get("databaseId") or run.get("id") or ""),
            "run_name": str(run.get("name") or ""), "job": job or ""}


def _judge_named_jobs(repo, runs, wanted):
    """Verdict over every job the red named. One completed red among them is the verdict, even when
    another named job is still running. Green only when each named job has completed successfully."""
    by_name = {name: [] for name in wanted}
    pending = False
    for run in runs:
        found, err = _run_jobs(repo, run)
        if err:
            return None
        for j in found or []:
            if not isinstance(j, dict) or j.get("name") not in by_name:
                continue
            if (j.get("status") or "") != "completed":
                pending = True
            else:
                by_name[j["name"]].append((run, j))
    for name, pairs in by_name.items():
        reds = [(run, j) for run, j in pairs if (j.get("conclusion") or "") in T.RED_CI_CONCLUSIONS]
        if reds:
            run, _j = reds[0]
            return _ci_record(run, reds[0][1].get("conclusion"), name)
    if pending or any(not pairs for pairs in by_name.values()):
        return None
    greens = []
    for name, pairs in by_name.items():
        ok = [(run, j) for run, j in pairs if (j.get("conclusion") or "") == "success"]
        if not ok:
            return None
        greens.append((name, ok[-1][0]))
    name, run = greens[-1]
    # One comment names every job that had to be green, not only the last.
    return _ci_record(run, "success", ", ".join(n for n, _r in greens))


def _aggregate_ci_watch(per_issue, issue_ids) -> dict:
    """One tip-level record from each red that commit lifted.

    A red on any of them is the tip's verdict immediately (the hold goes back; nobody else is closed).
    Success waits until every one of those reds has a success record, so one issue's close cannot mark
    the sha judged while a sibling is still open (#429)."""
    recs = []
    for number in issue_ids:
        rec = per_issue.get(str(number))
        recs.append(rec if isinstance(rec, dict) and rec.get("conclusion") else None)
    reds = [r for r in recs if r and r.get("conclusion") in T.RED_CI_CONCLUSIONS]
    if reds:
        r = reds[0]
    elif recs and all(r and r.get("conclusion") == "success" for r in recs):
        r = recs[-1]
    else:
        return {}
    return {"conclusion": r["conclusion"], "run_id": str(r.get("run_id") or ""),
            "run_name": str(r.get("run_name") or ""), "job": str(r.get("job") or "")}


def lease_free(state: State) -> bool:
    """True when no train holds the state dir's lease right now (a probe: taken and released at once)."""
    lease = Lease(state)
    ok, _ = lease.acquire()
    if ok:
        lease.release()
    return ok


class Daemon:
    """`merge-train-run.py daemon`: the train launches itself. Each tick reads the queue (one fetch, one
    tracker listing, no scratch tree) and, when it holds a launchable item (`queue` state: not held, not
    in a live gate's lane, not in a train, not launched at this tip) and no train holds the lease, runs
    ONE cycle in this process; otherwise it sleeps `interval` seconds. A cycle that planned members is
    followed by the next tick at once (the items past the batch limit are still waiting); any other
    tick sleeps first, so a queue whose launchable items the planner skips (a conflict, a fault) costs
    one preflight per interval, never a hot loop.

    Why: measured on one project, a READY waited 2 to 15 minutes for a person to notice it and type
    `run`, on every cycle, with the gate idle meanwhile. The holds and the lane are the queue's own
    rules, so the daemon honours them by reading the queue; a `daemon.pause` file in the state dir
    (its text is the reason) holds every launch while it exists, and a `daemon.stop` file ends the loop
    at the next tick (a running cycle finishes first). One daemon per state dir: `daemon.lock`.

    #558: SIGTERM or SIGINT ends the daemon without ending a live gate. The follower stops; the gate runs on in its own
    process group, records its own verdict, and stays named in gate.pid and the cycle record's `gate` entry. No batch
    row is written for it, so it is never `aborted`. #559: the next daemon (or `run`) re-attaches to that gate instead of
    planning: it follows the gate to its verdict and closes the cycle out (land, return or bisect) once, gating nothing again.

    The READY-to-launch gap is a `launched` ledger row per member, written by the cycle (whoever ran
    it), so the weekly report shows the row whether the launch was a person's or the daemon's.
    """

    def __init__(self, rc: RunConfig, log=None, interval=60, once=False, max_ticks=0, sleep=time.sleep, cycle=None):
        self.rc, self.cfg = rc, rc.cfg
        self.state = State(rc)
        self.log = log or (lambda m: print(f"{now_iso()} merge-train-daemon: {m}", flush=True))
        self.interval = max(0, int(interval))
        self.once, self.max_ticks, self.sleep = once, int(max_ticks or 0), sleep
        self.cycle = cycle or (lambda: Cycle(self.rc, log=self.log))
        self.paused_said = ""
        self.fd = None

    # files in the state dir
    @property
    def lock_path(self):
        return self.state.dir / "daemon.lock"

    @property
    def stop_path(self):
        return self.state.dir / "daemon.stop"

    @property
    def pause_path(self):
        return self.state.dir / "daemon.pause"

    @property
    def record_path(self):
        return self.state.dir / "daemon.json"

    def acquire(self):
        self.fd = os.open(self.lock_path, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            holder = os.pread(self.fd, 200, 0).decode(errors="replace").strip()
            os.close(self.fd)
            self.fd = None
            return False, holder or "unknown holder"
        os.ftruncate(self.fd, 0)
        os.pwrite(self.fd, f"pid {os.getpid()} since {now_iso()}\n".encode(), 0)
        return True, ""

    def release(self):
        if self.fd is not None:
            try:
                os.ftruncate(self.fd, 0)
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None

    @staticmethod
    def holder(state: State):
        """`pid N since TS` when a daemon holds the lock, else ""."""
        path = state.dir / "daemon.lock"
        if not path.exists():
            return ""
        fd = os.open(path, os.O_RDWR)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                return os.pread(fd, 200, 0).decode(errors="replace").strip() or "unknown holder"
            fcntl.flock(fd, fcntl.LOCK_UN)
            return ""
        finally:
            os.close(fd)

    def run_tick_cmd(self):
        """The project's own queue pass (filing a bot PR's tracking issue, starting a lane, telling a stale
        tip), run from the daemon so nothing depends on a hand run: at most once per `tickCmdEverySeconds`,
        under a generous timeout, one log line per run, never fatal to the tick."""
        cmd = self.rc.tick_cmd
        if not cmd:
            return
        stamp = self.state.dir / "tick-cmd.last"
        try:
            last = float(stamp.read_text().strip() or 0)
        except (OSError, ValueError):
            last = 0.0
        if time.time() - last < self.rc.tick_cmd_every:
            return
        # The stamp keeps the full clock: rounded to a second it could read up to half a second in the
        # future, and an interval of 0 then skipped a run on a fast host (CI, 2026-11-25).
        stamp.write_text(f"{time.time():.3f}")
        t0 = time.time()
        try:
            r = subprocess.run(["bash", "-c", cmd], cwd=str(self.cfg.repo), capture_output=True, text=True, timeout=self.rc.tick_cmd_timeout)
            last_line = (r.stdout.strip().splitlines() or r.stderr.strip().splitlines() or [""])[-1]
            self.log(f"tick command exited {r.returncode} in {int(time.time() - t0)}s: {last_line[:200]}")
        except subprocess.TimeoutExpired:
            self.log(f"tick command killed after {self.rc.tick_cmd_timeout}s (tickCmdTimeoutSeconds): {cmd[:120]}")
        except OSError as e:
            self.log(f"tick command could not run: {e}")

    def run_depbot(self):
        """The plugin's own dependency-bot pass (train_depbot.Pass), when `train.depbot` is on: at most once per
        `everySeconds` (the stamp `depbot.last`), after its own fetch (the pass reads the bot branches), one log line
        with the status segment, never fatal to the tick. A pass that cannot read PRs records `unknown`, never zero."""
        try:
            st = D.settings(self.cfg)
        except SystemExit as e:
            self.log(f"the dependency-bot pass is misconfigured: {e}")
            return
        if not st.enabled:
            return
        stamp = self.state.dir / "depbot.last"
        try:
            last = float(stamp.read_text().strip() or 0)
        except (OSError, ValueError):
            last = 0.0
        if time.time() - last < st.every:
            return
        stamp.write_text(f"{time.time():.3f}")
        t0 = time.time()
        try:
            f = T.git(self.cfg.repo, "fetch", self.cfg.remote, "-q")
            if f.returncode != 0:
                self.log(f"dependency-bot pass: git fetch {self.cfg.remote} failed ({f.stderr.strip()[:200]}); the pass reads what this clone has")
            ps = D.Pass(self.cfg, st, log=lambda m: self.log(f"depbot: {m}")).run()
            ps.save()
            self.log(f"dependency-bot pass in {int(time.time() - t0)}s: {D.status_segment(ps.record())}")
        except Exception as e:   # the pass is a side job of the tick: a failure is logged, the tick goes on
            self.log(f"dependency-bot pass failed ({type(e).__name__}: {str(e)[:300]}); next pass in {st.every}s")

    def _record(self, verdict, launchable, note=""):
        record = {"ts": now_iso(), "pid": os.getpid(), "verdict": verdict, "launchable": launchable, "note": note}
        _write_json(self.record_path, record)
        # Keep the tick notes for the weekly report. Journal I/O must not affect a launch.
        try:
            with (self.state.dir / "daemon-ticks.jsonl").open("a", encoding="utf-8") as journal:
                journal.write(json.dumps({**record, "interval": self.interval}) + "\n")
        except OSError as e:
            self.log(f"could not journal daemon tick: {e}")

    def watch_lifted_ci(self, _rows) -> bool:
        """Ask CI about tips whose fix has landed (#429). A red verdict is recorded so the next plan puts the
        hold back; a green one closes every tracking issue that commit cites, only when `closeOnGreenCi`
        is true. No verdict (still running, no runs, no `gh`) changes nothing and the lift stands.
        An issue already recorded is not asked again; a sibling on the same sha still is. The watch does
        not depend on a queue row still existing: a failed close has to be retried on a later tick even
        after the last ready item has landed. Returns True when the queue should be planned again."""
        if self.cfg.red_hold != "landed":
            return False
        try:
            return self._watch_lifted_ci()
        except Exception as e:  # a watch that throws must not skip the train; the lift stands
            self.log(f"CI watch failed ({type(e).__name__}: {str(e)[:200]}); the hold stays lifted")
            return False

    def _watch_lifted_ci(self) -> bool:
        reds = T.red_master_open(self.cfg)
        landed = T.landed_fix_map(self.cfg, reds)
        if not landed:
            return False
        state = T.ci_watch_read(self.cfg)
        changed = False
        co = {}
        for issue, sha in landed.items():
            co.setdefault(sha, []).append(issue)
        for issue, sha in landed.items():
            rec = state.get(sha) if isinstance(state.get(sha), dict) else {}
            per_all = rec.get("issues") if isinstance(rec.get("issues"), dict) else {}
            per = per_all.get(str(issue)) if isinstance(per_all.get(str(issue)), dict) else {}
            # Each red is judged on the jobs it named. A sibling's red record keeps the hold, and
            # must not skip a green close or leave that close unretried (#429).
            if per.get("conclusion") in T.RED_CI_CONCLUSIONS:
                continue
            if per.get("conclusion") == "success" and (not self.cfg.close_on_green_ci or per.get("closed")):
                continue
            if per.get("conclusion") == "success":
                verdict = per   # the close did not land; retry it without asking gh again
            else:
                full = json.loads(T.tracker(self.cfg, "issue_get", str(issue)).stdout)
                text = "\n".join([str(full.get("title") or ""), str(full.get("body") or "")])
                verdict = query_ci(self.cfg.repo, self.cfg.integration, sha, T.named_ci_jobs(text))
                if not verdict:
                    continue
            if verdict["conclusion"] == "success" and self.cfg.close_on_green_ci:
                run = verdict["run_id"]
                name = f" `{verdict['run_name']}`" if verdict.get("run_name") else ""
                job_bit = f", job `{verdict['job']}`" if verdict.get("job") else ""
                body = f"CI is green on `{self.cfg.integration}` at `{sha}` (run {run}{name}{job_bit})."
                if not Reporter(self.rc, self.state, self.log).say(issue, body, close=True):
                    continue  # this issue stays unjudged, so a sibling's record cannot hide the retry
                self.log(f"CI green on {sha} (run {run}); closed #{issue}")
                stored = {**verdict, "closed": True}
            elif verdict["conclusion"] == "success":
                self.log(f"CI green on {sha} (run {verdict['run_id']}); #{issue} stays open (closeOnGreenCi false)")
                stored = {**verdict, "closed": False}
            else:
                self.log(T.ci_red_phrase(sha, verdict["run_id"], verdict.get("job") or ""))
                stored = {**verdict, "closed": False}
            per_all = dict(per_all)
            per_all[str(issue)] = {k: v for k, v in stored.items() if k != "issues"}
            state[sha] = {**_aggregate_ci_watch(per_all, co[sha]), "issues": per_all}
            changed = True
        if changed:
            T.ci_watch_write(self.cfg, state)
        return changed

    def tick(self):
        """One decision. Returns `stopped`, `paused`, `train-live`, `idle`, `error`, `cycle:<exit code>` or
        `cycle:<exit code>:planned` (the cycle took members; the next tick follows at once)."""
        if self.stop_path.exists():
            self.stop_path.unlink(missing_ok=True)
            self._record("stopped", [])
            return "stopped"
        if self.pause_path.exists():
            reason = self.pause_path.read_text(errors="replace").strip() or "no reason given"
            if reason != self.paused_said:
                self.log(f"paused ({reason}); no train is launched while {self.pause_path} exists")
                self.paused_said = reason
            self._record("paused", [], reason)
            return "paused"
        self.paused_said = ""
        self.run_tick_cmd()
        self.run_depbot()
        if not lease_free(self.state):
            self._record("train-live", [])
            return "train-live"
        gate = live_gate(self.state)
        if gate:
            # #559: a gate an earlier daemon left running (a stop or restart mid-gate, #558): its members are in no
            # queue state the listing would launch, so the cycle is run for it whatever the queue holds.
            members = [int(i) for i in gate.get("members") or [] if str(i).isdigit()]
            self.log(f"a gate left by an earlier daemon is live; re-attaching ({describe_gate(gate)})")
            self._record("re-attaching", members)
            code, _ = self.cycle().run()
            self._record(f"cycle:{code}", members, "re-attached")
            return f"cycle:{code}"
        # #529: queued tracker writes are retried on every tick, not only when a cycle runs; no train holds the
        # lease here, so nothing else writes pending.json meanwhile.
        Reporter(self.rc, self.state, self.log).flush()
        c = self.cfg
        f = T.git(c.repo, "fetch", c.remote, "-q")
        if f.returncode != 0:
            self.log(f"git fetch {c.remote} failed in {c.repo}: {f.stderr.strip()}; next tick in {self.interval}s")
            self._record("error", [], f.stderr.strip()[:200])
            return "error"
        try:
            # A short listing is logged at the tick too (#452); the planner's per-item lines are the cycle's to log.
            tick_log = lambda line: self.log(f"tick: {line}") if line.startswith("listing short") else None
            rows = T.plan_queue(c, log=tick_log)
            if self.watch_lifted_ci(rows):
                rows = T.plan_queue(c, log=tick_log)   # a red CI puts the hold back; a green close drops the red (#429)
        except RuntimeError as e:
            self.log(f"the queue could not be read ({e}); next tick in {self.interval}s")
            self._record("error", [], str(e)[:200])
            return "error"
        # #564: a told `conflict` whose nudge found the owner's pane busy is retried once per tick.
        nudge_conflicts(self.rc, self.state, rows, self.log)
        launchable = [r for r in rows if r["state"] == "queue"]
        held = [r for r in rows if r["state"] == "held"]
        if not launchable:
            # #575: a hold with nothing launchable (a lone `conflict`, a `dep-held`) is told here, as a cycle would; the
            # record is once per tip, so the cycle that later plans the queue does not tell it again.
            tell_queue_verdicts(self.rc, self.state, Reporter(self.rc, self.state, self.log), self.log, rows)
            # A lift with nothing else launchable is still told: the hold ended (#428). A cycle logs its own.
            for sha in _lifted_shas(rows):
                line = _lift_pending_line(c, sha)
                if line:
                    self.log(line)
            # #7179: the status says what holds the queue, and the log says it once per change.
            note = f"{len(held)} held: red master " + ",".join(f"#{n}" for n in (held[0].get("red") or [])) if held else ""
            if note and note != getattr(self, "held_said", ""):
                self.log(f"no launchable item: {note}; the red's fix, a lane-labelled branch or a documents-only diff still lands")
            self.held_said = note
            self._record("idle", [], note)
            return "idle"
        self.held_said = ""
        ages = []
        now = datetime.now(timezone.utc)
        for r in launchable:
            ts = r.get("readyAt") or ""
            try:
                age = int((now - datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)).total_seconds())
                ages.append(f"#{r['issue']} (READY {age // 60}m ago)")
            except ValueError:
                ages.append(f"#{r['issue']}")
        self.log(f"{len(launchable)} launchable item(s): {' '.join(ages)}; launching a cycle")
        self._record("launching", [int(r["issue"]) for r in launchable])
        cyc = self.cycle()
        code, _ = cyc.run(launchable=[int(r["issue"]) for r in launchable])
        # #450: a cycle whose first gate said nothing about its members (infra, flaky, red base, regen) requeues them
        # unlaunched; following it at once would re-gate the same set back to back, so it sleeps like any other tick.
        planned = bool(getattr(cyc, "record", None)) and getattr(cyc, "first_verdict", "green") in ("green", "red", "empty", "conflicted")
        self._record(f"cycle:{code}", [int(r["issue"]) for r in launchable], "planned" if planned else "nothing planned")
        return f"cycle:{code}" + (":planned" if planned else "")

    def loop(self):
        """Exit 0 when stopped (the stop file, --once, --max-ticks), 1 when another daemon holds the lock.
        A tick that raises (a tracker call that timed out, a git fetch that failed inside the cycle) is logged and
        recorded as `tick-failed`; the daemon sleeps the interval and ticks again. Only a stop ends it: on
        2026-11-23 one GitHub API timeout inside plan_queue took the whole daemon down mid-cycle, and nothing
        launched trains until a person noticed."""
        ok, holder = self.acquire()
        if not ok:
            self.log(f"a daemon already runs for this state dir ({holder}); one per state dir")
            return 1
        self.log(f"daemon started (pid {os.getpid()}, interval {self.interval}s, state {self.state.dir}); "
                 f"stop: touch {self.stop_path}; pause: write a reason to {self.pause_path}")
        ticks = 0
        previous = self._trap_signals()
        try:
            while True:
                try:
                    v = self.tick()
                    _raise_pending_stop()
                except (KeyboardInterrupt, SystemExit):
                    raise
                except Exception as e:   # a tracker or git call that failed this tick (a GitHub API timeout) is not the daemon's end
                    self.log(f"tick failed ({type(e).__name__}: {str(e)[:300]}); the daemon stays up, next tick in {self.interval}s")
                    self._record("tick-failed", [], type(e).__name__)
                    ticks += 1
                    if self.once or (self.max_ticks and ticks >= self.max_ticks):
                        return 0
                    self.sleep(self.interval)
                    continue
                ticks += 1
                if v == "stopped":
                    self.log("stop file seen; the daemon ends")
                    return 0
                if self.once or (self.max_ticks and ticks >= self.max_ticks):
                    return 0
                if v.endswith(":planned"):
                    continue   # more may be waiting behind the batch limit
                self.sleep(self.interval)
        except FollowerStopped as e:
            gate = live_gate(self.state)
            note = f"the gate runs on ({describe_gate(gate)})" if gate else "no gate was running"
            self.log(f"{e.name}: the daemon ends; {note}")
            try:
                self._record("signalled", [], f"{e.name}; {note}"[:200])
            except OSError:
                pass
            return 128 + e.signum
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
            self.release()

    @staticmethod
    def _trap_signals():
        """#558: SIGTERM and SIGINT raise FollowerStopped, so a stop or restart ends the daemon without ending a live
        gate (its follower stops, the gate runs on). Only the main thread can set handlers; elsewhere none is set.
        Returns the handlers replaced, for the caller to put back."""
        previous = {}
        _SIGNALS["pending"] = None
        for signum in (signal.SIGTERM, signal.SIGINT):
            try:
                previous[signum] = signal.signal(signum, _on_stop_signal)
            except ValueError:   # not the main thread
                break
        return previous

