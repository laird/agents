"""Tests for plugins/autocoder/scripts/progress_ladder.py (#604, part of #602).

Pure functions over hand-built records: every verdict, the ladder as a state machine,
idempotency of a repeated tick, and the state file's round trip.
"""

import datetime
import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).parent.parent
SCRIPT = REPO_ROOT / "plugins/autocoder/scripts/progress_ladder.py"
_spec = importlib.util.spec_from_file_location("progress_ladder", SCRIPT)
pl = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pl)

NOW = 1_800_000_000.0
MIN = 60.0
CFG = dict(pl.DEFAULTS)


def transcript(**kw):
    base = {"unreadable": False, "max_identical_calls": 0, "max_file_rereads": 0,
            "failure_streak": 0, "context_pct": 20, "compactions": 0}
    base.update(kw)
    return base


def record(**kw):
    base = {"issue": 7, "priority": "P2", "claimed_at": NOW - 300 * MIN, "last_comment_at": None,
            "last_commit_at": None, "ready": False, "dirty": 0, "transcript": transcript(),
            "precheck_same_stage_fails": 0, "cost": None, "median_cost": None}
    base.update(kw)
    return base


def heartbeat(**kw):
    base = {"agent": "codex", "mode": "headless", "state": "working", "turn_started_at": NOW - 12 * MIN,
            "last_exit_code": None, "last_error_class": None}
    base.update(kw)
    return base


def test_heartbeat_evidence_names_state_and_turn_age():
    _, evidence = pl.classify(record(transcript=None, heartbeat=heartbeat(last_exit_code=1, last_error_class="other")), CFG, NOW)
    assert "codex heartbeat (headless): working, turn 12 min old, last exit 1, last error other" in evidence


# ── classify ──────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("rec, expected", [
    (record(transcript=None), "UNKNOWN"),
    (record(transcript=transcript(unreadable=True)), "UNKNOWN"),
    (record(last_commit_at=NOW - 10 * MIN), "PROGRESSING"),
    (record(last_comment_at=NOW - 89 * MIN), "PROGRESSING"),
    (record(ready=True, transcript=transcript(max_identical_calls=9)), "PROGRESSING"),
    (record(), "LONG_BUT_HONEST"),
    (record(last_commit_at=NOW - 91 * MIN), "LONG_BUT_HONEST"),
    (record(transcript=transcript(max_identical_calls=3)), "LOOPING"),
    (record(transcript=transcript(max_file_rereads=4)), "LOOPING"),
    (record(transcript=transcript(failure_streak=3)), "LOOPING"),
    (record(precheck_same_stage_fails=2), "LOOPING"),
    (record(transcript=transcript(max_identical_calls=2)), "LONG_BUT_HONEST"),
    (record(transcript=transcript(max_identical_calls=3, context_pct=85)), "CONTEXT_SATURATED"),
    (record(transcript=transcript(failure_streak=5, compactions=1)), "CONTEXT_SATURATED"),
    # No transcript: a busy headless heartbeat is judged on artifacts, and is never flagged.
    (record(transcript=None, heartbeat=heartbeat()), "LONG_BUT_HONEST"),
    (record(transcript=None, heartbeat=heartbeat(state="testing")), "LONG_BUT_HONEST"),
    (record(transcript=None, heartbeat=heartbeat(), last_commit_at=NOW - 5 * MIN), "PROGRESSING"),
    (record(transcript=None, heartbeat=heartbeat(), precheck_same_stage_fails=5), "UNKNOWN"),
    (record(transcript=None, heartbeat=heartbeat(state="auth_error"), last_commit_at=NOW - 5 * MIN), "UNKNOWN"),
    (record(transcript=None, heartbeat=heartbeat(state="quota_exhausted")), "UNKNOWN"),
    (record(transcript=None, heartbeat=heartbeat(state="idle")), "UNKNOWN"),
    (record(transcript=None, heartbeat=heartbeat(mode="interactive"), last_commit_at=NOW - 5 * MIN), "UNKNOWN"),
    # A transcript still decides when there is one.
    (record(transcript=transcript(max_identical_calls=3), heartbeat=heartbeat()), "LOOPING"),
    # Saturation without repetition is not a verdict of its own.
    (record(transcript=transcript(context_pct=95)), "LONG_BUT_HONEST"),
    # Repetition with a fresh artifact is progress.
    (record(last_commit_at=NOW - 5 * MIN, transcript=transcript(max_identical_calls=8)), "PROGRESSING"),
    (record(cost=30, median_cost=10), "OVERSPENDING"),
    (record(cost=29, median_cost=10), "LONG_BUT_HONEST"),
    (record(cost=30, median_cost=10, priority="P1"), "LONG_BUT_HONEST"),
    (record(cost=50, median_cost=10, priority="P0"), "OVERSPENDING"),
    (record(cost=80, median_cost=10, last_commit_at=NOW - MIN), "OVERBUDGET"),
    (record(cost=80, median_cost=10, transcript=transcript(max_identical_calls=5, context_pct=99)), "OVERBUDGET"),
    # No median: the ceilings are off.
    (record(cost=10_000, median_cost=None), "LONG_BUT_HONEST"),
    (record(cost=10_000, median_cost=0), "LONG_BUT_HONEST"),
])
def test_classify_verdicts(rec, expected):
    verdict, evidence = pl.classify(rec, CFG, NOW)
    assert verdict == expected
    assert evidence and all(isinstance(e, str) and e for e in evidence)


