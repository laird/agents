"""train_run_core.py -- the merge train runner's shared state and plumbing: the state dir (State), the lease, the live gate's pid, signals, JSON io.

Part of train_run.py (see its docstring for the whole runner and README-merge-train-run.md for adding a feature)."""

from __future__ import annotations

import fcntl
import json
import os
import re
import signal
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

import train_lib as T


SCRIPTS = T.SCRIPTS
LANDED_RE = re.compile(r"✅ Issue #\d+ merged into ")
ERROR_LINE_RE = re.compile(r"^(::error::|❌)")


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
RED_BASE_RE = re.compile(r"^merge-to-integration: RED-BASE -- .*$", re.M)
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


class FaultError(Exception):
    """The train's own machinery failed (scratch, toolchain, regeneration, push): no member is to blame."""


def lease_free(state: State) -> bool:
    """True when no train holds the state dir's lease right now (a probe: taken and released at once)."""
    lease = Lease(state)
    ok, _ = lease.acquire()
    if ok:
        lease.release()
    return ok
