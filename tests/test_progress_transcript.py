"""Tests for plugins/autocoder/scripts/progress_transcript.py (#603, sub-task of #602).

Each fixture in tests/fixtures/progress-transcripts/ is one pattern the progress
watchdog must tell apart: honest work, a loop of identical calls, re-reading,
a failing-command streak, a saturated context, compaction, and an unreadable
transcript. Every fixture ends its window at NOW. No network, no real ~/.claude.
"""

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).parent.parent
SCRIPT = REPO_ROOT / "plugins/autocoder/scripts/progress_transcript.py"
FIX = REPO_ROOT / "tests/fixtures/progress-transcripts"
NOW = "2026-12-14T12:00:00Z"

_spec = importlib.util.spec_from_file_location("progress_transcript", SCRIPT)
pt = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pt)


def run(name, **kw):
    kw.setdefault("now", NOW)
    return pt.analyze(FIX / name, **kw)


def write_transcript(path, entries):
    path.write_text("\n".join(json.dumps(e) for e in entries) + "\n")
    return path


def turn(ts, used, model="claude-opus-4-7", mid=None, blocks=None, **extra):
    entry = {
        "type": "assistant", "timestamp": ts, "isSidechain": False,
        "message": {"id": mid or f"m-{ts}", "model": model, "role": "assistant",
                    "content": blocks or [{"type": "text", "text": "working"}],
                    "usage": {"input_tokens": 0, "cache_creation_input_tokens": 0,
                              "cache_read_input_tokens": used, "output_tokens": 10}},
    }
    entry.update(extra)
    return entry


# ── fixtures: the expected counts per pattern ────────────────────────────────

EXPECTED = {
    "honest.jsonl": dict(max_repeat=2, reread=[], streak=1, current=None, turns=6,
                         total=252710, per_hour=168473, occupancy=0.214, compactions=(0, 0)),
    "looping.jsonl": dict(max_repeat=5, reread=[], streak=0, current=None, turns=11,
                          total=220960, per_hour=265152, occupancy=0.1, compactions=(0, 0)),
    "rereading.jsonl": dict(max_repeat=1, reread=[("/w/src/a.py", 3), ("/w/src/b.py", 2)],
                            streak=0, current=None, turns=7, total=140720, per_hour=140720,
                            occupancy=0.1, compactions=(0, 0)),
    "failing-streak.jsonl": dict(max_repeat=2, reread=[], streak=4, current=4, turns=9,
                                 total=180940, per_hour=135705, occupancy=0.1, compactions=(0, 0)),
    "saturated.jsonl": dict(max_repeat=1, reread=[], streak=0, current=None, turns=3,
                            total=417500, per_hour=417500, occupancy=0.85, compactions=(0, 0)),
    "compaction.jsonl": dict(max_repeat=1, reread=[], streak=0, current=None, turns=3,
                             total=82510, per_hour=55007, occupancy=0.1, compactions=(2, 1)),
}


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_fixture_counts(name):
    exp = EXPECTED[name]
    r = run(name)
    assert r["status"] == "ok"
    assert r["max_identical_calls"] == exp["max_repeat"]
    assert [(x["path"], x["count"]) for x in r["files_reread"]] == exp["reread"]
    assert r["failure_streak"] == exp["streak"]
    current = r["failure_streaks"]["current"]
    assert (current["length"] if current else None) == exp["current"]
    assert r["tokens"]["turns"] == exp["turns"]
    assert r["tokens"]["total"] == exp["total"]
    assert r["tokens"]["per_hour"] == exp["per_hour"]
    assert r["context"]["occupancy"] == exp["occupancy"]
    assert (r["compactions"], r["compactions_failed"]) == exp["compactions"]
    assert r["context_pct"] == round(exp["occupancy"] * 100, 1)
    assert r["unreadable"] is False


def test_looping_names_the_repeated_call():
    top = run("looping.jsonl")["repeated_calls"][0]
    assert top["count"] == 5 and top["name"] == "Grep"
    assert "def resolve" in top["summary"]


def test_failing_streak_keeps_last_command_and_tail():
    r = run("failing-streak.jsonl")
    lf = r["last_failure"]
    assert lf["exit"] == "1"
    assert lf["command"] == "bash tests/test_merge.sh 2>&1 | tail -5"
    assert lf["tail"][-1] == "FAIL: merge keeps both sides"
    assert len(lf["tail"]) == pt.FAIL_TAIL_LINES
    # The exit-2 streak ended at a passing command; the exit-1 one is still running
    # across the Read between its failures.
    assert r["failure_streaks"]["longest"]["exit"] == "1"


def test_saturated_reports_used_and_window():
    ctx = run("saturated.jsonl")["context"]
    assert ctx["used_tokens"] == 170000 and ctx["window_tokens"] == 200000
    assert ctx["window_inferred"] is False


