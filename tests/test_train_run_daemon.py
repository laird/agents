"""merge train runner tests (train_run_daemon.py): the daemon: tick command, launches, stop and restart around a live gate.

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

import pytest

from train_run_fx import _batch_rows, _reattach_fixture, CLI, fx, R, sh  # noqa: F401 - `fx` is the fixture


def test_the_daemon_runs_the_project_tick_command_at_most_once_per_interval(fx):
    marker = fx.state / "tick-cmd.log"
    fx.train["tickCmd"] = f"echo ran >> {marker}"
    fx.train["tickCmdEverySeconds"] = 3600
    fx.write_config()
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=1, max_ticks=3, sleep=lambda s: None)
    assert d.loop() == 0
    assert marker.read_text().splitlines() == ["ran"]              # three ticks, one run inside the interval
    fx.train["tickCmdEverySeconds"] = 0
    fx.write_config()
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=1, max_ticks=2, sleep=lambda s: None)
    assert d.loop() == 0
    assert marker.read_text().splitlines() == ["ran", "ran", "ran"]   # every tick when the interval is 0


def test_a_failing_or_slow_tick_command_never_ends_the_tick(fx):
    logged = []
    fx.train["tickCmd"] = "echo boom >&2; exit 7"
    fx.train["tickCmdEverySeconds"] = 0
    fx.write_config()
    d = R.Daemon(fx.rc(), log=logged.append, interval=1, max_ticks=1, sleep=lambda s: None)
    assert d.loop() == 0
    assert any("tick command exited 7" in m and "boom" in m for m in logged)
    assert json.loads((fx.rc().cfg.state_dir / "daemon.json").read_text())["verdict"] == "idle"
    fx.train["tickCmd"] = "sleep 5"
    fx.train["tickCmdTimeoutSeconds"] = 1
    fx.write_config()
    logged.clear()
    d = R.Daemon(fx.rc(), log=logged.append, interval=1, max_ticks=1, sleep=lambda s: None)
    assert d.loop() == 0
    assert any("tick command killed after 1s" in m for m in logged)


# ── the daemon: the train launches itself ───────────────────────────────────────────────
def _timings(fx):
    p = fx.state / "timings.log"
    return p.read_text().splitlines() if p.exists() else []


def test_a_cycle_writes_a_launched_row_per_member_when_it_takes_them(fx):
    issues = fx.members(2)
    code, _ = fx.run()
    assert code == 0
    launched = [ln for ln in _timings(fx) if "--event launched" in ln]
    assert sorted(int(ln.split("--issue ")[1].split()[0]) for ln in launched) == sorted(issues)
    assert all(fx.on_master(i) for i in range(2))


def test_the_daemon_launches_a_cycle_when_the_queue_has_a_launchable_item(fx):
    fx.members(2)
    slept = []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=7, once=True, sleep=slept.append)
    assert d.loop() == 0
    assert all(fx.on_master(i) for i in range(2))
    assert len(fx.gates()) == 1
    assert [ln for ln in _timings(fx) if "--event launched" in ln]
    rec = json.loads((fx.rc().cfg.state_dir / "daemon.json").read_text())
    assert rec["verdict"] == "cycle:0" and rec["note"] == "planned"
    assert slept == []   # --once: no sleep after the tick


def test_the_daemon_sleeps_after_a_cycle_that_ended_infrastructure(fx):
    # #450 review: the requeued members are unlaunched, so following the cycle at once would re-gate the same
    # set back to back while the runner's fault lasts; it sleeps the interval like an idle tick.
    fx.members(2)
    (fx.state / "infra.script").write_text("infra\ninfra\ninfra\ninfra\n")
    slept = []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=7, max_ticks=2, sleep=slept.append)
    assert d.loop() == 0
    assert slept == [7] and len(fx.gates()) == 4                # two ticks, each a gate and its one re-gate


def test_the_daemon_idles_and_sleeps_when_nothing_is_launchable(fx):
    slept = []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=7, max_ticks=2, sleep=slept.append)
    assert d.loop() == 0
    assert fx.gates() == []
    assert slept == [7]   # a sleep between the two ticks, none after the last
    ticks = [json.loads(line) for line in (d.state.dir / "daemon-ticks.jsonl").read_text().splitlines()]
    assert [(tick["verdict"], tick["note"], tick["interval"]) for tick in ticks] == [("idle", "", 7)] * 2
    assert json.loads((fx.rc().cfg.state_dir / "daemon.json").read_text())["verdict"] == "idle"


def test_the_daemon_waits_while_a_train_holds_the_lease(fx):
    fx.members(1)
    held = R.Lease(R.State(fx.rc()))
    ok, _ = held.acquire()
    assert ok
    try:
        d = R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True)
        assert d.tick() == "train-live"
    finally:
        held.release()
    assert fx.gates() == []
    assert not fx.on_master(0)
    # the lease released, the next tick launches
    assert R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True).tick() == "cycle:0:planned"
    assert fx.on_master(0)


def test_a_pause_file_holds_every_launch_and_says_why_once(fx):
    fx.members(1)
    rc = fx.rc()
    (rc.cfg.state_dir).mkdir(parents=True, exist_ok=True)
    (rc.cfg.state_dir / "daemon.pause").write_text("gate host is being rebooted\n")
    said = []
    d = R.Daemon(rc, log=said.append, interval=0)
    assert d.tick() == "paused"
    assert d.tick() == "paused"
    assert sum("paused (gate host is being rebooted)" in m for m in said) == 1
    assert fx.gates() == []
    (rc.cfg.state_dir / "daemon.pause").unlink()
    assert d.tick() == "cycle:0:planned"
    assert fx.on_master(0)


def test_a_stop_file_ends_the_loop_at_the_next_tick_and_is_consumed(fx):
    fx.members(1)
    rc = fx.rc()
    rc.cfg.state_dir.mkdir(parents=True, exist_ok=True)
    (rc.cfg.state_dir / "daemon.stop").write_text("x\n")
    d = R.Daemon(rc, log=lambda m: None, interval=0)
    assert d.loop() == 0
    assert not (rc.cfg.state_dir / "daemon.stop").exists()
    assert fx.gates() == []   # stopped before launching


def test_a_second_daemon_is_refused_while_the_lock_is_held(fx):
    rc = fx.rc()
    first = R.Daemon(rc, log=lambda m: None)
    ok, _ = first.acquire()
    assert ok
    try:
        said = []
        assert R.Daemon(rc, log=said.append, interval=0, once=True).loop() == 1
        assert any("a daemon already runs" in m and f"pid {os.getpid()}" in m for m in said)
        assert R.Daemon.holder(R.State(rc)).startswith(f"pid {os.getpid()}")
    finally:
        first.release()
    assert R.Daemon.holder(R.State(rc)) == ""


def test_a_cycle_that_planned_nothing_sleeps_before_the_next_tick(fx):
    """Launchable items the planner skips must not spin the daemon: one preflight per interval."""
    fx.members(1)
    slept = []

    class Nothing:
        record = {}

        def run(self, size=None, launchable=None):
            return 0, []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=9, max_ticks=2, sleep=slept.append, cycle=Nothing)
    assert d.loop() == 0
    assert slept == [9]
    assert json.loads((fx.rc().cfg.state_dir / "daemon.json").read_text())["note"] == "nothing planned"


def test_the_daemon_tells_the_ready_age_of_what_it_launches(fx):
    fx.members(1)
    said = []
    assert R.Daemon(fx.rc(), log=said.append, interval=0, once=True).loop() == 0
    assert any(re.search(r"1 launchable item\(s\): #\d+ \(READY \d+m ago\); launching a cycle", m) for m in said)


def test_the_daemon_survives_a_tick_that_raises_and_ticks_again(fx):
    """A tracker call that times out inside the cycle (a GitHub API i/o timeout in plan_queue) raised through
    tick() and ended the daemon; nothing launched trains until a person noticed. The loop now logs the failure,
    records it as `tick-failed`, sleeps the interval and ticks again."""
    fx.members(1)
    said, slept, runs = [], [], []

    class Boom:
        def __init__(self, *a, **k):
            pass

        def run(self, size=None, launchable=None):
            runs.append(1)
            raise RuntimeError("tracker call `issue_list --state working` exited 3: Post https://api/graphql: i/o timeout")

    d = R.Daemon(fx.rc(), log=said.append, interval=5, max_ticks=2, sleep=slept.append, cycle=Boom)
    assert d.loop() == 0                                             # two ticks, both raising, no traceback out of loop()
    assert len(runs) == 2 and slept == [5]                           # it slept the interval between them, not after the last
    assert sum("tick failed (RuntimeError" in m and "the daemon stays up" in m for m in said) == 2
    rec = json.loads(d.record_path.read_text())
    assert rec["verdict"] == "tick-failed" and rec["note"] == "RuntimeError"


def test_the_cli_runs_a_daemon_tick_and_reports_pauses_stops_and_status(fx):
    fx.members(1)
    cwd = fx.work
    r = sh(sys.executable, str(CLI), "daemon", "--pause", "maintenance", cwd=cwd)
    assert "paused: maintenance" in r.stdout
    r = sh(sys.executable, str(CLI), "daemon", "--once", "--interval", "0", cwd=cwd)
    assert fx.gates() == []
    r = sh(sys.executable, str(CLI), "daemon", "--status", cwd=cwd)
    assert "not running" in r.stdout and "paused: maintenance" in r.stdout and "last tick" in r.stdout and "paused" in r.stdout
    r = sh(sys.executable, str(CLI), "daemon", "--resume", cwd=cwd)
    assert "resumed" in r.stdout
    r = sh(sys.executable, str(CLI), "daemon", "--once", "--interval", "0", cwd=cwd)
    assert r.returncode == 0 and fx.on_master(0)
    r = sh(sys.executable, str(CLI), "daemon", "--stop", cwd=cwd)
    assert "stop requested" in r.stdout
    r = sh(sys.executable, str(CLI), "status", cwd=cwd)
    assert "daemon: not running; stop requested; last tick" in r.stdout


# ── #558: a daemon stop or restart never costs a live gate its verdict ─────────────────
SLOW_GATE = """#!/bin/bash
# the fixture gate, held until $FX_STATE/release exists: a gate in flight that a test can stop the daemon under
touch "$FX_STATE/gating"
while [ ! -e "$FX_STATE/release" ]; do sleep 0.1; done
exec bash "$(dirname "$0")/gate.sh" "$@"
"""


def _wait_for(pred, timeout=60, what="condition"):
    import time as _t
    deadline = _t.time() + timeout
    while _t.time() < deadline:
        if pred():
            return
        _t.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}")


def _slow_daemon(fx):
    """A daemon (the CLI, its own process) whose first cycle is gating one member under the held gate."""
    (fx.root / "slow-gate.sh").write_text(SLOW_GATE)
    fx.train["gate"] = f"bash {fx.root / 'slow-gate.sh'} {{train}} {{sha}}"
    fx.write_config()
    issue = fx.member(0)
    state = R.State(fx.rc())
    log = open(fx.root / "daemon.out", "w")
    d = subprocess.Popen([sys.executable, str(CLI), "daemon", "--interval", "0"], cwd=fx.work, stdout=log, stderr=subprocess.STDOUT)
    _wait_for(lambda: (fx.state / "gating").exists() and (state.dir / R.GATE_PID).exists() and state.cycle().get("gate"),
              what="the daemon's gate to start")
    return d, state, issue


def _wait_gone(pid, timeout=60):
    def gone():
        try:
            os.killpg(pid, 0)
            return False
        except ProcessLookupError:
            return True
    _wait_for(gone, timeout, f"gate group {pid} to end")


@pytest.mark.parametrize("signame", ["SIGTERM", "SIGINT"])
def test_sigterm_to_the_daemon_mid_gate_leaves_the_gate_running_and_writes_no_aborted_row(fx, signame):
    # a SIGINT used to take the gate's group down with the waiter (killpg 9): the verdict was lost and the row aborted
    import signal as _sig
    sig = getattr(_sig, signame)
    d, state, issue = _slow_daemon(fx)
    try:
        gate = state.cycle()["gate"]
        assert gate["members"] == [str(issue)] and gate["train"] and gate["log"] and gate["pidfile"] == str(state.dir / R.GATE_PID)
        d.send_signal(sig)
        assert d.wait(30) == 128 + sig
        out = (fx.root / "daemon.out").read_text()
        assert f"{signame}: stopped following the gate and left it running" in out and "the gate runs on" in out
        os.killpg(gate["pid"], 0)                                     # the gate's process group is still alive
        rec = state.cycle()
        assert rec["gate"]["followerStopped"]["signal"] == signame  # the record names the gate a new daemon must find
        assert (state.dir / R.GATE_PID).exists() and R.live_gate(state)["pid"] == gate["pid"]
        assert _batch_rows(fx) == []                                  # no batch row at all, so never `aborted`
        assert json.loads((state.dir / "daemon.json").read_text())["verdict"] == "signalled"
        # #559: a new daemon re-attaches to the live gate: it plans nothing, launches no second gate, follows the gate
        # to its verdict and closes the cycle out once
        log2 = open(fx.root / "daemon2.out", "w")
        d2 = subprocess.Popen([sys.executable, str(CLI), "daemon", "--once", "--interval", "0"], cwd=fx.work, stdout=log2, stderr=subprocess.STDOUT)
        try:
            _wait_for(lambda: "re-attaching to the gate g1" in (fx.root / "daemon2.out").read_text(), what="the new daemon to re-attach")
            assert d2.poll() is None and state.cycle().get("gate") and fx.gates() == []   # following it; nothing gated
            (fx.state / "release").touch()
            assert d2.wait(60) == 0
        finally:
            if d2.poll() is None:
                d2.kill()
        out2 = (fx.root / "daemon2.out").read_text()
        assert not re.search(r"merge-train-daemon: (planned \d|plan: )", out2)    # nothing re-planned
        assert "the re-attached gate's verdict: green" in out2 and fx.on_master(0)
        assert len(fx.gates()) == 1                                    # the one gate, run once
        assert fx.state_of(issue).lower() == "closed" and state.cycle() == {} and R.live_gate(state) is None
        assert not (state.dir / R.GATE_PID).exists()
        rows = _batch_rows(fx)
        assert sum("--verdict green" in r and "--gate-s" in r for r in rows) == 1 and not any("aborted" in r for r in rows)
    finally:
        (fx.state / "release").touch()
        if d.poll() is None:
            d.kill()


def test_daemon_stop_waits_for_the_live_gates_verdict_with_progress_and_returns_once_the_daemon_exited(fx):
    d, state, issue = _slow_daemon(fx)
    try:
        stop = subprocess.Popen([sys.executable, str(CLI), "daemon", "--stop", "--progress-every", "1"], cwd=fx.work,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        import time as _t
        _t.sleep(2.5)
        assert stop.poll() is None and d.poll() is None              # still waiting: the gate has no verdict yet
        (fx.state / "release").touch()
        out, _ = stop.communicate(timeout=60)
        assert stop.returncode == 0, out
        # --stop returns once the daemon has released daemon.lock, the last act of its run loop: its work is done.
        # The OS process still has to unwind, so wait for it rather than poll() at once (#626: that raced).
        assert R.Daemon.holder(state) == ""                          # the daemon had ended when --stop returned
        assert d.wait(timeout=30) == 0                               # ...and its process exits cleanly
        assert "waiting for the verdict of the gate g1" in out and f"#{issue}" in out and "running " in out
        assert "the daemon has exited" in out
        assert any("--verdict green" in r for r in _batch_rows(fx)) and fx.state_of(issue).lower() == "closed"
        assert not (state.dir / "daemon.stop").exists() and state.cycle() == {}
    finally:
        (fx.state / "release").touch()
        if d.poll() is None:
            d.kill()


def _fake_live_gate(state):
    """A cycle record naming a live gate (a sleeping process group) and a daemon lock held by this process."""
    p = subprocess.Popen(["sleep", "60"], start_new_session=True)
    state.dir.mkdir(parents=True, exist_ok=True)
    (state.dir / R.GATE_PID).write_text(f"{p.pid} {R._proc_start(p.pid)}\n")
    state.save_cycle({"started": R.now_iso(), "members": [{"issue": "7", "branch": "feature/m7", "tip": "0" * 40, "status": "gating"}],
                      "gate": {"pid": p.pid, "start": R._proc_start(p.pid), "pidfile": str(state.dir / R.GATE_PID), "log": "/x/g1.log",
                               "train": "train/abc", "sha": "1" * 40, "tag": "g1", "startedAt": R.now_iso(), "members": ["7"]}})
    return p


def test_daemon_stop_returns_at_once_with_no_cycle_and_now_warns_that_a_live_gate_s_verdict_will_be_lost(fx):
    rc = fx.rc()
    state = R.State(rc)
    r = sh(sys.executable, str(CLI), "daemon", "--stop", cwd=fx.work)   # no daemon at all
    assert r.stdout.startswith("stop requested: ") and len(r.stdout.splitlines()) == 1   # returned at once, no wait
    holder = R.Daemon(rc, log=lambda m: None)
    assert holder.acquire()[0]
    p = None
    try:
        r = sh(sys.executable, str(CLI), "daemon", "--stop", "--timeout", "30", cwd=fx.work)   # a daemon, no cycle in flight
        assert r.returncode == 0 and r.stdout.startswith("stop requested: ") and len(r.stdout.splitlines()) == 1
        p = _fake_live_gate(state)
        r = sh(sys.executable, str(CLI), "daemon", "--stop", "--now", cwd=fx.work)
        assert r.returncode == 0 and "--now does not wait for the live gate g1 of train/abc (#7)" in r.stdout
        assert "loses its verdict" in r.stdout and p.poll() is None
        # without --now it waits, names the gate, and gives up at the bound with the stop still requested
        r = sh(sys.executable, str(CLI), "daemon", "--stop", "--timeout", "2", "--progress-every", "1", cwd=fx.work, check=False)
        assert r.returncode == 1, r.stdout
        assert "waiting for the verdict of the gate g1 of train/abc (#7)" in r.stdout and "still running after" in r.stdout
        assert (state.dir / "daemon.stop").exists() and p.poll() is None
    finally:
        holder.release()
        if p is not None and p.poll() is None:
            p.kill()


def test_a_stop_during_the_gate_launch_is_held_until_the_record_names_the_gate():
    # #558 review: a signal between Popen and the record write must not leave a gate that nothing names
    import signal as _sig
    R._SIGNALS.update(defer=1, pending=None)
    try:
        R._on_stop_signal(_sig.SIGTERM, None)                         # deferred: noted, not raised
        assert R._SIGNALS["pending"] == _sig.SIGTERM
        R._raise_pending_stop()                                       # still deferred: nothing yet
        R._SIGNALS["defer"] = 0
        with pytest.raises(R.FollowerStopped) as e:
            R._raise_pending_stop()
        assert e.value.name == "SIGTERM" and R._SIGNALS["pending"] is None
        with pytest.raises(R.FollowerStopped):
            R._on_stop_signal(_sig.SIGINT, None)                      # not deferred: raised at once
    finally:
        R._SIGNALS.update(defer=0, pending=None)


def test_a_live_process_group_under_another_start_time_is_not_the_recorded_gate(fx):
    # #558 review: a reused pid (or a stray grandchild's group) must not hold every later cycle off
    state = R.State(fx.rc())
    p = _fake_live_gate(state)
    try:
        assert R.live_gate(state)
        rec = state.cycle()
        rec["gate"]["start"] = "not-its-start-time"
        state.save_cycle(rec)
        (state.dir / R.GATE_PID).write_text(f"{p.pid} not-its-start-time\n")
        assert R.live_gate(state) is None
        logs = []
        R.Cycle(fx.rc(), log=logs.append).reconcile()
        assert state.cycle() == {} and not (state.dir / R.GATE_PID).exists()   # reconciled, the stale pidfile removed
        assert p.poll() is None                                                # and nothing was signalled
    finally:
        p.kill()


def test_a_cycle_re_attaches_to_a_live_red_gate_and_returns_its_member_without_gating_again(fx):
    issue = fx.member(0, bad=True)

    def red(log, proc):
        log.write_text(log.read_text() + "::error::tests: 1 failed\n")
        proc.kill()
    state, cyc, logs, proc = _reattach_fixture(fx, [issue], red)
    assert cyc.run()[0] == 0
    assert any("re-attaching to the gate g1 of train/reattached" in m for m in logs)
    assert not any(m.startswith("planned ") or m.startswith("plan:") for m in logs)   # nothing re-planned
    assert fx.gates() == []                                                            # and no gate launched
    assert any("gate red" in m for m in logs) and any("the re-attached gate's verdict: red" in m for m in logs)
    assert "passed without it" in fx.comments(issue) and fx.state_of(issue) == "OPEN"   # bisected: returned to its owner
    assert state.cycle() == {} and not (state.dir / R.GATE_PID).exists()
    assert sum("--verdict red" in r for r in _batch_rows(fx)) == 1                     # the verdict, recorded once


def test_a_re_attached_gate_that_ends_infra_is_not_re_gated(fx):
    issues = fx.members(2)

    def infra(log, proc):
        log.write_text(log.read_text() + "::error::check-disk-space: INFRASTRUCTURE -- full disk (/tmp)\n")
        proc.kill()
    state, cyc, logs, proc = _reattach_fixture(fx, issues, infra)
    assert cyc.run()[0] == 0
    assert fx.gates() == [] and any("the re-attached gate's verdict: infra" in m for m in logs)
    assert not any("re-gating" in m for m in logs)
    assert any("infrastructure red: the cycle ends" in m for m in logs)
    assert all(fx.state_of(i) == "OPEN" for i in issues) and state.cycle() == {}


def test_a_record_whose_gate_pid_is_dead_is_reconciled_and_planned_as_before(fx):
    issue = fx.member(0)
    state, cyc, logs, proc = _reattach_fixture(fx, [issue], lambda log, p: None)
    proc.kill()
    proc.wait()
    assert R.live_gate(state) is None
    assert cyc.run()[0] == 0
    assert not any("re-attaching" in m for m in logs)
    assert any("reconciling a cycle left by a dead process" in m for m in logs)
    assert len(fx.gates()) == 1 and fx.state_of(issue) == "CLOSED"     # planned and gated afresh, as today


def test_the_daemon_re_attaches_to_a_live_gate_even_with_nothing_launchable(fx):
    state = R.State(fx.rc())
    runs = []

    class Follow:
        record = {}

        def run(self, size=None, launchable=None):
            runs.append(launchable)
            return 0, []
    p = _fake_live_gate(state)
    try:
        said = []
        d = R.Daemon(fx.rc(), log=said.append, interval=0, once=True, cycle=Follow)
        assert d.loop() == 0
        assert runs == [None] and any("re-attaching (gate g1 of train/abc (#7)" in m for m in said)
        assert json.loads((state.dir / "daemon.json").read_text())["note"] == "re-attached"
    finally:
        p.kill()


def test_a_re_attached_gate_whose_log_is_gone_is_abandoned_and_its_cycle_closed(fx):
    issue = fx.member(0)

    def gone(log, proc):
        log.unlink()
        proc.kill()
    state, cyc, logs, proc = _reattach_fixture(fx, [issue], gone)
    assert cyc.run()[0] == 0
    assert fx.gates() == [] and any("the re-attached gate's verdict: abandoned" in m for m in logs)
    assert fx.state_of(issue) == "OPEN" and state.cycle() == {}
    assert sum("--verdict aborted" in r for r in _batch_rows(fx)) == 1
