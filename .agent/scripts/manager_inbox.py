#!/usr/bin/env python3
"""manager_inbox.py: the manager's inbox, and the watch that turns it into wakes (#638, part of #637).

manager-signal.sh (append one signal) and manager-watch.sh (print one line per wake) are the entry points;
README.md beside this file documents them and the `manager` settings.

Files, all beside the inbox (default <git common dir>/autocoder-manager-inbox.jsonl, so every worktree of a
repository shares them):
  <inbox>             one JSON object per line: at, source, subject, kind, detail, worktree
  <inbox>.state       {"offset": bytes already taken in, "pending": {subject: {"kinds": [...], "detail": "..."}}}
  <inbox>.lock        flock held for each append and each state change; never while printing
  <inbox>.watch.lock  flock held for a watch's lifetime; the kernel drops it when the watch dies

Delivery is at least once: a signal moves from the inbox to `pending` in one locked step and leaves `pending`
after its wake is printed. A watch killed between the two repeats that wake; none is lost.
"""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import os
import re
import select
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

SUBJECT_RE = re.compile(r"(issue|pr)-[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z")
KIND_RE = re.compile(r"[a-z][a-z0-9-]{0,39}\Z")
DETAIL_MAX = 200
MAX_BYTES = 1024 * 1024      # an inbox past this is compacted
DEFAULT_WINDOW = 60.0
SOURCE_RETRY = 60.0          # seconds before an event source that failed is started again


def note(msg):
    print(f"manager-inbox: {msg}", file=sys.stderr, flush=True)


def one_line(text):
    """`text` as one printable line: every control, separator and format character becomes a space."""
    return " ".join("".join(c if c.isprintable() else " " for c in str(text)).split())[:DETAIL_MAX]


def _git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else ""


