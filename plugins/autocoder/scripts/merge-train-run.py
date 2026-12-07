#!/usr/bin/env python3
"""merge-train-run.py -- run a merge train cycle (library: train_run.py; planning: merge-train.py).

  run     [--size N]     one cycle: lease, preflight, plan up to the adaptive limit, assemble ONE tree,
                         gate it through merge-to-integration.sh, publish and close out, and on a red
                         attribute / re-gate the remaining members / bisect (see train_run.py)
  status                 the batch limit and its history, the live cycle record, queued tracker writes
  limit   [--set N]      print the adaptive batch limit; --set pins it (clamped to batchMin..batchMax)
  abandon                clear a cycle record without touching the tracker or any branch
  stop-gate [--reason R] stop the running train gate on purpose (#523): write the stop marker, then end the
                         gate's process group. The cycle judges the gate `abandoned`: nobody blamed or returned,
                         nothing bisected or re-gated, the batch limit unchanged. Exit 1 when no gate runs.
  daemon  [--interval S] [--once] [--max-ticks N]
                         launch a cycle whenever the queue has a launchable item and no train holds the
                         lease; otherwise poll every S seconds (60). Holds, the lane and launched tips are
                         the queue's own rules. `daemon --stop` ends a running daemon at its next tick (a
                         running cycle finishes first) and, while a cycle is in flight, WAITS for it (#558):
                         a progress line names the gate and its running time, and it returns once the daemon
                         has exited (exit 1 if it is still running after --timeout S, 14400). With no cycle in
                         flight it returns at once. `--stop --now` returns at once whatever is running.
                         `--pause REASON` / `--resume` hold and release every launch; `--status` says what it
                         is doing. One daemon per state dir. SIGTERM or SIGINT ends a daemon without ending
                         its live gate: the gate runs on and records its own verdict (train_run.py, Daemon); the
                         next daemon re-attaches to it, follows it to its verdict and closes its cycle out (#559).

Common: --repo DIR (default: the current directory), --config FILE (default: the main worktree's
.autocoder.json, key `train`). Keys: see train_run_config.py and scripts/README-merge-train-run.md.
Exit: 0 cycle ran (or nothing to train); 1 refused (lease held, preflight failed); 2 planner or scratch
fault (nobody blamed); 3 environment error. daemon: 0 stopped, 1 another daemon holds the lock.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import train_run as R  # noqa: E402


def daemon_status(state):
    """`live (pid N since TS)` or `not running`, the pause reason when paused, and the last tick's verdict."""
    holder = R.Daemon.holder(state)
    parts = [f"live ({holder})" if holder else "not running"]
    pause = state.dir / "daemon.pause"
    if pause.exists():
        parts.append("paused: " + (pause.read_text(errors="replace").strip() or "no reason given"))
    if (state.dir / "daemon.stop").exists():
        parts.append("stop requested")
    last = R._read_json(state.dir / "daemon.json", {})
    if last:
        parts.append(f"last tick {last.get('ts')} {last.get('verdict')}" + (f" ({last['note']})" if last.get("note") else "")
                     + (" launchable " + " ".join(f"#{i}" for i in last["launchable"]) if last.get("launchable") else ""))
    return "; ".join(parts)


