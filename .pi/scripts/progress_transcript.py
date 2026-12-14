#!/usr/bin/env python3
"""progress_transcript.py: the transcript half of a worker's progress record (#603, sub-task of #602).

Reads the last window of a Claude Code session transcript (JSONL) and reports
what the worker did in it. It is a pure reader: a path and a window go in, a
dict comes out. It touches no tracker, git or pane. #602's classifier decides
the verdict from this result; nothing here judges.

Signals, all counted over entries whose timestamp is inside the window:

  repeated_calls   tool calls grouped by (name, hash of the arguments), with
                   the count of each group seen two or more times
  files_reread     paths read two or more times, by the Read tool or by
                   cat/head/tail/less/more/bat in a shell command
  failure_streak   consecutive failing shell commands with the same exit code.
                   A passing shell command, or one failing with another code,
                   ends a streak; other tools (Read, Edit) do not
  tokens           per-turn usage, each API message counted once, and tokens
                   per hour over the part of the window the session covers
  context          the latest main-thread turn's prompt size (input +
                   cache-creation + cache-read tokens) against the model's
                   context window
  compactions      compact_boundary events, and failed automatic compactions
                   ("Prompt is too long", "automatic compaction failed")
  last_text        the last assistant text in the window, truncated

Lines that do not parse are skipped and counted, never fatal. A missing,
unreadable or empty transcript returns {"status": "unreadable", "unreadable":
true, ...}, so the caller can report UNKNOWN instead of guessing.

The keys progress_ladder.classify() (#604) reads are flat numbers, so a reader
never has to know the detail's shape: `unreadable` (bool),
`max_identical_calls`, `max_file_rereads`, `failure_streak` (the longest),
`context_pct` (0-100) and `compactions` (failed ones included). The detail
behind them sits beside them: `repeated_calls`, `files_reread`,
`failure_streaks`, `last_failure`, `context`, `compaction_events`.

The context count includes cache-creation tokens on purpose. The turn after a
cache miss carries the whole prompt as cache_creation_input_tokens; counting
only input + cache-read would show that turn as nearly empty.

Model context windows: a small table with a default (200k). Override it with
--model-window NAME=TOKENS (NAME matches as a prefix of the model id) and
--default-window TOKENS, or the `model_windows` / `default_window` arguments.
A turn larger than its table window can only be running in a larger window, so
the window is raised to 1M for that turn and `window_inferred` says so.

Used two ways:
  * imported: analyze(path, window_min=90, now=None, ...) -> dict and
    render_packet(result) -> str, the ~40-line evidence packet;
  * CLI: progress_transcript.py --transcript PATH [--window-min 90]
    [--now ISO8601] (--json | --packet)

Exit codes: 0 with a result (unreadable included: it is a result), 2 on a
usage error.
"""

import argparse
import datetime as _dt
import hashlib
import json
import math
import os
import re
import shlex
import stat
import sys

DEFAULT_WINDOW_MIN = 90
DEFAULT_CONTEXT_WINDOW = 200_000
LARGE_CONTEXT_WINDOW = 1_000_000
# Model-id prefix -> context window; the longest matching prefix wins, and a model
# no prefix names gets the default window. Every current Claude model has a 200k
# window unless the session runs with the 1M option (an id ending "[1m]", or a
# turn bigger than 200k: see _window_for).
MODEL_WINDOWS = {}
LAST_TEXT_MAX = 600
FAIL_TAIL_LINES = 8
PACKET_MAX_LINES = 40
READ_CHUNK = 1 << 20     # bytes read per step from the end of the transcript
MAX_TOKENS = 10 ** 12          # per field per turn; anything larger is corrupt
MAX_WINDOW_MIN = 7 * 24 * 60   # a week; the watchdog uses 90 minutes
READ_SLACK_MIN = 10      # read this far before the window, for out-of-order timestamps