def write_private(path, data):
    """Write a new 0600 file at `path`, never through something already there."""
    path.unlink(missing_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
        f.write(data)


class Settings:
    """The `manager` block of the main checkout's .autocoder.json: one file, so every worktree agrees."""

    def __init__(self):
        common = _git("rev-parse", "--path-format=absolute", "--git-common-dir").strip()
        if not common:
            raise SystemExit("manager-inbox: not inside a git checkout")
        first = _git("worktree", "list", "--porcelain").split("\n", 1)[0]
        main = Path(first[len("worktree "):]) if first.startswith("worktree ") else Path(common).parent
        block = {}
        try:
            block = json.loads((main / ".autocoder.json").read_text()).get("manager") or {}
        except FileNotFoundError:
            pass
        except (OSError, ValueError, AttributeError, RecursionError) as e:
            note(f"cannot read {main / '.autocoder.json'} ({e}); the event watch is off")
        if not isinstance(block, dict):
            note("`manager` in .autocoder.json is not an object; the event watch is off")
            block = {}
        self.block = block
        self.enabled = block.get("eventWatch") is True
        self.inbox = Path(common) / "autocoder-manager-inbox.jsonl"
        if isinstance(block.get("inbox"), str) and block["inbox"]:
            self.inbox = main / os.path.expanduser(block["inbox"])
        self.window = DEFAULT_WINDOW
        window = block.get("wakeWindowSeconds", DEFAULT_WINDOW)
        if isinstance(window, (int, float)) and not isinstance(window, bool) and 0 <= window < float("inf"):
            self.window = float(window)
        else:
            note(f"manager.wakeWindowSeconds must be a number of seconds; using {DEFAULT_WINDOW:g}")


class Inbox:
    def __init__(self, path):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.state_path = self._beside(".state")

    def _beside(self, suffix):
        return self.path.with_name(self.path.name + suffix)

    @contextlib.contextmanager
    def locked(self):
        fd = os.open(self._beside(".lock"), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)

    def hold_watch(self):
        """The fd of the watch lock, or None when another watch holds it."""
        fd = os.open(self._beside(".watch.lock"), os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return None
        return fd

    # ── call these with the lock held ──
    def _state(self):
        try:
            s = json.loads(self.state_path.read_text())
            offset, pending = int(s["offset"]), s["pending"]
            for subject, p in pending.items():
                if not (SUBJECT_RE.match(subject) and p["kinds"] and isinstance(p["kinds"], list)
                        and all(KIND_RE.match(k) for k in p["kinds"])
                        and isinstance(p["detail"], str)):
                    raise ValueError(f"bad pending entry {one_line(subject)}")
        except FileNotFoundError:
            return 0, {}
        except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError) as e:
            note(f"unreadable state ({one_line(e)}); reading the inbox from its start")
            return 0, {}
        size = self.path.stat().st_size if self.path.exists() else 0
        return (offset if 0 <= offset <= size else 0), pending

    def _save(self, offset, pending):
        tmp = self._beside(".state.tmp")
        write_private(tmp, json.dumps({"offset": offset, "pending": pending}).encode())
        os.replace(tmp, self.state_path)

    def _compact(self):
        """Drop what was already taken in; when nobody has been reading, keep the newest half of the limit."""
        offset, pending = self._state()
        data = self.path.read_bytes()[offset:]
        if len(data) > MAX_BYTES // 2:
            data = data[-(MAX_BYTES // 2):]
            data = data[data.find(b"\n") + 1:]
            note("the inbox was full with no watch reading it; the oldest signals were dropped")
        self._save(0, pending)     # first: a crash before the replace repeats signals, it does not skip any
        tmp = self._beside(".tmp")
        write_private(tmp, data)
        os.replace(tmp, self.path)

    # ── these take it ──
    def append(self, entry):
        line = (json.dumps(entry) + "\n").encode()
        with self.locked():
            if self.path.exists() and self.path.stat().st_size > MAX_BYTES:
                self._compact()
            fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
            with os.fdopen(fd, "r+b", buffering=0) as f:
                size = f.seek(0, os.SEEK_END)
                if size:
                    f.seek(size - 1)
                    if f.read(1) != b"\n":      # a writer died mid-line: keep its fragment off this one
                        line = b"\n" + line
                f.write(line)

    def take(self):
        """Move every complete new line into `pending`; returns `pending`."""
        with self.locked():
            offset, pending = self._state()
            try:
                with open(self.path, "rb") as f:
                    f.seek(offset)
                    data = f.read()
            except FileNotFoundError:
                data = b""
            data = data[:data.rfind(b"\n") + 1]
            if not data:
                return pending
            for raw in data.split(b"\n"):
                if not raw.strip():
                    continue
                try:
                    e = json.loads(raw)
                    subject, kind, detail = e["subject"], e["kind"], one_line(e.get("detail") or "")
                    if not (SUBJECT_RE.match(subject) and KIND_RE.match(kind)):
                        raise ValueError("bad subject or kind")
                except (ValueError, KeyError, TypeError, AttributeError, RecursionError) as err:
                    note(f"skipped a malformed line ({one_line(err)})")
                    continue
                p = pending.setdefault(subject, {"kinds": [], "detail": ""})
                if kind not in p["kinds"]:
                    p["kinds"].append(kind)
                p["detail"] = detail or p["detail"]
            self._save(offset + len(data), pending)
            return pending

    def delivered(self, subjects):
        with self.locked():
            offset, pending = self._state()
            for s in subjects:
                pending.pop(s, None)
            self._save(offset, pending)


class Source:
    """manager-pr-events.sh, when the plugin ships it: run beside the watch. Its stdin is a pipe that closes when
    the watch dies, however it dies. Exit 0 means it has nothing to do here; any other exit is retried."""

    def __init__(self, script):
        self.script, self.proc, self.retry_at = script, None, 0.0

    def tend(self, now):
        if self.proc is not None and self.proc.poll() is not None:
            code = self.proc.returncode
            self.stop()
            if code == 0:
                self.script = None
            else:
                note(f"{self.script.name} exited {code}; starting it again in {SOURCE_RETRY:g}s")
                self.retry_at = now + SOURCE_RETRY
        if self.proc is None and self.script and self.script.exists() and now >= self.retry_at:
            self.proc = subprocess.Popen(["bash", str(self.script)], stdin=subprocess.PIPE, stdout=sys.stderr,
                                         start_new_session=True)

    def stop(self):
        if self.proc is None:
            return
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(self.proc.pid, signal.SIGTERM)
        self.proc.stdin.close()
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(self.proc.pid, signal.SIGKILL)
            self.proc.wait()
        self.proc = None


def reader_gone():
    """True when stdout is a pipe nobody reads any more."""
    p = select.poll()
    p.register(sys.stdout.fileno(), 0)
    return any(ev & (select.POLLERR | select.POLLHUP) for _, ev in p.poll(0))


def cmd_signal(argv):
    ap = argparse.ArgumentParser(prog="manager-signal.sh", description="Append one signal to the manager's inbox.",
                                 usage="manager-signal.sh <issue> <kind> [detail]\n"
                                       "       manager-signal.sh --source github --subject pr-<N> <kind> [detail]")
    ap.add_argument("--source", choices=("worker", "github"), default="worker")
    ap.add_argument("--subject", help="issue-<N> or pr-<N>, in place of <issue>")
    # REMAINDER: a detail that starts with a dash is text, not an option.
    ap.add_argument("words", nargs=argparse.REMAINDER, metavar="arg")
    a = ap.parse_args(argv)
    words = list(a.words)
    if "--" in words:     # REMAINDER keeps the usual separator
        words.remove("--")
    if not words:
        ap.error("expected an issue and a kind")
    subject = a.subject if a.subject is not None else "issue-" + words.pop(0).lstrip("#")
    if not 1 <= len(words) <= 2:
        ap.error("expected a kind and at most one detail (quote it)")
    if not SUBJECT_RE.match(subject):
        ap.error(f"bad issue or subject: {one_line(subject)}")
    if not KIND_RE.match(words[0]):
        ap.error(f"bad kind (lower-case letters, digits and dashes): {one_line(words[0])}")
    s = Settings()
    if not s.enabled:
        return 0
    Inbox(s.inbox).append({
        "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "source": a.source, "subject": subject,
        "kind": words[0], "detail": one_line(words[1]) if len(words) > 1 else "",
        "worktree": _git("rev-parse", "--show-toplevel").strip()})
    return 0


def cmd_watch(argv):
    ap = argparse.ArgumentParser(prog="manager-watch.sh", description="Print one MANAGER_WAKE line per wake.")
    ap.add_argument("--poll", type=float, default=1.0, help="seconds between looks at the inbox (default 1)")
    a = ap.parse_args(argv)
    if not 0 < a.poll <= 60:
        ap.error("--poll takes seconds, above 0 and up to 60")
    s = Settings()
    if not s.enabled:
        note("manager.eventWatch is not true in .autocoder.json; nothing to watch")
        return 0
    inbox = Inbox(s.inbox)
    lock = inbox.hold_watch()
    if lock is None:
        note(f"another watch already follows {s.inbox}")
        return 3
    # A stop signal only sets a flag; the loop sees it and shuts down through its own finally (#705). Raising
    # SystemExit from the handler is not safe: when the signal lands while a deallocator runs (Popen.__del__),
    # Python prints the exception as "ignored" and the watch keeps running, holding the lock.
    stopping = []
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda signum, _frame: stopping.append(signum))
    source = Source(Path(__file__).resolve().parent / "manager-pr-events.sh")
    parent, quiet_until = os.getppid(), {}
    note(f"watching {s.inbox} (one wake per subject every {s.window:g}s)")
    try:
        # A watch whose session is gone must not keep the lock from the next manager's.
        while not stopping and os.getppid() == parent and not reader_gone():
            now = time.monotonic()
            source.tend(now)
            quiet_until = {k: t for k, t in quiet_until.items() if t > now}
            due = {k: p for k, p in inbox.take().items() if k not in quiet_until}
            for subject, p in due.items():
                print(f"MANAGER_WAKE {subject} {','.join(p['kinds'])} {one_line(p['detail'])}".rstrip(), flush=True)
                quiet_until[subject] = now + s.window
            if due:
                inbox.delivered(due)
            # Python resumes a sleep after a handled signal (PEP 475), so nap in short steps to stop promptly.
            end = time.monotonic() + a.poll
            while not stopping and time.monotonic() < end:
                time.sleep(min(0.1, max(0.0, end - time.monotonic())))
    except BrokenPipeError:
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())   # no second error at exit
    finally:
        source.stop()
        # Cleanup is done; a late stop signal must not kill the interpreter on its way out (Python puts the
        # default handlers back while it shuts down) and turn a clean stop into a 143.
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
    return 0


def main(argv):
    for stream in (sys.stdout, sys.stderr):      # an ASCII locale must not turn a detail into a crash
        if stream is not None:                   # None when the caller closed it
            stream.reconfigure(errors="backslashreplace")
    commands = {"signal": cmd_signal, "watch": cmd_watch}
    if not argv or argv[0] not in commands:
        print("usage: manager_inbox.py signal|watch ... (use manager-signal.sh, manager-watch.sh)", file=sys.stderr)
        return 2
    try:
        return commands[argv[0]](argv[1:])
    except OSError as e:
        note(one_line(e))
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