def test_context_saturated_outranks_looping_and_cites_both():
    verdict, evidence = pl.classify(record(transcript=transcript(max_identical_calls=4, context_pct=90)), CFG, NOW)
    assert verdict == "CONTEXT_SATURATED"
    text = " ".join(evidence)
    assert "4 identical tool calls" in text and "90% full" in text


def test_classify_accepts_iso_times_and_config_overrides():
    iso = "2027-01-15T08:00:00Z"
    now = pl.to_epoch(iso) + 20 * MIN
    assert pl.classify(record(last_commit_at=iso), CFG, now)[0] == "PROGRESSING"
    assert pl.classify(record(last_commit_at=iso), {"window_min": 10}, now)[0] == "LONG_BUT_HONEST"
    assert pl.classify(record(transcript=transcript(max_identical_calls=2)), {"repeat": 2}, now)[0] == "LOOPING"


def test_merge_config_ignores_bad_values():
    cfg = pl.merge_config({"repeat": "five", "context_pct": -1, "hard_x": True, "unknown": 3, "window_min": 30})
    assert cfg["repeat"] == 3 and cfg["context_pct"] == 80 and cfg["hard_x"] == 8.0
    assert cfg["window_min"] == 30 and "unknown" not in cfg


def test_load_config_reads_workers_progress(tmp_path):
    path = tmp_path / ".autocoder.json"
    path.write_text(json.dumps({"workers": {"progress": {"window_min": 45, "soft_x": 2}}}))
    cfg = pl.load_config(str(path))
    assert cfg["window_min"] == 45 and cfg["soft_x"] == 2 and cfg["repeat"] == 3
    assert pl.load_config(str(tmp_path / "missing.json")) == pl.DEFAULTS
    (tmp_path / "bad.json").write_text("{not json")
    assert pl.load_config(str(tmp_path / "bad.json")) == pl.DEFAULTS


# ── ladder ────────────────────────────────────────────────────────────────────

def run(steps, priority="P2", state=None):
    """Feed (minutes-from-start, verdict) steps through next_action; return the actions."""
    actions = []
    for minutes, verdict in steps:
        action, state = pl.next_action(state, verdict, priority, NOW + minutes * MIN, CFG)
        actions.append(action)
    return actions, state


def test_loop_is_nudged_then_waits_out_the_deadline_then_restaffed_then_escalated():
    actions, state = run([(0, "LOOPING"), (15, "LOOPING"), (90, "LOOPING"), (105, "LOOPING"), (180, "LOOPING")])
    assert actions == ["nudge", "wait", "restaff", "wait", "escalate"]
    assert state["rung"] == "escalated" and state["restaffs"] == 1


def test_saturated_is_refreshed_not_nudged():
    actions, _ = run([(0, "CONTEXT_SATURATED"), (95, "CONTEXT_SATURATED")])
    assert actions == ["refresh", "restaff"]


def test_overspending_is_nudged():
    assert run([(0, "OVERSPENDING")])[0] == ["nudge"]


def test_progress_resets_the_rung_but_restaff_happens_once_per_issue():
    actions, state = run([(0, "LOOPING"), (90, "LOOPING"), (100, "PROGRESSING"), (200, "LOOPING")])
    assert actions == ["nudge", "restaff", "none", "escalate"]
    assert state["restaffs"] == 1


