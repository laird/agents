"""Every pytest test starts from an environment with no live orchestration state (#520).

A test that runs a real orchestration script (gate runner, merge job, sentinel,
merge train) passes it the test process's own environment unless it builds one
from scratch, and most tests build theirs as ``{**os.environ, ...}``. Run from a
worker's or a merge job's shell, that environment names the live merge state
root (AUTOCODER_TMP), the live job's ledger, train and stage files, and the
developer's herdr session. The script then acts on the live job's state, and an
exit trap that removes "its" tree or ends "its" processes destroys the live job.
Seen three times on a consumer project.

tests/lib/private-event-logs.sh does this for the shell tests. Here:

* At startup (pytest_configure, so collection, module-scoped fixtures and
  in-process imports are covered too) every AUTOCODER_* and MERGE_* variable is
  dropped except the few in KEEP, which configure the test runner itself and
  name no state. So are git's repository variables (GIT_DIR and friends, #257)
  and the herdr session (#461); HERDR_SOCKET_PATH points at a path nobody
  listens on. AUTOCODER_TMP, XDG_STATE_HOME, the reboot state dir and every
  event log then point into a private session directory.
* Each test (the autouse fixture below) drops anything an earlier test leaked
  into os.environ and gets its own fresh AUTOCODER_TMP, XDG_STATE_HOME, reboot
  state dir and event logs, via monkeypatch, so the changes are undone after it.

A test that needs one of these variables sets it on top (monkeypatch.setenv, or
its own ``env=``). tests/test_conftest_env.py checks all of this.
"""
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest

# Runner configuration (run-shell-suite.sh, CI): they name no state, and the suite's
# summary depends on them.
KEEP = frozenset({"AUTOCODER_PYTEST", "AUTOCODER_REQUIRE_PYTEST", "AUTOCODER_SPOT_CHECK_RATE"})

# Event logs and ledgers the scripts append to (as in tests/lib/private-event-logs.sh).
EVENT_FILES = ("AUTOCODER_ISSUE_EVENTS", "AUTOCODER_MERGE_EVENTS", "AUTOCODER_LANDING_TIMINGS",
               "AUTOCODER_TRACES", "AUTOCODER_TICKS", "AUTOCODER_EVAL_RESULTS",
               "AUTOCODER_EVAL_DECISIONS", "AUTOCODER_HARNESS_TRACK")
STATE_DIRS = ("AUTOCODER_TMP", "XDG_STATE_HOME", "AUTOCODER_REBOOT_STATE_DIR", "AUTOCODER_EVAL_CASES")

HERDR_VARS = ("HERDR_ENV", "HERDR_PANE_ID", "HERDR_TAB_ID", "HERDR_WORKSPACE_ID", "HERDR_BIN_PATH")
_GIT_FALLBACK = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
                 "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_PREFIX",
                 "GIT_NAMESPACE", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
                 "GIT_GRAFT_FILE", "GIT_IMPLICIT_WORK_TREE", "GIT_INTERNAL_SUPER_PREFIX",
                 "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE")


def _git_local_env_vars():
    try:
        out = subprocess.run(["git", "rev-parse", "--local-env-vars"], capture_output=True,
                             text=True, timeout=10).stdout.split()
    except (OSError, subprocess.SubprocessError):
        out = []
    return tuple(sorted(set(out) | set(_GIT_FALLBACK)))


GIT_VARS = _git_local_env_vars()


def live_state_vars(environ=None):
    """The names to drop from ``environ``: every AUTOCODER_*/MERGE_* not in KEEP, git's
    repository variables and the herdr session."""
    environ = os.environ if environ is None else environ
    return sorted(k for k in environ
                  if (k.startswith(("AUTOCODER_", "MERGE_")) and k not in KEEP)
                  or k in GIT_VARS or k in HERDR_VARS)


def _private_env(root: Path):
    """Fresh private paths under ``root`` for every state variable."""
    root.mkdir(parents=True, exist_ok=True)
    env = {}
    for name in STATE_DIRS:
        d = root / name.lower()
        d.mkdir(mode=0o700, exist_ok=True)
        env[name] = str(d)
    for name in EVENT_FILES:
        env[name] = str(root / f"{name.lower()}.jsonl")
    herdr = root / "no-herdr"
    herdr.mkdir(exist_ok=True)
    env["HERDR_SOCKET_PATH"] = str(herdr / "herdr.sock")
    return env


def _scrub(mp: pytest.MonkeyPatch, root: Path):
    for name in live_state_vars():
        mp.delenv(name, raising=False)
    for name, value in _private_env(root).items():
        mp.setenv(name, value)


def pytest_configure(config):
    # Before collection: a module that spawns a script or reads the environment at import
    # time, and every module- or session-scoped fixture, sees the scrubbed environment.
    mp = pytest.MonkeyPatch()
    root = Path(tempfile.mkdtemp(prefix="pytest-autocoder-env."))
    _scrub(mp, root)
    config._autocoder_env = (mp, root)


def pytest_unconfigure(config):
    mp, root = getattr(config, "_autocoder_env", (None, None))
    if mp is not None:
        mp.undo()
    if root is not None:
        shutil.rmtree(root, ignore_errors=True)


@pytest.fixture(autouse=True)
def _private_autocoder_env(monkeypatch, tmp_path_factory):
    """Each test: no live state variables, and its own AUTOCODER_TMP, state dir and logs."""
    _scrub(monkeypatch, tmp_path_factory.mktemp("autocoder-env"))