SHELL_TOOLS = {"Bash", "PowerShell"}
READ_TOOLS = {"Read"}
READ_COMMANDS = {"cat", "head", "tail", "less", "more", "bat"}
# Read commands' options that take a value (head -n 20, tail -c 100).
READ_VALUE_OPTS = {"-n", "-c", "--lines", "--bytes"}
REDIRECTS = {">", ">>", "<", "2>", "2>>", "&>", "1>"}
EXIT_RE = re.compile(r"^(?:Error: )?Exit code (-?\d+)")
FAILED_COMPACT_RE = re.compile(r"Prompt is too long|automatic compaction failed", re.I)


# ── helpers ──────────────────────────────────────────────────────────────────

def _parse_ts(value):
    """ISO-8601 (with Z or an offset) -> aware datetime, or None."""
    if not isinstance(value, str) or not value:
        return None
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        ts = _dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=_dt.timezone.utc)
    return ts


def _str(value):
    """A non-empty string field, or None. Entries come from a file, so every field
    is checked before use: a wrong type skips the field, never the run."""
    return value if isinstance(value, str) and value else None


def _int(value):
    """A token count: a finite int or float in 0..MAX_TOKENS (never a bool), else 0.

    The ceiling keeps a hostile count (10**400) from overflowing the float
    division in occupancy and tokens per hour; no real turn is near it."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    if isinstance(value, float) and not math.isfinite(value):
        return 0
    value = int(value)
    return value if 0 <= value <= MAX_TOKENS else 0


def _iso(ts):
    return ts.astimezone(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts else None


def _arg_hash(tool_input):
    canon = json.dumps(tool_input, sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(canon.encode("utf-8")).hexdigest()[:12]


def _one_line(text, limit=160):
    text = " ".join(str(text).split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def _call_summary(name, tool_input):
    """A short human label for a call: the command, the path, or the arguments."""
    if not isinstance(tool_input, dict):
        return _one_line(f"{name} {tool_input}")
    if "pattern" in tool_input:
        where = f" in {tool_input['path']}" if tool_input.get("path") else ""
        return _one_line(f"{name}: {tool_input['pattern']}{where}")
    for key in ("command", "file_path", "path", "url", "skill", "prompt"):
        if key in tool_input:
            return _one_line(f"{name}: {tool_input[key]}")
    return _one_line(f"{name} {json.dumps(tool_input, sort_keys=True, default=str)}")


def _result_text(content):
    """tool_result content (a string or a list of blocks) -> plain text."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                parts.append(str(block.get("text", "")))
            elif isinstance(block, str):
                parts.append(block)
        return "\n".join(parts)
    return ""


def _shell_read_paths(command):
    """Paths a shell command reads with cat/head/tail/less/more/bat."""
    if not isinstance(command, str):
        return []
    paths = []
    # Split on pipeline and list separators; shlex then handles the quoting.
    for segment in re.split(r"\|\||&&|[|;\n]", command):
        try:
            words = shlex.split(segment, comments=True)
        except ValueError:
            continue
        # Skip leading VAR=value assignments.
        while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
            words.pop(0)
        if not words or os.path.basename(words[0]) not in READ_COMMANDS:
            continue
        skip_next = False
        for word in words[1:]:
            if skip_next:
                skip_next = False
                continue
            if word in READ_VALUE_OPTS or word in REDIRECTS:
                skip_next = True   # the option's value, or the redirect's target
                continue
            if word.startswith("-") or re.match(r"^\d*[<>]", word):
                continue           # an option, or a redirect glued to its target (>out, 2>&1)
            paths.append(word)
    return paths


def _window_for(model, used, table, default):
    """(window, inferred) for a model id and the prompt size seen."""
    best_len, window = -1, default
    model = model or ""
    if "[1m]" in model.lower():
        window = LARGE_CONTEXT_WINDOW
    else:
        for prefix, size in table.items():
            if model.startswith(prefix) and len(prefix) > best_len:
                best_len, window = len(prefix), size
    if used > window and window < LARGE_CONTEXT_WINDOW:
        return LARGE_CONTEXT_WINDOW, True
    return window, False


class _NotRegular(OSError):
    pass