def test_compaction_ignores_quoted_error_text_in_tool_results():
    events = run("compaction.jsonl")["compaction_events"]
    assert [(e["time"], e["failed"]) for e in events] == [
        ("2026-12-14T11:00:00Z", False), ("2026-12-14T11:40:00Z", True)]


def test_last_text():
    assert run("rereading.jsonl")["last_text"] == "Re-reading a.py to check the resolver once more."


# ── window and malformed input ───────────────────────────────────────────────

def test_only_entries_inside_the_window_count():
    # honest.jsonl runs `git status` three times at 09:0x, before the window.
    r = run("honest.jsonl")
    assert all("git status" not in x["summary"] for x in r["repeated_calls"])
    # A wider window takes them in.
    wide = run("honest.jsonl", window_min=200)
    assert any(x["summary"] == "Bash: git status" and x["count"] == 3 for x in wide["repeated_calls"])
    # The compaction before the window is outside it; widen and it counts.
    assert run("compaction.jsonl", window_min=180)["compactions"] == 3


def test_entries_after_now_do_not_count():
    r = run("looping.jsonl", now="2026-12-14T11:16:00Z")
    assert r["max_identical_calls"] == 2


def test_malformed_lines_are_skipped_not_fatal():
    r = run("honest.jsonl")
    assert r["status"] == "ok" and r["skipped_lines"] == 1


def test_split_message_usage_counted_once(tmp_path):
    p = write_transcript(tmp_path / "t.jsonl", [
        turn("2026-12-14T11:00:00Z", 1000, mid="same"),
        turn("2026-12-14T11:00:01Z", 1000, mid="same"),
    ])
    assert pt.analyze(p, now=NOW)["tokens"]["turns"] == 1


# ── unreadable ───────────────────────────────────────────────────────────────

def test_unreadable_fixture():
    r = run("unreadable.jsonl")
    assert r["status"] == "unreadable" and r["reason"] == "no parseable entries"
    assert r["unreadable"] is True


def test_missing_empty_and_directory(tmp_path):
    assert pt.analyze(tmp_path / "nope.jsonl", now=NOW)["status"] == "unreadable"
    (tmp_path / "empty.jsonl").write_text("")
    assert pt.analyze(tmp_path / "empty.jsonl", now=NOW)["reason"] == "empty transcript"
    assert pt.analyze(tmp_path, now=NOW)["status"] == "unreadable"


def test_unreadable_packet_says_so(tmp_path):
    packet = pt.render_packet(pt.analyze(tmp_path / "nope.jsonl", now=NOW))
    assert "UNREADABLE" in packet


# ── context window table ─────────────────────────────────────────────────────

def test_turn_larger_than_window_infers_1m(tmp_path):
    p = write_transcript(tmp_path / "t.jsonl", [turn("2026-12-14T11:00:00Z", 300000)])
    ctx = pt.analyze(p, now=NOW)["context"]
    assert ctx["window_tokens"] == pt.LARGE_CONTEXT_WINDOW and ctx["window_inferred"] is True
    assert ctx["occupancy"] == 0.3


def test_1m_model_id_and_overrides(tmp_path):
    p = write_transcript(tmp_path / "a.jsonl", [turn("2026-12-14T11:00:00Z", 100000, model="claude-opus-4-7[1m]")])
    assert pt.analyze(p, now=NOW)["context"]["window_tokens"] == 1_000_000
    p = write_transcript(tmp_path / "b.jsonl", [turn("2026-12-14T11:00:00Z", 100000, model="claude-haiku-9")])
    assert pt.analyze(p, now=NOW, model_windows={"claude-haiku": 125000})["context"]["occupancy"] == 0.8
    assert pt.analyze(p, now=NOW, default_window=400000)["context"]["occupancy"] == 0.25


def test_sidechain_turns_do_not_set_context_or_repeats(tmp_path):
    call = [{"type": "tool_use", "id": "x", "name": "Bash", "input": {"command": "ls"}}]
    p = write_transcript(tmp_path / "t.jsonl", [
        turn("2026-12-14T11:00:00Z", 50000),
        *[turn(f"2026-12-14T11:1{i}:00Z", 190000, blocks=call, isSidechain=True) for i in range(3)],
    ])
    r = pt.analyze(p, now=NOW)
    assert r["context"]["used_tokens"] == 50000
    assert r["repeated_calls"] == []
    assert r["tokens"]["turns"] == 4   # sidechain spend still counts


# ── shell reads ──────────────────────────────────────────────────────────────