def test_progress_after_a_nudge_resets_to_a_fresh_ladder():
    actions, state = run([(0, "LOOPING"), (30, "PROGRESSING"), (60, "LOOPING")])
    assert actions == ["nudge", "none", "nudge"]
    assert state["restaffs"] == 0


@pytest.mark.parametrize("prior", [None, "nudged", "refreshed", "restaffed"])
def test_overbudget_escalates_from_any_rung(prior):
    state = None if prior is None else dict(pl._fresh_state(), rung=prior, acted_at=NOW - 10 * MIN)
    action, new = pl.next_action(state, "OVERBUDGET", "P3", NOW, CFG)
    assert action == "escalate" and new["rung"] == "escalated"


@pytest.mark.parametrize("priority", ["P0", "P1", "p1"])
@pytest.mark.parametrize("verdict", ["LOOPING", "CONTEXT_SATURATED", "OVERSPENDING"])
def test_p0_p1_escalate_at_the_first_flag(priority, verdict):
    assert pl.next_action(None, verdict, priority, NOW, CFG)[0] == "escalate"


@pytest.mark.parametrize("verdict", ["LONG_BUT_HONEST", "UNKNOWN"])
def test_status_only_verdicts_never_act(verdict):
    actions, state = run([(0, verdict), (200, verdict)])
    assert actions == ["status", "status"] and state["rung"] == "none"


def test_escalated_is_terminal_until_progress():
    actions, state = run([(0, "OVERBUDGET"), (15, "LOOPING"), (30, "OVERBUDGET"), (45, "PROGRESSING")])
    assert actions == ["escalate", "none", "none", "none"]
    assert state["rung"] == "none"


def test_same_tick_twice_yields_one_action():
    action1, s1 = pl.next_action(None, "LOOPING", "P2", NOW, CFG)
    action2, s2 = pl.next_action(s1, "LOOPING", "P2", NOW, CFG)
    assert (action1, action2) == ("nudge", "none")
    assert s2 == s1
    # The same tick given as ISO text is the same tick.
    iso = pl._dt.datetime.fromtimestamp(NOW, pl._dt.timezone.utc).isoformat()
    assert pl.next_action(s1, "LOOPING", "P2", iso, CFG)[0] == "none"


def test_next_action_does_not_mutate_its_input():
    state = dict(pl._fresh_state())
    snapshot = dict(state)
    pl.next_action(state, "LOOPING", "P2", NOW, CFG)
    assert state == snapshot


# ── state file and tick ───────────────────────────────────────────────────────

def test_state_round_trip(tmp_path):
    path = tmp_path / "sub" / "progress-state.json"
    _, s7 = pl.next_action(None, "LOOPING", "P2", NOW, CFG)
    states = {"7": s7, "9": pl._fresh_state()}
    pl.save_state(str(path), states)
    assert pl.load_state(str(path)) == states
    assert not [p for p in path.parent.iterdir() if p.name.startswith(".progress-state.")]


def test_load_state_tolerates_missing_and_corrupt(tmp_path):
    assert pl.load_state(str(tmp_path / "none.json")) == {}
    (tmp_path / "bad.json").write_text("[1,2")
    assert pl.load_state(str(tmp_path / "bad.json")) == {}


def test_tick_is_idempotent_and_skips_bad_records():
    records = [record(issue=7, transcript=transcript(max_identical_calls=3)), {"no": "issue"}, "junk",
               record(issue=8, last_commit_at=NOW - MIN)]
    rows, states = pl.tick(records, {}, CFG, NOW)
    assert [(r["issue"], r["verdict"], r["action"]) for r in rows] == [(7, "LOOPING", "nudge"), (8, "PROGRESSING", "none")]
    rows2, states2 = pl.tick(records, states, CFG, NOW)
    assert [r["action"] for r in rows2] == ["none", "none"] and states2 == states


def test_cli_tick_saves_state_unless_dry_run(tmp_path):
    state = tmp_path / "state.json"
    stdin = json.dumps([record(issue=7, transcript=transcript(max_identical_calls=3))])
    base = [sys.executable, str(SCRIPT), "tick", "--state", str(state),
            "--config", str(tmp_path / "absent.json"), "--now", str(NOW)]
    dry = subprocess.run(base + ["--dry-run"], input=stdin, capture_output=True, text=True, check=True)
    assert json.loads(dry.stdout)[0]["action"] == "nudge" and not state.exists()
    real = subprocess.run(base, input=stdin, capture_output=True, text=True, check=True)
    assert json.loads(real.stdout)[0]["action"] == "nudge"
    again = subprocess.run(base, input=stdin, capture_output=True, text=True, check=True)
    assert json.loads(again.stdout)[0]["action"] == "none"
    bad = subprocess.run(base, input="{}", capture_output=True, text=True)
    assert bad.returncode == 2 and "JSON array" in bad.stderr


