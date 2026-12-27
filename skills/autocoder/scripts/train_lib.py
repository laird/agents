"""train_lib.py -- the merge queue and train planner (library; CLI is merge-train.py).

A merge train lands several finished branches as ONE tree: the queue reads which issues are
READY from the issue tracker, the planner picks the next N whose branches merge cleanly onto the
integration branch plus the train so far, and the assembly/gate/publish steps (merge-train.py,
later slices) gate that one tree through merge-to-integration.sh.

This module is the first half: READY pickup, overrides, classification, ordering and the
planner. Nothing here knows a project; everything a project tunes is read from the `train`
object of its `.autocoder.json` (see `Config`) or from the overrides file.

Tracker access goes through issue-fns.sh (`issue_list`, `issue_get`, `issue_update`,
`issue_comment`), so every backend (github, ado, jira, file) works. The backends differ in what
a comment carries: GitHub, ADO and Jira give `createdAt`, each in its own format, and the file backend
appends comments to the issue body as `> **<time>** text` blockquotes. `ready_comments()` normalises them
all into one oldest-first list with UTC times; a missing or unreadable timestamp is None, never a guess.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import time
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

if str(Path(__file__).resolve().parent) not in sys.path:   # a test may load this file by path (importlib)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import branch_policy  # noqa: E402  the one branch-naming resolver (#620, #612); it ships beside this file


SCRIPTS = Path(__file__).resolve().parent
ISSUE_FNS = SCRIPTS / "issue-fns.sh"
HUMAN_HOLD = SCRIPTS / "human-hold.sh"   # #614: whether a person holds an issue, under `.autocoder.json` `assignment`
TEST_CMD_FNS = SCRIPTS / "test-cmd-fns.sh"   # is_docs_only_diff: the one documents rule (merge-to-integration.sh applies the same)

DEFAULT_READY_RE = r"(^|[^A-Za-z])READY([^A-Za-z]|$)"
# #547: a lockfile's cheap consistency check (seconds, writes nothing). npm's fails when package.json and
# package-lock.json are not in sync ("Missing: <pkg> from lock file") before it would install anything.
DEFAULT_LOCKFILE_CHECKS = {"package-lock.json": "npm ci --ignore-scripts --dry-run"}
# The lockfiles of the common package managers: a member changing one is tried first when a regeneration fails
# on a lockfile-sync error (#547), whether or not it has a check of its own.
LOCKFILE_NAMES = ("package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "Cargo.lock",
                  "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock", "composer.lock", "go.sum")
# The block enqueue.sh prints: a READY carrying it was preflighted on a host that does not gate, never
# pre-checked, so the batch gate is its first full test. The queue takes it like any other READY and says so.
DEFAULT_PREFLIGHT_RE = r"=== preflight \(enqueue\.sh\): PASS ==="
READY_STATES = ("open", "working", "blocked", "all")   # the `issue_list --state` values a READY may be found under
READY_TIPS = ("named", "current")   # `readyTip`: hold the branch's tip to the sha the READY names, or take whatever tip it has
# The sha a READY names for its branch: the hex word RIGHT AFTER the branch's backticked name, joined by
# `@`, `at` or `:` and optional backticks (`READY `feat/x` @ abc1234`, enqueue.sh's line, `` `feat/x` @ `abc1234` ``).
# A sha anywhere else on the line (another branch of a stack quoted before the tip, a base, a CI number)
# names nothing, so the rule fails open to the branch's current tip, never to a refusal.
NAMED_SHA_RE = re.compile(r"^\s*(?:@|at|:)?\s*`?([0-9a-f]{7,40})`?(?![0-9A-Za-z])")
NEXT_TRAIN_NOTE = "waits for the next train: a train is live, and a non-lane READY joins the next one rather than landing beside it (#460)"
PREFLIGHT_NOTE = "preflight READY (enqueued from a host that does not gate): the batch gate is its first full test"
# A READY comment SAYS so first. Its first line matches readyPattern, and the lead before the match (a swarm
# or worker prefix: `[swarm] worker `w`: **READY**`) names no branch, no sha and no issue reference and
# runs under READY_LEAD_WORDS words. A comment that merely mentions READY (an FYI quoting another issue's
# READY and branch, a coordinator's "re-READY" note, a quoted READY under `> `) is not one: read as one, an
# FYI on a landed issue re-queued it at another issue's branch and the close-out reopened it.
READY_LEAD_WORDS = 12
ISSUE_REF_RE = re.compile(r"#\d+")
HEX_WORD_RE = re.compile(r"(?<![0-9A-Za-z])[0-9a-f]{7,40}(?![0-9A-Za-z])")
# `branchOwnership`: `issue` (default) plans a READY's branch only when it belongs to the issue (its name
# carries the number as `issue-<n>` or a segment `<n>-`, or the READY has a `stack:` line naming the branch
# with `#<n>`); `any` takes any branch the READY names, as before.
BRANCH_OWNERSHIPS = ("issue", "any")
STACK_LINE_RE = re.compile(r"^\s*(?:[-*]\s*)?(?:\*\*)?stack(?:\*\*)?\s*:\s*(.*)$", re.IGNORECASE | re.MULTILINE)
# `<prefix>/<name>`, no file extension in the last segment: `fix/7-x` is a branch, `docs/x.md` is not. An all-digit
# "extension" is a version, not a file: a dependency-update bot's `dependabot/npm_and_yarn/lodash-4.17.21` is a branch.
BRANCH_TOKEN_RE = re.compile(r"`([A-Za-z0-9_./-]+)`")
BRANCH_SHAPE_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+$")
FILE_EXT_RE = re.compile(r"(^|/)[^/]*\.(?![0-9]+$)[A-Za-z0-9]{1,6}$")
ENV_BRANCHES = {"master", "main", "develop", "uat", "prod"}
BLOCKQUOTE_COMMENT_RE = re.compile(r"^> \*\*(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}[^*]*)\*\* ?(.*)$")
# Every merge the planner or the assembly makes runs with the repository's HOOKS OFF. A project's
# post-merge hook that regenerates the tree belongs to the ASSEMBLED tree, once (train_run's
# `regenerate`), never to a candidate probe, whose only outputs are the verdict and the
# driver-resolved tree. Measured on one project: the hook ran per accepted candidate, so a size-6
# plan over 17 candidates took 27 minutes. Merge DRIVERS are not hooks and still run.
HOOKS_OFF = ["-c", "core.hooksPath=/dev/null"]

# A live gate is a pidfile `autocoder-merge-[<repo-id>-]<issue>.pid` whose pid is alive: merge-launch.sh
# writes `<private tmp root>/autocoder-merge-<repo-id>-<issue>.pid` (repo-id-fns.sh), a project's own
# launcher may write `/tmp/autocoder-merge-<issue>.pid`. The issue number is the last `-<digits>` before
# `.pid`, so a repo id ending in hex digits never reads as the issue; a repo id that is not this repo's is
# another repository's gate (two repos on one host share issue numbers, never state). The gate's own
# files are its siblings: `<stem>.log` (the job's output), `<stem>.run.sh` (merge-launch.sh's wrapper,
# which names the branch from the moment of launch, before a queued job has printed it), `<stem>.exit`
# (written when the job ended: a pidfile beside one is a finished gate whatever its pid now is).
GATE_PIDFILE_RE = re.compile(r"^autocoder-merge-(?:(?P<repo>.+)-)?(?P<issue>\d+)\.pid$")
GATE_LOG_HEAD = 256 * 1024   # bytes of each sibling file the branch check reads (the branch is named in the first lines)


# ── configuration ───────────────────────────────────────────────────────────────────────
@dataclass
class Config:
    repo: Path
    remote: str = "origin"
    integration: str = "master"
    ready_labels: list = field(default_factory=lambda: ["ready-for-review"])
    any_labels: list = field(default_factory=list)   # non-empty: an item must ALSO carry at least one of these
    ready_states: list = field(default_factory=lambda: ["open"])   # the tracker states a READY is listed under
    priority_labels: list = field(default_factory=lambda: ["P0", "P1", "P2", "P3"])
    lane_labels: list = field(default_factory=lambda: ["hotfix"])
    # The red-integration guard (#7179 on one project): {"label": "P0", "titlePrefix": "Red master:"}; empty = off. While the
    # tracker has an OPEN issue carrying the label whose title starts with the prefix, the queue admits only the red's own
    # fix (the branch that issue's READY names), a lane-labelled branch, or a documents-only diff; every other READY is
    # `held` (told once per tip and red set) and the status line names the red.
    red_master: dict = field(default_factory=dict)
    # `redHold.releaseOn` (#428): `closed` (default) keeps the hold until the tracking issue closes; `landed` lifts it
    # once that red's fix is on the integration tip and the gate that published the fix was green.
    # `redHold.closeOnGreenCi` (#429): when the lift's CI watch sees green, close the tracking issue. Default false,
    # so a green CI leaves the issue for the repository's own closer. A red CI on that tip puts the hold back.
    red_hold: str = "closed"
    close_on_green_ci: bool = False
    gate_log_dir: Path = None   # train gate logs (gateLogDir / AUTOCODER_TRAIN_LOG_DIR); the red-hold lift reads them
    ready_pattern: str = DEFAULT_READY_RE
    note_pattern: str = ""          # a comment matching this is a coordinator's note, not a worker's READY
    preflight_pattern: str = DEFAULT_PREFLIGHT_RE   # a READY matching this was preflighted, not pre-checked (enqueue.sh)
    ready_tip: str = "named"        # `named`: a tip is held to the sha the READY names (same patches pass); `current`: any tip
    branch_ownership: str = "issue"  # `issue`: a READY's branch must belong to the issue (name or `stack:` line); `any`: as named
    branch_policy: object = None    # branch_policy.Policy from the config's `branch` block (#623); None: the defaults
    swarm: str = "merge-train"      # the train's own comments start with `<swarm>: `; the queue never reads them as READYs
    size: int = 4
    stale_days: int = 0             # 0 = a READY never goes stale
    classify_limit: int = 0         # 0 = merge-check every launchable item
    state_dir: Path = None
    overrides: Path = None
    launched: Path = None
    scratch: Path = None
    seed_dirs: list = field(default_factory=list)
    seed_marker: str = ".package-lock.json"
    hooks: dict = field(default_factory=dict)
    regenerated_drivers: list = field(default_factory=list)   # merge drivers of paths a landing regenerates
    regenerated_advice: str = ""    # appended to a regenerate-only item's note and comment (the project's remedy)
    gate_dirs: list = field(default_factory=list)   # where live gates leave `autocoder-merge-*.pid` (default: the launcher's tmp root and the temp dir)
    depbot: dict = None                             # the dependency-bot pass (train_depbot.py reads it): None = no object = off
    # `lockfileChecks` (#547): lockfile basename -> a cheap consistency check run in that lockfile's directory, on a
    # member merged onto the integration branch alone, before the member is assembled into a train. `{}` turns it off.
    lockfile_checks: dict = field(default_factory=lambda: dict(DEFAULT_LOCKFILE_CHECKS))
    # `.autocoder.json` top-level `keepOpenOnLandLabels` (#532): a member carrying any of these labels is landed but not
    # closed, because a second half (an environment apply, an approval) happens after the landing. Empty = always close.
    keep_open_labels: list = field(default_factory=list)
    keep_ready: dict = field(default_factory=dict)   # `keepReady` (#583, train_keep.py): off unless {"on": True, ...}
    # A newest READY carrying the partial-slice marker (#600, PARTIAL_SLICE_RE) lands without closing its issue.
    # AUTOCODER_TRAIN_PARTIAL_SLICE=0 (or off, false, no) turns the check off: every landing closes as before.
    partial_slice: bool = True

    @property
    def ref(self):
        return f"{self.remote}/{self.integration}"

    def remote_ref(self, branch):
        return f"refs/remotes/{self.remote}/{branch}"


def _main_worktree(repo: Path) -> Path:
    out = subprocess.run(["git", "-C", str(repo), "worktree", "list", "--porcelain"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if line.startswith("worktree "):
            return Path(line.split(" ", 1)[1])
    return repo


def _default_integration(repo: Path, remote: str) -> str:
    r = subprocess.run(["git", "-C", str(repo), "symbolic-ref", "--short", f"refs/remotes/{remote}/HEAD"], capture_output=True, text=True)
    if r.returncode == 0 and "/" in r.stdout:
        return r.stdout.strip().split("/", 1)[1]
    for b in ("master", "main"):
        if subprocess.run(["git", "-C", str(repo), "show-ref", "--verify", "--quiet", f"refs/remotes/{remote}/{b}"]).returncode == 0:
            return b
    return "master"


def _ready_states(raw, path) -> list:
    """`readyStates`: the tracker states (`issue_list --state`) the queue lists for READYs; default `["open"]`.

    A tracker's `open` is its CLAIMABLE queue, so the GitHub backend's `open` leaves out an issue
    carrying `working` (and every other lock or blocking label): a project whose convention keeps the
    claim label on an issue until its landing closes it lists `["open", "working"]`, or a READY posted
    while the issue is held is never an item. An absent or empty value is the default, like every
    other key; a value outside READY_STATES is a misspelling the tracker would refuse at list time,
    so it is refused here, naming the file."""
    states = list(raw or ["open"])
    bad = [s for s in states if s not in READY_STATES]
    if bad:
        raise SystemExit(f"merge-train: train.readyStates in {path} must be a list of {list(READY_STATES)}; got {states!r}")
    return states


def _ready_tip(raw, path) -> str:
    """`readyTip`: `named` (default) holds a branch's tip to the sha its READY names, taking a later tip only when
    it carries the same patches (a rebase or a fast-forward); `current` takes whatever tip the branch has."""
    value = str(raw or "named")
    if value not in READY_TIPS:
        raise SystemExit(f"merge-train: train.readyTip in {path} must be one of {list(READY_TIPS)}; got {value!r}")
    return value


def _red_master(raw, path) -> dict:
    """`redMaster`: absent or null = off; else an object with non-empty string `label` and `titlePrefix`."""
    if raw in (None, {}, False):
        return {}
    if not isinstance(raw, dict) or not all(isinstance(raw.get(k), str) and raw.get(k, "").strip() for k in ("label", "titlePrefix")):
        raise SystemExit(f"merge-train: train.redMaster in {path} must be {{\"label\": \"<label>\", \"titlePrefix\": \"<prefix>\"}}, got {raw!r}")
    return {"label": raw["label"].strip(), "titlePrefix": raw["titlePrefix"].strip()}


RED_HOLD_RELEASES = ("closed", "landed")


def _red_hold(raw, path) -> str:
    """`redHold.releaseOn`: absent, null or {} is `closed` (today's hold, until the issue closes).

    `landed` lifts the hold once the red's fix is on the integration tip and the gate that published it was
    green (#428). Any other shape is refused here, naming the file, as a malformed `redMaster` is.
    `closeOnGreenCi` may sit beside `releaseOn`; `_close_on_green_ci` reads it (#429)."""
    if raw in (None, {}, False):
        return "closed"
    release = raw.get("releaseOn") if isinstance(raw, dict) else None
    if release not in RED_HOLD_RELEASES:
        raise SystemExit(f'merge-train: train.redHold in {path} must be {{"releaseOn": "landed"|"closed"}}, got {raw!r}')
    return release


def _close_on_green_ci(raw, path) -> bool:
    """`redHold.closeOnGreenCi`: absent is false. A green CI on a lifted tip closes the tracking issue only
    when this is true (#429). A non-bool is a typo and is refused here, naming the file."""
    if not isinstance(raw, dict) or "closeOnGreenCi" not in raw:
        return False
    value = raw.get("closeOnGreenCi")
    if not isinstance(value, bool):
        raise SystemExit(f"merge-train: train.redHold.closeOnGreenCi in {path} must be true or false, got {value!r}")
    return value


def _branch_ownership(raw, path) -> str:
    """`branchOwnership`: `issue` (default) refuses a READY whose branch does not belong to the issue as
    `foreign-branch`; `any` takes any branch the READY names. Anything else refuses to load, naming the file."""
    value = str(raw or "issue")
    if value not in BRANCH_OWNERSHIPS:
        raise SystemExit(f"merge-train: train.branchOwnership in {path} must be one of {list(BRANCH_OWNERSHIPS)}; got {value!r}")
    return value


def default_gate_dirs(env=None) -> list:
    """Where gates leave their pidfiles when the project configures nothing: merge-launch.sh's private temp
    root (the candidates of repo-id-fns.sh's autocoder_tmp_root, in its order: `AUTOCODER_TMP`, else
    `$XDG_STATE_HOME`/`~/.local/state` `/autocoder/merge`, else `<tmp>/autocoder-<uid>`; the ones that exist,
    since a listing creates nothing), the session's `TMPDIR` when set, and `/tmp` itself (a project's own
    launcher's `/tmp/autocoder-merge-<issue>.pid`: a session with its own TMPDIR still shares the host's /tmp)."""
    env = {**os.environ, **dict(env or {})}
    tmp = Path(env.get("TMPDIR") or "/tmp")
    private = []
    if env.get("AUTOCODER_TMP"):
        private.append(Path(env["AUTOCODER_TMP"]))
    else:
        state = env.get("XDG_STATE_HOME") or (f"{env['HOME']}/.local/state" if env.get("HOME") else "")
        if state:
            private.append(Path(state) / "autocoder" / "merge")
        private.append(tmp / f"autocoder-{os.getuid()}")
    out = []
    for d in [x for x in private if x.is_dir()] + [tmp, Path("/tmp")]:
        if d not in out:
            out.append(d)
    return out


def _gate_dirs(env_value, raw, env) -> list:
    """`AUTOCODER_TRAIN_GATE_DIRS` (colon-separated) wins, then the config's `gateDirs`, else the defaults."""
    if env_value:
        return [Path(x) for x in env_value.split(":") if x]
    if raw:
        return [Path(x).expanduser() for x in raw]
    return default_gate_dirs(env)


def _lockfile_checks(value, path) -> dict:
    """`lockfileChecks` (#547): absent is the default (npm's); an object of lockfile basename -> shell command."""
    if value is None:
        return dict(DEFAULT_LOCKFILE_CHECKS)
    if not isinstance(value, dict) or not all(isinstance(k, str) and k and "/" not in k and isinstance(v, str) and v.strip()
                                              for k, v in value.items()):
        raise SystemExit(f"merge-train: train.lockfileChecks in {path} must map lockfile basenames to commands, got {value!r}")
    return dict(value)


def _keep_open_labels(value, path) -> list:
    """`keepOpenOnLandLabels` (#532, top level of `.autocoder.json`): absent is an empty list."""
    if value is None:
        return []
    if not isinstance(value, list) or not all(isinstance(x, str) and x for x in value):
        raise SystemExit(f"merge-train: keepOpenOnLandLabels in {path} must be a list of label names, got {value!r}")
    return list(value)


def kept_open_by(cfg: Config, issue):
    """The `keepOpenOnLandLabels` that <issue> carries (#532): a landing posts its comment and parks the issue
    instead of closing it. No list configured costs no tracker read. None when a list is configured but the
    issue cannot be read: the caller keeps it open rather than close it on a guess."""
    if not cfg.keep_open_labels:
        return []
    r = tracker(cfg, "issue_get", str(issue), check=False)
    try:
        data = json.loads(r.stdout) if r.returncode == 0 else None
    except ValueError:
        data = None
    if not isinstance(data, dict) or not isinstance(data.get("labels") or [], list):
        return None
    names = {l.get("name") if isinstance(l, dict) else l for l in (data.get("labels") or [])}
    return [lb for lb in cfg.keep_open_labels if lb in names]


# The partial-slice marker (#600): a line of its own in a READY, `::autocoder::close-on-land=false::`. Any
# `::<name>::` namespace is read the same, so a project that already writes its own spelling
# (`::athena::close-on-land=false::`) keeps working. Only a line that is the marker alone counts: a READY that
# quotes it in prose, or under `> `, is not a partial slice.
PARTIAL_SLICE_RE = re.compile(r"^[ \t]*::[A-Za-z0-9_.-]+::close-on-land=false::[ \t]*$", re.M)


def newest_ready_marks_partial(cfg: Config, comments: list) -> bool:
    """True when the issue's newest READY (is_ready; a coordinator's note under `notePattern` is not one) carries
    the partial-slice marker on a line of its own. Only the newest READY is read: a marker on an older READY
    does not hold a later landing open."""
    note_re = re.compile(cfg.note_pattern) if cfg.note_pattern else None
    newest = next((c for c in reversed(comments)
                   if is_ready(cfg, c["body"]) and not (note_re and note_re.search(c["body"]))), None)
    return bool(newest and PARTIAL_SLICE_RE.search(newest["body"]))


def partial_slice(cfg: Config, issue):
    """Whether <issue>'s newest READY marks the landing a partial slice (#600): the close-out then leaves the issue
    open. False when `AUTOCODER_TRAIN_PARTIAL_SLICE` turns the check off (no tracker read); None when the issue
    cannot be read, so the caller can say it closed on the old rule."""
    if not cfg.partial_slice:
        return False
    r = tracker(cfg, "issue_get", str(issue), check=False)
    try:
        data = json.loads(r.stdout) if r.returncode == 0 else None
    except ValueError:
        data = None
    if not isinstance(data, dict):
        return None
    return newest_ready_marks_partial(cfg, ready_comments(data))


def _branch_policy(top, path):
    """The `branch` block of the same config file as a branch_policy.Policy (#623). An invalid block refuses to
    load, naming the key, as the resolver's own callers do: never a silent fall back to the default names."""
    try:
        return branch_policy.Policy(top.get("branch") if isinstance(top, dict) else None)
    except branch_policy.PolicyError as e:
        raise SystemExit(f"merge-train: {e} in {path}")


def load_config(repo, config_file=None, env=None) -> Config:
    """`.autocoder.json` of the main worktree, key `train`; environment overrides win.

    keys: readyLabels, anyLabels, readyStates, readyTip, branchOwnership, swarm, priorityLabels, laneLabels, redMaster{label, titlePrefix}, redHold{releaseOn}, gateLogDir, readyPattern, notePattern, preflightPattern, size,
    staleDays, classifyLimit, integration, remote, stateDir, overridesFile, launchedFile, scratch,
    seedDirs, seedMarker, regeneratedMergeDrivers, regeneratedAdvice, gateDirs, hooks{preflight, prepareScratch, mergeFault, regenerate, attribute, landed, redBase},
    depbot{enabled, authors, labels, priority, everySeconds, titlePrefix, limit} (train_depbot.py), lockfileChecks (#547),
    keepReady (#583: train_keep.py; hooks{selectedTests, readers, imports});
    `enqueue` is enqueue.sh's (see there). One top-level key is read too: keepOpenOnLandLabels (#532).
    """
    env = os.environ if env is None else env
    repo = Path(repo).resolve()
    path = Path(config_file) if config_file else _main_worktree(repo) / ".autocoder.json"
    raw, top = {}, {}
    if path.is_file():
        try:
            top = json.loads(path.read_text()) or {}
            raw = top.get("train") or {}
        except (OSError, ValueError) as e:
            raise SystemExit(f"merge-train: cannot read the train config in {path}: {e}")
    remote = env.get("AUTOCODER_TRAIN_REMOTE") or raw.get("remote") or "origin"
    integration = env.get("AUTOCODER_TRAIN_INTEGRATION") or raw.get("integration") or _default_integration(repo, remote)
    url = subprocess.run(["git", "-C", str(repo), "remote", "get-url", remote], capture_output=True, text=True).stdout.strip() or str(repo)
    key = hashlib.sha256(f"{url.removesuffix('.git')}\n{integration}".encode()).hexdigest()[:16]
    state_root = Path(env.get("AUTOCODER_TRAIN_STATE") or raw.get("stateDir")
                      or Path(env.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "autocoder" / "train" / key)
    if env.get("AUTOCODER_TRAIN_STATE") or raw.get("stateDir"):
        # An explicit state dir may sit in a shared directory; the default is under your own home (#593).
        _parents_trusted(state_root, "state dir", "train.stateDir")
        try:
            st = os.lstat(state_root)
        except FileNotFoundError:
            st = None
        if st and (stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid()):
            raise SystemExit(f"merge-train: refusing the state dir {state_root}: it is a symlink or not yours; "
                             "set train.stateDir to a directory you own")
        if st and st.st_mode & stat.S_IWOTH and not st.st_mode & stat.S_ISVTX:
            raise SystemExit(f"merge-train: refusing the state dir {state_root}: anyone can write to it and it has no "
                             f"sticky bit; chmod o-w {state_root}, or set train.stateDir to a directory you own")  # #594
    cfg = Config(
        repo=repo, remote=remote, integration=integration,
        ready_labels=list(raw.get("readyLabels") or ["ready-for-review"]),
        any_labels=list(raw.get("anyLabels") or []),
        ready_states=_ready_states(raw.get("readyStates"), path),
        priority_labels=list(raw.get("priorityLabels") or ["P0", "P1", "P2", "P3"]),
        lane_labels=list(raw.get("laneLabels") or ["hotfix"]),
        red_master=_red_master(raw.get("redMaster"), path),
        red_hold=_red_hold(raw.get("redHold"), path),
        close_on_green_ci=_close_on_green_ci(raw.get("redHold"), path),
        gate_log_dir=Path(env.get("AUTOCODER_TRAIN_LOG_DIR") or raw.get("gateLogDir") or state_root / "logs"),
        ready_pattern=raw.get("readyPattern") or DEFAULT_READY_RE,
        note_pattern=raw.get("notePattern") or "",
        preflight_pattern=raw.get("preflightPattern") or DEFAULT_PREFLIGHT_RE,
        ready_tip=_ready_tip(raw.get("readyTip"), path),
        branch_ownership=_branch_ownership(raw.get("branchOwnership"), path),
        branch_policy=_branch_policy(top, path),
        swarm=str(raw.get("swarm") or "merge-train"),
        size=int(env.get("AUTOCODER_TRAIN_SIZE") or raw.get("size") or 4),
        stale_days=int(raw.get("staleDays") or 0),
        classify_limit=int(raw.get("classifyLimit") or 0),
        state_dir=state_root,
        overrides=Path(raw.get("overridesFile") or state_root / "overrides"),
        launched=Path(raw.get("launchedFile") or state_root / "launched.tsv"),
        # The default lives in the per-user state dir, never at a predictable path in a shared /tmp (#592).
        scratch=Path(env.get("AUTOCODER_TRAIN_SCRATCH") or raw.get("scratch") or state_root / "scratch"),
        seed_dirs=list(raw.get("seedDirs") or []),
        seed_marker=raw.get("seedMarker") or ".package-lock.json",
        hooks=dict(raw.get("hooks") or {}),
        regenerated_drivers=list(raw.get("regeneratedMergeDrivers") or []),
        regenerated_advice=str(raw.get("regeneratedAdvice") or ""),
        gate_dirs=_gate_dirs(env.get("AUTOCODER_TRAIN_GATE_DIRS"), raw.get("gateDirs"), env),
        depbot=dict(raw["depbot"]) if isinstance(raw.get("depbot"), dict) else None,
        lockfile_checks=_lockfile_checks(raw.get("lockfileChecks"), path),
        keep_open_labels=_keep_open_labels(top.get("keepOpenOnLandLabels") if isinstance(top, dict) else None, path),
        keep_ready=keep_parse(raw.get("keepReady"), path),
        partial_slice=(env.get("AUTOCODER_TRAIN_PARTIAL_SLICE") or "").strip().lower() not in ("0", "off", "false", "no"),
    )
    if cfg.size < 1:
        raise SystemExit(f"merge-train: train size must be a positive integer, got {cfg.size}")
    return cfg


_KEEP_MODULE = []   # the loaded train_keep, once


def _keep_module():
    """train_keep.py beside this file (#583), loaded by path so a caller that loaded train_lib by path (a test,
    a launcher's copy) finds it too; None where it is absent, and keepReady then reads as off. A train_keep
    imported from another directory is never used."""
    path = (SCRIPTS / "train_keep.py").resolve()
    if not path.is_file():
        return None
    if not _KEEP_MODULE:
        mod = sys.modules.get("train_keep")
        if mod is None or Path(getattr(mod, "__file__", "") or "").resolve() != path:
            import importlib.util
            spec = importlib.util.spec_from_file_location("train_keep", path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
        _KEEP_MODULE.append(mod)
    return _KEEP_MODULE[0]


def keep_parse(raw, path):
    mod = _keep_module()
    return mod.parse(raw, path) if mod else {"on": False}


def keep_verdict(cfg, picked, now=None):
    """(kept, base, note) of train_keep.verdict, or (None, None, "") without the module."""
    mod = _keep_module()
    return mod.verdict(cfg, picked, now) if mod else (None, None, "")


# ── git and tracker plumbing ────────────────────────────────────────────────────────────
def git(repo, *args, check=False, input=None, env=None):
    r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, input=input, env=env)
    if check and r.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed in {repo}: {r.stderr.strip() or r.stdout.strip()}")
    return r


# A tracker call that died in transport (the API edge refusing a TCP connect, a reset, a TLS handshake
# that timed out, a gateway 5xx) is retried a bounded number of times with these pauses, because a fresh
# dial usually reaches another edge: measured on one host, `api.github.com` resolved to one of six
# addresses at a time, one of the six refused connects for a minute or so, and every call in that minute
# failed while the other five addresses answered in milliseconds. Any other failure raises at once.
# The forms are the HTTP client's (`gh` reports a GraphQL call that died in transport as `Post
# "https://api.github.com/graphql": <cause>`: a dial that timed out, a TLS handshake that did not finish, a
# connection the edge reset, a bare `EOF` when the edge closed the stream), the resolver's and the gateway's.
# A read that dies this way is retried and never read as an empty answer.
# issue-deps.sh's _IDEPS_TRANSPORT_RE matches the same forms for the blocked-by scan (#601): keep the two in step.
TRACKER_TRANSPORT_ERROR = re.compile(
    r"i/o timeout|connection reset|connection refused|TLS handshake timeout|unexpected EOF|no such host|"
    r"network is unreachable|context deadline exceeded|HTTP (502|503|504)\b|Bad Gateway|Service Unavailable|Gateway Timeout|"
    r"\b(Post|Get|Put|Patch|Delete) \"https?://[^\"]*\": |\b(dial|read|write) tcp\b|(^|[\s:])EOF\s*$|error connecting to|"
    r"\bgraphql:.*\b(timed? ?out|connection|EOF|reset)\b",
    re.I | re.M)
TRACKER_RETRY_PAUSES = (2, 8, 30)


def tracker(cfg: Config, *args, check=True, sleep=time.sleep, env=None, input=None):
    """Run one `issue_*` function of issue-fns.sh from the repo (so issue-config.sh finds its config);
    `env` adds variables to that call's environment and `input` is its stdin.

    A transport error is retried after each pause of TRACKER_RETRY_PAUSES, whatever `check` says (a
    transport error is never the tracker's answer); the last attempt's result is what `check` judges."""
    attempt = 0
    while True:
        r = subprocess.run(["bash", "-c", 'source "$1" || exit 99; shift; "$@"', "_", str(ISSUE_FNS), *args],
                           capture_output=True, text=True, cwd=str(cfg.repo), env={**os.environ, **env} if env else None,
                           input=input)
        out = (r.stderr or r.stdout).strip()
        # A `timeout(1)`-wrapped call that was killed (124, or 137 for SIGKILL) with nothing on stderr is the shape a transport stall
        # takes on a host whose wrapper cuts the call off before the client can name an error.
        stalled = r.returncode in (124, 137) and not out
        if r.returncode != 0 and attempt < len(TRACKER_RETRY_PAUSES) and (stalled or TRACKER_TRANSPORT_ERROR.search(out)):
            pause = TRACKER_RETRY_PAUSES[attempt]
            attempt += 1
            print(f"tracker call `{' '.join(args)}` died in transport (attempt {attempt} of {len(TRACKER_RETRY_PAUSES) + 1}): "
                  f"{out[:160] or f'exit {r.returncode}, no output (the call was cut off)'}; retrying in {pause}s", file=sys.stderr)
            sleep(pause)
            continue
        if check and r.returncode != 0:
            tries = f" after {attempt + 1} attempts" if attempt else ""
            raise RuntimeError(f"tracker call `{' '.join(args)}` exited {r.returncode}{tries}: {out[:300]}")
        return r


def branch_exists(cfg: Config, branch: str) -> bool:
    return git(cfg.repo, "show-ref", "--verify", "--quiet", cfg.remote_ref(branch)).returncode == 0


def short_tip(cfg: Config, branch: str) -> str:
    r = git(cfg.repo, "rev-parse", "--short=10", cfg.remote_ref(branch))
    return r.stdout.strip() if r.returncode == 0 else "-"


def landing_proof(cfg: Config, tip, ref=None, siblings=()) -> str:
    """How <ref> (default: the integration branch) carries <tip>'s work; "" when it does not.

    `ancestor`  tip is in ref's history (a merge or fast-forward landing);
    `patch`     every commit of tip is patch-equivalent to one in ref (a rebase landing, `git cherry`);
    `content`   merging tip into ref adds nothing: the merge's tree IS ref's tree (`git merge-tree`, the
                repository's merge drivers honoured). A squash landing (one commit for a train of members,
                or for a branch with merge commits) is proven only this way, and it survives later landings
                that touch other hunks of the same files.
    `drivers (ignored driver-owned: <paths>)`
                merging tip into ref differs from ref (or conflicts) ONLY in paths a custom merge driver owns
                (a regenerated file the landing rewrote, a stamp line a driver re-stamps), and tip changes at
                least one path no driver owns. Every hunk of tip's own sources is in ref, and a driver-owned
                file's re-merge is the driver's artefact, not evidence that the member is missing (#377). The
                ignored paths are named so the close-out can be audited.
    `lines (re-merge conflicts only where another landing edited beside this one: <paths>[; ignored driver-owned: <paths>])`
                the re-merge conflicts in paths no driver owns and, once driver-owned paths are set aside,
                differs from ref nowhere else. Each remaining path was modified on both sides since the merge
                base. Ref contains the non-blank additions (#394) and reflects the net removals. A
                driver-owned path beside that conflict (the regenerated page in the same landing, #377) is
                not evidence the member is missing; the close-out names it. A reorder, a pure removal, or an
                added line missing from ref is not this. `landing_gap` names a missing addition or a retained removal.
    `rows`      merging tip into ref changes nothing but the ORDER of lines inside files a merge driver
                owns. A keyed-row driver writes the merged rows in an order it derives from the three
                sides (the ancestor's rows first, then each side's additions), so a landing that went
                through the driver with another ancestor than this proof's (the gate rebased the train
                onto an integration branch that moved under it) holds the member's rows in another order,
                and the re-merge puts them back. Same rows in a driver-owned file: the work is there. A
                reorder in a file no driver owns is the branch's own change and proves nothing.
    `duplicate-add: <paths>`
                merging tip into ref is clean but adds lines to ref, and nothing else: in each differing path
                (a modification, no custom merge driver) the re-merge only ADDS lines, each re-added run is
                already in ref's copy, and every non-blank line tip added since the merge base is in ref. Two
                members that added the same function at the same spot are folded into one copy by the
                landing; a member's stale hunk then no longer lines up with ref's context, so git adds it a
                second time instead of recognising it as present (#545). Granted only with <siblings>, the
                tips of the OTHER members of the same landing: each re-added run must be one this member and
                a sibling both added. A copy ref holds for another reason (boilerplate the file already had)
                is not the member's, so without that sibling evidence the member is unproven.
                The run need not be where the member put it (the fold puts the one copy elsewhere), so a
                sibling's identical run anywhere in the file counts: the identical code is in the landing.
    A tip with no commit of its own (ref already is its tip) is `ancestor`.

    A path merged by one of `regeneratedMergeDrivers` keeps ref's copy in the re-merge (its driver is
    replaced by `true` for the probe): a landing regenerates it from its sources, so the branch's copy of
    it is never what lands and its generator must not run here, from whatever tree this repository has
    checked out.
    """
    ref = ref or cfg.ref
    if git(cfg.repo, "merge-base", "--is-ancestor", tip, ref).returncode == 0:
        return "ancestor"
    cherry = git(cfg.repo, "cherry", ref, tip)
    if cherry.returncode == 0 and not any(ln.startswith("+") for ln in cherry.stdout.splitlines()):
        return "patch"
    keep_ours = [x for d in cfg.regenerated_drivers for x in ("-c", f"merge.{d}.driver=true")]
    merged = git(cfg.repo, *keep_ours, "merge-tree", "--write-tree", "--no-messages", ref, tip)
    if merged.returncode not in (0, 1):   # 1: the merge conflicts (the tree and the conflicted paths still print)
        return ""
    lines = merged.stdout.split("\n")
    merged_tree = lines[0].strip()
    ref_tree = git(cfg.repo, "rev-parse", f"{ref}^{{tree}}").stdout.strip()
    if merged.returncode == 0:
        if merged_tree == ref_tree:
            return "content"
        if same_rows_in_driver_owned_paths(cfg, ref, ref_tree, merged_tree):
            return "rows"
        dup = duplicate_add_paths(cfg, ref, tip, ref_tree, merged_tree, siblings)
        if dup:
            return "duplicate-add: " + ", ".join(dup[:5]) + (f" and {len(dup) - 5} more" if len(dup) > 5 else "")
    conflicted = {ln.split("\t", 1)[1] for ln in lines[1:] if "\t" in ln}
    ignored = differs_only_in_driver_owned_paths(cfg, ref, tip, ref_tree, merged_tree, conflicted)
    if ignored:
        shown = ", ".join(ignored[:5]) + (f" and {len(ignored) - 5} more" if len(ignored) > 5 else "")
        return f"drivers (ignored driver-owned: {shown})"
    adjacent, owned_ignored = lines_present_in_conflicted_paths(cfg, ref, tip, ref_tree, merged_tree, conflicted)
    if adjacent:
        shown = ", ".join(adjacent[:5]) + (f" and {len(adjacent) - 5} more" if len(adjacent) > 5 else "")
        extra = ""
        if owned_ignored:
            ig = ", ".join(owned_ignored[:5]) + (f" and {len(owned_ignored) - 5} more" if len(owned_ignored) > 5 else "")
            extra = f"; ignored driver-owned: {ig}"
        return f"lines (re-merge conflicts only where another landing edited beside this one: {shown}{extra})"
    return ""


def _merged_commit(cfg: Config, ours, theirs):
    """An unreferenced commit merging <theirs> into <ours>, or "" when they do not merge cleanly."""
    keep_ours = [x for d in cfg.regenerated_drivers for x in ("-c", f"merge.{d}.driver=true")]
    merged = git(cfg.repo, *keep_ours, "merge-tree", "--write-tree", "--no-messages", ours, theirs)
    if merged.returncode != 0:
        return ""
    made = git(cfg.repo, "-c", "user.name=merge-train", "-c", "user.email=merge-train@localhost", "commit-tree",
               merged.stdout.split("\n")[0].strip(), "-p", ours, "-p", theirs, "-m", "landing proof probe")
    return made.stdout.strip() if made.returncode == 0 else ""


def _changes_a_plain_path(cfg: Config, ref, tip) -> bool:
    """True when <tip> changes, since its merge base with <ref>, a path no custom merge driver owns."""
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return False
    own = [p for p in git(cfg.repo, "diff", "--name-only", "--no-renames", "-z", base, tip).stdout.split("\0") if p]
    drivers = merge_driver_attrs(cfg, ref, own)
    return any(drivers.get(p, "") in BUILTIN_MERGE_DRIVERS for p in own)


def _strict_proof(cfg: Config, tip, ref) -> str:
    """landing_proof's answer when it covers every hunk of <tip> outside driver-owned paths; "" for `lines` and
    `duplicate-add`. Those two count lines in a file without their place, and a conflict one branch causes lets
    the count stand in for another branch's hunk, so they never speak for a second branch (#681 review)."""
    proof = landing_proof(cfg, tip, ref)
    return "" if proof.startswith(("lines (", "duplicate-add: ")) else proof


def carried_proof(cfg: Config, tip, ref=None, others=()) -> str:
    """How <ref> carries <tip> TOGETHER WITH one or more of <others>; "" when that is not shown (#681).

    landing_proof judges a tip alone, so a line the tip added and another branch then rewrote reads as missing
    work: the base of a two-branch stack was left open and queued after both had landed in one squash commit.

    `stack (carried by <sha>: <proof>)`   <tip> is in the history of another tip that landing_proof finds in <ref>.
                When that proof ignored driver-owned paths, <tip> must change a path no driver owns.
    `merged with <shas>: <proof>`         <tip> merges cleanly with other tips (a sibling stacked on an earlier
                version of it, or two siblings stacked on it), and landing_proof finds that merge in <ref>.
                Git's own merge decides whose line wins, so every line of <tip> that survives it must be in <ref>.
                <tip> must change a path no custom merge driver owns: driver-owned differences are ignored, so
                a tip with nothing else would have no evidence of its own.

    Only tips with <tip>'s own merge bases with <ref> are asked (a stack's tip that merged a newer <ref> is not). A later one can already hold <tip>'s work from a
    landing <ref> has since reverted: the merge then shows no change of <tip>'s, and the revert reads as landed.

    Only a strict proof of the other tip or the merge counts (_strict_proof), so <others> need not have been in
    the same landing: the proof is always of content <ref> holds."""
    ref = ref or cfg.ref
    contains = lambda a, b: git(cfg.repo, "merge-base", "--is-ancestor", a, b).returncode == 0
    bases = lambda t: sorted(git(cfg.repo, "merge-base", "--all", ref, t).stdout.split())   # a criss-cross has several
    own = bases(tip)
    others = [o for o in dict.fromkeys(others) if o and o != tip and own and bases(o) == own]
    above = [o for o in others if contains(tip, o)]
    plain = _changes_a_plain_path(cfg, ref, tip)
    for o in above:
        proof = _strict_proof(cfg, o, ref)
        if proof and (plain or not proof.startswith("drivers (")):
            return f"stack (carried by {o[:10]}: {proof})"
    beside = [o for o in others if not contains(o, tip)]
    if not beside or not plain:
        return ""
    # One at a time first, so a sibling that did not land cannot hide one that did; then all of them together.
    for group in [[o] for o in beside if o not in above] + ([beside] if len(beside) > 1 else []):
        whole, used = tip, []
        for o in group:
            merged = _merged_commit(cfg, whole, o)
            if merged:
                whole = merged
                used.append(o[:10])
        proof = _strict_proof(cfg, whole, ref) if used else ""
        if proof:
            return f"merged with {', '.join(used)}: {proof}"
    return ""


def lines_present_in_conflicted_paths(cfg: Config, ref, tip, ref_tree, merged_tree, conflicted):
    """The plain paths whose re-merge conflict is an ADJACENT edit, not missing work, and the driver-owned
    paths set aside to judge them.

    Returns `(plain, ignored)`. `plain` is empty unless the re-merge of <tip> into <ref> conflicts in those
    paths and, once paths a custom merge driver owns are set aside, differs from <ref> nowhere else. Each
    plain path is a modification on both sides since their merge base, and every non-blank line <tip> ADDED
    to it (against the merge base) is in <ref>'s copy at least as many times. Each non-blank
    line the tip removed occurs no more often in ref than in tip. `ignored` is the driver-owned
    paths that conflicted or differed (a regenerated page, a re-stamped line): their re-merge is the driver's
    artefact, not evidence the member is missing (#377). Two members of one batch that appended at the same
    place of one file land cleanly in the batch's own merge, but each member's re-merge onto the landed
    commit then conflicts with the other's lines right there (#394); a driver-owned difference beside that
    conflict used to hide the member. `([], [])` means the conflict is not of that kind, so the caller keeps
    its verdict."""
    if not conflicted:
        return [], []
    status = git(cfg.repo, "diff", "--name-status", "--no-renames", "-z", ref_tree, merged_tree).stdout.split("\0")
    pairs = [(status[i], status[i + 1]) for i in range(0, len(status) - 1, 2)]
    differing = {p for _, p in pairs}
    involved = sorted(set(conflicted) | differing)
    drivers = merge_driver_attrs(cfg, ref, involved)
    owned = lambda p: drivers.get(p, "") not in BUILTIN_MERGE_DRIVERS
    ignored = [p for p in involved if owned(p)]
    conflicted = {p for p in conflicted if not owned(p)}
    differing = {p for p in differing if not owned(p)}
    if not conflicted or not differing <= conflicted:
        return [], []
    if ignored and driver_owned_change_missing(cfg, ref, tip, ignored, drivers):
        return [], []   # a driver-owned path is set aside only when the tip's own change to it landed (#711)
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return [], []
    for p in sorted(conflicted):
        tip_blob = git(cfg.repo, "rev-parse", "-q", "--verify", f"{tip}:{p}")
        ref_blob = git(cfg.repo, "rev-parse", "-q", "--verify", f"{ref}:{p}")
        base_blob = git(cfg.repo, "rev-parse", "-q", "--verify", f"{base}:{p}")
        if tip_blob.returncode or ref_blob.returncode or base_blob.returncode:
            return [], []   # an addition, deletion or rename: not an adjacent edit
        base_counts, added_lines, removed_lines = _net_changed_lines(cfg, f"{base}:{p}", f"{tip}:{p}")
        ref_counts = _line_counts(cfg, f"{ref}:{p}")
        if ref_counts == base_counts:
            return [], []   # ref did not touch the file: nothing edited beside this branch, so the conflict is its own
        if not added_lines or _first_short_added(cfg, f"{tip}:{p}", ref_counts, added_lines) is not None:
            return [], []   # a reorder, a pure removal, or a line this branch added that is not in ref
        if _first_retained_removal(ref_counts, removed_lines) is not None:
            return [], []
    return sorted(conflicted), ignored


def _added_blocks(diff_text):
    """The runs of added lines of a `git diff -U0`, each as its list of non-blank lines (empty runs dropped)."""
    blocks, run = [], []
    for ln in diff_text.split("\n"):
        if ln.startswith("+") and not ln.startswith("+++"):
            if ln[1:].strip():
                run.append(ln[1:].rstrip("\r"))
            continue
        if run:
            blocks.append(run)
        run = []
    if run:
        blocks.append(run)
    return blocks


def _nonblank_lines(cfg: Config, spec):
    blob = subprocess.run(["git", "-C", str(cfg.repo), "cat-file", "-p", spec], capture_output=True).stdout
    return [ln.decode("utf-8", "replace").rstrip("\r") for ln in blob.split(b"\n") if ln.strip()]


def _holds_block(lines, block):
    """True when <block> occurs in <lines> as a contiguous run."""
    n = len(block)
    return any(lines[i:i + n] == block for i in range(len(lines) - n + 1))


def _in_some_block(blocks, block):
    return any(_holds_block(b, block) for b in blocks)


# A re-added run shorter than this is not evidence of a folded duplicate: a single `return None`, `}` or
# `pass` occurs elsewhere in most files and in most branches' additions (#545).
DUPLICATE_MIN_LINES = 2


def _readded_blocks(cfg: Config, ref_tree, merged_tree, p):
    """The runs <merged_tree>:<p> adds to <ref_tree>:<p> (non-blank lines, contiguous) when it ONLY adds, each
    run is at least DUPLICATE_MIN_LINES long and each already occurs in <ref_tree>:<p> as a contiguous run:
    the duplicate-add shape (#545). None when the path is not that shape."""
    d = git(cfg.repo, "diff", "-U0", "--no-color", "--no-renames", ref_tree, merged_tree, "--", p)
    if d.returncode != 0:
        return None
    if any(ln.startswith("-") and not ln.startswith("---") for ln in d.stdout.split("\n")):
        return None
    blocks = _added_blocks(d.stdout)
    held = _nonblank_lines(cfg, f"{ref_tree}:{p}")
    if blocks and all(len(b) >= DUPLICATE_MIN_LINES and _holds_block(held, b) for b in blocks):
        return blocks
    return None


def _own_added_blocks(cfg: Config, ref, tip, p):
    """The runs <tip> added to <p> since its merge base with <ref> ([] when it has none, or no such file)."""
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return []
    return _added_blocks(git(cfg.repo, "diff", "-U0", "--no-color", "--no-renames", base, tip, "--", p).stdout)


def duplicate_add_paths(cfg: Config, ref, tip, ref_tree, merged_tree, siblings=()):
    """The sorted paths in which a CLEAN re-merge of <tip> into <ref> differs from <ref> only by re-adding
    lines <ref> already holds, when every differing path is such a path (a modification with a built-in merge
    driver), every non-blank line <tip> added since the merge base is in <ref> with no removal of <tip>'s
    retained, and every re-added run is one <tip> and one of <siblings> (the other members of the same
    landing) both added: the landing folded their two copies into one (#545). [] otherwise, and always []
    with no siblings: a run <ref> holds that no sibling added is not proven to be this member's."""
    siblings = [s for s in siblings if s and s != tip]
    if not siblings:
        return []
    status = git(cfg.repo, "diff", "--name-status", "--no-renames", "-z", ref_tree, merged_tree).stdout.split("\0")
    pairs = [(status[i], status[i + 1]) for i in range(0, len(status) - 1, 2)]
    if not pairs or any(st != "M" for st, _ in pairs):
        return []
    paths = sorted(p for _, p in pairs)
    drivers = merge_driver_attrs(cfg, ref, paths)
    if any(drivers.get(p, "") not in BUILTIN_MERGE_DRIVERS for p in paths):
        return []
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return []
    for p in paths:
        readded = _readded_blocks(cfg, ref_tree, merged_tree, p)
        if readded is None:
            return []
        if any(git(cfg.repo, "rev-parse", "-q", "--verify", f"{side}:{p}").returncode for side in (base, tip)):
            return []
        _, added_lines, removed_lines = _net_changed_lines(cfg, f"{base}:{p}", f"{tip}:{p}")
        ref_counts = _line_counts(cfg, f"{ref}:{p}")
        if _first_short_added(cfg, f"{tip}:{p}", ref_counts, added_lines) is not None:
            return []
        if _first_retained_removal(ref_counts, removed_lines) is not None:
            return []
        mine = _own_added_blocks(cfg, ref, tip, p)
        theirs = [b for s in siblings for b in _own_added_blocks(cfg, ref, s, p)]
        if not all(_in_some_block(mine, b) and _in_some_block(theirs, b) for b in readded):
            return []
    return paths


# merge drivers git implements itself, plus the attribute states check-attr reports when no named driver
# is set. `set` is the boolean `merge` attribute (built-in 3-way); `unset` is `-merge`; `unspecified` is
# no attribute. A named driver is `merge=<name>` and is not in this set. None of the built-in drivers
# reorders lines, so a line-order difference in a path they own is a real change of the branch's.
BUILTIN_MERGE_DRIVERS = {"", "unspecified", "unset", "set", "text", "binary", "union"}


def merge_driver_attrs(cfg: Config, source, paths):
    """{path: the `merge` attribute of <source>'s tree} (git 2.40+ reads the tree's .gitattributes; an older
    git reads the working tree's)."""
    if not paths:
        return {}
    stdin = "\0".join(paths) + "\0"   # on stdin, so a tree-wide list never hits the argv limit
    r = git(cfg.repo, "check-attr", "-z", "--stdin", f"--source={source}", "merge", input=stdin)
    if r.returncode != 0:
        r = git(cfg.repo, "check-attr", "-z", "--stdin", "merge", input=stdin)
    if r.returncode != 0:
        return {}
    fields = r.stdout.split("\0")
    return {fields[i]: fields[i + 2] for i in range(0, len(fields) - 2, 3)}


def same_rows_in_driver_owned_paths(cfg: Config, ref, ref_tree, merged_tree) -> bool:
    """True when <merged_tree> differs from <ref_tree> only in the order of lines inside files whose `merge`
    attribute (in <ref>'s tree) names a custom merge driver: every differing path is a modification (no
    file added, deleted or retyped), its driver is not one of git's own, and the two copies hold the same
    lines the same number of times."""
    status = git(cfg.repo, "diff", "--name-status", "--no-renames", "-z", ref_tree, merged_tree).stdout.split("\0")
    pairs = [(status[i], status[i + 1]) for i in range(0, len(status) - 1, 2)]
    if not pairs or any(st != "M" for st, _ in pairs):
        return False
    paths = [p for _, p in pairs]
    drivers = merge_driver_attrs(cfg, ref, paths)
    for p in paths:
        if drivers.get(p, "") in BUILTIN_MERGE_DRIVERS:
            return False
        if _line_counts(cfg, f"{ref_tree}:{p}") != _line_counts(cfg, f"{merged_tree}:{p}"):
            return False
    return True


def differs_only_in_driver_owned_paths(cfg: Config, ref, tip, ref_tree, merged_tree, conflicted=()):
    """The sorted paths in which re-merging <tip> into <ref> differs from <ref> (<merged_tree> against
    <ref_tree>, plus the merge's <conflicted> paths) when every one of them is owned by a custom merge driver
    (its `merge` attribute in <ref>'s tree is not one of git's own) and <tip> changes at least one path no
    such driver owns; [] otherwise. The second condition is what makes this a proof: a member whose only
    changes are driver-owned has nothing outside them that could show it landed."""
    diff = git(cfg.repo, "diff", "--name-only", "--no-renames", "-z", ref_tree, merged_tree)
    if diff.returncode != 0:
        return []
    paths = sorted({p for p in diff.stdout.split("\0") if p} | set(conflicted))
    if not paths:
        return []
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return []
    own = [p for p in git(cfg.repo, "diff", "--name-only", "--no-renames", "-z", base, tip).stdout.split("\0") if p]
    drivers = merge_driver_attrs(cfg, ref, sorted(set(paths) | set(own)))
    owned = lambda p: drivers.get(p, "") not in BUILTIN_MERGE_DRIVERS
    if not all(owned(p) for p in paths) or all(owned(p) for p in own):
        return []
    if driver_owned_change_missing(cfg, ref, tip, paths, drivers):
        return []
    return paths


def driver_owned_change_missing(cfg: Config, ref, tip, paths, drivers=None) -> str:
    """`<path>: <line>` (or `<path>: retained removed line <line>`) for the first change <tip> made to a
    driver-owned path of <paths> that <ref> does not hold; "" when every such change is there (#711, #712).

    A driver-owned path is set aside by the `drivers` and `lines` proofs because its re-merge is the
    driver's artefact, but the tip's own change to it is still the tip's work: a keyed row the tip added,
    or a row whose value it changed, must be on <ref>, or the member's other changes can land while the
    row never does. Per hunk of <tip>'s diff from its merge base: each non-blank line it adds must be in
    <ref>'s copy. The one exception is a hunk that replaces N lines with N lines: its i-th added line may be
    absent when <ref> no longer holds the i-th line it replaced either (the landing rewrote that line: a
    re-stamped stamp line, #377). Any other hunk, one that also adds or drops lines, gets no exception, so
    a member that both changed and added rows is proven only when <ref> holds them all; otherwise it stays
    in the queue. Accepted limit: a row whose value <ref> also changed, to another value, reads as
    re-stamped; without the driver's semantics the two cannot be told apart. A row the tip deleted must be
    gone from <ref> too (#712): in every hunk, a removed non-blank line that <ref> holds more times than <tip>
    does is missing work, even when the line that replaced it is on <ref> (a sibling may have added it). A
    re-stamp is unaffected, since <ref> no longer holds the line it rewrote. Counts, not presence, so a row
    the tip only moved, or one it keeps elsewhere, is not a removal.
    Lines are compared as bytes (decoded losslessly), so two rows that differ only in bytes that
    are not UTF-8 never match. Paths of `regeneratedMergeDrivers` are skipped: the branch's copy of a
    regenerated file is never what lands."""
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return ""
    drivers = drivers if drivers is not None else merge_driver_attrs(cfg, ref, list(paths))
    for p in sorted(paths):
        driver = drivers.get(p, "")
        if driver in BUILTIN_MERGE_DRIVERS or driver in cfg.regenerated_drivers:
            continue
        ref_counts, tip_counts = (_text_line_counts(cfg, f"{side}:{p}") for side in (ref, tip))
        # Bytes, decoded leniently: a driver-owned file need not be UTF-8. No external diff or textconv: the
        # hunks must be the file's own lines, as `held` is.
        raw = subprocess.run(["git", "-C", str(cfg.repo), "diff", "-U0", "--no-color", "--no-renames",
                              "--no-ext-diff", "--no-textconv", base, tip, "--", p], capture_output=True)
        if raw.returncode != 0:
            return f"{p}: its change could not be read"
        for removed, added in _diff_hunks(raw.stdout.decode("utf-8", "surrogateescape")):
            one_for_one = len(removed) == len(added)
            for i, ln in enumerate(added):
                if ln in ref_counts or (one_for_one and removed[i] not in ref_counts):
                    continue   # on ref, or the line it replaced was rewritten on ref too (a re-stamp)
                return f"{p}: {_show_added_line(_shown(ln))}"
            for ln in removed:   # every hunk: an added line master holds for another reason does not excuse it
                if ref_counts.get(ln, 0) > tip_counts.get(ln, 0):
                    return f"{p}: retained removed line {_show_added_line(_shown(ln))}"
    return ""


def _text_line_counts(cfg: Config, spec):
    """{line: count} of <spec>'s non-blank lines, CR stripped, decoded losslessly; {} when it does not exist."""
    blob = subprocess.run(["git", "-C", str(cfg.repo), "cat-file", "-p", spec], capture_output=True).stdout
    counts = {}
    for ln in blob.decode("utf-8", "surrogateescape").split("\n"):
        if ln.strip():
            ln = ln.rstrip("\r")
            counts[ln] = counts.get(ln, 0) + 1
    return counts


def _shown(line) -> str:
    return line.encode("utf-8", "surrogateescape").decode("utf-8", "replace")


def _diff_hunks(diff_text):
    """[(removed, added)] per hunk of a `git diff -U0`, each the hunk's non-blank lines."""
    hunks, cur = [], None
    for ln in diff_text.split("\n"):
        if ln.startswith("@@"):
            cur = ([], [])
            hunks.append(cur)
        elif cur is None:
            continue   # the file header (one path per diff): its ---/+++ lines come before the first hunk
        elif ln.startswith("-") and ln[1:].strip():
            cur[0].append(ln[1:].rstrip("\r"))
        elif ln.startswith("+") and ln[1:].strip():
            cur[1].append(ln[1:].rstrip("\r"))
    return hunks


def _line_counts(cfg: Config, spec):
    blob = subprocess.run(["git", "-C", str(cfg.repo), "cat-file", "-p", spec], capture_output=True).stdout
    counts = {}
    for ln in blob.splitlines(keepends=True):
        counts[ln] = counts.get(ln, 0) + 1
    return counts


def _net_changed_lines(cfg: Config, base_spec, tip_spec):
    """Base counts, net additions, and maximum remaining counts for non-blank net removals."""
    base_counts = _line_counts(cfg, base_spec)
    tip_counts = _line_counts(cfg, tip_spec)
    added = {line: n - base_counts.get(line, 0) for line, n in tip_counts.items()
             if line.strip() and n > base_counts.get(line, 0)}
    removed = {line: tip_counts.get(line, 0) for line, n in base_counts.items()
               if line.strip() and tip_counts.get(line, 0) < n}
    return base_counts, added, removed


def _first_retained_removal(ref_counts, removed_lines):
    return next((line for line, limit in removed_lines.items() if ref_counts.get(line, 0) > limit), None)


def _first_short_added(cfg: Config, tip_spec, ref_counts, added_lines):
    """The first non-blank line of <tip_spec>, in file order, that <tip> added and <ref_counts> holds
    fewer times than were added; None when every such line is there."""
    blob = subprocess.run(["git", "-C", str(cfg.repo), "cat-file", "-p", tip_spec], capture_output=True).stdout
    seen = set()
    for line in blob.splitlines(keepends=True):
        if line not in added_lines or line in seen:
            continue
        seen.add(line)
        if ref_counts.get(line, 0) < added_lines[line]:
            return line
    return None


def _show_added_line(line) -> str:
    text = line.decode("utf-8", "replace") if isinstance(line, bytes) else line
    text = text.rstrip("\r\n")
    return text if len(text) <= 120 else text[:117] + "..."


def landing_gap(cfg: Config, tip, ref=None) -> str:
    """Describe a missing addition or a retained removal in a plain path."""
    ref = ref or cfg.ref
    base = git(cfg.repo, "merge-base", ref, tip).stdout.strip()
    if not base:
        return ""
    paths = [p for p in git(cfg.repo, "diff", "--name-only", "--no-renames", "-z", base, tip).stdout.split("\0") if p]
    if not paths:
        return ""
    drivers = merge_driver_attrs(cfg, ref, paths)
    for p in sorted(paths):
        if drivers.get(p, "") not in BUILTIN_MERGE_DRIVERS:
            continue
        if any(git(cfg.repo, "rev-parse", "-q", "--verify", f"{side}:{p}").returncode for side in (base, tip, ref)):
            continue
        _, added_lines, removed_lines = _net_changed_lines(cfg, f"{base}:{p}", f"{tip}:{p}")
        if not added_lines:
            continue
        ref_counts = _line_counts(cfg, f"{ref}:{p}")
        short = _first_short_added(cfg, f"{tip}:{p}", ref_counts, added_lines)
        if short is not None:
            return f"{p}: {_show_added_line(short)}"
        retained = _first_retained_removal(ref_counts, removed_lines)
        if retained is not None:
            return f"{p}: retained removed line {_show_added_line(retained)}"
    owned = [p for p in paths if drivers.get(p, "") not in BUILTIN_MERGE_DRIVERS
             and not git(cfg.repo, "rev-parse", "-q", "--verify", f"{ref}:{p}").returncode]
    missing = driver_owned_change_missing(cfg, ref, tip, owned, drivers) if owned else ""
    if missing:
        return missing   # a driver-owned row the tip added or changed is not on ref, or one it deleted still is (#711, #712)
    # Nothing missing and nothing retained: say what the re-merge does instead of implying lost work (#545).
    keep_ours = [x for d in cfg.regenerated_drivers for x in ("-c", f"merge.{d}.driver=true")]
    merged = git(cfg.repo, *keep_ours, "merge-tree", "--write-tree", "--no-messages", ref, tip)
    if merged.returncode == 0:
        merged_tree = merged.stdout.split("\n")[0].strip()
        ref_tree = git(cfg.repo, "rev-parse", f"{ref}^{{tree}}").stdout.strip()
        status = git(cfg.repo, "diff", "--name-status", "--no-renames", "-z", ref_tree, merged_tree).stdout.split("\0")
        pairs = [(status[i], status[i + 1]) for i in range(0, len(status) - 1, 2)]
        differ = [p for _, p in pairs]
        kinds = merge_driver_attrs(cfg, ref, differ)
        dup = [p for st, p in pairs if st == "M" and kinds.get(p, "") in BUILTIN_MERGE_DRIVERS
               and _readded_blocks(cfg, ref_tree, merged_tree, p) is not None]
        # Only when every other difference is a driver's artefact: a missing file is not a duplicate.
        if dup and all(p in dup or kinds.get(p, "") not in BUILTIN_MERGE_DRIVERS for p in differ):
            return f"re-merge duplicates lines {ref} already holds in {', '.join(dup[:5])}"
    return ""


def regenerate_only(cfg: Config, ref, base=None):
    """The paths <ref> changes against <base> (default: the integration branch) when EVERY one of them
    is merged by one of `regeneratedMergeDrivers` (the `merge` attribute of <base>'s .gitattributes); None
    when any path is not, or when nothing changed, or when no driver is configured.

    A landing regenerates such a path from its sources (the project's regenerate step runs on the
    assembled tree), so a change that touches only regenerated paths lands NOTHING: the regenerated
    copy is what the sources say, whatever the branch wrote. Measured on one project: three bot PRs that
    edited only a generated export each took a tracking issue, a READY and a train slot, and the train
    landed an empty rebase. A branch that also edits a source (or .gitattributes itself) is not this.
    """
    if not cfg.regenerated_drivers:
        return None
    base = base or cfg.ref
    mb = git(cfg.repo, "merge-base", base, ref).stdout.strip() or base
    paths = [p for p in git(cfg.repo, "diff", "--name-only", "--no-renames", "-z", mb, ref).stdout.split("\0") if p]
    if not paths:
        return None
    # The attributes of <base>'s tree (git 2.40+); an older git reads the working tree's .gitattributes.
    stdin = "\0".join(paths) + "\0"   # on stdin, so a tree-wide diff never hits the argv limit
    r = git(cfg.repo, "check-attr", "-z", "--stdin", f"--source={base}", "merge", input=stdin)
    if r.returncode != 0:
        r = git(cfg.repo, "check-attr", "-z", "--stdin", "merge", input=stdin)
    if r.returncode != 0:
        return None
    fields = r.stdout.split("\0")
    drivers = {fields[i]: fields[i + 2] for i in range(0, len(fields) - 2, 3)}
    if all(drivers.get(p) in cfg.regenerated_drivers for p in paths):
        return paths
    return None


def regenerate_only_note(cfg: Config, paths):
    shown = ", ".join(f"`{p}`" for p in paths[:6]) + (f" and {len(paths) - 6} more" if len(paths) > 6 else "")
    return (f"changes only regenerated files ({shown}), which a landing regenerates from their sources: it would land nothing."
            + (f" {cfg.regenerated_advice}" if cfg.regenerated_advice else ""))


# ── READY pickup ────────────────────────────────────────────────────────────────────────
def _iso(ts: str) -> str:
    """'2026-11-21 02:00' (file backend) -> '2026-11-21T02:00:00Z'; an ISO string passes through."""
    ts = ts.strip()
    if re.match(r"^\d{4}-\d{2}-\d{2}T", ts):
        return ts
    try:
        return datetime.strptime(ts[:16], "%Y-%m-%d %H:%M").replace(tzinfo=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return ts


def ready_comments(issue: dict) -> list:
    """Every comment of an `issue_get` result, oldest first, as {body, createdAt|None, id|None}. `createdAt` is
    ledger_ts()'s UTC form, so two of them compare as text whatever offset the tracker writes. `id` is the
    tracker's comment id (GitHub's node id, else the comment's url), or None where the backend gives none."""
    out = []
    for c in issue.get("comments") or []:
        if isinstance(c, dict):
            out.append({"body": c.get("body") or "", "createdAt": ledger_ts(c.get("createdAt") or c.get("created_at")),
                        "id": c.get("id") or c.get("url") or None})
    if out:
        return out
    # The file backend keeps a comment as a blockquote appended to the body: `> **<time>** <first line>`,
    # and the comment's remaining lines follow as they were written (a multi-line READY: the block in a
    # fence). Comments are appended after the body, so once the first header is seen every line up to the
    # next header belongs to the comment before it; a `> ` prefix on such a line is stripped.
    cur = None
    for line in (issue.get("body") or "").splitlines():
        m = BLOCKQUOTE_COMMENT_RE.match(line)
        if m:
            cur = {"body": m.group(2), "createdAt": ledger_ts(_iso(m.group(1))), "id": None}
            out.append(cur)
        elif cur is not None:
            cur["body"] += "\n" + (line[2:] if line.startswith("> ") else line)
    for c in out:
        c["body"] = c["body"].strip()
    return out


# The branch position of a READY line: `@`, `at` or `:` and then a sha. NAMED_SHA_RE's separator is optional, which
# would let a backticked word followed by a run number count; a bare name needs the explicit separator (#531).
BRANCH_POSITION_RE = re.compile(r"^\s*(?:@|at\b|:)\s*`?[0-9a-f]{7,40}`?(?![0-9A-Za-z])")


def _names_a_tip(body: str, end: int) -> bool:
    """True when the rest of the line after <end> starts with `@`, `at` or `:` and a sha (`` `b` @ sha ``): the
    token before it sits in the READY line's branch position."""
    nl = body.find("\n", end)
    return bool(BRANCH_POSITION_RE.match(body[end: nl if nl >= 0 else len(body)]))


def _bare_name(name: str) -> bool:
    """A slash-less backticked token that could be a branch name: not empty, not a file, not a hex word (a sha)."""
    return bool(name) and "/" not in name and not FILE_EXT_RE.search(name) and not re.fullmatch(r"[0-9a-f]{7,40}", name)


def branch_candidates(body: str, extra_exclude=()) -> list:
    """Backticked branch-shaped names in order of appearance; `origin/` stripped, environment branches dropped.
    A name needs a `/` (BRANCH_SHAPE_RE: a stray backticked word is no branch), except in the branch position,
    right before the sha a READY names for it (`` `issue-12-x` @ sha ``, #531): a bare name there is a branch."""
    body = body or ""
    seen, out = set(), []
    for m in BRANCH_TOKEN_RE.finditer(body):
        name = re.sub(r"^origin/", "", m.group(1))
        shaped = BRANCH_SHAPE_RE.match(name) or (_bare_name(name) and _names_a_tip(body, m.end()))
        if not shaped or FILE_EXT_RE.search(name):
            continue
        if name in ENV_BRANCHES or name in extra_exclude or name in seen:
            continue
        seen.add(name)
        out.append(name)
    return out


def no_branch_note(body: str, candidates) -> str:
    """The note of a `no-branch` item: the names it tried; with none, the backticked names on the READY's first
    line that the branch pattern refused for want of a `/` (#531), so the owner can fix the name; else that the
    READY names no backticked branch."""
    if candidates:
        return ",".join(candidates)
    first = next((ln for ln in (body or "").splitlines() if ln.strip()), "")
    bare = []
    for tok in BRANCH_TOKEN_RE.findall(first):
        name = re.sub(r"^origin/", "", tok)
        if _bare_name(name) and name not in ENV_BRANCHES and name not in bare:
            bare.append(name)
    if bare:
        names = ", ".join(f"`{b}`" for b in bare)
        return (f"{names} did not match the branch pattern (no `/`); name the branch as `<prefix>/<name>`, or put the "
                f"sha right after it (`` `{bare[0]}` @ <sha> ``), and post READY again")
    return "the READY names no backticked branch"


def ready_basis(cfg: Config, body: str) -> str:
    """'preflight' when the READY carries enqueue.sh's PASS block (preflighted on a host that does not gate,
    never pre-checked: the batch gate is its first full test), else 'ready'."""
    return "preflight" if cfg.preflight_pattern and re.search(cfg.preflight_pattern, body or "") else "ready"


def named_tip(body: str, branch: str):
    """The sha a READY names for <branch>: the hex word (7 to 40 digits) right after the branch's backticked
    name, joined by `@`, `at` or `:` (`` `b` @ sha ``), or None. Nothing else counts: a sha elsewhere on the
    line or in the comment (a base the branch was rebased onto, another branch of a stack quoted before the
    tip, a landed commit, a run number) is not this branch's tip, and no sha means the current tip."""
    for line in (body or "").splitlines():
        for token in (f"`{branch}`", f"`origin/{branch}`"):
            at = line.find(token)
            if at >= 0:
                m = NAMED_SHA_RE.match(line[at + len(token):])
                return m.group(1) if m else None
    return None


def branch_patch_id(cfg: Config, rev) -> str:
    """One patch id for the whole work of <rev> against its merge base with the integration branch,
    with no context lines, so a rebase over a neighbouring edit keeps it and a change to the branch's own
    lines (new work, a conflict resolved) changes it. "" when <rev> adds nothing."""
    base = git(cfg.repo, "merge-base", cfg.ref, rev).stdout.strip()
    if not base:
        return ""
    diff = git(cfg.repo, "diff", "-U0", "--no-renames", "--no-color", "--no-ext-diff", base, rev).stdout
    out = git(cfg.repo, "patch-id", "--stable", input=diff).stdout.split()
    return out[0] if out else ""


def tip_relation(cfg: Config, branch: str, named: str):
    """How the branch's current remote tip relates to the sha its READY named: (relation, named_full).

    same          the tip is the named sha
    fast-forward  the named sha is in the tip's history and the tip carries the same patches (the branch
                  merged the integration branch in, or an empty commit)
    rebase        the tip carries the same patches on another base (a rebase, a squash, a reword)
    moved         the tip carries other work: its patches against the integration branch differ
    base          the named sha is in the integration branch's history (a base the READY mentioned,
                  or landed work): it names no tip of this branch
    unknown       this clone has no such commit (a force-push never fetched here, a typo)
    """
    r = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{named}^{{commit}}")
    if r.returncode != 0:
        return ("unknown", named)
    full = r.stdout.strip()
    tip = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{cfg.remote_ref(branch)}^{{commit}}").stdout.strip()
    if full == tip:
        return ("same", full)
    if git(cfg.repo, "merge-base", "--is-ancestor", full, cfg.ref).returncode == 0:
        return ("base", full)
    if branch_patch_id(cfg, full) != branch_patch_id(cfg, tip):
        return ("moved", full)
    ff = git(cfg.repo, "merge-base", "--is-ancestor", full, cfg.remote_ref(branch)).returncode == 0
    return ("fast-forward" if ff else "rebase", full)


def ready_lead(cfg: Config, body: str):
    """The lead of a READY comment (the text before READY on its first line), or None when the comment is no
    READY: its first non-empty line does not match readyPattern, is a quote (`> `), or the lead names a
    branch, a hex word of 7 digits or more (a sha) or an issue reference (`#<n>`), or runs past
    READY_LEAD_WORDS words. `[swarm] READY:`, `[swarm] worker `w`: **READY** —`, `**[swarm]** READY` and a
    bare `READY `b` @ sha` pass; `no label change here: the commits ride in the stack on `b` @ sha (READY posted
    on #<m>)`, `FYI: #<m>'s READY ...`, `Landed: `b` (READY abc)` and a `> `-quoted READY do not."""
    first = next((ln for ln in (body or "").splitlines() if ln.strip()), "")
    if first.lstrip().startswith(">"):
        return None
    m = re.compile(cfg.ready_pattern).search(first)
    if not m:
        return None
    lead = first[:m.start()]
    if branch_candidates(lead) or HEX_WORD_RE.search(lead) or ISSUE_REF_RE.search(lead) or len(lead.split()) > READY_LEAD_WORDS:
        return None
    return lead


def is_ready(cfg: Config, body: str) -> bool:
    """True for a comment that SAYS READY first (ready_lead) and is not one of the train's own (`<swarm>: `)."""
    return bool(not (body or "").lstrip().startswith(f"{cfg.swarm}:") and ready_lead(cfg, body) is not None)


def mentions_ready(cfg: Config, comments: list) -> bool:
    """True when some comment (not the train's own) contains the READY word at all, READY comment or not."""
    ready_re = re.compile(cfg.ready_pattern)
    return any(ready_re.search(c["body"]) and not c["body"].lstrip().startswith(f"{cfg.swarm}:") for c in comments)


_DEFAULT_BRANCH_POLICY = branch_policy.Policy()   # no `branch` block: compiled once, not per READY


def branch_names_issue(branch: str, issue, policy=None) -> bool:
    """The branch's name carries the issue number. The branch-naming policy decides first (#623): the issue
    `policy.issue_of(branch)` reads back (the `branch` block of .autocoder.json, or its defaults when `policy` is
    None), so a branch cut by a custom `pattern` or matched by `accept` belongs to its issue. Failing that, the
    looser READY forms still count: `issue-<n>` (not followed by a digit) or a path segment starting `<n>-`
    (`hotfix/x/issue-12-y`, `12-login`); `issue-120` is not 12."""
    if (policy or _DEFAULT_BRANCH_POLICY).issue_of(branch) == str(issue):
        return True
    n = re.escape(str(issue))
    return bool(re.search(rf"(^|[^0-9A-Za-z])issue-{n}(?![0-9])", branch) or re.search(rf"(^|/){n}-", branch))


def stack_declares(body: str, branch: str, issue) -> bool:
    """The comment has a `stack:` line naming <branch> in backticks together with `#<issue>`: the explicit
    statement that the branch is a stack carrying this issue (a lower slice rides in an upper slice's branch)."""
    tokens = (f"`{branch}`", f"`origin/{branch}`")
    ref = re.compile(rf"#{re.escape(str(issue))}(?![0-9])")
    return any(any(t in m.group(1) for t in tokens) and ref.search(m.group(1)) for m in STACK_LINE_RE.finditer(body or ""))


def branch_owned(cfg: Config, body: str, branch: str, issue) -> bool:
    """Whether a READY on <issue> may plan <branch>: `branchOwnership: any`, a name carrying the number, or a
    `stack:` line declaring it (see branch_names_issue, stack_declares)."""
    return (cfg.branch_ownership == "any" or branch_names_issue(branch, issue, cfg.branch_policy)
            or stack_declares(body, branch, issue))


def foreign_branch_note(branch: str, issue) -> str:
    return (f"`{branch}` does not belong to #{issue}: its name carries neither `issue-{issue}` nor a segment `{issue}-`, and the READY "
            f"has no `stack:` line naming it with #{issue}; not planned. A stack carrying this issue says so in the READY: "
            f"a line `stack: `{branch}` carries #{issue}`; otherwise post the READY on the branch's own issue (or set "
            f"`train.branchOwnership` to `any`)")


def pick_ready(cfg: Config, comments: list, issue):
    """The READY an item is read from: {createdAt, body, branch|None, foreign|None, candidates, named, basis}, or None.

    A READY comment says READY first (is_ready: the first line, a short lead naming no branch, sha or issue
    reference; a comment that merely mentions READY is passed over, as are the train's own `<swarm>: ` comments,
    whose `tip-moved` and drop notes quote the branch, its tip and the word READY). Of the READYs, newest first,
    the first that names a branch existing on the remote decides: when that branch belongs to <issue>
    (branch_owned: the name carries the number, or a `stack:` line declares it) it is the item's branch; when it
    does not, the item is `foreign` at that branch and never plans (an older READY is not consulted: the newest is
    the worker's word, wrong or not). A comment naming no existing branch is passed over, so a coordinator's later
    "rebase and re-READY" note never shadows the worker's READY. When none names an existing branch, the newest
    READY that is not a coordinator's note stands (else the newest), so the no-branch report still quotes what
    the worker said. `basis` is ready_basis() of the comment picked: a preflight READY (enqueue.sh) is a
    first-class item, taken and gated like any other, and the row says what it is. `named` is the sha the READY
    names for the branch (named_tip), or None.
    """
    note_re = re.compile(cfg.note_pattern) if cfg.note_pattern else None
    ready = [c for c in reversed(comments) if is_ready(cfg, c["body"])]
    if not ready:
        return None
    newest_worker = next((c for c in ready if not (note_re and note_re.search(c["body"]))), ready[0])
    for c in ready:
        cands = branch_candidates(c["body"], {cfg.integration})
        foreign = None
        for b in cands:
            if not branch_exists(cfg, b):
                continue
            if branch_owned(cfg, c["body"], b, issue):
                return {**c, "branch": b, "foreign": None, "candidates": cands, "named": named_tip(c["body"], b), "basis": ready_basis(cfg, c["body"])}
            foreign = foreign or b
        if foreign:
            return {**c, "branch": None, "foreign": foreign, "candidates": cands, "named": None, "basis": ready_basis(cfg, c["body"])}
    return {**newest_worker, "branch": None, "foreign": None, "candidates": branch_candidates(newest_worker["body"], {cfg.integration}),
            "named": None, "basis": ready_basis(cfg, newest_worker["body"])}


def ready_pick(cfg: Config, comments, issue, rc=0, err=""):
    """`merge-train.py pick-ready`'s answer (#464): (exit, object). The READY the train would act on for <issue>,
    from pick_ready over <comments> and nothing else, so a lane beside the train reads READY by the same rule:

      0  {branch, sha, tip, comment_id, created_at, flags}: `sha` is the sha the READY names for the branch
         (named_tip) or null, `tip` the branch's current remote tip; `flags` lists `preflight` for an
         enqueue.sh READY (ready_basis)
      1  {reason, note}, reason one of the plan's own states: `unread` (comments is None or empty: the read
         failed or came back short; read again), `no-ready` (comments read, none says READY first),
         `no-branch` (the READY names no branch on the remote; note: the names tried), `foreign-branch` (it
         names a branch that is not the issue's; note: why)
    """
    if not comments:
        return 1, {"reason": "unread", "note": UNREAD_NOTE.format(rc=rc, n=0, err=f" ({err})" if err else "")}
    picked = pick_ready(cfg, comments, issue)
    if picked is None:
        return 1, {"reason": "no-ready", "note": NO_READY_NOTE if mentions_ready(cfg, comments) else
                   f"no comment says READY ({len(comments)} comment(s) read)"}
    if picked.get("foreign"):
        return 1, {"reason": "foreign-branch", "note": foreign_branch_note(picked["foreign"], issue)}
    if not picked["branch"]:
        return 1, {"reason": "no-branch", "note": no_branch_note(picked.get("body"), picked["candidates"])}
    tip = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{cfg.remote_ref(picked['branch'])}^{{commit}}").stdout.strip()
    out = {"branch": picked["branch"], "sha": picked["named"], "tip": tip or None, "comment_id": picked.get("id"),
           "created_at": picked.get("createdAt"), "flags": ["preflight"] if picked["basis"] == "preflight" else []}
    kept, base, note = keep_verdict(cfg, picked)   # #583: `base`, and `keep` when keepReady is on
    out["base"] = base
    if kept is not None:
        out["keep"] = {"kept": kept, "note": note}
    return 0, out


# ── overrides, launched tips, train state ───────────────────────────────────────────────
def read_rows(path):
    p = Path(path) if path else None
    if not p or not p.is_file():
        return []
    return [ln.split() for ln in p.read_text().splitlines() if ln.strip() and not ln.lstrip().startswith("#")]


def _row_ids(tokens):
    """The issue ids on an override row, up to an inline comment: every token until one that starts a comment
    (`#` alone, or `#` and a non-digit). A `#123` is the id 123, as a person writes it."""
    ids = []
    for t in tokens:
        if t.startswith("#") and not re.fullmatch(r"#\d+", t):
            break
        ids.append(t.lstrip("#"))
    return ids


@dataclass
class Overrides:
    """The overrides file: one row per intent. `first A B C` and `retry A B C` take every id on the row (in that
    order for `first`), up to an inline `# comment`. `hold <id> <reason...>` takes one id and a free-text reason;
    a row whose words after the id are all ids (`hold A B C`) holds every one of them with no reason."""
    hold: dict
    first: list
    retry: set

    @classmethod
    def read(cls, path):
        hold, first, retry = {}, [], set()
        for row in read_rows(path):
            if len(row) < 2:
                continue
            kind = row[0]
            if kind == "hold":
                ids = _row_ids(row[1:])
                if len(ids) > 1 and all(re.fullmatch(r"[0-9]+", i) for i in ids):
                    for i in ids:
                        hold[i] = ""
                else:
                    reason = row[2:]
                    cut = next((n for n, t in enumerate(reason) if t.startswith("#") and not re.fullmatch(r"#\d+", t)), len(reason))
                    hold[row[1]] = " ".join(reason[:cut])
            elif kind == "first":
                first.extend(i for i in _row_ids(row[1:]) if i not in first)
            elif kind == "retry":
                retry.update(_row_ids(row[1:]))
        return cls(hold, first, retry)

    def first_rank(self, issue):
        return self.first.index(str(issue)) + 1 if str(issue) in self.first else 999999


def launched_tip(cfg: Config, issue):
    tip = ""
    for row in read_rows(cfg.launched):
        if row[0] == str(issue) and len(row) > 1:
            tip = row[1]
    return tip


def clear_launched(cfg: Config, issues) -> int:
    """Remove every `launched` row for each (issue, tip) in <issues> (#450): a member a cycle never gated (an
    infrastructure end, an abandoned cycle) is no longer launched, and a re-launch at the same tip keeps one
    row, not one per cycle. Matches a row's tip by prefix either way (rows hold short tips). Returns the count."""
    p = Path(cfg.launched) if cfg.launched else None
    if not p or not p.is_file():
        return 0
    want = [(str(i), str(t)) for i, t in issues if t]
    if not want:
        return 0
    keep, gone = [], 0
    for ln in p.read_text().splitlines():
        row = ln.split()
        hit = len(row) > 1 and not ln.lstrip().startswith("#") and any(
            row[0] == i and (row[1].startswith(t) or t.startswith(row[1])) for i, t in want)
        if hit:
            gone += 1
        else:
            keep.append(ln)
    if gone:
        tmp = p.with_suffix(p.suffix + ".tmp")
        tmp.write_text("".join(ln + "\n" for ln in keep))
        os.replace(tmp, p)
    return gone


def launched_gate_gone(cfg: Config, tip) -> bool:
    """True when nothing could still be gating a `launched` tip (#450): no train holds the state dir's lease, no
    `cycle.json` is left, and no `train/*` branch on the remote carries the tip. A live lane gate is `in-lane`
    before this is asked."""
    if train_live(cfg) or (cfg.state_dir / "cycle.json").is_file():
        return False
    refs = git(cfg.repo, "for-each-ref", "--format=%(refname)", f"refs/remotes/{cfg.remote}/train/").stdout.split()
    return not any(git(cfg.repo, "merge-base", "--is-ancestor", tip, ref).returncode == 0 for ref in refs)


def train_state(cfg: Config, issue, tip):
    """'in-train' when the live train holds the issue, 'train-dropped' when a train dropped this very tip, else ''."""
    cur = cfg.state_dir / "current.tsv"
    if cur.is_file() and any(ln.split("\t")[0] == str(issue) for ln in cur.read_text().splitlines() if ln.strip()):
        return "in-train"
    dropped = ""
    f = cfg.state_dir / "dropped.tsv"
    if f.is_file():
        for ln in f.read_text().splitlines():
            parts = ln.split("\t")
            if parts and parts[0] == str(issue) and len(parts) > 1:
                dropped = parts[1]
    return "train-dropped" if dropped and dropped == tip else ""


def _lock_held(path) -> bool:
    """True while some process holds an exclusive flock on <path> (a probe: a shared lock, taken and dropped)."""
    import fcntl
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)   # granted only while no holder has it exclusively
    except OSError:
        os.close(fd)
        return True
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    return False


def train_live(cfg: Config) -> bool:
    """True while a train runner holds the state dir's lease (train_run.Lease: an flock the OS releases when
    the holder dies). A state dir whose lease is free, or that has no lease file, has no live train: its
    `current.tsv` is what a killed or rebooted run left behind, which the next run recovers."""
    return _lock_held(cfg.state_dir / "lease.lock")


def daemon_live(cfg: Config) -> bool:
    """True while a `merge-train-run.py daemon` holds the state dir's `daemon.lock` (train_run.Daemon.acquire)."""
    return _lock_held(cfg.state_dir / "daemon.lock")


def train_carries(cfg: Config, branch: str):
    """The live train's member row {issue, branch, tip} carrying <branch> (current.tsv: its planned, assembled
    and gating members, while a runner holds the lease), else None. A lane launch refuses on it: the
    train's gate lands this work, and a second gate over the same commits makes whichever publishes
    second pay a full re-gate. `refs/heads/<b>`, `<remote>/<b>` and `refs/remotes/<remote>/<b>` name <b>."""
    cur = cfg.state_dir / "current.tsv"
    if not cur.is_file() or not train_live(cfg):
        return None
    names = {branch, branch.removeprefix("refs/heads/"), branch.removeprefix(f"refs/remotes/{cfg.remote}/"), branch.removeprefix(f"{cfg.remote}/")}
    for ln in cur.read_text().splitlines():
        parts = ln.rstrip("\n").split("\t")
        if len(parts) >= 2 and parts[1] in names:
            return {"issue": parts[0], "branch": parts[1], "tip": parts[2] if len(parts) > 2 else ""}
    return None


def train_members(cfg: Config) -> list:
    """The live train's member issues (current.tsv's first column), in its order; [] when it has none yet."""
    cur = cfg.state_dir / "current.tsv"
    if not cur.is_file():
        return []
    return [ln.split("\t")[0] for ln in cur.read_text().splitlines() if ln.strip()]


def next_train(cfg: Config, issue, branch: str):
    """(verdict, reason) for a solo merge job about to land <branch> for <issue> (#460, #387 option 3).

    `join`: a train is live, a daemon runs to launch the next one, and the next plan would take the item: it carries
    every ready label (and an `anyLabels` one when set), its READY names this branch, it waits on no open dependency,
    and `readyStates` lists `open`, where the job puts a joined issue back (the backend's requeue: out of `merging`; the
    train's ready label keeps /fix-loop workers off it, #405). Landing it alone now would publish between the train's gate and its push
    and cost the train a re-sync and a re-gate, so the job lands nothing and the next train takes it.
    `land`: anything else, said why: no live train, no daemon to replan it, a lane-labelled item (`laneLabels`), the
    fix of an open red (`redMaster`), a documents-only diff, or an item the next plan would not take. Those keep
    their immediate paths, as the red-hold rule does.

    A tracker read that fails raises RuntimeError; the caller lands as configured, since a train that cannot be
    asked must never strand a landing."""
    if not train_live(cfg):
        return "land", "no merge train is live"
    if not daemon_live(cfg):
        return "land", "no train daemon runs to launch the next train"
    if "open" not in cfg.ready_states:
        return "land", "`readyStates` does not list `open`, where a joined issue waits for the next train"
    names = {branch, branch.removeprefix("refs/heads/"), branch.removeprefix(f"refs/remotes/{cfg.remote}/"), branch.removeprefix(f"{cfg.remote}/")}
    try:
        r = tracker(cfg, "issue_get", str(issue), check=False)
        if r.returncode != 0:
            raise RuntimeError(f"issue_get {issue} exited {r.returncode}: {(r.stderr or r.stdout).strip()[:200]}")
        try:
            data = json.loads(r.stdout)
        except ValueError as e:
            raise RuntimeError(f"issue_get {issue}: unreadable body ({e})")
        labels = [(lb["name"] if isinstance(lb, dict) else str(lb)) for lb in (data.get("labels") or [])]
        lane = [lb for lb in labels if lb in cfg.lane_labels]
        if lane:
            return "land", f"lane-labelled (`{lane[0]}`): a lane item lands at once"
        missing = [lb for lb in cfg.ready_labels if lb not in labels]
        if missing:
            return "land", f"no `{missing[0]}` label: the train does not list this issue"
        if cfg.any_labels and not any(lb in labels for lb in cfg.any_labels):
            return "land", "none of the `anyLabels` labels: the train does not list this issue"
        picked = pick_ready(cfg, ready_comments(data), issue)
        if not picked or picked.get("branch") not in names:
            return "land", "no READY names this branch: the train would not plan it"
        waits, unreadable = waiting_detail(cfg, [{"number": int(issue), "body": data.get("body") or "", "labels": labels}])
        deps = waits.get(int(issue))
        if deps:
            return "land", f"{dep_held_note(deps, unreadable, issue).split(': not planned')[0]}: the train would hold it"
        if any(picked["branch"] in red["branches"] for red in red_master_open(cfg)):
            return "land", "the fix of an open red integration branch lands at once"
    except subprocess.CalledProcessError as e:
        raise RuntimeError(f"the tracker could not be read: {' '.join(map(str, e.cmd))[-120:]} exited {e.returncode}")
    if docs_only_diff(cfg, cfg.remote_ref(picked["branch"])):
        return "land", "a documents-only diff lands at once"
    members = train_members(cfg)
    gating = f"a merge train is gating {', '.join('#' + m for m in members)}" if members else "a merge train is planning"
    return "join", (f"{gating}; landing this alone would publish under it and cost it a re-gate, so it joins the next train "
                    f"(its READY stands; nothing to do on your side)")


# ── live gates: what the queue never plans beside ───────────────────────────────────────
def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True   # someone else's live process
    except (OverflowError, ValueError):
        return False
    return True


def live_gates(cfg: Config, repo=None) -> list:
    """Every live gate of this repository on this host: [{issue, pid, pidfile, log}], one per
    `autocoder-merge-[<repo-id>-]<issue>.pid` under `gateDirs` (GATE_PIDFILE_RE) that is this user's, carries
    no repo id or this repository's (repo_id; any id when the helper cannot say), has no `.exit` sibling, and
    whose pid is alive. A dead pid, a written `.exit` (the job ended; its pid may be anyone's by now), another
    user's file (the shared temp directory is anyone's to write) or another repository's are not gates; an
    unreadable file or directory is none. Whoever launched the gate (a worker's merge-launch.sh, a manager's
    lane), its pidfile is the one record every launcher leaves."""
    repo = repo_id(cfg) if repo is None else repo
    uid = os.getuid()
    gates, seen = [], set()
    for d in cfg.gate_dirs:
        try:
            names = sorted(os.listdir(d))
        except OSError:
            continue
        for name in names:
            m = GATE_PIDFILE_RE.match(name)
            if not m or (m.group("repo") and repo and m.group("repo") != repo):
                continue
            path = Path(d) / name
            try:
                if path.stat().st_uid != uid or path.with_suffix(".exit").exists():
                    continue
                pid = int(path.read_text().split()[0])
            except (OSError, ValueError, IndexError):
                continue
            if pid <= 0 or not pid_alive(pid) or (path.parent.resolve(), name) in seen:
                continue
            seen.add((path.parent.resolve(), name))
            gates.append({"issue": int(m.group("issue")), "pid": pid, "pidfile": path, "log": path.with_suffix(".log")})
    return gates


def _gate_log_head(gate: dict) -> str:
    """The first GATE_LOG_HEAD bytes of each of the gate's sibling files (`<stem>.log`, `<stem>.run.sh`, an
    archived attempt's log; never the pidfile), joined; read once per gate per listing."""
    if "head" not in gate:
        stem = gate["pidfile"].name[: -len(".pid")]
        heads = []
        try:
            names = sorted(os.listdir(gate["pidfile"].parent))
        except OSError:
            names = []
        for name in names:
            if not name.startswith(stem + ".") or name == stem + ".pid":
                continue
            path = gate["pidfile"].parent / name
            try:
                if not path.is_file():
                    continue
                with open(path, "rb") as f:
                    heads.append(f.read(GATE_LOG_HEAD).decode("utf-8", "replace"))
            except OSError:
                continue
        gate["head"] = "\n".join(heads)
    return gate["head"]


def gate_carrying(gates: list, issue, branch: str, remote: str = "origin") -> str:
    """The note of the live gate that holds this item, else "": a gate for the issue itself (whoever launched
    it), or a gate whose files name the branch as a whole word, bare or as `<remote>/<b>`, `refs/heads/<b>`,
    `refs/remotes/<remote>/<b>` (a stack's upper slice gated under another number, a lane launched under the
    issue's twin). Measured on one project: a READY whose branch was in a hotfix lane was planned by the next
    train twice in one morning, so two gates carried the same commits."""
    for g in gates:
        if g["issue"] == int(issue):
            return f"a live gate for #{issue} (pid {g['pid']}, {g['log']}) holds it; a second gate would carry the same commits"
    if branch:
        prefixes = "|".join(re.escape(x) for x in (f"refs/remotes/{remote}/", "refs/heads/", f"{remote}/"))
        pat = re.compile(rf"(?<![A-Za-z0-9_./-])(?:{prefixes})?{re.escape(branch)}(?![A-Za-z0-9_./-])")
        for g in gates:
            if pat.search(_gate_log_head(g)):
                return f"the live gate of #{g['issue']} (pid {g['pid']}, {g['log']}) names `{branch}`; it is being landed there"
    return ""


# ── prefilter and real merge ────────────────────────────────────────────────────────────
def merge_prefilter(cfg: Config, repo, ref, base):
    """A millisecond verdict before any real merge, from `git merge-tree`.

    ('clean',)                      the real merge is clean too (a merge driver only ever runs on a
                                    path the merge found conflicting)
    ('conflict', unowned, owned)    paths no merge driver owns conflict: the real merge reports them too
    ('driver', owned)               every conflicting path is driver-owned: only the real merge decides
    ('unknown',)                    merge-tree could not say
    """
    # merge-tree runs the merge drivers too (on the paths it finds conflicting), so it carries the train
    # switch like the real chain merge it precedes (#364).
    r = git(repo, "merge-tree", "--write-tree", "--name-only", "--no-messages", base, ref, env=train_merge_env("plan"))
    if r.returncode == 0:
        return ("clean",)
    if r.returncode != 1:
        return ("unknown",)
    paths = [p for p in r.stdout.splitlines()[1:] if p]
    if not paths:
        return ("unknown",)
    unowned, owned = [], []
    for p in paths:
        attr = ""
        for src in (base, ref):
            out = git(repo, "check-attr", f"--source={src}", "merge", "--", p).stdout
            attr = out.rsplit(": merge: ", 1)[-1].strip() if ": merge: " in out else ""
            if attr not in ("", "unspecified", "unset"):
                break
        (owned if attr not in ("", "unspecified", "unset") else unowned).append(p)
    return ("conflict", ",".join(unowned), ",".join(owned)) if unowned else ("driver", ",".join(owned))


def _abort_merge(repo):
    if git(repo, "merge", "--abort").returncode != 0:
        git(repo, "reset", "-q", "--hard", "HEAD")
    git(repo, "clean", "-fdq")


TRAIN_MERGE_SWITCH = "AUTOCODER_TRAIN_MERGE"
TRAIN_MERGE_PHASE = "AUTOCODER_TRAIN_PHASE"


def train_merge_env(phase):
    """The environment of a train CHAIN merge: `AUTOCODER_TRAIN_MERGE=1` and `AUTOCODER_TRAIN_PHASE=<phase>`
    (`plan`, `assemble` or `attribute`) beside the process's own.

    A chain merge's regenerated content is thrown away: the `regenerate` hook rewrites the assembled tree
    once and the gate verifies it. So a repository's merge driver for a regenerated file may read the
    switch, keep one side and exit 0, instead of running its generator per candidate (measured: about
    3 min per candidate that touched a generated file, 1476 s to plan seven; #364). Any non-empty value
    means on; the phase is for the driver's log line.
    """
    return {**os.environ, TRAIN_MERGE_SWITCH: "1", TRAIN_MERGE_PHASE: phase}


def merge_into(cfg: Config, scratch, ref, message=None, phase="plan"):
    """A real merge of <ref> into the scratch HEAD (drivers honoured, hooks off: HOOKS_OFF), with the
    train switch in the drivers' environment (train_merge_env; `phase` names the caller: the planner's
    `plan`, the run's `assemble`, a regeneration failure's `attribute`).

    Returns (verdict, detail): 'clean' (kept as a commit when `message` is given, else aborted),
    'conflict' (detail = unmerged paths, comma-joined), 'driver-fault' or 'generator-failed' (the
    `mergeFault` hook classified the merge output). On every non-clean verdict the scratch is
    cleared back to its HEAD: a half-merged tree must never reach the next candidate.
    """
    ident = ["-c", "user.name=autocoder-train", "-c", "user.email=autocoder-train@localhost"]
    keep = message is not None
    r = git(scratch, *ident, *HOOKS_OFF, "merge", "--no-ff", *([] if keep else ["--no-commit"]), "-q", *(["-m", message] if keep else []), ref,
            env=train_merge_env(phase))
    if r.returncode == 0:
        if not keep:
            _abort_merge(scratch)
        return ("clean", "")
    paths = ",".join(git(scratch, "diff", "--name-only", "--diff-filter=U").stdout.split())
    out = (r.stdout or "") + (r.stderr or "")
    _abort_merge(scratch)
    hook = cfg.hooks.get("mergeFault")
    if hook:
        h = subprocess.run(["bash", "-c", hook], input=f"{paths}\n{out}", capture_output=True, text=True, cwd=str(scratch))
        first = (h.stdout.strip().splitlines() or [""])[0]
        kind, _, detail = first.partition("\t")
        if kind in ("driver-fault", "generator-failed"):
            return (kind, detail or "(no detail)")
    return ("conflict", paths or "?")


# ── the scratch tree ────────────────────────────────────────────────────────────────────
def _untrusted_dir(st) -> str:
    """Why a directory with this stat could be swapped by another user, or "" when it cannot (#593): it is
    yours, or root's and not writable by others unless sticky (/tmp). Group write is not counted: a
    private per-user group (umask 002) is common, and a shared group is the operator's own choice."""
    if st.st_uid not in (os.getuid(), 0):
        return f"it is owned by uid {st.st_uid}, not you ({os.getuid()}) or root"
    if st.st_mode & stat.S_IWOTH and not st.st_mode & stat.S_ISVTX:
        return "anyone can write to it and it has no sticky bit"
    return ""


def _parents_trusted(p: Path, what: str, setting: str):
    """Refuse a path whose existing parents another user could control (#593). The parents are walked one
    component at a time from /, following each symlink by hand, so every directory the kernel would pass
    through is checked, including the one holding each symlink and those a symlink leads through: each must
    pass _untrusted_dir, and each symlink must be yours or root's. Checking the leaf alone let a planted
    /tmp/x -> /victim/dir carry /tmp/x/scratch past the check. `..` is taken as the kernel takes it, after
    the symlink before it. With every directory on the way yours, or root's and safe, no one else can swap
    a component between this check and the use."""
    def refuse(c, why):
        raise SystemExit(f"merge-train: refusing the {what} {p}: its parent {c} is not safe: {why}; "
                         f"set {setting} to a directory you own")
    raw = str(p) if os.path.isabs(p) else os.path.join(os.getcwd(), str(p))
    todo = [c for c in raw.split("/")[:-1]]  # the parents only; the leaf is the caller's to check
    cur, hops = Path("/"), 0
    why = _untrusted_dir(os.stat(cur))
    if why:
        refuse(cur, why)
    while todo:
        name = todo.pop(0)
        if name in ("", "."):
            continue
        if name == "..":
            cur = cur.parent  # cur is a real directory reached through checked ones, so its parent was checked
            continue
        nxt = cur / name
        try:
            st = os.lstat(nxt)
        except FileNotFoundError:
            if ".." in todo:  # a `..` past the missing part would climb back into directories not checked
                refuse(nxt, "it does not exist and a later `..` would leave it")
            return  # a missing tail is created later, by you
        except OSError as e:
            refuse(nxt, e.strerror or str(e))
        if stat.S_ISLNK(st.st_mode):
            if st.st_uid not in (os.getuid(), 0):
                refuse(nxt, f"it is a symlink owned by uid {st.st_uid}, not you or root")
            hops += 1
            if hops > 40:
                refuse(nxt, "too many levels of symlinks")
            try:
                target = os.readlink(nxt)
            except OSError as e:
                refuse(nxt, e.strerror or str(e))
            if target.startswith("/"):
                cur = Path("/")
            todo = target.split("/") + todo
            continue
        if not stat.S_ISDIR(st.st_mode):
            refuse(nxt, "it is not a directory")
        why = _untrusted_dir(st)
        if why:
            refuse(nxt, why)
        cur = nxt


def _scratch_owned(s: Path):
    """Refuse a scratch path that is a symlink or belongs to another user (#592), or whose parents another
    user could control (#593): the train resets, cleans and merges in it, so on a shared /tmp another
    user could otherwise plant the tree it works in."""
    _parents_trusted(s, "scratch", "train.scratch")
    try:
        st = os.lstat(s)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(st.st_mode):
        raise SystemExit(f"merge-train: refusing the scratch {s}: it is a symlink; set train.scratch to a directory you own")
    if st.st_uid != os.getuid():
        raise SystemExit(f"merge-train: refusing the scratch {s}: it is owned by uid {st.st_uid}, not you ({os.getuid()}); "
                         "set train.scratch to a directory you own")
    if st.st_mode & stat.S_IWOTH and not st.st_mode & stat.S_ISVTX:
        # #594: your own scratch that anyone can write to lets another user plant entries in it before the reset
        raise SystemExit(f"merge-train: refusing the scratch {s}: anyone can write to it and it has no sticky bit; "
                         f"chmod o-w {s}, or set train.scratch to a directory you own")


def scratch_prepare(cfg: Config, ref=None, path=None):
    """A detached worktree of the repo at <ref>, reset and cleaned; created on first use. `path` names another
    scratch than the train's own (#561: one per parallel regeneration-attribution worker)."""
    ref = ref or cfg.ref
    s = Path(path) if path else cfg.scratch
    _scratch_owned(s)
    if not (s / ".git").exists():
        shutil.rmtree(s, ignore_errors=True)
        git(cfg.repo, "worktree", "prune")
        git(cfg.repo, "worktree", "add", "-q", "--detach", str(s), ref, check=True)
        _scratch_owned(s)  # an empty directory planted between the removal and the add is adopted by git
    else:
        git(s, "merge", "--abort")
        git(s, "checkout", "-q", "--detach", ref, check=True)
        git(s, "reset", "-q", "--hard", ref, check=True)
        # -x drops ignored files too, so nothing planted in the scratch survives a reset into the tree the
        # train merges and gates in (#595); -ff also drops nested repositories. The seeded dependency
        # copies are kept: seed_scratch re-copies one only when its marker no longer matches the repo's.
        keep = [a for d in cfg.seed_dirs for a in ("-e", "/" + str(d).strip("/"))]
        git(s, "clean", "-ffdxq", *keep, check=True)
    return s


def reset_undoes(cfg: Config, scratch) -> str:
    """What the next scratch_prepare reset would undo in <scratch>: changed tracked files and every untracked
    or ignored path outside the kept seed dirs, as `git status --porcelain --ignored` lines. A caller that
    prepares a toolchain once and resets between passes (#557) must prepare again when this is not empty:
    since #595 the reset drops ignored output too."""
    seeds = [str(d).strip("/") for d in cfg.seed_dirs]
    out = git(scratch, "status", "--porcelain", "--ignored").stdout.splitlines()
    return "\n".join(l for l in out   # only untracked or ignored paths under a seed dir survive the reset
                     if not (l[:2] in ("??", "!!")
                             and any(l[3:].rstrip("/") == d or l[3:].startswith(d + "/") for d in seeds))).strip()


def queue_scratch(cfg: Config) -> Path:
    """#589: the scratch a queue classification or a hand-run `plan` merges in, never the train's own
    (`cfg.scratch`). scratch_prepare resets a scratch on every use, so a reader sharing the assembler's
    reset it mid-assembly and the gate was handed the integration branch's tip instead of the train."""
    return Path(f"{cfg.scratch}-queue")


@contextmanager
def scratch_lock(path):
    """An exclusive flock on `<path>.lock` while a reader prepares and merges in that scratch, so two hand
    runs of `queue` or `plan` wait for each other instead of resetting the tree under one another. The OS
    drops the lock when its holder dies."""
    import fcntl
    lock = Path(f"{path}.lock")
    lock.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _seed_copy_has_foreign_entries(src, dst):
    """True when the scratch copy of a seed dir holds an entry neither we nor the repo's copy own (#596).

    The marker inode only says the repo's tree was not reinstalled. A file another local user planted
    inside the copy (a scratch that was once world-writable) keeps that marker and would survive every
    reset into the tree the train gates. An entry passes when it is owned by us or by the owner of the
    same path in the repo (a hardlink keeps its source's owner).
    """
    me = os.getuid()
    try:
        if os.lstat(dst).st_uid not in (me, os.lstat(src).st_uid):
            return True
    except OSError:
        return True
    unreadable = []
    for root, dirs, files in os.walk(dst, onerror=unreadable.append):
        for name in dirs + files:
            p = os.path.join(root, name)
            try:
                uid = os.lstat(p).st_uid
            except OSError:
                return True
            if uid == me:
                continue
            try:
                if os.lstat(os.path.join(src, os.path.relpath(p, dst))).st_uid == uid:
                    continue
            except OSError:
                pass
            return True
    return bool(unreadable)   # a directory we could not list is not known to be clean


def seed_scratch(cfg: Config, scratch):
    """Hardlink-copy each configured directory (an installed dependency tree) from the repo into the scratch.

    A copy, never a symlink: a generator that writes under it must land in the scratch, not in the
    tree every gate reads. A copy is replaced when its marker file is a different inode than the
    repo's (a reinstall replaced it). Returns notes for what could not be seeded.
    """
    notes = []
    for d in cfg.seed_dirs:
        src, dst = cfg.repo / d, scratch / d
        if dst.is_symlink():
            dst.unlink()
        if not src.is_dir():
            notes.append(f"{d} is not present in {cfg.repo}; a generator that needs it fails in the scratch")
            continue
        if dst.is_dir():
            ms, md = src / cfg.seed_marker, dst / cfg.seed_marker
            if (ms.exists() and md.exists() and os.stat(ms).st_ino == os.stat(md).st_ino
                    and not _seed_copy_has_foreign_entries(src, dst)):
                continue
            shutil.rmtree(dst)   # a copy we cannot clear raises: the train fails closed, never gates it
        dst.parent.mkdir(parents=True, exist_ok=True)
        r = subprocess.run(["cp", "-al", str(src), str(dst)], capture_output=True, text=True)
        if r.returncode != 0:  # a different filesystem cannot hardlink: fall back to a real copy
            r = subprocess.run(["cp", "-a", str(src), str(dst)], capture_output=True, text=True)
        if r.returncode != 0:
            notes.append(f"could not copy {d} into the scratch: {r.stderr.strip()[:200]}")
    return notes


def prepare_toolchain(cfg: Config, scratch):
    """Seed the scratch and run the project's `prepareScratch` hook; (ok, reason).

    The planner's real merges run the repo's merge drivers, and a driver whose generator cannot run
    falls back to a textual merge that reads as a conflict: the toolchain is made and proven BEFORE
    any candidate is judged, never after.
    """
    seed_scratch(cfg, scratch)
    hook = cfg.hooks.get("prepareScratch")
    if hook:
        r = subprocess.run(["bash", "-c", hook], capture_output=True, text=True, cwd=str(scratch))
        if r.returncode != 0:
            tail = (r.stdout + r.stderr).strip().splitlines()[-1:] or ["(no output)"]
            return False, f"prepareScratch exited {r.returncode}: {tail[0][:200]}"
    return True, ""


# ── the queue ───────────────────────────────────────────────────────────────────────────
def priority_rank(cfg: Config, labels):
    for i, p in enumerate(cfg.priority_labels):
        if p in labels:
            return i + 1
    return len(cfg.priority_labels) + 1


# A listing is checked for completeness (#452): under transport pressure a paginated listing can end
# early with exit 0, and the short answer then reads as the whole queue. Two checks, each independent of
# the other: (1) the listing is taken twice, and again after each pause while two consecutive listings
# differ; when none agree the plan takes the union of this cycle's listings, never one short listing alone;
# (2) every item the last complete listing held and this one does not is read on its own (issue_get), and
# one whose labels and state are exactly what they were then is a shortfall: nothing about it changed, so it
# is put back. (2) catches a listing that is short the same way every time (the same page failing on each
# attempt), which (1) cannot. A READY posted while every listing is short the same way is not caught.
LISTING_RETRY_PAUSES = (5, 20)
LISTING_SHORT_NOTE = "listing short: {n} of {m} listed (state {state}, label {label}{why})"


def _listing(cfg: Config, state):
    # issue-fns.sh's `issue_list --state open` is the CLAIMABLE queue, which leaves out an issue whose
    # dependency is open (#458): right for a worker picking work, wrong for a planner listing landings, where
    # the READY then had no row at all. The planner lists without that filter and holds such an item itself
    # (waiting_on, `dep-held`).
    r = tracker(cfg, "issue_list", "--state", state, "--label", cfg.ready_labels[0], "--limit", "500",
                env={"AUTOCODER_IGNORE_DEPENDENCIES": "1"})
    return {int(it["number"]): it for it in json.loads(r.stdout or "[]")}


def _mark(it):
    """What an item looked like when listed: its sorted label names and its state."""
    return {"labels": sorted((lb["name"] if isinstance(lb, dict) else lb) for lb in it.get("labels") or []),
            "state": str(it.get("state", "OPEN")).upper()}


def _still_listed(cfg: Config, number, then):
    """An item the last complete listing held and this one does not, read on its own: its listing entry when
    its labels and state are exactly what they were then (nothing about it changed, so only a short listing
    can have left it out), else None. A changed item left the state for a reason (claimed, re-labelled,
    closed), and one the tracker says is gone (a non-transport error) is gone. One that could not be read in
    transport stays, so the plan gives it an `unread` row rather than dropping it unseen."""
    r = tracker(cfg, "issue_get", str(number), check=False)
    if r.returncode != 0 and not TRACKER_TRANSPORT_ERROR.search((r.stderr or r.stdout or "").strip()):
        return None
    try:
        data = json.loads(r.stdout) if r.returncode == 0 else None
    except ValueError:
        data = None
    if not isinstance(data, dict):
        return {"number": number, "labels": list(then.get("labels") or []), "state": "OPEN"}
    if _mark(data) != then:
        return None
    return {"number": number, "labels": _mark(data)["labels"], "state": "OPEN", "createdAt": data.get("createdAt")}


def withdrawn(cfg: Config, number) -> str:
    """Why a planned item is no longer READY, read on its own right before its gate (#519): "" while it still is.

    The plan lists items minutes before their gate starts (merge checks, assembly), and a coordinator can withdraw
    one meanwhile by taking its READY label off. Withdrawn means closed, a `readyLabels` label gone, or none of the
    `anyLabels` left. An item the tracker says is gone (a non-transport error) is withdrawn too, as in
    `_still_listed`. One that cannot be read (a transport error, an unreadable answer) is kept: a slow tracker
    must not empty a train the listing already admitted."""
    try:
        r = tracker(cfg, "issue_get", str(number), check=False)
    except Exception:   # noqa: BLE001 - a tracker that cannot be asked says nothing about the item
        return ""
    if r.returncode != 0:
        err = (r.stderr or r.stdout or "").strip()
        return "" if TRACKER_TRANSPORT_ERROR.search(err) else f"the tracker no longer has it: {err[:160]}"
    try:
        data = json.loads(r.stdout)
    except ValueError:
        return ""
    if not isinstance(data, dict):
        return ""
    mark = _mark(data)
    if mark["state"] != "OPEN":
        return f"the issue is {mark['state'].lower()}"
    gone = [lb for lb in cfg.ready_labels if lb not in mark["labels"]]
    if gone:
        return "label " + ", ".join(f"`{lb}`" for lb in gone) + " removed"
    if cfg.any_labels and not any(lb in mark["labels"] for lb in cfg.any_labels):
        return "none of " + ", ".join(f"`{lb}`" for lb in cfg.any_labels) + " left"
    return ""


def complete_listing(cfg: Config, state, log=None, sleep=None):
    """One state's listing, checked for completeness: ({number: item}, record).

    `record` is {listed, listings, agreed, short, missed}: `listed` the count planned from, `listings` each
    listing's count in order, `agreed` whether two consecutive listings returned the same items, `short` how
    many shortfalls were seen, `missed` the items put back from the last complete listing. `log(line)`
    receives one `listing short` line per shortfall."""
    say, sleep = log or (lambda line: None), sleep or time.sleep
    label = cfg.ready_labels[0]
    last_path = cfg.state_dir / f"listing-{re.sub(r'[^A-Za-z0-9_.-]', '_', state)}.json"
    prev = _listing(cfg, state)
    counts, got, short, agreed = [len(prev)], dict(prev), 0, False
    for attempt in range(len(LISTING_RETRY_PAUSES) + 1):
        cur = _listing(cfg, state)
        counts.append(len(cur))
        got.update(cur)
        if cur.keys() == prev.keys():
            agreed = True
            break
        short += 1
        say(LISTING_SHORT_NOTE.format(n=min(len(cur), len(prev)), m=len(got), state=state, label=label, why="; two listings differ"))
        if attempt < len(LISTING_RETRY_PAUSES):
            sleep(LISTING_RETRY_PAUSES[attempt])
        prev = cur
    try:
        last = {int(k): v for k, v in json.loads(last_path.read_text()).items() if isinstance(v, dict)}
    except (OSError, ValueError, TypeError, AttributeError):
        last = {}
    missed = []
    for n, then in sorted(last.items()):
        if n not in got and (entry := _still_listed(cfg, n, then)) is not None:
            got[n] = entry
            missed.append(n)
    if missed:
        short += 1
        say(LISTING_SHORT_NOTE.format(n=len(got) - len(missed), m=len(got), state=state, label=label,
                                      why="; unchanged since the last complete listing: " + ",".join(f"#{n}" for n in missed)))
    if len(got) < len(last):   # fewer than the last complete listing held: planned, and the vanished items named
        gone = sorted(n for n in last if n not in got)
        say(f"listing shrank {len(last)} -> {len(got)} (state {state}); the missing items: " + ", ".join(f"#{n}" for n in gone))
    if agreed:   # only a listing two listings agreed on is the next cycle's "last complete listing"
        try:
            last_path.parent.mkdir(parents=True, exist_ok=True)
            last_path.write_text(json.dumps({str(n): _mark(it) for n, it in sorted(got.items())}))
        except OSError:
            pass
    return got, {"listed": len(got), "listings": counts, "agreed": agreed, "short": short, "missed": missed}


def list_items(cfg: Config, log=None, record=None, sleep=None):
    """Open issues carrying every ready label, and at least one `anyLabels` label when any are
    configured, listed under each `readyStates` tracker state: [{number, labels[], createdAt|None}].

    `readyLabels` is "all of" (the READY state); `anyLabels` is "at least one of" (a scope: several
    hosts or teams feed one queue, each tagging its READYs with its own label, and a queue takes the
    union it is configured for). An item carrying none of the `anyLabels` is not this queue's.
    `readyStates` is the tracker states the queue lists (default `["open"]`): a backend's `open` is
    its claimable queue, which leaves out a claimed (`working`) issue, so a project whose claim label
    stays on the issue until it lands lists `["open", "working"]`. An issue listed under two states
    is one item; one the tracker itself reports closed is none.

    Each state's listing is checked for completeness (complete_listing, #452); `record`, when given, is
    filled with each state's counts ({state: {listed, listings, agreed, short, missed}}) for the cycle record."""
    items, seen = [], set()
    for state in cfg.ready_states:
        listing, rec = complete_listing(cfg, state, log=log, sleep=sleep)
        if record is not None:
            record[state] = rec
        for it in listing.values():
            number = int(it["number"])
            labels = [(lb["name"] if isinstance(lb, dict) else lb) for lb in it.get("labels") or []]
            if number in seen or str(it.get("state", "OPEN")).upper() != "OPEN" or not all(x in labels for x in cfg.ready_labels):
                continue
            if cfg.any_labels and not any(x in labels for x in cfg.any_labels):
                continue
            seen.add(number)
            items.append({"number": number, "labels": labels, "createdAt": it.get("createdAt"), "body": it.get("body") or ""})
    return items


WAITS_LINE = re.compile(r"^⏳ #(\d+) waits on (.+)$")


def waiting_on(cfg: Config, items) -> dict:
    """{issue: [unmet dependencies]}: waiting_detail()'s first half, for callers that need no more."""
    return waiting_detail(cfg, items)[0]


UNREADABLE_DEP_LINE = re.compile(r"^⏳ #(\d+) could not be read")


def waiting_detail(cfg: Config, items, sleep=time.sleep):
    """({issue: [unmet dependencies]}, {dependencies the tracker could not read}) for the listed items that wait on
    one (#458), by the claimable queue's own rule: issue-deps.sh `_ideps_filter` over the items as listed (body
    `Depends on:` lines, the backend's native blockers, a sub-task never gating its parent, an unreadable dependency
    counted as unmet), in ONE call per plan: the GitHub backend reads the native blockers once and the outside
    dependencies in one batched request. A call that exits non-zero raises, as a listing does: the queue is then not
    planned at all. That includes a GitHub blocked-by scan that failed (#462), which fails the filter rather than
    reading as no blockers. AUTOCODER_IGNORE_DEPENDENCIES=1 in the planner's environment makes every item free, as it
    does for a claim.

    The batched read can die in transport while the filter still exits 0, every dependency it could not read said on
    stderr and counted unmet (#544): a closed dependency then held its item as if it were open. A pass that reports an
    unreadable dependency is read again after each pause of TRACKER_RETRY_PAUSES, the back-off a single tracker call
    uses, and the last read stands; the numbers it still could not read come back in the second half, so a hold on
    them says the state was unreadable, never that the dependency is open."""
    if not items:
        return {}, set()
    listed = json.dumps([{"number": it["number"], "body": it.get("body") or "", "labels": it.get("labels") or [],
                          "state": "OPEN"} for it in items])
    attempt = 0
    while True:
        r = tracker(cfg, "_ideps_filter", input=listed)
        out, unreadable = {}, set()
        for line in (r.stderr or "").splitlines():
            line = line.strip()
            m = WAITS_LINE.match(line)
            if m:
                n = int(m.group(1))
                out[n] = [int(d) for d in re.findall(r"#(\d+)", m.group(2))]
                # A hold that names no number (an issue a kept blocked-by scan does not list, #601): the issue's own
                # blockers are unknown, so it waits on its own unreadable record and is read again, never planned as free.
                if not out[n]:
                    out[n] = [n]
                    unreadable.add(n)
            m = UNREADABLE_DEP_LINE.match(line)
            if m:
                unreadable.add(int(m.group(1)))
        if not unreadable or attempt >= len(TRACKER_RETRY_PAUSES):
            return out, unreadable
        pause = TRACKER_RETRY_PAUSES[attempt]
        attempt += 1
        print(f"dependency read: {len(unreadable)} dependenc{'y' if len(unreadable) == 1 else 'ies'} could not be read "
              f"(attempt {attempt} of {len(TRACKER_RETRY_PAUSES) + 1}); reading again in {pause}s", file=sys.stderr)
        sleep(pause)


def dep_held_note(deps, unreadable, issue) -> str:
    """The `dep-held` note (#458): the open dependencies, and apart from them the ones the tracker could not read
    (#544), so an owner waits out a tracker fault instead of looking for a dependency that is in fact closed."""
    known = [d for d in deps if d not in unreadable]
    lost = [d for d in deps if d in unreadable]
    if deps == [int(issue)] and lost:   # its own blockers are unknown (#601), never "depends on itself"
        return (f"its GitHub blocked-by links could not be read (not in the kept scan): not planned until the tracker "
                f"can be read again; a `first {issue}` override admits it now")
    if not lost:
        return DEP_HELD_NOTE.format(deps=", ".join(f"#{d}" for d in known), close="it closes" if len(known) == 1 else "they close",
                                    issue=issue)
    parts = ([f"depends on {', '.join(f'#{d}' for d in known)} (open)"] if known else []) \
        + [f"{'depends on ' if not known else ''}{', '.join(f'#{d}' for d in lost)} (state unreadable: the tracker read failed)"]
    return (f"{'; '.join(parts)}: not planned until {'they close and ' if known else ''}the tracker can be read again; "
            f"a `first {issue}` override admits it now")


DEP_HELD_NOTE = "depends on {deps} (open): not planned until {close}; a `first {issue}` override admits it now"


def red_master_open(cfg: Config) -> list:
    """The open tracker issues the `redMaster` guard matches: [{number, title, branches}], `branches` the fix branches
    each one's READY names (pick_ready over its comments; an issue with no READY names none). Empty when the guard
    is off. A tracker that cannot be read raises, as list_items does: the queue is then not planned at all."""
    g = cfg.red_master
    if not g:
        return []
    # `--state all`, never `open`: a backend's open list is the CLAIMABLE list (issues-gh.sh BLOCKING_LABELS,
    # issues-file.py's buckets), which drops a red the moment a worker claims it (`working`) or a lane labels it, so
    # the guard lifted while the red was being fixed and a train planned eight members onto it (2026-11-23). The
    # state check below keeps the open ones.
    r = tracker(cfg, "issue_list", "--state", "all", "--label", g["label"], "--limit", "100")
    out = []
    for it in json.loads(r.stdout or "[]"):
        if str(it.get("state", "OPEN")).upper() != "OPEN":
            continue
        number = int(it["number"])
        issue = json.loads(tracker(cfg, "issue_get", str(number)).stdout) if it.get("title") is None else it
        title = str(issue.get("title") or "")
        if not title.startswith(g["titlePrefix"]):
            continue
        full = issue if "comments" in issue else json.loads(tracker(cfg, "issue_get", str(number)).stdout)
        picked = pick_ready(cfg, ready_comments(full), number)
        created = it.get("createdAt") or issue.get("createdAt") or full.get("createdAt") or ""
        out.append({"number": number, "title": title, "createdAt": created,
                    "branches": [picked["branch"]] if picked and picked.get("branch") else []})
    return out


def docs_only_diff(cfg: Config, ref) -> bool:
    """Every file <ref> changes against the integration branch is a document, by the plugin's one rule
    (test-cmd-fns.sh `is_docs_only_diff`: Markdown, reStructuredText, AsciiDoc, docs/, AUTOCODER_DOCS_PATHS, never
    AUTOCODER_DOCS_CODE_PATHS), the rule merge-to-integration.sh lands such a change by without the test stages."""
    r = subprocess.run(["bash", "-c", 'source "$1" || exit 99; shift; is_docs_only_diff "$@"', "_", str(TEST_CMD_FNS),
                        str(cfg.repo), ref, cfg.integration], capture_output=True, text=True, cwd=str(cfg.repo))
    return r.returncode == 0


def red_master_hold(cfg: Config, reds: list, labels, branch, ref):
    """The `held` note for an item while reds are open, or "" when the item is admitted: the red's own fix (its READY
    branch), a lane-labelled item (`laneLabels`) or a documents-only diff lands; everything else waits."""
    if not reds:
        return ""
    if any(lb in cfg.lane_labels for lb in labels) or any(branch in red["branches"] for red in reds) or docs_only_diff(cfg, ref):
        return ""
    names = ", ".join(f"#{red['number']}" for red in reds)
    lane = "/".join(f"`{lb}`" for lb in cfg.lane_labels) or "a lane"
    until = "until it closes" if cfg.red_hold != "landed" else "until its fix is on the integration tip with a green gate"
    return (f"red {cfg.integration} {names} is open: only its fix (the branch its READY names), a {lane}-labelled branch "
            f"or a documents-only diff lands {until}; this READY waits, nothing to do on your side")


# A gate log is green when it carries merge-to-integration's success line and not a red-base publish (that line
# also says "merged into", then that the gate did not pass). The hex tokens are the published tree.
_GATE_MERGED_RE = re.compile(r"✅ Issue #\d+ merged into ")
_GATE_DID_NOT_PASS_RE = re.compile(r"RED-BASE|gate did not pass|NOT pushing|on a red base")
_HOTFIX_BRANCH_RE = re.compile(r"(?<![A-Za-z0-9_])hotfix/")
_ISSUE_NUM_RE = re.compile(r"(?<![0-9])#(\d+)(?![0-9])")


def _mentions_issue(text, number) -> bool:
    n = str(number)
    return any(m.group(1) == n for m in _ISSUE_NUM_RE.finditer(text or ""))


def _integration_commits(cfg: Config, limit=120):
    """`(sha, message)` of the newest commits on the integration tip, message = subject + body."""
    r = git(cfg.repo, "log", "-n", str(limit), "--format=%H%x1f%s%x1f%b%x1e", cfg.ref)
    if r.returncode != 0:
        return []
    out = []
    for rec in r.stdout.split("\x1e"):
        if not rec.strip():
            continue
        sha, subject, body = (rec.strip("\n").split("\x1f", 2) + ["", ""])[:3]
        sha = sha.strip()
        if sha:
            out.append((sha, f"{subject}\n{body}"))
    return out


def _introduced_by(cfg: Config, sha) -> set:
    """Commits a published tip introduced: the tip itself, plus what is reachable from it and not from its
    first parent (a train merge's members, a squash's single commit). The root commit introduces only itself."""
    parent = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{sha}^")
    if parent.returncode != 0:
        return {sha}
    listed = git(cfg.repo, "rev-list", sha, "--not", parent.stdout.strip())
    return {ln.strip() for ln in listed.stdout.splitlines() if ln.strip()} or {sha}


def _merge_log_roots():
    roots = []
    if os.environ.get("AUTOCODER_TMP"):
        roots.append(Path(os.environ["AUTOCODER_TMP"]))
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    roots.append(Path(state) / "autocoder" / "merge")
    return roots


def _green_gate_commits(cfg: Config) -> set:
    """Commits a green gate published onto the integration tip.

    Train gate logs (`gate_log_dir`) and worker merge logs (`autocoder-merge-*.log`) count. A log is green when
    it has merge-to-integration's success line and does not say the gate failed (a red-base publish still says
    `merged into`). Hex words in that log that resolve and sit on the integration tip are published trees; each
    contributes the commits it introduced. The newest 40 logs are enough: under a hold only the lane lands."""
    paths = []
    if cfg.gate_log_dir and Path(cfg.gate_log_dir).is_dir():
        paths.extend(Path(cfg.gate_log_dir).glob("*.log"))
    for root in _merge_log_roots():
        if root.is_dir():
            paths.extend(p for p in root.glob("autocoder-merge-*.log") if p.is_file())
    paths = sorted({p for p in paths if p.is_file()}, key=lambda p: p.stat().st_mtime, reverse=True)[:40]
    found = set()
    for path in paths:
        try:
            text = path.read_text(errors="replace")
        except OSError:
            continue
        if not _GATE_MERGED_RE.search(text) or _GATE_DID_NOT_PASS_RE.search(text):
            continue
        for token in HEX_WORD_RE.findall(text.lower()):
            rev = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{token}^{{commit}}")
            if rev.returncode != 0:
                continue
            full = rev.stdout.strip()
            if git(cfg.repo, "merge-base", "--is-ancestor", full, cfg.ref).returncode != 0:
                continue
            found.update(_introduced_by(cfg, full))
    return found


def _lane_issue_blobs(cfg: Config) -> list:
    """Lane-labelled issues in any state: `{blob, branches}`. `blob` is title, body and comments, so a READY
    that names the red still counts after the lane issue has closed and its branch has been deleted."""
    out, seen = [], set()
    for label in cfg.lane_labels:
        listed = tracker(cfg, "issue_list", "--state", "all", "--label", label, "--limit", "100")
        for it in json.loads(listed.stdout or "[]"):
            number = int(it["number"])
            if number in seen:
                continue
            seen.add(number)
            full = it if (it.get("body") or it.get("comments")) else json.loads(tracker(cfg, "issue_get", str(number)).stdout)
            if "> **" not in (full.get("body") or "") and not full.get("comments"):
                full = json.loads(tracker(cfg, "issue_get", str(number)).stdout)
            blob = "\n".join([str(full.get("title") or ""), str(full.get("body") or "")]
                             + [str(c.get("body") or "") for c in (full.get("comments") or []) if isinstance(c, dict)])
            out.append({"blob": blob, "branches": branch_candidates(blob, {cfg.integration})})
    return out


# A CI conclusion that puts a lifted hold back (#429). The same set ci-watch.sh treats as a red run.
RED_CI_CONCLUSIONS = ("failure", "timed_out", "startup_failure")
CI_JOB_RE = re.compile(r"(?m)^[ \t]*ci-job:[ \t]*(\S+)[ \t]*$")
CI_JOB_TICK_RE = re.compile(r"job `([^`]+)`")


def named_ci_jobs(text) -> list:
    """The CI jobs a red issue names, or [] (then every run on the tip counts).

    A `ci-job: <name>` line is that one job. Otherwise every ``job `<name>``` (ci-watch.sh writes one
    per failed job). A later red job must not be ignored because an earlier one went green (#429)."""
    m = CI_JOB_RE.search(text or "")
    if m:
        return [m.group(1)]
    out = []
    for found in CI_JOB_TICK_RE.finditer(text or ""):
        name = found.group(1).strip()
        if name and name not in out:
            out.append(name)
    return out


def ci_watch_path(cfg: Config) -> Path:
    return cfg.state_dir / "ci-watch.json"


def ci_watch_read(cfg: Config) -> dict:
    """The daemon's CI watch (`{sha: {conclusion, run_id, run_name, job, issues}}`), or {}.

    `conclusion` is set when the tip is red, or when every open red that commit lifted has a success
    record. `issues` maps each of those reds to its own record, so one close cannot hide a sibling."""
    try:
        data = json.loads(ci_watch_path(cfg).read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def ci_watch_write(cfg: Config, data: dict) -> None:
    path = ci_watch_path(cfg)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, indent=1, sort_keys=True))
    os.replace(tmp, path)


def ci_red_phrase(sha, run_id="", job="") -> str:
    """The log and status-line wording when a lifted tip's CI is red (#429)."""
    job_bit = f", job `{job}`" if job else ""
    run_bit = f" (run {run_id}{job_bit})" if run_id else ""
    return f"hold back: CI red on {sha}{run_bit}"


def _ci_red_shas(cfg: Config) -> set:
    return {sha for sha, rec in ci_watch_read(cfg).items()
            if isinstance(rec, dict) and rec.get("conclusion") in RED_CI_CONCLUSIONS}


def landed_fix_map(cfg: Config, reds: list) -> dict:
    """`{issue: sha}` of open reds whose fix has landed, when `redHold.releaseOn` is `landed`; {} otherwise.

    A fix is a commit on the integration tip that a green gate published, and it is a lane or hotfix landing
    that references the red. The commit message cites `#<red>` and names a `hotfix/` branch or the lane
    issue's branch; or a lane-labelled issue cites `#<red>` and its READY branch's tip (or the sha its
    close-out comment names, once the branch is deleted) is that published commit. A different commit that
    only cites the red does not lift the hold, nor does a fix that is not on the tip or whose gate did not pass.
    This map ignores the CI watch: a red verdict hides the sha from `red_fixes_landed` without forgetting
    which issue it belongs to."""
    if cfg.red_hold != "landed" or not reds:
        return {}
    commits = _integration_commits(cfg)
    covered = _green_gate_commits(cfg)
    lane = _lane_issue_blobs(cfg) if covered else []
    out = {}
    for red in reds:
        number = red["number"]
        sha = _landed_fix_sha(cfg, number, commits, covered, lane)
        if sha:
            out[number] = sha
    return out


def red_fixes_landed(cfg: Config, reds: list) -> dict:
    """`landed_fix_map` minus tips whose CI watch recorded a red verdict (#429).

    A red CI puts that red back in the holding set. No verdict, or a green one, leaves the lift in place
    (a green closes the issue only when `closeOnGreenCi` is true, which removes the red entirely)."""
    red_ci = _ci_red_shas(cfg)
    return {n: sha for n, sha in landed_fix_map(cfg, reds).items() if sha not in red_ci}


def ci_green_notes(cfg: Config, lifted: dict) -> list:
    """Status-line records for lifts whose CI watch already recorded success. The pending phrase would
    be a lie once the verdict is in and `closeOnGreenCi` left the issue open."""
    watch = ci_watch_read(cfg)
    out, seen = [], set()
    for sha in lifted.values():
        if sha in seen:
            continue
        rec = watch.get(sha)
        if isinstance(rec, dict) and rec.get("conclusion") == "success":
            seen.add(sha)
            out.append({"sha": sha, "run": str(rec.get("run_id") or "")})
    return out


def ci_hold_backs(cfg: Config, landed: dict) -> list:
    """Status-line records for fixes that landed and whose CI came back red, in `landed`'s order."""
    watch = ci_watch_read(cfg)
    out = []
    for number, sha in landed.items():
        rec = watch.get(sha)
        if not isinstance(rec, dict) or rec.get("conclusion") not in RED_CI_CONCLUSIONS:
            continue
        out.append({"sha": sha, "run": str(rec.get("run_id") or ""), "job": str(rec.get("job") or ""), "issue": number})
    return out


def _landed_fix_sha(cfg: Config, number, commits, covered, lane) -> str:
    """The published commit that is this red's lane or hotfix landing, or ""."""
    citing = [b for b in lane if _mentions_issue(b["blob"], number)]
    for csha, message in commits:
        if csha not in covered or not _mentions_issue(message, number):
            continue
        # The commit itself is the hotfix landing, or it names the lane issue's branch (a squash message
        # carries that branch). A different commit that merely cites the red — a documents landing — is not.
        if _HOTFIX_BRANCH_RE.search(message) or any(br in message for b in citing for br in b["branches"]):
            return csha
    for b in citing:
        for branch in b["branches"]:
            tip = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{cfg.remote_ref(branch)}^{{commit}}").stdout.strip()
            if tip and tip in covered:
                return tip
        # The branch is gone once the landing deletes it. The close-out comment names the published sha.
        for token in HEX_WORD_RE.findall(b["blob"].lower()):
            rev = git(cfg.repo, "rev-parse", "--verify", "--quiet", f"{token}^{{commit}}")
            full = rev.stdout.strip()
            if rev.returncode == 0 and full in covered:
                return full
    return ""


def classify(cfg: Config, ov: Overrides, issue, picked, in_flight, skip_merge_check=False, now=None, gates=(), hold_note="", dep_note=""):
    """(state, tip, note, named) of one item; `named` is followed_tip()'s (kind, text) for a tip that is not
    the sha the READY named (("", "") when there is nothing to say); plan_queue appends the text to the note. States:

    no-ready    (plan_queue) the label is set and a comment mentions READY, but none says READY first
    human-held  (plan_queue) a person holds the issue under the `assignment` policy (human-hold.sh, #616): not an
                item whatever its READY says; the note names the holder and the signal. The hand-off label, or
                the hold ending, makes it an item again. No `assignment` block: never this state
    no-branch   the READY names nothing on the remote (note: the names it tried, or the bare names the branch
                pattern refused, #531; a cycle tells the issue once per READY)
    foreign-branch  the READY names a branch that exists but does not belong to the issue (`branchOwnership:
                issue`: no `issue-<n>` or `<n>-` in its name, no `stack:` line naming it with #<n>); never planned
                (a cycle tells the issue once per tip)
    hold        a `hold <issue>` row
    in-flight   the caller said a gate for the issue is live (`--in-flight`)
    in-lane     a live gate on this host holds it (live_gates: its own issue's pidfile, or a live gate whose log
                names the branch); the note names the gate. Never planned: that gate lands the work
    in-train    the live train holds it
    train-dropped  a train dropped this tip; re-bank to offer it again, or add a `retry <issue>` row (#450: the item
                is then classified on, and its note says `retry row honoured`)
    stale       the READY is older than staleDays
    unchecked   not merge-checked: classifyLimit launchable items were already found
    on-master   the branch has no commit the integration branch lacks
    tip-moved   the READY named a sha and the branch's tip carries other work (`readyTip: named`): not READY
                until one is posted at this tip. A tip that carries the SAME patches as the named sha (a
                rebase onto a moved integration branch, a merge of it into the branch) is classified as any
                other, and the note says which tip was taken and why; a cycle tells the issue once per tip.
    regenerate-only  every path it changes is merged by a `regeneratedMergeDrivers` driver, so a landing
                would regenerate them from their sources and land nothing (note: the files); never planned
                at this tip (a cycle tells the issue once per tip)
    conflict    master does not merge cleanly into it (prefilter in an unowned path, else a real merge)
    driver-fault / generator-failed   the project's mergeFault hook classified the real merge
    launched    this queue already launched this tip and no `retry <issue>` row says again (a retry row offers it as
                `queue`, `retry row honoured`); a marker no train, cycle record or remote train branch can still be
                gating reads as `queue`, `stale launched marker cleared` (#450)
    dep-held    the issue has an open dependency (`dep_note`, computed by plan_queue from waiting_on, #458)
                and no `first` override: listed with the dependency named, never planned; told once per tip and
                dependency set. The dependency closing admits it
    held        a `redMaster` issue is open and this item is neither its fix, a lane-labelled item nor a documents-only
                diff (`hold_note`, computed by plan_queue): waits, told once per tip and red set, never planned.
                `redHold.releaseOn: landed` drops a red from that set once its fix is on the tip with a green gate,
                unless the daemon's CI watch recorded a red verdict for that sha (#429)
    queue       launchable
    """
    branch = picked["branch"] if picked else None
    if picked and picked.get("foreign"):
        return ("foreign-branch", short_tip(cfg, picked["foreign"]), foreign_branch_note(picked["foreign"], issue), ("", ""))
    if not branch:
        tried = no_branch_note(picked.get("body"), picked["candidates"]) if picked else ""
        return ("no-branch", "-", tried, ("", ""))
    tip = short_tip(cfg, branch)
    if str(issue) in ov.hold:
        return ("hold", tip, ov.hold[str(issue)], ("", ""))
    if issue in in_flight:
        return ("in-flight", tip, "-", ("", ""))
    lane = gate_carrying(gates, issue, branch, cfg.remote)
    if lane:
        return ("in-lane", tip, lane, ("", ""))
    if dep_note:
        return ("dep-held", tip, dep_note, ("", ""))
    if hold_note:
        return ("held", tip, hold_note, ("", ""))
    ts = train_state(cfg, issue, tip)
    if ts == "in-train":
        return ("in-train", tip, "in the live train", ("", ""))
    retried = ""
    if ts == "train-dropped":
        if drop_stands(cfg, ov, issue, tip):
            return ("train-dropped", tip, dropped_note(ov, issue), ("", ""))
        # #450: a `retry` row re-offers a dropped tip without a re-bank; #516: so does later evidence that the
        # failure was the integration branch's (a re-offer row).
        retried = reoffer_note(cfg, issue, tip) or RETRY_DROPPED_NOTE
    posted = parse_ts(picked.get("createdAt")) if cfg.stale_days else None
    if posted:
        age = ((now or datetime.now(timezone.utc)) - posted).days
        if age >= cfg.stale_days:
            return ("stale", tip, f"READY is {age} days old (limit {cfg.stale_days}); re-bank to offer it again", ("", ""))
    if skip_merge_check:
        return ("unchecked", tip, "not merge-checked: enough launchable items were found ahead of it (classifyLimit)", ("", ""))
    ref = cfg.remote_ref(branch)
    proof = landing_proof(cfg, ref)
    if proof:
        return ("on-master", tip, f"landing proof: {proof}", ("", ""))
    named = followed_tip(cfg, branch, picked.get("named"), tip)
    if named[0] == "moved":
        return ("tip-moved", tip, named[1], ("", ""))
    state, tip, note = _classify_merge(cfg, ov, issue, ref, tip)
    if retried and state in ("queue", "launched"):
        note = retried if note == "-" else f"{retried}; {note}"
    kept = keep_verdict(cfg, picked, now) if state in ("queue", "launched") else (None, None, "")
    if kept[0] is not None:   # #583: whether the READY's pre-bank still stands on the moved integration branch
        note = kept[2] if note == "-" else f"{note}; {kept[2]}"
    return (state, tip, note, named)


def followed_tip(cfg: Config, branch, named, tip):
    """The named-tip verdict for a classified item: (kind, text).

    ("", "")            nothing to say: the READY names no sha, `readyTip` is `current`, the tip is the named sha,
                        or the sha names a base of the integration branch rather than a tip of this branch
    ("taken", note)     the tip carries the named sha's patches on another base or ahead of it: taken, the
                        note says which tip and why (the cycle tells the issue once per tip)
    ("unknown", note)   this clone cannot resolve the sha: the current tip is taken and the note says so
    ("moved", why)      the tip carries other work: refused as `tip-moved` until a READY names it
    """
    if cfg.ready_tip != "named" or not named:
        return ("", "")
    relation, full = tip_relation(cfg, branch, named)
    short = full[:10]
    if relation in ("same", "base"):
        return ("", "")
    if relation == "unknown":
        return ("unknown", f"READY names `{short}`, which this clone cannot resolve; taking the branch's current tip `{tip}`")
    if relation == "moved":
        return ("moved", f"the tip `{tip}` carries work the READY at `{short}` did not name (the patches differ); "
                         f"re-post READY at this tip (a rebase or fast-forward of the same patches is taken without one)")
    kind = "fast-forwarded" if relation == "fast-forward" else "rebased"
    return ("taken", f"READY named `{short}`, taking the {kind} tip `{tip}`: same patches")


def _classify_merge(cfg: Config, ov: Overrides, issue, ref, tip):
    """The merge-dependent tail of classify(): regenerate-only, the prefilter, the real merge, launched, queue."""
    regen = regenerate_only(cfg, ref)
    if regen:
        return ("regenerate-only", tip, regenerate_only_note(cfg, regen))
    pre = merge_prefilter(cfg, cfg.repo, ref, cfg.ref)
    if pre[0] == "conflict":
        owned = f"; a merge driver owns the other conflicting path(s) {pre[2]}, which the real merge decides" if pre[2] else ""
        return ("conflict", tip, f"needs rebase (conflicts in {pre[1]}; merge-tree prefilter, no merge driver owns them{owned})")
    if pre[0] != "clean":
        qs = queue_scratch(cfg)   # #589: never the train's scratch, which a live assembly may be using
        with scratch_lock(qs):
            scratch = scratch_prepare(cfg, path=qs)
            ok, why = prepare_toolchain(cfg, scratch)
            verdict, detail = merge_into(cfg, scratch, ref) if ok else (None, None)
        if not ok:
            return ("driver-fault", tip, f"the scratch toolchain is not working ({why}); a fault of the scratch, not of the branch")
        if verdict == "driver-fault":
            return ("driver-fault", tip, f"the merge driver could not run in the scratch ({detail}); a fault of the scratch, not of the branch")
        if verdict == "generator-failed":
            return ("generator-failed", tip, f"a generator failed on its merge with {cfg.integration} ({detail}); regenerate, commit, re-bank")
        if verdict != "clean":
            return ("conflict", tip, f"needs rebase (real merge conflicts in {detail})")
    last = launched_tip(cfg, issue)
    if last and last == tip:
        if str(issue) in ov.retry:
            return ("queue", tip, RETRY_LAUNCHED_NOTE)
        if launched_gate_gone(cfg, tip):
            return ("queue", tip, STALE_LAUNCHED_NOTE)
        return ("launched", tip, f'awaiting its gate; add "retry {issue}" to re-gate')
    return ("queue", tip, "-")


# #450: the notes of a launched or dropped tip that classify() offers again anyway.
RETRY_DROPPED_NOTE = "retry row honoured: dropped from a train at this tip, offered again"
RETRY_LAUNCHED_NOTE = "retry row honoured: launched at this tip, offered again"
STALE_LAUNCHED_NOTE = ("stale launched marker cleared: launched at this tip, but no train holds the lease, no cycle record "
                       "is left and no train branch on the remote carries it")


NO_READY_NOTE = ("the word READY appears only inside a comment (an FYI, a quote, a note), never first: a READY comment says READY "
                 "on its first line after at most a swarm or worker prefix, then the branch in backticks and its tip "
                 "(`[swarm] READY: `feature/issue-N` @ <sha>`); labelled but not READY")
# A labelled item whose read holds comments and none says READY: a true no-READY, not retried (the next READY is a new comment).
NO_READY_COMMENTS_NOTE = "labelled {labels} but no comment says READY ({n} comment(s) read, issue_get exit 0): not an item until a READY is posted"
# A labelled item whose READY could not be read: the read failed (a non-zero exit after the transport retries) or came back
# short (exit 0 with no comment at all, which under transport pressure is a truncated answer, not a verdict). Read again next cycle.
UNREAD_NOTE = "the READY could not be read: issue_get exited {rc} with {n} comment(s) read{err}; not planned this cycle, read again next cycle"
# An item the tick that launched this cycle listed as launchable, which the plan's own listing does not return at all.
UNLISTED_NOTE = ("launchable at the tick that launched this cycle but absent from the plan's own listing ({got} item(s) listed now, "
                 "{want} launchable then): a listing lost in transport or a label change; not planned this cycle, listed again next")
# A labelled item a person holds under the `assignment` policy (#616, part of #613): not an item while they hold it.
HUMAN_HELD_NOTE = "human-held: {who} ({signal}): a person holds this issue, so it is not an item until they {release}"
SKIP_ROW_STATES = ("unread", "unlisted", "no-ready", "human-held")   # rows with no branch: the plan passes them over, each with its reason


def read_issue(cfg: Config, issue):
    """One item's tracker read: (issue object, exit, error).

    A read that failed (a non-zero exit, after tracker()'s transport retries) or whose body is not an issue is
    (None, exit, message), never an empty answer; a read that succeeded is (the issue object, 0, "")."""
    try:
        r = tracker(cfg, "issue_get", str(issue), check=False)
    except RuntimeError as e:
        return None, -1, str(e)[:200]
    if r.returncode != 0:
        return None, r.returncode, (r.stderr or r.stdout).strip()[:200]
    try:
        data = json.loads(r.stdout)
    except ValueError as e:
        return None, 0, f"unreadable body ({e})"
    if not isinstance(data, dict):
        return None, 0, "unreadable body (not an issue object)"
    return data, 0, ""


def read_item(cfg: Config, issue):
    """One item's tracker read for the plan: (comments, exit, error); read_issue() with the READY comments taken out."""
    data, rc, err = read_issue(cfg, issue)
    return (ready_comments(data) if data is not None else None), rc, err


def _human_hold(cfg: Config, fn: str, data=None, env=None):
    """Run one function of human-hold.sh in the repo (so it reads the repo's `.autocoder.json`): (exit, stdout).
    `data`, when given, is the issue object, sent on stdin. The shell helper is the one place the rules live, so the
    planner and the claim, pick and sweep paths cannot drift apart."""
    r = subprocess.run(["bash", "-c", 'source "$1" || exit 99; shift; "$@"', "_", str(HUMAN_HOLD), fn, *(["-"] if data is not None else [])],
                       capture_output=True, text=True, cwd=str(cfg.repo), input=json.dumps(data) if data is not None else None,
                       env={**os.environ, **env} if env else None)
    return r.returncode, r.stdout.strip()


def human_hold_policy(cfg: Config, log=None):
    """(hand-off label, env) when an `assignment` block is configured (the label "" when it names none), else None: no
    block, no check, and the plan is what it was before #613. `env` carries the swarm's own login, asked of `gh` once
    per listing (each helper call is a fresh shell, so its own cache would ask once per item). A helper that cannot
    read the config (exit 2) or cannot be found is no policy, and `log` says so."""
    rc, _ = _human_hold(cfg, "human_hold_configured")
    if rc != 0:
        if rc != 1 and log:
            log(f"human-hold policy check failed (exit {rc}): human-held items are not reported this cycle")
        return None
    env = {}
    if "AUTOCODER_BOT_LOGIN" not in os.environ:
        try:
            r = subprocess.run(["gh", "api", "user", "--jq", ".login"], capture_output=True, text=True, timeout=30)
            if r.returncode == 0 and r.stdout.strip():
                env["AUTOCODER_BOT_LOGIN"] = r.stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            pass   # the helper asks again itself
    return _human_hold(cfg, "human_hold_handoff_label", env=env)[1], env


def human_holder(cfg: Config, data, env=None, log=None):
    """(holder, signal) when a person holds the issue under the `assignment` policy, else None. An issue or config
    the helper could not read (exit 2) is not held: the READY decides, as it did before the policy, and `log` says so."""
    rc, out = _human_hold(cfg, "issue_held_by_human", data, env=env)
    if rc == 0 and out:
        who, _, signal = out.partition(" ")   # a login has no space; a `comment:/…/` signal may
        return " ".join(who.split()) or "-", " ".join(signal.split()) or "-"
    if rc not in (0, 1) and log:
        log(f"#{data.get('number', '?')}: human-hold check failed (exit {rc}); planned on its READY")
    return None


def human_held_note(who, signal, handoff):
    release = (f"add the `{handoff}` label or unassign themselves" if handoff else "unassign themselves or the hold ends")
    return HUMAN_HELD_NOTE.format(who=who, signal=signal, release=release)


def plan_queue(cfg: Config, in_flight=(), now=None, expected=None, log=None, listing=None, mark_next_train=False):
    """The ordered queue: [{order, state, issue, branch, tip, rank, created, note, basis, named, followed}].

    EVERY LABELLED ITEM GETS A ROW. An item whose READY cannot be read is `unread` (the read exited non-zero
    after the transport retries, or came back with no comment at all: a short answer under transport pressure
    is not a verdict), with the exit code and the comment count in its note, and is read again next cycle; an
    item whose read holds comments and none says READY is `no-ready` and is not retried. `expected` (the issue
    numbers a daemon tick listed as launchable before it launched the cycle) adds an `unlisted` row for each
    one the plan's own listing does not return, so a listing lost in transport names what it lost. `log(line)`
    receives one line per such row (the daemon keeps them in its log) and each `listing short` line;
    `listing`, when given, is filled with each ready state's listing counts (list_items). `mark_next_train` (the
    `queue` listing, #460): while a train is live, each launchable row is `nextTrain` and its note says it waits for
    the next train, as does the status line.

    `basis` is `preflight` for a READY enqueue.sh posted from a host that does not gate (the batch gate is
    its first full test; a launchable one's note says so), else `ready`. `named` is the sha the READY names
    for the branch (or `-`); `followed` is the note of a LAUNCHABLE tip taken in its place (same patches, rebased
    or fast-forwarded), else "" (the note carries it for every state; the cycle tells the issue once per tip).

    Order: `first` rows in file order, then the lane (lane-labelled items), then priority rank, then
    age (the tracker's createdAt when it reports one, else the issue number), then number. The order
    needs no classification, so it is sorted first and classified in that order: once classifyLimit
    launchable items are found the rest skip the merge check (cheap states still show).
    """
    ov = Overrides.read(cfg.overrides)
    say = log or (lambda line: None)
    counts = {} if listing is None else listing
    items = list_items(cfg, log=say, record=counts)
    waits, unreadable_deps = waiting_detail(cfg, items)   # once per listing: the items an unmet dependency holds (#458, #544)
    in_flight = {int(x) for x in in_flight}
    gates = live_gates(cfg)   # once per listing: the host's live gates, which no item is planned beside
    reds = red_master_open(cfg)   # once per listing: the open red-integration issues (#7179), which hold every other item
    landed = landed_fix_map(cfg, reds)   # releaseOn landed: a red whose fix is on the tip with a green gate (#428)
    lifted = {n: sha for n, sha in landed.items() if sha not in _ci_red_shas(cfg)}   # a red CI puts that red back (#429)
    holding = [red for red in reds if red["number"] not in lifted]
    for issue, tip in reoffer_for_reds(cfg, holding):   # #516: a red filed for a member's failure re-offers that member
        say(f"re-offered #{issue} @ {tip}: an open red {cfg.integration} issue, filed after its drop, names the files the drop named")
    lifted_shas = [lifted[red["number"]] for red in reds if red["number"] in lifted]
    ci_backs = ci_hold_backs(cfg, landed)
    ci_greens = ci_green_notes(cfg, lifted)
    # #460: a reader outside the train (`queue`) marks a launchable item as waiting for the next train while one is live.
    # A cycle plans under its own lease, so it never asks.
    live = mark_next_train and train_live(cfg)
    policy = human_hold_policy(cfg, log=say)   # once per listing: None when no `assignment` block is configured (#616)
    handoff, hold_env = policy if policy else (None, None)

    def key(it):
        lane = 0 if any(lb in cfg.lane_labels for lb in it["labels"]) else 1
        return (ov.first_rank(it["number"]), lane, priority_rank(cfg, it["labels"]), it["createdAt"] or "", it["number"])

    def skip_row(n, issue, labels, created, state, note):
        return {"order": n, "state": state, "issue": issue, "branch": "-", "tip": "-", "rank": priority_rank(cfg, labels),
                "created": created or "-", "note": note, "basis": "ready", "named": "-", "followed": "", "readyAt": "",
                "red": [red["number"] for red in holding], "lifted": lifted_shas, "ciBack": ci_backs, "ciGreen": ci_greens}

    rows, found = [], 0
    for n, it in enumerate(sorted(items, key=key), 1):
        issue = it["number"]
        data, rc, err = read_issue(cfg, issue)
        held = human_holder(cfg, data, env=hold_env, log=say) if data is not None and policy else None
        if held:   # a person holds it (#616): not an item, whatever its READY says or which train or gate carries it
            rows.append(skip_row(n, issue, it["labels"], it["createdAt"], "human-held", human_held_note(*held, handoff)))
            say(f"#{issue}: human-held: {held[0]} ({held[1]})")
            continue
        comments = ready_comments(data) if data is not None else None
        picked = pick_ready(cfg, comments, issue) if comments else None
        if picked is None:
            if comments:   # a complete read with comments, none of them a READY: a true no-READY, never retried
                note = NO_READY_NOTE if mentions_ready(cfg, comments) else \
                    NO_READY_COMMENTS_NOTE.format(labels=", ".join(cfg.ready_labels), n=len(comments))
                rows.append(skip_row(n, issue, it["labels"], it["createdAt"], "no-ready", note))
                say(f"#{issue}: no-ready: issue_get exit 0, {len(comments)} comment(s) read, none says READY")
            else:          # the read failed, or came back with no comment at all: unread, read again next cycle
                note = UNREAD_NOTE.format(rc=rc, n=0, err=f" ({err})" if err else "")
                rows.append(skip_row(n, issue, it["labels"], it["createdAt"], "unread", note))
                say(f"#{issue}: unread: issue_get exit {rc}, 0 comment(s) read{(': ' + err) if err else ''}; not planned this cycle")
            continue
        skip = bool(cfg.classify_limit) and found >= cfg.classify_limit
        hold_note = red_master_hold(cfg, holding, it["labels"], picked["branch"], cfg.remote_ref(picked["branch"])) if holding and picked.get("branch") else ""
        backed = {b.get("issue") for b in ci_backs}
        if hold_note and holding and all(red["number"] in backed for red in holding):
            # The fix is already on the tip; the landed-release sentence would say it is still waiting to land.
            hold_note = hold_note.replace(
                "until its fix is on the integration tip with a green gate",
                "until CI on that landed tip is green")
        deps = [] if str(issue) in ov.first else waits.get(issue, [])
        dep_note = dep_held_note(deps, unreadable_deps, issue) if deps else ""
        state, tip, note, (named_kind, named_text) = classify(cfg, ov, issue, picked, in_flight, skip_merge_check=skip, now=now, gates=gates,
                                                              hold_note=hold_note, dep_note=dep_note)
        if not skip and state in ("queue", "launched"):
            found += 1
        basis = picked.get("basis") or "ready"
        # a lane item, a red's fix and a documents-only diff land at once, as next_train says; only the rest wait
        waits_train = (live and state == "queue" and not any(lb in cfg.lane_labels for lb in it["labels"])
                       and not any(picked["branch"] in red["branches"] for red in reds)
                       and not docs_only_diff(cfg, cfg.remote_ref(picked["branch"])))
        parts = ([PREFLIGHT_NOTE] if basis == "preflight" and state == "queue" else []) + ([NEXT_TRAIN_NOTE] if waits_train else []) \
            + ([note] if note != "-" else []) + ([named_text] if named_text else [])
        rows.append({"order": n, "state": state, "issue": issue, "branch": picked["branch"] or picked.get("foreign") or "-", "tip": tip,
                     "rank": priority_rank(cfg, it["labels"]), "created": it["createdAt"] or "-", "note": "; ".join(parts) or "-", "basis": basis,
                     "named": (picked.get("named") or "-"),
                     "followed": named_text if named_kind == "taken" and state in ("queue", "launched") else "",
                     "readyAt": ledger_ts(picked.get("createdAt")) or "", "red": [red["number"] for red in holding],
                     "lifted": lifted_shas, "ciBack": ci_backs, "ciGreen": ci_greens, "deps": deps, "nextTrain": waits_train})
    if expected is not None:
        want = {int(x) for x in expected}
        listed = {it["number"] for it in items}
        for issue in sorted(want - listed):
            note = UNLISTED_NOTE.format(got=len(items), want=len(want))
            rows.append(skip_row(len(rows) + 1, issue, [], None, "unlisted", note))
            say(f"#{issue}: unlisted: launchable at the tick, absent from the plan's listing ({len(items)} listed now, {len(want)} launchable then)")
    return rows


def parse_ts(ts):
    """A tracker's time as a UTC datetime in whole seconds, or None when there is none or it is unreadable.
    Before Python 3.11 `fromisoformat` refuses an offset without a colon (Jira: `+0000`) and a fraction that is
    not 3 or 6 digits (ADO: `.88`), so both are rewritten first (#737)."""
    text = re.sub(r"(:\d\d)[.,]\d+", r"\1", str(ts or "").strip().replace("Z", "+00:00"))
    text = re.sub(r"(:\d\d[+-]\d\d)(\d\d)$", r"\1:\2", text)
    try:
        d = datetime.fromisoformat(text)
        return (d if d.tzinfo else d.replace(tzinfo=timezone.utc)).astimezone(timezone.utc)
    except (ValueError, OverflowError):   # overflow: an offset that carries it out of years 1-9999
        return None


def ledger_ts(ts):
    """A tracker's comment time as the landing ledger writes it (`YYYY-MM-DDTHH:MM:SSZ`, UTC), or None
    when the backend gave none or something unreadable (ADO and Jira give offsets and fractions)."""
    d = parse_ts(ts)
    return d.strftime("%Y-%m-%dT%H:%M:%SZ") if d else None


def note_readys(cfg: Config, rows, write):
    """A `ready` row in the landing ledger the FIRST time the queue sees a READY: once per (issue, READY
    time), remembered in `ready-seen.tsv` under the state dir, with the comment's own time as the row's
    `ts`, so the wait after READY and READY-to-landed are measured from when the worker posted, not from
    when a cycle happened to run. `write(issue, ts)` appends the row. A re-bank is a new comment and a new
    row; a READY naming no branch is still a READY (the wait starts there). Returns the issues written."""
    seen_file = cfg.state_dir / "ready-seen.tsv"
    seen = {tuple(r[:2]) for r in read_rows(seen_file)}
    done = []
    for r in rows:
        ts = r.get("readyAt")
        if not ts or (str(r["issue"]), ts) in seen:
            continue
        write(r["issue"], ts)
        seen_file.parent.mkdir(parents=True, exist_ok=True)
        with open(seen_file, "a") as f:
            f.write(f"{r['issue']}\t{ts}\t{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}\n")
        seen.add((str(r["issue"]), ts))
        done.append(r["issue"])
    return done


def repo_id(cfg: Config):
    """repo-id-fns.sh's id of the repository (`<basename>-<8 hex>` over the git common dir), the value
    every landing-ledger row carries as `repo`; None when the helper is missing."""
    fns = SCRIPTS / "repo-id-fns.sh"
    if not fns.is_file():
        return None
    r = subprocess.run(["bash", "-c", 'source "$1" && autocoder_repo_id "$2"', "_", str(fns), str(cfg.repo)], capture_output=True, text=True)
    out = r.stdout.strip()
    return out if r.returncode == 0 and out else None


def status_line(rows, when=None):
    when = when or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%MZ")
    waiting = []
    counts, nxt, named, preflight, reds, lifted, backs, greens = {}, None, {"no-branch": [], "in-lane": [], "held": [], "dep-held": [], "human-held": [], "unread": [], "unlisted": []}, 0, [], [], [], []
    for r in rows:
        reds = r.get("red") or reds
        for sha in r.get("lifted") or []:
            if sha not in lifted:
                lifted.append(sha)
        for rec in r.get("ciBack") or []:
            if rec not in backs:
                backs.append(rec)
        for rec in r.get("ciGreen") or []:
            if rec not in greens:
                greens.append(rec)
        counts[r["state"]] = counts.get(r["state"], 0) + 1
        preflight += 1 if r.get("basis") == "preflight" else 0
        if r.get("nextTrain"):
            waiting.append(f"#{r['issue']}")
        if r["state"] == "queue" and not nxt:
            nxt = f"#{r['issue']} {r['branch']} @ {r['tip']}"
        if r["state"] in named:
            named[r["state"]].append(f"#{r['issue']}")
    order = ["queue", "in-flight", "in-lane", "in-train", "launched", "hold", "held", "dep-held", "conflict", "generator-failed", "driver-fault",
             "stale", "train-dropped", "tip-moved", "on-master", "regenerate-only", "unchecked", "no-branch", "human-held", "unread", "unlisted"]
    line = f"{when} merge-train: {len(rows)} ready | next {nxt or 'none'}"
    if reds:
        line += " | red master " + ",".join(f"#{n}" for n in reds)
    green_by_sha = {rec.get("sha"): rec for rec in greens}
    for sha in lifted:
        rec = green_by_sha.get(sha)
        if rec:
            run = f", run {rec['run']}" if rec.get("run") else ""
            line += f" | hold lifted: fix landed {sha} (CI green{run})"
        else:
            line += f" | hold lifted: fix landed {sha} (CI verdict pending)"
    for rec in backs:
        line += " | " + ci_red_phrase(rec.get("sha") or "", rec.get("run") or "", rec.get("job") or "")
    for s in order:
        if counts.get(s):
            line += f" | {counts[s]} {s}" + (f" ({','.join(named[s])})" if s in named else "")
    if waiting:
        line += f" | {len(waiting)} waiting for the next train ({','.join(waiting)}: a train is live)"
    if preflight:
        line += f" | {preflight} preflight"
    return line


# ── the planner ─────────────────────────────────────────────────────────────────────────
def _rows(cfg: Config, name, issue, tip) -> list:
    f = cfg.state_dir / name
    if not f.is_file():
        return []
    return [ln.split("\t") for ln in f.read_text().splitlines() if ln.split("\t")[:2] == [str(issue), tip]]


def drops_left(cfg: Config, issue, tip) -> int:
    """The drops of <tip> still standing: its rows in dropped.tsv less the drops a re-offer row cancelled (#516).
    A re-offer row names the drop it cancels by number (its 5th column, `drop N`), so two writers that re-offer the
    same drop at once cancel it once, and a train that drops the re-offered tip again leaves one drop standing."""
    drops = len(_rows(cfg, "dropped.tsv", issue, tip))
    cancelled = {r[4] for r in _rows(cfg, "reoffered.tsv", issue, tip) if len(r) > 4}
    return drops - len({c for c in cancelled if c.startswith("drop ") and c[5:].isdigit() and 1 <= int(c[5:]) <= drops})


def retry_clears_drop(cfg: Config, ov: Overrides, issue, tip) -> bool:
    """True when a `retry <issue>` row re-offers the dropped <tip> (#450): the row is there and the tip was dropped
    once. A dropped tip is never planned again on its own, so a second drop row at the same tip is a train that took
    it on the retry and dropped it again: a retry row left in the file never re-offers a tip a later train found
    guilty, whatever else rewrites the overrides file. Re-bank (a new tip) to offer it after that. Drops that a
    re-offer row cancelled (#516) do not count."""
    if str(issue) not in ov.retry:
        return False
    return drops_left(cfg, issue, tip) <= 1


def drop_stands(cfg: Config, ov: Overrides, issue, tip) -> bool:
    """True while a drop of <tip> still keeps it out of every plan: dropped, not re-offered (#516), no retry row."""
    return drops_left(cfg, issue, tip) > 0 and not retry_clears_drop(cfg, ov, issue, tip)


def dropped_note(ov: Overrides, issue) -> str:
    """Why a dropped tip is skipped, and the operator's lever (#516): a `retry` row re-offers it; a `first` row does
    not, and the note says so rather than planning around it in silence."""
    if str(issue) in ov.retry:
        return "returned again at this tip after a retry; re-bank to offer it again"
    lead = "first row, but returned at this tip" if str(issue) in ov.first else "returned at this tip"
    return f'{lead}: "retry {issue}" re-offers it, or re-bank'


def reoffer_note(cfg: Config, issue, tip) -> str:
    """The note of the last re-offer row for <tip> when re-offers cancelled every drop of it (#516), else ""."""
    f = cfg.state_dir / "reoffered.tsv"
    if not f.is_file() or drops_left(cfg, issue, tip) > 0:
        return ""
    note = ""
    for ln in f.read_text().splitlines():
        p = ln.split("\t")
        if p[:2] == [str(issue), tip] and len(p) > 3:
            note = p[3]
    return note


def reoffer_drops(cfg: Config, covers, why) -> list:
    """Re-offer the standing drop of each issue's latest dropped tip when new evidence puts its failure on the
    integration branch (#516): `covers(files, dropped_at)` says whether the evidence names every failing file of a
    drop made at `dropped_at`. Only the latest tip of an issue counts (an older tip was re-banked past), and a drop
    that recorded no files is never re-offered this way. Appends a re-offer row per drop; returns [(issue, tip)].
    The append is best effort: a state directory the caller cannot write (a read-only `queue`) re-offers nothing."""
    f = cfg.state_dir / "dropped.tsv"
    if not f.is_file():
        return []
    latest = {}
    for ln in f.read_text().splitlines():
        p = ln.split("\t")
        if len(p) > 1:
            latest[p[0]] = (p[1], p[2] if len(p) > 2 else "", p[4].split() if len(p) > 4 else [])
    out = []
    for issue, (tip, at, files) in latest.items():
        left = drops_left(cfg, issue, tip)
        if not files or left <= 0 or not covers(files, at):
            continue
        drops = len(_rows(cfg, "dropped.tsv", issue, tip))
        stamp = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        try:
            with open(cfg.state_dir / "reoffered.tsv", "a") as g:
                g.write(f"{issue}\t{tip}\t{stamp}\t{why}\tdrop {drops}\n")
        except OSError:
            continue
        out.append((issue, tip))
    return out


def _names_file(text, path) -> bool:
    """True when <text> names <path> as a whole token, not inside a longer name (`a.py` is not in `data.py`)."""
    return re.search(r"(?<![\w./-])" + re.escape(path) + r"(?![\w/-]|\.\w)", text) is not None


_ISO_Z_RE = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")


def red_seen_at(cfg: Config, red) -> str:
    """When a red-integration issue was filed, as a UTC `...Z` stamp: the tracker's `createdAt` when it gives one in
    that form, else the time this train first listed the red (`reds-seen.tsv`, written on first sight, best effort).
    No backend's list reports a creation time today, and a listing runs every tick, so first sight is within a tick
    of the filing. Empty when neither is known."""
    created = str(red.get("createdAt") or "")
    if _ISO_Z_RE.match(created):
        return created
    f = cfg.state_dir / "reds-seen.tsv"
    if f.is_file():
        for ln in f.read_text().splitlines():
            p = ln.split("\t")
            if len(p) > 1 and p[0] == str(red["number"]):
                return p[1]
    stamp = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    try:
        if cfg.state_dir.is_dir():
            with open(f, "a") as g:
                g.write(f"{red['number']}\t{stamp}\n")
            return stamp
    except OSError:
        pass
    return ""


def reoffer_for_reds(cfg: Config, reds) -> list:
    """Re-offer drops whose failing files a red-integration issue still holding the queue names in its title, when
    the red was filed after the drop (#516): the failure was the integration branch's, filed as its own red, so the
    returned member was not at fault. A red filed before the drop (by `red_seen_at`), or of unknown age, re-offers
    nothing: the member may have been dropped for the very file the red already said was broken."""
    out = []
    for red in reds:
        title, created = red.get("title") or "", red_seen_at(cfg, red)
        if not created:
            continue
        named = lambda files, at, t=title, c=created: bool(at) and at < c and all(_names_file(t, x) for x in files)
        out += reoffer_drops(cfg, named, f"re-offered: red {cfg.integration} #{red['number']}, filed after the drop, names the same failing file(s)")
    return out


def dropped_tip(cfg: Config, issue):
    f = cfg.state_dir / "dropped.tsv"
    tip = ""
    if f.is_file():
        for ln in f.read_text().splitlines():
            p = ln.split("\t")
            if p and p[0] == str(issue) and len(p) > 1:
                tip = p[1]
    return tip


CONFLICT_SKIP = re.compile(r"conflicts with \S+ plus the train so far in (\S+) \(merge-tree prefilter; no merge driver owns the path\)"
                           r"(?:; train members that touched it: ((?:#\d+ ?)+))?")


def train_members_touching(cfg: Config, scratch, files):
    """The train members whose candidate merges in the scratch changed any of <files> (#562): each `candidate #N`
    merge on the scratch's first-parent line since the integration branch, diffed against the train before it."""
    out = []
    log = git(scratch, "log", "--merges", "--first-parent", "--format=%H %s", f"{cfg.ref}..HEAD").stdout
    for ln in reversed(log.splitlines()):
        sha, _, subject = ln.partition(" ")
        m = re.match(r"candidate #(\d+)$", subject.strip())
        if m and git(scratch, "--literal-pathspecs", "diff", "--quiet", f"{sha}^1", sha, "--", *files).returncode == 1 and m.group(1) not in out:
            out.append(m.group(1))
    return out


def conflict_skip(reason):
    """(files, blocking members) from a planner skip reason that judge_candidate wrote for a prefilter conflict with
    the train so far; None for any other skip. Files and members are lists of strings, members without the `#`."""
    m = CONFLICT_SKIP.search(reason or "")
    if not m:
        return None
    return [f for f in m.group(1).split(",") if f], (m.group(2) or "").replace("#", "").split()


def judge_candidate(cfg: Config, scratch, r):
    """One candidate against the scratch (the integration branch plus the train so far).

    Returns (kind, text): kind 'train', 'skip' or 'drop' with text the planner's row, or 'fault' with
    text the reason the plan cannot be trusted. Decisions, in order (each learned from a measured miss):
      1. a tip a train already dropped is skipped, unless a `retry <issue>` row offers it again (#450);
      2. a tip already contained in the train so far (a stack's lower slice carried by its tip) is a member
         that needs no merge: stacks land at their tip;
      3. the PREFILTER (merge-tree, no checkout) decides next: a conflict in a path no driver owns skips the
         candidate at once, with no merge attempted;
      4. otherwise ONE real merge, hooks off, both judges and accepts it (no separate verdict merge): a clean
         merge is kept, so the next candidate is judged against the train so far;
      5. a failed merge is CLEARED before the next candidate (a half-merged tree must never reach it), and a
         conflict from a prefilter-clean candidate is the planner's fault, not the branch's.
    """
    issue, branch, tip = r["issue"], r["branch"], r["tip"]
    ov = Overrides.read(cfg.overrides)
    if dropped_tip(cfg, issue) == tip and drop_stands(cfg, ov, issue, tip):
        return "skip", f"skip\t{issue}\t{branch}\t{dropped_note(ov, issue)}"
    ref = cfg.remote_ref(branch)
    if git(scratch, "merge-base", "--is-ancestor", ref, "HEAD").returncode == 0:
        return "train", f"train\t{issue}\t{branch}\t{tip}\tcarried by an earlier member (a stack lands at its tip)"
    pre = merge_prefilter(cfg, scratch, ref, "HEAD")
    if pre[0] == "conflict":
        blocking = train_members_touching(cfg, scratch, pre[1].split(","))
        return "skip", (f"skip\t{issue}\t{branch}\tconflicts with {cfg.integration} plus the train so far in {pre[1]} (merge-tree prefilter; no merge driver owns the path)"
                        + (f"; train members that touched it: {' '.join('#' + n for n in blocking)}" if blocking else ""))
    verdict, detail = merge_into(cfg, scratch, ref, message=f"candidate #{issue}")
    if verdict == "clean":
        return "train", f"train\t{issue}\t{branch}\t{tip}\t{r['note']}"
    if verdict == "generator-failed":
        return "drop", f"drop\t{issue}\t{branch}\t{tip}\ta generator failed on its merge with {cfg.integration} plus the train so far: {detail}"
    if verdict == "driver-fault" or pre[0] == "clean":
        why = detail if verdict == "driver-fault" else f"the prefilter says clean onto the train so far but the real merge failed in {detail} (a merge driver did not do its job)"
        return "fault", f"#{issue} ({branch}): {why}"
    return "skip", f"skip\t{issue}\t{branch}\tdoes not merge clean onto {cfg.integration} plus the train so far ({detail})"


def plan_train(cfg: Config, rows, size=None, on_candidate=None, path=None):
    """plan_train_in, holding the lock on the scratch it merges in. `path` names another scratch than the
    train's own: a hand-run `plan` passes queue_scratch (#589), so it never resets a live assembly."""
    with scratch_lock(path or cfg.scratch):
        return plan_train_in(cfg, rows, size, on_candidate, path)


def plan_train_in(cfg: Config, rows, size=None, on_candidate=None, path=None):
    """Pick up to <size> members from the queue, each merged for real onto the integration branch
    plus the train so far, so the output is a train that assembles.

    Returns (rows, fault): rows are tab-separated records
      train  <issue> <branch> <tip> <note>      a member, in train order
      skip   <issue> <branch> <reason>          passed over; the planner goes on to the next candidate
      drop   <issue> <branch> <tip> <reason>    a generator failed on this candidate's merge: dropped for this plan
    and <fault> is a string when the planner itself failed (the scratch toolchain, a merge driver that
    could not run, a merge the prefilter called clean that failed): the plan is then NOT trustworthy and
    no branch is blamed.

    `on_candidate(issue, kind, seconds)` is called for every launchable candidate the planner judged
    (judge_candidate's decisions), with the seconds its probe took: the planning time of a cycle is
    their sum; merge-train-run.py records them as `plan` rows of the landing timings.

    Every merge runs hooks off (HOOKS_OFF): a project's regeneration runs ONCE on the assembled tree.
    """
    size = size or cfg.size
    out, members = [], 0
    scratch = scratch_prepare(cfg, path=path)
    ok, why = prepare_toolchain(cfg, scratch)
    if not ok:
        return out, f"the scratch toolchain is not working ({why}); fix the scratch at {scratch}, then plan again"
    for r in rows:
        if members >= size:
            break
        issue, branch, state = r["issue"], r["branch"], r["state"]
        if state not in ("queue", "launched"):
            if state == "driver-fault":
                return out, f"#{issue} ({branch}): {r['note']}"
            out.append(f"skip\t{issue}\t{branch}\t{state}: {r['note']}")
            continue
        t0 = time.monotonic()
        kind, text = judge_candidate(cfg, scratch, r)
        if on_candidate:
            on_candidate(issue, kind, round(time.monotonic() - t0, 1))
        if kind == "fault":
            return out, text
        out.append(text)
        if kind == "train":
            members += 1
    return out, None


# ── reopening an issue closed under a newer READY ───────────────────────────────────────
def newer_ready(cfg: Config, issue, member_branch, landed, launched=None):
    """A landing closes the member's issue, but a stack's issue can carry a newer READY naming a branch the
    landing did not carry (the lower slice closed the issue while the upper slice was READY on it).

    Returns {branch, tip, createdAt} when the issue's newest READY that names an existing branch names one whose
    tip is NOT an ancestor of <landed> and that is either another branch than the member's or was posted after
    <launched> (needs comment timestamps; a backend without them reopens only for another branch). None otherwise.
    The same tests as the queue's apply (pick_ready): a comment that only mentions READY is no READY, and a branch
    that does not belong to the issue (`branchOwnership`) never reopens it. On one project an FYI on a landed issue
    ("the commits ride in the stack on `<other issue's branch>` @ sha (READY posted on #<m>)") reopened it at that
    branch, and the plan then held both issues out as conflicting.
    """
    picked = pick_ready(cfg, ready_comments(json.loads(tracker(cfg, "issue_get", str(issue)).stdout)), issue)
    if not picked or not picked["branch"]:
        return None   # no READY (an FYI quoting another issue's READY is none), or a foreign branch: nothing reopens
    branch = picked["branch"]
    if branch == member_branch and not (launched and picked["createdAt"] and picked["createdAt"] > launched):
        return None
    tip = git(cfg.repo, "rev-parse", "--verify", "--quiet", cfg.remote_ref(branch) + "^{commit}").stdout.strip()
    if not tip or landing_proof(cfg, tip, landed):
        return None
    return {"branch": branch, "tip": tip, "createdAt": picked["createdAt"] or ""}


def reopen_if_newer_ready(cfg: Config, issue, member_branch, landed, launched=None, who="merge-train", kept_open=False, parked=None):
    """Mechanically reopen <issue> (state open, ready labels back) when newer_ready() finds one; True when reopened.
    A kept-open issue (#532, or a partial slice, #600) is still open: only its ready labels come back, so the unlanded
    READY is queued. `parked` (default: kept_open) says it was parked under awaiting-integration, which comes off."""
    n = newer_ready(cfg, issue, member_branch, landed, launched)
    if not n:
        return False
    if not kept_open:
        tracker(cfg, "issue_update", str(issue), "--status", "open")
    elif parked is None or parked:
        tracker(cfg, "issue_update", str(issue), "--remove-label", "awaiting-integration")   # parked issues are not listed
    for lb in cfg.ready_labels:
        tracker(cfg, "issue_update", str(issue), "--add-label", lb)
    was = "stayed open" if kept_open else "closed"
    tracker(cfg, "issue_comment", str(issue), "--body",
            f"{who}: {'re-queued' if kept_open else 'reopened'}. This issue {was} when `{member_branch}` landed as `{landed[:10]}`, but its newest READY "
            f"names `{n['branch']}` @ `{n['tip'][:10]}`, which that landing does not carry; it rejoins the queue at that tip.")
    return True
