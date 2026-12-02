"""tests/conftest.py keeps a live orchestrator's environment away from spawned scripts (#520).

A test that spawns merge-launch.sh, a gate or the sentinel with the test process's own
environment used to inherit the live merge state root (AUTOCODER_TMP) and the live job's
context from the shell that ran pytest, and act on the live job's state.
"""
import os
import shutil
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "plugins" / "autocoder" / "scripts"
CONFTEST = ROOT / "tests" / "conftest.py"

# What a live worker or merge job exports, as seen by a test run from its shell.
LIVE = {
    "AUTOCODER_LANDING_REPO": "live-repo",
    "AUTOCODER_STAGE_TIMINGS_FILE": "/nonexistent/live-stage-timings",
    "AUTOCODER_TRAIN_SCRATCH": "/nonexistent/live-train-scratch",
    "AUTOCODER_SENTINEL_STATE_DIR": "/nonexistent/live-sentinel",
    "MERGE_QUEUE_DIR": "/nonexistent/live-queue",
    "MERGE_QUEUE_LOCK": "/nonexistent/live-queue.lock",
    "GIT_DIR": "/nonexistent/live.git",
    "HERDR_ENV": "1",
    "HERDR_PANE_ID": "live-pane",
}

INNER_TEST = textwrap.dedent('''
    import os, subprocess
    from pathlib import Path

    LIVE_TMP = os.environ.get("OUTER_LIVE_TMP")


    def test_spawned_script_sees_only_private_state(tmp_path):
        env = {**os.environ}   # the pattern most tests use: the test process's own environment
        script = (
            'source "$1/repo-id-fns.sh"\\n'
            'root=$(autocoder_tmp_root) || exit 9\\n'
            'echo destroyed > "$root/live-merge.pid"\\n'
            'rm -f "$root/live-merge.run.sh"\\n'
            'env | grep -E "^(AUTOCODER|MERGE|GIT_DIR|HERDR)" | sort\\n'
            'echo "ROOT=$root"\\n')
        r = subprocess.run(["bash", "-c", script, "_", os.environ["OUTER_SCRIPTS"]],
                           capture_output=True, text=True, env=env)
        assert r.returncode == 0, r.stderr
        out = r.stdout
        root = [l for l in out.splitlines() if l.startswith("ROOT=")][0][5:]
        assert root != LIVE_TMP and not root.startswith(LIVE_TMP + "/"), out
        for name in %(live)r:
            assert name + "=" not in out, out
        assert "AUTOCODER_PYTEST=keep-me" in out, out
        Path(os.environ["OUTER_REPORT"]).write_text(out)
''')


def test_each_test_gets_a_private_autocoder_tmp(tmp_path_factory):
    tmp = Path(os.environ["AUTOCODER_TMP"])
    assert tmp.is_dir() and not any(tmp.iterdir())
    base = tmp_path_factory.getbasetemp()
    for name in ("AUTOCODER_TMP", "XDG_STATE_HOME", "AUTOCODER_REBOOT_STATE_DIR", "AUTOCODER_EVAL_CASES",
                 "AUTOCODER_ISSUE_EVENTS", "AUTOCODER_MERGE_EVENTS", "AUTOCODER_LANDING_TIMINGS"):
        assert Path(os.environ[name]).is_relative_to(base), (name, os.environ[name])


def test_no_live_state_variable_survives():
    import conftest
    # Only the private paths the fixture itself set are left.
    assert set(conftest.live_state_vars()) <= set(conftest.STATE_DIRS) | set(conftest.EVENT_FILES)
    for name in LIVE:
        assert name not in os.environ, name
    assert "AUTOCODER_MERGE_ATTEMPT" not in os.environ


def test_live_state_vars_keeps_runner_config():
    import conftest
    env = {**LIVE, "AUTOCODER_PYTEST": "x", "AUTOCODER_REQUIRE_PYTEST": "1",
           "AUTOCODER_SPOT_CHECK_RATE": "0", "AUTOCODER_TMP": "/live", "PATH": "/bin", "HOME": "/h"}
    assert conftest.live_state_vars(env) == sorted([*LIVE, "AUTOCODER_TMP"])


def test_a_pytest_run_under_a_live_shell_leaves_its_merge_state_alone(tmp_path):
    """The acceptance case: pytest started from a shell whose AUTOCODER_TMP is a populated
    live merge root. A test that spawns a script with its own os.environ must not reach it."""
    live = tmp_path / "live-merge-root"
    live.mkdir(mode=0o700)
    (live / "live-merge.pid").write_text("12345\n")
    (live / "live-merge.run.sh").write_text("#!/bin/bash\necho live\n")
    (live / "live-merge.log").write_text("gate running\n")
    before = {p.name: p.read_text() for p in live.iterdir()}

    inner = tmp_path / "inner"
    inner.mkdir()
    shutil.copy(CONFTEST, inner / "conftest.py")
    (inner / "test_inner.py").write_text(INNER_TEST % {"live": list(LIVE)})
    report = tmp_path / "report.txt"

    env = {**os.environ, **LIVE, "AUTOCODER_TMP": str(live), "AUTOCODER_PYTEST": "keep-me",
           "OUTER_LIVE_TMP": str(live), "OUTER_SCRIPTS": str(SCRIPTS), "OUTER_REPORT": str(report),
           "PYTHONDONTWRITEBYTECODE": "1"}
    r = subprocess.run([sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider",
                        "--rootdir", str(inner), str(inner)],
                       capture_output=True, text=True, env=env, cwd=inner)
    assert r.returncode == 0, r.stdout + r.stderr
    assert report.exists(), r.stdout
    assert {p.name: p.read_text() for p in live.iterdir()} == before