# ── review round 1 ────────────────────────────────────────────────────────────

def test_overbudget_needs_no_transcript():
    assert pl.classify(record(transcript=None, cost=100, median_cost=1), CFG, NOW)[0] == "OVERBUDGET"
    assert pl.classify(record(transcript=None, cost=5, median_cost=1), CFG, NOW)[0] == "UNKNOWN"


def test_restaffed_worker_gets_a_window_before_escalation():
    actions, state = run([(0, "LOOPING"), (90, "LOOPING"), (105, "LOOPING"), (180, "LOOPING")])
    assert actions == ["nudge", "restaff", "wait", "escalate"]
    assert state["restaffs"] == 1


@pytest.mark.parametrize("bad", ["inf", "nan", float("inf"), float("nan"), "-Infinity"])
def test_non_finite_times_are_ignored(bad):
    assert pl.to_epoch(bad) is None
    assert pl.classify(record(last_commit_at=bad, cost=bad, median_cost=1), CFG, NOW)[0] == "LONG_BUT_HONEST"


class OldDatetime(datetime.datetime):
    """datetime as Python 3.10 and older parse it: an offset needs its colon and a fraction has 3 or 6 digits."""

    @classmethod
    def fromisoformat(cls, text):
        if not re.fullmatch(r"\d{4}-\d\d-\d\d(.\d\d:\d\d(:\d\d(\.\d{3}(\d{3})?)?)?([+-]\d\d:\d\d)?)?", text):
            raise ValueError(f"Invalid isoformat string: {text!r}")
        return super().fromisoformat(text)


@pytest.mark.parametrize("raw, want", [
    ("2026-01-01T00:00:00.000+0000", 1767225600),
    ("2026-01-01T09:30:00.000-0530", 1767279600),
    ("2026-01-01T00:00:00.88Z", 1767225600.88),
    ("2026-01-01T00:00:00.1234567Z", 1767225600.123456),
])
def test_a_jira_or_ado_time_reads_the_same_on_an_old_python(monkeypatch, raw, want):
    """#743: Jira writes an offset without a colon and Azure DevOps a fraction of any length."""
    monkeypatch.setattr(pl._dt, "datetime", OldDatetime)
    with pytest.raises(ValueError):
        pl._dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))   # the stand-in refuses what an old Python refuses
    assert pl.to_epoch(raw) == pytest.approx(want, abs=1e-6)


def test_corrupt_state_entry_does_not_crash():
    action, state = pl.next_action({"restaffs": None, "rung": "bogus"}, "LOOPING", "P2", NOW, CFG)
    assert action == "nudge" and state["restaffs"] == 0


def test_unreadable_state_file_warns(tmp_path, capsys):
    (tmp_path / "bad.json").write_text("{oops")
    assert pl.load_state(str(tmp_path / "bad.json")) == {}
    assert "unreadable" in capsys.readouterr().err


def test_a_new_claim_starts_a_fresh_ladder():
    first = record(issue=7, claimed_at=NOW - 500 * MIN, transcript=transcript(max_identical_calls=3), cost=100, median_cost=1)
    rows, states = pl.tick([first], {}, CFG, NOW)
    assert rows[0]["action"] == "escalate"
    reclaimed = dict(first, claimed_at=NOW + 5 * MIN, cost=None)
    rows, states = pl.tick([reclaimed], states, CFG, NOW + 10 * MIN)
    assert rows[0]["action"] == "nudge" and states["7"]["restaffs"] == 0
    # The same claim keeps its ladder.
    rows, _ = pl.tick([reclaimed], states, CFG, NOW + 20 * MIN)
    assert rows[0]["action"] == "wait"


def test_a_claim_time_appearing_later_keeps_the_ladder():
    rec = record(issue=1, claimed_at=None, transcript=transcript(max_identical_calls=9))
    rows, states = pl.tick([rec], {}, CFG, NOW)
    rows, _ = pl.tick([dict(rec, claimed_at=NOW - 100 * MIN)], states, CFG, NOW + 10 * MIN)
    assert rows[0]["action"] == "wait"