def test_shell_read_paths():
    cmd = "FOO=1 tail -n 5 a.txt && cat 'b c.txt' > out 2>&1; grep x f | head -3 g.txt"
    assert pt._shell_read_paths(cmd) == ["a.txt", "b c.txt", "g.txt"]
    assert pt._shell_read_paths("echo cat a.txt") == []
    assert pt._shell_read_paths("cat 'unterminated") == []


# ── evidence packet ──────────────────────────────────────────────────────────

@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_packet_within_40_lines(name):
    packet = pt.render_packet(run(name))
    assert len(packet.splitlines()) <= 40
    assert packet.startswith("Transcript: ")


def test_packet_caps_a_long_last_text_and_many_items(tmp_path):
    entries = []
    for i in range(12):
        ts = f"2026-12-14T11:{i:02d}:00Z"
        for _ in range(2):
            entries.append(turn(ts, 1000, mid=f"r{i}-{_}", blocks=[
                {"type": "tool_use", "id": f"t{i}{_}", "name": "Read", "input": {"file_path": f"/w/f{i}.py"}}]))
    entries.append(turn("2026-12-14T11:59:00Z", 1000, blocks=[
        {"type": "text", "text": "\n".join(f"line {n}" for n in range(200))}]))
    packet = pt.render_packet(pt.analyze(write_transcript(tmp_path / "t.jsonl", entries), now=NOW))
    lines = packet.splitlines()
    assert len(lines) <= 40
    assert sum(1 for l in lines if l.startswith("  2x ")) == 10   # 5 repeats + 5 re-reads
    assert lines[-1].strip() == "…"


def test_packet_content_for_failing_streak():
    packet = pt.render_packet(run("failing-streak.jsonl"))
    assert "longest streak 4x exit 1, current streak 4x" in packet
    assert "Last failing command (exit 1): bash tests/test_merge.sh 2>&1 | tail -5" in packet
    assert "Context: 20k of 200k (10%)" in packet


# ── CLI ──────────────────────────────────────────────────────────────────────

def cli(*args):
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


def test_cli_json_and_packet():
    r = cli("--transcript", str(FIX / "looping.jsonl"), "--window-min", "90", "--now", NOW, "--json")
    assert r.returncode == 0 and json.loads(r.stdout)["max_identical_calls"] == 5
    r = cli("--transcript", str(FIX / "looping.jsonl"), "--now", NOW, "--packet")
    assert r.returncode == 0 and "5x Grep" in r.stdout


def test_cli_unreadable_is_a_result_not_an_error(tmp_path):
    r = cli("--transcript", str(tmp_path / "missing.jsonl"), "--json")
    assert r.returncode == 0 and json.loads(r.stdout)["status"] == "unreadable"


@pytest.mark.parametrize("args", [
    ["--now", "yesterday"],
    ["--now", "0001-01-01T00:10:00+05:00"],
    ["--now", "9999-12-31T23:59:59-05:00"],
    ["--window-min", "0"],
    ["--window-min", "99999999999999"],
    ["--model-window", "claude"],
    ["--json", "--packet"],
])
def test_cli_usage_errors(args):
    r = cli("--transcript", str(FIX / "honest.jsonl"), *args)
    assert r.returncode == 2


# ── hostile input: odd field types, special files, the tail read ─────────────

ODD_VALUES = [None, 5, -3, 1.5, float("inf"), float("nan"), 10 ** 400, 1e308, True, "x", ["a"], {"k": "v"}]


def _paths(obj, prefix=()):
    """Every key path in a JSON object."""
    if isinstance(obj, dict):
        for k, v in obj.items():
            yield prefix + (k,)
            yield from _paths(v, prefix + (k,))
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            yield from _paths(v, prefix + (i,))


def _set(obj, path, value):
    for key in path[:-1]:
        obj = obj[key]
    obj[path[-1]] = value


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_any_field_of_any_type_never_crashes(tmp_path, name):
    entries = [json.loads(l) for l in (FIX / name).read_text().splitlines()
               if l.strip() and l.lstrip().startswith("{") and l.rstrip().endswith("}")]
    p = tmp_path / "t.jsonl"
    for i, entry in enumerate(entries):
        for path in _paths(entry):
            if path == ("timestamp",):
                continue   # an entry without a usable timestamp is simply outside the window
            for value in ODD_VALUES:
                mutated = json.loads(json.dumps(entry))
                _set(mutated, path, value)
                write_transcript(p, entries[:i] + [mutated] + entries[i + 1:])
                r = pt.analyze(p, now=NOW)
                assert r["status"] == "ok", (path, value)
                pt.render_packet(r)


def test_fifo_is_unreadable_not_a_hang(tmp_path):
    fifo = tmp_path / "pipe.jsonl"
    os.mkfifo(fifo)
    r = pt.analyze(fifo, now=NOW)
    assert r["status"] == "unreadable" and r["reason"] == "not a regular file"