def _read_tail(path, stop_before):
    """Parse the transcript from its end back to the first entry older than `stop_before`.

    Transcripts grow for the life of a session (hundreds of MB is common) and the
    watchdog reads one per worker on every tick, so only the tail is read. Claude
    Code appends entries as they happen, so timestamps are near-monotonic;
    `stop_before` carries slack for small disorder. The trade-off: an in-window
    entry written before an entry older than the slack is not seen.

    Returns (entries in file order, skipped line count, whether the read reached
    the start of the file). Only a regular file is opened: a FIFO would block
    the caller.
    """
    st = os.stat(path)
    if stat.S_ISDIR(st.st_mode):
        raise IsADirectoryError(path)
    if not stat.S_ISREG(st.st_mode):
        raise _NotRegular(path)
    entries, skipped = [], 0
    with open(path, "rb") as fh:
        pos = fh.seek(0, os.SEEK_END)
        buf = b""
        while True:
            if pos > 0:
                step = min(READ_CHUNK, pos)
                pos -= step
                fh.seek(pos)
                buf = fh.read(step) + buf
                parts = buf.split(b"\n")
                buf, lines = parts[0], parts[1:]   # parts[0] may be a partial line
            else:
                lines, buf = [buf], b""
            for raw in reversed(lines):
                line = raw.decode("utf-8", errors="replace").strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except (ValueError, RecursionError):   # RecursionError: a hostile, deeply nested line
                    skipped += 1
                    continue
                if not isinstance(obj, dict):
                    skipped += 1
                    continue
                entries.append(obj)
                ts = _parse_ts(obj.get("timestamp"))
                if ts is not None and ts < stop_before:
                    entries.reverse()
                    return entries, skipped, False
            if pos == 0 and not buf:
                entries.reverse()
                return entries, skipped, True


def _unreadable(path, reason, window_min):
    return {
        "status": "unreadable",
        "unreadable": True,
        "transcript": str(path),
        "reason": reason,
        "window": {"minutes": window_min},
    }


# ── analysis ─────────────────────────────────────────────────────────────────

