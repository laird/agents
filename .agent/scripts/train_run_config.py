"""train_run_config.py -- the merge train runner's the `train` settings (RunConfig) read from .autocoder.json.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import dataclass, field
from pathlib import Path

import train_lib as T
from train_run_regen import ATTRIBUTE_SEARCHES
from train_run_notices import nudge_text


INFRA_RE_DEFAULT = r"^::error::[A-Za-z0-9_-]+: INFRASTRUCTURE"
# merge-to-integration.sh's lines for a rebase that left nothing to land (every commit dropped as
# already upstream), matched at the start of a line with the gate's own marker, never a test's quote
# of them; a gate that prints one and did not push landed nothing, whatever its exit code.
EMPTY_RE_DEFAULT = (r"^(❌|ℹ️) +Rebasing \S+ \(\w+\) .*(dropped every commit as already upstream|left nothing to land)"
                    r"|^ℹ️ +\S+ \(\w+\) is already on origin/\S+ as patch-equivalent commits .*nothing to land\.$")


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
    hooks: dict = field(default_factory=dict)   # preflight, regenerate, attribute, landed, returned (plus slice 1's)
    attribute_search: str = "halving"   # #557: how a regeneration failure that names nobody is attributed: halving | serial
    attribute_parallel: int = 1    # #561: serial: members tried alone at once, each in its own scratch
    attribute_max_load: float = 0  # #561: at or above this 1-minute load the serial search runs one at a time (0: no cap)
    regen_paths: list = field(default_factory=list)   # #561: globs of generator / generated paths whose members go first
    gate_log_dir: Path = None
    log_keep: int = 300            # gate logs kept per directory (the newest by modification time; a cited red log is never pruned)
    tick_cmd: str = ""             # a project command the daemon runs on a tick (a queue pass: bot PRs, a lane), never fatal
    tick_cmd_every: int = 900      # seconds between two runs of tick_cmd (a tick is 60 s; a queue pass is minutes)
    tick_cmd_timeout: int = 3600   # a generous bound, never an SLA: a pass that hangs is killed and logged
    fill_cmd: str = ""             # #555: prints the pre-checks in flight on the host, one per line, `<issue> <state> ...`
    fill_wait: int = 0             # #555: the most seconds a short batch waits for them before the plan (0: off)
    fill_poll: int = 30            # #555: seconds between two runs of fill_cmd while waiting
    nudge: str = "conflict"        # #564: which told holds nudge the owner's pane: conflict | off
    nudge_text: str = ""           # #564: the nudge's text; {issue} {branch} {tip} {integration} {files}; empty: the default
    nudge_cmd: str = ""            # #564: the nudge script; default worker-nudge.sh beside this file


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
    nudge, nudgeText, hooks.{preflight, regenerate, attribute, landed, returned}."""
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
        log_keep=_number_setting({**raw, "logKeep": env.get("AUTOCODER_TRAIN_LOG_KEEP") or raw.get("logKeep")}, "logKeep", 300, int, 10),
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
              f"{rc.attribute_search!r}; using {next(iter(ATTRIBUTE_SEARCHES))}", file=sys.stderr)
        rc.attribute_search = next(iter(ATTRIBUTE_SEARCHES))
    rc.batch_min = max(1, rc.batch_min)
    rc.batch_max = max(rc.batch_min, rc.batch_max)
    rc.batch_start = min(max(rc.batch_start, rc.batch_min), rc.batch_max)
    return rc