def test_tail_read_stops_before_the_window(tmp_path):
    # The garbage line sits before an entry older than the window: never read.
    p = tmp_path / "t.jsonl"
    p.write_text("not json\n" + "\n".join(json.dumps(e) for e in [
        turn("2026-12-14T08:00:00Z", 1000), turn("2026-12-14T11:00:00Z", 2000)]) + "\n")
    r = pt.analyze(p, now=NOW)
    assert r["skipped_lines"] == 0 and r["tokens"]["turns"] == 1
    assert r["tokens"]["hours"] == 1.5   # the session began before the window


def test_session_starting_inside_the_window_uses_its_own_span(tmp_path):
    p = write_transcript(tmp_path / "t.jsonl", [turn("2026-12-14T11:30:00Z", 3000)])
    assert pt.analyze(p, now=NOW)["tokens"]["hours"] == 0.5


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_small_read_chunks_give_the_same_result(monkeypatch, name):
    whole = run(name)
    monkeypatch.setattr(pt, "READ_CHUNK", 37)
    assert run(name) == whole


def test_deeply_nested_line_is_skipped(tmp_path):
    p = tmp_path / "t.jsonl"
    p.write_text("[" * 100000 + "]" * 100000 + "\n" + json.dumps(turn("2026-12-14T11:00:00Z", 1000)) + "\n")
    r = pt.analyze(p, now=NOW)
    assert r["status"] == "ok" and r["skipped_lines"] == 1


def test_non_finite_and_negative_usage_count_as_zero(tmp_path):
    entry = turn("2026-12-14T11:00:00Z", 1000)
    entry["message"]["usage"].update(input_tokens=float("inf"), output_tokens=-50)
    r = pt.analyze(write_transcript(tmp_path / "t.jsonl", [entry]), now=NOW)
    assert r["tokens"]["input"] == 0 and r["tokens"]["output"] == 0 and r["tokens"]["total"] == 1000


def test_packet_with_a_lone_surrogate_prints(tmp_path):
    p = tmp_path / "t.jsonl"
    entry = turn("2026-12-14T11:00:00Z", 1000)
    p.write_text(json.dumps(entry).replace('"working"', '"bad \\ud800 text"') + "\n")
    r = cli("--transcript", str(p), "--now", NOW, "--packet")
    assert r.returncode == 0 and "bad" in r.stdout


def test_huge_token_counts_count_as_zero(tmp_path):
    entry = turn("2026-12-14T11:00:00Z", 1000)
    entry["message"]["usage"].update(input_tokens=10 ** 400, cache_creation_input_tokens=1e308)
    r = pt.analyze(write_transcript(tmp_path / "t.jsonl", [entry]), now=NOW)
    assert r["tokens"]["total"] == 1010 and r["context"]["used_tokens"] == 1000


def test_window_reaching_before_year_one(tmp_path):
    p = write_transcript(tmp_path / "t.jsonl", [turn("0001-01-01T00:05:00Z", 1000)])
    assert pt.analyze(p, now="0001-01-01T00:10:00Z")["status"] == "ok"
    r = cli("--transcript", str(p), "--now", "0001-01-01T00:10:00Z")
    assert r.returncode == 2 and "1970" in r.stderr


def test_ladder_contract_keys_are_flat_numbers():
    """#604's progress_ladder.classify() reads these keys; a missing or non-number key counts as 0."""
    r = run("failing-streak.jsonl")
    for key in ("max_identical_calls", "max_file_rereads", "failure_streak", "context_pct", "compactions"):
        assert isinstance(r[key], (int, float)) and not isinstance(r[key], bool), key
    assert isinstance(r["unreadable"], bool)
    assert run("saturated.jsonl")["context_pct"] == 85.0
    assert run("rereading.jsonl")["max_file_rereads"] == 3
    assert run("compaction.jsonl")["compactions"] == 2


LADDER = REPO_ROOT / "plugins/autocoder/scripts/progress_ladder.py"


@pytest.mark.skipif(not LADDER.exists(), reason="progress_ladder.py (#604) not on this branch yet")
def test_ladder_classifies_the_fixtures():
    spec = importlib.util.spec_from_file_location("progress_ladder", LADDER)
    ladder = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ladder)
    now = pt._parse_ts(NOW)
    def verdict(name):
        return ladder.classify({"transcript": run(name)}, ladder.DEFAULTS, now)[0]
    for name in ("looping.jsonl", "rereading.jsonl", "failing-streak.jsonl"):
        assert verdict(name) == "LOOPING", name
    assert verdict("honest.jsonl") == "LONG_BUT_HONEST"
    assert verdict("unreadable.jsonl") == "UNKNOWN"