def analyze(path, window_min=DEFAULT_WINDOW_MIN, now=None, model_windows=None,
            default_window=DEFAULT_CONTEXT_WINDOW):
    """Analyse the last `window_min` minutes of the transcript at `path`.

    `now` (a datetime or ISO string) ends the window; it defaults to the
    current time. Returns the result dict described in the module docstring.
    """
    if isinstance(now, str):
        now = _parse_ts(now)
    if now is None:
        now = _dt.datetime.now(_dt.timezone.utc)
    elif now.tzinfo is None:
        now = now.replace(tzinfo=_dt.timezone.utc)
    try:
        start = now - _dt.timedelta(minutes=window_min)
    except OverflowError:          # a window reaching back before year 1
        start = _dt.datetime.min.replace(tzinfo=_dt.timezone.utc)
    table = dict(MODEL_WINDOWS)
    if model_windows:
        table.update(model_windows)

    try:
        try:
            stop_before = start - _dt.timedelta(minutes=READ_SLACK_MIN)
        except OverflowError:
            stop_before = start
        entries, skipped, whole_file = _read_tail(path, stop_before)
    except FileNotFoundError:
        return _unreadable(path, "no such file", window_min)
    except IsADirectoryError:
        return _unreadable(path, "is a directory", window_min)
    except _NotRegular:
        return _unreadable(path, "not a regular file", window_min)
    except OSError as exc:
        return _unreadable(path, f"cannot read: {exc.strerror or exc}", window_min)
    if not entries:
        return _unreadable(path, "no parseable entries" if skipped else "empty transcript", window_min)

    # When the read stopped short of the file's start, the session began before
    # the window and the whole window counts towards tokens per hour.
    first_ts = None
    if whole_file:
        for obj in entries:
            ts = _parse_ts(obj.get("timestamp"))
            if ts and (first_ts is None or ts < first_ts):
                first_ts = ts

    calls = {}            # tool_use_id -> (name, input)
    call_groups = {}      # (name, hash) -> {"name", "arg_hash", "count", "summary"}
    reads = {}            # path -> count
    usage_seen = set()
    tokens = {"input": 0, "cache_creation": 0, "cache_read": 0, "output": 0}
    turns = 0
    context = None
    compactions = []
    last_text, last_text_ts = None, None
    tool_calls = 0
    in_window = 0
    current, longest, last_failure = None, None, None

    for obj in entries:
        ts = _parse_ts(obj.get("timestamp"))
        if ts is None or ts < start or ts > now:
            continue
        in_window += 1
        etype = obj.get("type")
        sidechain = bool(obj.get("isSidechain"))
        msg = obj.get("message") if isinstance(obj.get("message"), dict) else {}

        if etype == "system":
            if obj.get("subtype") == "compact_boundary":
                meta = obj.get("compactMetadata") if isinstance(obj.get("compactMetadata"), dict) else {}
                compactions.append({"time": _iso(ts), "trigger": _str(meta.get("trigger")),
                                    "pre_tokens": _int(meta.get("preTokens")) or None, "failed": False})
            elif FAILED_COMPACT_RE.search(str(obj.get("content", ""))):
                compactions.append({"time": _iso(ts), "trigger": "auto", "pre_tokens": None, "failed": True})
            continue

        if etype == "assistant":
            content = msg.get("content") if isinstance(msg.get("content"), list) else []
            # A failed automatic compaction surfaces as an API error message.
            if obj.get("isApiErrorMessage"):
                text = " ".join(_result_text([b]) for b in content if isinstance(b, dict))
                if FAILED_COMPACT_RE.search(text):
                    compactions.append({"time": _iso(ts), "trigger": "auto", "pre_tokens": None, "failed": True})
                continue
            usage = msg.get("usage") if isinstance(msg.get("usage"), dict) else None
            if usage:
                # One API message is split over several entries that repeat its usage.
                key = _str(msg.get("id")) or _str(obj.get("requestId")) or _str(obj.get("uuid")) or f"line-{in_window}"
                if key not in usage_seen:
                    usage_seen.add(key)
                    turns += 1
                    for name, field in (("input", "input_tokens"),
                                        ("cache_creation", "cache_creation_input_tokens"),
                                        ("cache_read", "cache_read_input_tokens"),
                                        ("output", "output_tokens")):
                        tokens[name] += _int(usage.get(field))
                if not sidechain:
                    used = sum(_int(usage.get(f)) for f in (
                        "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
                    if used > 0:
                        model = _str(msg.get("model"))
                        window, inferred = _window_for(model, used, table, default_window)
                        context = {"model": model, "used_tokens": used, "window_tokens": window,
                                   "occupancy": round(used / window, 3), "window_inferred": inferred,
                                   "time": _iso(ts)}
            if sidechain:
                continue
            for block in content:
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "text" and str(block.get("text", "")).strip():
                    last_text, last_text_ts = str(block["text"]).strip(), ts
                elif block.get("type") == "tool_use":
                    name = str(block.get("name", "?"))
                    tool_input = block.get("input")
                    tool_calls += 1
                    if _str(block.get("id")):
                        calls[block["id"]] = (name, tool_input)
                    key = (name, _arg_hash(tool_input))
                    group = call_groups.setdefault(key, {
                        "name": name, "arg_hash": key[1], "count": 0,
                        "summary": _call_summary(name, tool_input)})
                    group["count"] += 1
                    if isinstance(tool_input, dict):
                        if name in READ_TOOLS and tool_input.get("file_path"):
                            fp = str(tool_input["file_path"])
                            reads[fp] = reads.get(fp, 0) + 1
                        elif name in SHELL_TOOLS:
                            for fp in _shell_read_paths(tool_input.get("command")):
                                reads[fp] = reads.get(fp, 0) + 1
            continue

        if etype == "user" and not sidechain:
            content = msg.get("content") if isinstance(msg.get("content"), list) else []
            for block in content:
                if not isinstance(block, dict) or block.get("type") != "tool_result":
                    continue
                name, tool_input = calls.get(_str(block.get("tool_use_id")), (None, None))
                if name not in SHELL_TOOLS:
                    continue
                text = _result_text(block.get("content"))
                command = tool_input.get("command") if isinstance(tool_input, dict) else None
                if not block.get("is_error"):
                    current = None
                    continue
                m = EXIT_RE.match(text.lstrip())
                exit_code = m.group(1) if m else "error"
                tail = [l for l in text.rstrip().splitlines() if l.strip()][-FAIL_TAIL_LINES:]
                last_failure = {"command": _one_line(command or "?", 300), "exit": exit_code,
                                "tail": tail, "time": _iso(ts)}
                if current and current["exit"] == exit_code:
                    current["length"] += 1
                    current["command"] = last_failure["command"]
                    current["tail"] = tail
                    current["end"] = _iso(ts)
                else:
                    current = {"length": 1, "exit": exit_code, "command": last_failure["command"],
                               "tail": tail, "start": _iso(ts), "end": _iso(ts)}
                if longest is None or current["length"] >= longest["length"]:
                    longest = dict(current)

    repeated = sorted((g for g in call_groups.values() if g["count"] >= 2),
                      key=lambda g: (-g["count"], g["summary"]))
    reread = sorted(({"path": p, "count": c} for p, c in reads.items() if c >= 2),
                    key=lambda r: (-r["count"], r["path"]))

    total = sum(tokens.values())
    covered_from = max(start, first_ts) if first_ts else start
    hours = max((now - covered_from).total_seconds(), 60.0) / 3600.0
    tokens["total"] = total
    tokens["turns"] = turns
    tokens["hours"] = round(hours, 3)
    tokens["per_hour"] = int(round(total / hours)) if total else 0
    tokens["output_per_hour"] = int(round(tokens["output"] / hours)) if tokens["output"] else 0

    if last_text and len(last_text) > LAST_TEXT_MAX:
        last_text = last_text[: LAST_TEXT_MAX - 1] + "…"

    return {
        "status": "ok",
        "unreadable": False,
        "transcript": str(path),
        "window": {"minutes": window_min, "start": _iso(start), "end": _iso(now)},
        "entries_in_window": in_window,
        "skipped_lines": skipped,
        "tool_calls": tool_calls,
        "repeated_calls": repeated,
        "max_identical_calls": repeated[0]["count"] if repeated else (1 if tool_calls else 0),
        "files_reread": reread,
        "max_file_rereads": reread[0]["count"] if reread else 0,
        "failure_streak": longest["length"] if longest else 0,
        "failure_streaks": {"longest": longest, "current": current},
        "last_failure": last_failure,
        "tokens": tokens,
        "context_pct": round(context["occupancy"] * 100, 1) if context else 0,
        "context": context,
        "compactions": len(compactions),
        "compactions_failed": sum(1 for c in compactions if c["failed"]),
        "compaction_events": compactions,
        "last_text": last_text,
        "last_text_time": _iso(last_text_ts),
    }


# ── evidence packet ──────────────────────────────────────────────────────────

def _fmt_tokens(n):
    n = int(n or 0)
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1_000:
        return f"{n / 1_000:.0f}k"
    return str(n)


def render_packet(result, max_lines=PACKET_MAX_LINES):
    """The evidence packet a manager reads instead of the transcript (<= max_lines)."""
    if result.get("status") != "ok":
        return (f"Transcript: {result.get('transcript')}\n"
                f"UNREADABLE: {result.get('reason', 'unknown')} (no verdict from the transcript)")

    w = result["window"]
    out = [f"Transcript: {result['transcript']}",
           f"Window: last {w['minutes']} min ({w['start']} .. {w['end']}), "
           f"{result['entries_in_window']} entries, {result['tool_calls']} tool calls"]

    out.append("Repeated identical calls:")
    reps = result["repeated_calls"][:5]
    out += [f"  {r['count']}x {r['summary']}" for r in reps] or ["  none"]

    out.append("Files re-read:")
    rr = result["files_reread"][:5]
    out += [f"  {r['count']}x {_one_line(r['path'], 140)}" for r in rr] or ["  none"]

    streak = result["failure_streaks"]
    lf = result["last_failure"]
    longest = streak["longest"]
    if longest:
        out.append(f"Failing commands: longest streak {longest['length']}x exit {longest['exit']}"
                   + (f", current streak {streak['current']['length']}x" if streak["current"] else ", streak ended"))
    else:
        out.append("Failing commands: none")
    if lf:
        out.append(f"Last failing command (exit {lf['exit']}): {_one_line(lf['command'], 200)}")
        out += [f"  | {_one_line(l, 180)}" for l in lf["tail"]]

    t = result["tokens"]
    out.append(f"Spend: {_fmt_tokens(t['total'])} tokens over {t['turns']} turns "
               f"({_fmt_tokens(t['per_hour'])}/h; output {_fmt_tokens(t['output_per_hour'])}/h)")
    ctx = result["context"]
    if ctx:
        out.append(f"Context: {_fmt_tokens(ctx['used_tokens'])} of {_fmt_tokens(ctx['window_tokens'])} "
                   f"({ctx['occupancy'] * 100:.0f}%) on {ctx['model'] or 'unknown model'}"
                   + (" (window inferred)" if ctx["window_inferred"] else ""))
    else:
        out.append("Context: no turn in the window")
    out.append(f"Compactions: {result['compactions']} ({result['compactions_failed']} failed)")

    out.append("Last words:")
    text = result.get("last_text") or "(no assistant text in the window)"
    words = [_one_line(l, 180) for l in text.splitlines() if l.strip()]
    room = max_lines - len(out)
    if len(words) > room:
        words = words[: max(room - 1, 0)] + ["  …"]
    out += [f"  {l}" for l in words]
    return "\n".join(out[:max_lines])


# ── CLI ──────────────────────────────────────────────────────────────────────

def _model_window_arg(value):
    name, sep, size = value.partition("=")
    if not sep or not name or not size.isdigit() or int(size) <= 0:
        raise argparse.ArgumentTypeError(f"expected NAME=TOKENS, got {value!r}")
    return name, int(size)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Summarise the last window of a Claude Code transcript (#603).")
    ap.add_argument("--transcript", required=True, help="path to the session's .jsonl transcript")
    ap.add_argument("--window-min", type=int, default=DEFAULT_WINDOW_MIN, help="window in minutes (default 90)")
    ap.add_argument("--now", help="end of the window, ISO-8601 (default: the current time)")
    ap.add_argument("--model-window", type=_model_window_arg, action="append", default=[],
                    metavar="NAME=TOKENS", help="context window for model ids starting NAME (repeatable)")
    ap.add_argument("--default-window", type=int, default=DEFAULT_CONTEXT_WINDOW,
                    help="context window for models the table does not name (default 200000)")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--json", action="store_true", help="print the result as JSON (default)")
    mode.add_argument("--packet", action="store_true", help="print the evidence packet")
    args = ap.parse_args(argv)

    if not 0 < args.window_min <= MAX_WINDOW_MIN:
        ap.error(f"--window-min must be between 1 and {MAX_WINDOW_MIN}")
    if args.default_window <= 0:
        ap.error("--default-window must be positive")
    now = None
    if args.now:
        now = _parse_ts(args.now)
        if now is None:
            ap.error(f"--now is not an ISO-8601 time: {args.now!r}")
        if not 1970 <= now.year <= 9000:
            ap.error(f"--now must fall between the years 1970 and 9000: {args.now!r}")

    result = analyze(args.transcript, window_min=args.window_min, now=now,
                     model_windows=dict(args.model_window), default_window=args.default_window)
    text = render_packet(result) if args.packet else json.dumps(result, indent=2, sort_keys=True)
    # A transcript may carry a lone surrogate ("\ud800"); print a replacement, not a traceback.
    sys.stdout.write(text.encode("utf-8", "replace").decode("utf-8") + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