def stop_daemon(state, now=False, timeout=14400, every=60, sleep=None, out=print):
    """#558: request the stop, then wait while the daemon is still in a cycle, so a stop never costs a live gate's
    verdict. Returns 0 once the daemon has exited (or at once when no cycle is in flight, or with --now), 1 when
    it is still running after `timeout` seconds (the stop stays requested)."""
    import time
    sleep = sleep or time.sleep
    (state.dir / "daemon.stop").write_text(f"stop requested {R.now_iso()}\n")
    holder = R.Daemon.holder(state)
    gate = R.live_gate(state)
    if now:
        out("stop requested: " + daemon_status(state))
        if gate:
            out(f"warning: --now does not wait for the live {R.describe_gate(gate)}; if the daemon is killed or "
                f"restarted before that gate ends, the train loses its verdict")
        return 0
    # in a cycle: a gate runs, a record exists, or the train lease is held (preflight and planning write no record yet)
    if not holder or not (gate or state.cycle() or not R.lease_free(state)):
        out("stop requested: " + daemon_status(state))
        return 0
    out(f"stop requested; the daemon ({holder}) ends after its cycle. Waiting for it (at most {timeout}s; "
        f"--now does not wait)")
    t0 = time.time()
    next_line = t0
    while R.Daemon.holder(state):
        waited = int(time.time() - t0)
        if waited >= timeout:
            out(f"the daemon is still running after {waited}s; the stop stays requested: " + daemon_status(state))
            return 1
        if time.time() >= next_line:
            gate = R.live_gate(state)
            what = f"waiting for the verdict of the {R.describe_gate(gate)}" if gate else "the cycle is between gates or closing out"
            out(f"{R.now_iso()} waited {waited // 60}m{waited % 60:02d}s: {what}")
            next_line = time.time() + every
        sleep(min(1.0, max(0.05, every / 10)))
    out("the daemon has exited: " + daemon_status(state))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--config")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--size", type=int)
    sub.add_parser("status")
    lim = sub.add_parser("limit")
    lim.add_argument("--set", type=int, dest="set_to")
    sub.add_parser("abandon")
    sg = sub.add_parser("stop-gate")
    sg.add_argument("--reason", default="", help="why the gate is stopped; the cycle's log and report name it")
    d = sub.add_parser("daemon")
    d.add_argument("--interval", type=int, default=60, help="seconds between ticks when nothing is launchable (60)")
    d.add_argument("--once", action="store_true", help="one tick, then exit (tests, cron)")
    d.add_argument("--max-ticks", type=int, default=0)
    d.add_argument("--stop", action="store_true",
                   help="end the running daemon at its next tick; waits while it is in a cycle (a live gate's verdict)")
    d.add_argument("--now", action="store_true", help="with --stop: return at once, without waiting for a live gate")
    d.add_argument("--timeout", type=int, default=14400, help="with --stop: the most seconds to wait (14400)")
    d.add_argument("--progress-every", type=int, default=60, help="with --stop: seconds between progress lines (60)")
    d.add_argument("--pause", metavar="REASON", help="hold every launch until --resume")
    d.add_argument("--resume", action="store_true", help="release a --pause")
    d.add_argument("--status", action="store_true")
    a = ap.parse_args(argv)
    rc = R.load_run_config(a.repo, a.config)
    state = R.State(rc)
    if a.cmd == "run":
        code, _ = R.Cycle(rc).run(a.size)
        return code
    if a.cmd == "status":
        b = state.batch()
        print(f"batch limit {b['limit']} (start {rc.batch_start}, floor {rc.batch_min}, ceiling {rc.batch_max})")
        for h in b["history"][-8:]:
            print(f"  {h['ts']} size {h['size']} {h['verdict']} limit {h['limit']} -> {h['limit_after']}")
        c = state.cycle()
        print("live cycle: " + (json.dumps({k: c[k] for k in ("started", "limit", "trainBranches") if k in c}) if c else "none"))
        for m in c.get("members", []):
            print(f"  #{m['issue']} {m['branch']} {m['tip'][:10]} {m['status']}")
        print(f"queued tracker writes: {len(state.pending())}")
        print("daemon: " + daemon_status(state))
        return 0
    if a.cmd == "daemon":
        if a.status:
            print(daemon_status(state))
            return 0
        if a.stop:
            return stop_daemon(state, now=a.now, timeout=a.timeout, every=a.progress_every,
                               out=lambda m: print(m, flush=True))
        if a.now:
            ap.error("--now goes with --stop")
        if a.pause is not None:
            (state.dir / "daemon.pause").write_text(a.pause.strip() + "\n")
            print("paused: " + daemon_status(state))
            return 0
        if a.resume:
            (state.dir / "daemon.pause").unlink(missing_ok=True)
            print("resumed: " + daemon_status(state))
            return 0
        return R.Daemon(rc, interval=a.interval, once=a.once, max_ticks=a.max_ticks).loop()
    if a.cmd == "stop-gate":
        code, msg = R.stop_gate(state, a.reason)
        print(msg)
        return code
    if a.cmd == "limit":
        if a.set_to:
            b = state.batch()
            b["limit"] = min(max(a.set_to, rc.batch_min), rc.batch_max)
            R._write_json(state.dir / "batch.json", b)
        print(state.limit())
        return 0
    undecided = [m for m in state.cycle().get("members", []) if m.get("status") in ("planned", "assembled", "gating")]
    cleared = state.unlaunch(undecided)   # #450: never gated, so never left `awaiting its gate`
    state.clear_cycle()
    if cleared:
        print(f"cleared {cleared} launched marker(s) of " + " ".join(f"#{m['issue']}" for m in undecided))
    print("cycle record cleared; a train branch on the remote, if any, is left for you to delete")
    return 0


if __name__ == "__main__":
    sys.exit(main())
