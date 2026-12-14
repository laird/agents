"""Weekly reporting of idle intervals from the train's daemon tick journal."""

import json
import os

from test_landing_timings import report


def test_week_splits_observed_idle_time_and_clips_to_week(tmp_path):
    journal = tmp_path / "daemon-ticks.jsonl"
    ticks = [
        ("2026-11-15T23:59:30Z", 1, "idle", "2 held: red master #1"),
        ("2026-11-16T00:00:30Z", 1, "idle", ""),
        ("2026-11-16T00:01:30Z", 1, "paused", "maintenance"),
        ("2026-11-16T00:02:30Z", 1, "launching", ""),
        ("2026-11-16T00:12:00Z", 1, "idle", ""),
        ("2026-11-16T00:20:00Z", 1, "train-live", ""),
        ("2026-11-16T00:20:30Z", 1, "idle", ""),
        ("2026-11-16T00:21:30Z", 2, "train-live", ""),
        ("2026-11-22T23:59:30Z", 2, "paused", "maintenance"),
        ("2026-11-23T00:00:30Z", 2, "stopped", ""),
    ]
    journal.write_text("".join(json.dumps(dict(ts=ts, pid=pid, verdict=verdict, note=note, interval=60)) + "\n"
                               for ts, pid, verdict, note in ticks))
    args = ("--week", "2026-11-16", "--log", os.devnull, "--tracker", "off", "--ci", "off", "--loop", "off")
    env = {"AUTOCODER_TRAIN_STATE": str(tmp_path)}
    result = report(*args, "--json", env=env)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["train_idle_minutes"] == {
        "red_hold": 0.5, "no_launchable_item": 2, "paused": 1.5,
    }
    result = report(*args, env=env)
    assert result.returncode == 0, result.stderr
    assert "Train idle minutes: red hold 0.50, no launchable item 2.00, paused 1.50" in result.stdout


def test_week_without_tick_journal_shows_zeroes(tmp_path):
    result = report("--week", "2026-11-16", "--log", os.devnull, "--tracker", "off", "--ci", "off",
                    "--loop", "off", "--train-ticks", str(tmp_path / "missing"))
    assert result.returncode == 0, result.stderr
    assert "Train idle minutes: red hold 0.00, no launchable item 0.00, paused 0.00" in result.stdout


# ── progress watchdog (#605, sub-task of #602) ────────────────────────────
WEEK = ("--week", "2026-11-16", "--log", os.devnull, "--tracker", "off", "--ci", "off", "--loop", "off")


def progress_ledger(path):
    def ev(ts, event, issue, verdict=None, repo=None):
        row = {"ts": ts, "event": event, "issue": issue, "worker": "w1"}
        if verdict:
            row["detail"] = {"verdict": verdict, "evidence": "3x same call", "cost": 4.2}
        if repo:
            row["repo"] = repo
        return json.dumps(row) + "\n"
    path.write_text("".join([
        ev("2026-11-17T10:00:00Z", "progress-flagged", 11, "LOOPING"),
        ev("2026-11-17T10:00:00Z", "progress-nudged", 11),
        ev("2026-11-17T11:30:00Z", "progress-restaffed", 11),
        ev("2026-11-18T09:00:00Z", "progress-flagged", 12, "CONTEXT_SATURATED"),
        ev("2026-11-18T09:30:00Z", "progress-refreshed", 12),
        ev("2026-11-19T09:00:00Z", "progress-flagged", 13, "OVERBUDGET"),
        ev("2026-11-19T09:00:00Z", "progress-escalated", 13),
        ev("2026-11-20T09:00:00Z", "progress-flagged", 14, "OVERSPENDING"),   # flagged, never acted on
        ev("2026-11-10T09:00:00Z", "progress-flagged", 15, "LOOPING"),       # the week before: out of window
        ev("2026-11-17T09:00:00Z", "claimed", 11),                           # not a progress event
        "not json\n",
    ]))


def test_week_counts_progress_events_and_splits_stuck_from_full(tmp_path):
    ledger = tmp_path / "issue-events.jsonl"
    progress_ledger(ledger)
    r = report(*WEEK, "--issue-events", str(ledger), "--train-ticks", str(tmp_path / "none"), "--json")
    assert r.returncode == 0, r.stderr
    pw = json.loads(r.stdout)["progress"]
    assert pw["events"] == {"progress-flagged": 4, "progress-nudged": 1, "progress-refreshed": 1,
                            "progress-restaffed": 1, "progress-escalated": 1}
    assert (pw["stuck"], pw["full"], pw["other"]) == ([11, 13, 14], [12], [])
    # #11 acted on at once, #12 after 0.5 h, #13 at once; #14 never: 4 + 3.5 + 4.
    assert pw["acted_on"] == 3 and pw["hours_saved_estimate"] == 11.5


def test_week_page_labels_the_hours_saved_as_an_estimate_with_its_basis(tmp_path):
    ledger = tmp_path / "issue-events.jsonl"
    progress_ledger(ledger)
    r = report(*WEEK, "--issue-events", str(ledger), "--train-ticks", str(tmp_path / "none"), "--progress-stall-hours", "2")
    assert r.returncode == 0, r.stderr
    line = next(x for x in r.stdout.splitlines() if x.startswith("- Progress watchdog:"))
    assert "flagged 4, nudged 1, refreshed 1, re-staffed 1, escalated 1" in line
    assert "stuck 3 (#11, #13, #14), full 1 (#12)" in line
    assert "hours saved (estimate): 5.5 h" in line          # 2 + 1.5 + 2
    assert "would otherwise have stalled 2 h, less the time from flag to action" in line


def test_week_with_no_progress_events_says_none(tmp_path):
    ledger = tmp_path / "issue-events.jsonl"
    ledger.write_text(json.dumps({"ts": "2026-11-17T09:00:00Z", "event": "claimed", "issue": 1, "worker": "w"}) + "\n")
    for events in (str(ledger), str(tmp_path / "missing.jsonl")):
        r = report(*WEEK, "--issue-events", events, "--train-ticks", str(tmp_path / "none"))
        assert r.returncode == 0, r.stderr
        assert "- Progress watchdog: none (no progress-watchdog lifecycle event in the window)" in r.stdout
