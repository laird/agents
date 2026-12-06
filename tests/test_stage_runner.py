"""Tests for plugins/autocoder/scripts/stage-runner.py, driven with scripted stages.

Every stage here is a `sleep`, an `echo` or a `false`, so the tests own all timing and the
verdicts: independent stages overlap, declared and barrier ordering holds, a failing stage fails
the run with its failure block before the verdict, the memory budget serialises what does not fit,
a group's wrapper spans its inner stages, and the tree guard catches a mutation after the barrier.
"""

import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

RUNNER = Path(__file__).parent.parent / "plugins/autocoder/scripts/stage-runner.py"


def run(tmp_path, stages, *extra, top=None, expect_rc=None, cwd=None, env=None, name="m"):
    manifest = {"version": 1, "heartbeat_s": 0, **(top or {}), "stages": stages}
    mpath = tmp_path / f"{name}.json"
    mpath.write_text(json.dumps(manifest))
    timings = tmp_path / f"{name}-t.json" if name != "m" else tmp_path / "t.json"
    t0 = time.monotonic()
    p = subprocess.run([sys.executable, str(RUNNER), "--manifest", str(mpath), "--timings", str(timings),
                        "--cwd", str(cwd or tmp_path), *extra], capture_output=True, text=True, timeout=120,
                       env={**os.environ, **(env or {})})
    p.wall = time.monotonic() - t0
    p.timings = json.loads(timings.read_text()) if timings.exists() else None
    if expect_rc is not None:
        assert p.returncode == expect_rc, p.stdout + p.stderr
    return p


def st(name, cmd, **kw):
    return {"name": name, "cmd": cmd, **kw}


def test_independent_stages_overlap_and_serial_does_not(tmp_path):
    stages = [st("a", "sleep 1"), st("b", "sleep 1"), st("c", "sleep 1")]
    par = run(tmp_path, stages, expect_rc=0)
    assert par.wall < 2.3, par.stdout
    ser = run(tmp_path, stages, "--serial", expect_rc=0)
    assert ser.wall >= 3.0, ser.stdout
    assert par.stdout.rstrip().splitlines()[-1].startswith("stage runner: PASS")


def test_needs_orders_a_stage_after_its_prerequisite(tmp_path):
    p = run(tmp_path, [st("a", "sleep 0.6"), st("b", "true", needs=["a"]), st("c", "sleep 0.1")], expect_rc=0)
    s = p.timings["stages"]
    assert s["b"]["start_s"] >= s["a"]["start_s"] + s["a"]["seconds"] - 0.1
    assert s["c"]["start_s"] < s["a"]["start_s"] + s["a"]["seconds"]  # independent c did not wait


def test_exclusive_stage_is_a_barrier(tmp_path):
    p = run(tmp_path, [st("a", "sleep 0.5"), st("b", "sleep 0.5"),
                       st("barrier", "sleep 0.3", exclusive=True),
                       st("c", "sleep 0.5"), st("d", "sleep 0.5")], expect_rc=0)
    s = p.timings["stages"]
    end = lambda n: s[n]["start_s"] + s[n]["seconds"]  # noqa: E731
    assert s["barrier"]["start_s"] >= max(end("a"), end("b")) - 0.1
    assert min(s["c"]["start_s"], s["d"]["start_s"]) >= end("barrier") - 0.1
    assert abs(s["c"]["start_s"] - s["d"]["start_s"]) < 0.3  # c and d still overlap


def test_concurrency_limit_is_respected(tmp_path):
    p = run(tmp_path, [st(n, "sleep 0.5") for n in "abcd"], "--concurrency", "2", expect_rc=0)
    assert p.wall >= 1.0


def test_memory_budget_serialises_stages_that_do_not_fit(tmp_path):
    fits = run(tmp_path, [st("a", "sleep 0.6", memory_mib=400), st("b", "sleep 0.6", memory_mib=400)],
               top={"memory_budget_mib": 1000}, expect_rc=0)
    assert fits.wall < 1.15
    tight = run(tmp_path, [st("a", "sleep 0.6", memory_mib=600), st("b", "sleep 0.6", memory_mib=600)],
                top={"memory_budget_mib": 1000}, expect_rc=0)
    assert tight.wall >= 1.2


def test_stage_larger_than_budget_still_runs_alone(tmp_path):
    p = run(tmp_path, [st("big", "true", memory_mib=5000)], top={"memory_budget_mib": 1000}, expect_rc=0)
    assert p.timings["stages"]["big"]["status"] == "pass"


def test_stage_sees_its_declared_memory_and_manifest_env(tmp_path):
    p = run(tmp_path, [st("a", 'echo "mem=$AUTOCODER_STAGE_MEMORY_MIB name=$AUTOCODER_STAGE_NAME x=$X"', memory_mib=77)],
            top={"env": {"X": "{run_dir}/f"}}, expect_rc=0)
    assert "mem=77 name=a x=" in p.stdout and "/f" in p.stdout


def test_break_proof_failing_stage_fails_the_run_with_its_output_and_verdict_last(tmp_path):
    p = run(tmp_path, [st("ok", "echo fine"),
                       st("boom", "for i in $(seq 1 40); do echo line$i; done; echo BADTHING; exit 3", tail=5)],
            expect_rc=1)
    lines = p.stdout.splitlines()
    assert lines[-1].startswith("stage runner: FAIL boom (rc=3)")
    assert "BADTHING" in p.stdout and "line1\n" not in p.stdout  # tail only: bounded
    header = next(i for i, ln in enumerate(lines) if ln.startswith("── stage boom: FAIL rc=3"))
    summary = next(i for i, ln in enumerate(lines) if ln.startswith("==="))
    assert header < lines.index("BADTHING") < summary < len(lines) - 1  # failure block, summary, verdict
    assert p.timings["verdict"] == "fail"


def test_failure_cancels_running_stages_and_skips_dependents(tmp_path):
    p = run(tmp_path, [st("slow", "sleep 30"), st("bad", "sleep 0.3; exit 1"),
                       st("after", "true", needs=["bad"]), st("later", "true", needs=["after"])], expect_rc=1)
    assert p.wall < 10
    s = p.timings["stages"]
    assert s["slow"]["status"] == "cancelled" and s["bad"]["status"] == "fail"
    assert s["after"]["status"] == "skipped" and s["later"]["status"] == "skipped"
    assert "── stage slow: CANCELLED" in p.stdout


def test_on_failure_finish_lets_running_stages_end(tmp_path):
    p = run(tmp_path, [st("slow", "sleep 1; echo done-slow"), st("bad", "exit 1"),
                       st("never", "true", needs=["bad"])], top={"on_failure": "finish"}, expect_rc=1)
    assert p.timings["stages"]["slow"]["status"] == "pass" and "done-slow" in p.stdout


def test_output_is_in_manifest_order_whatever_finishes_first(tmp_path):
    p = run(tmp_path, [st("first", "sleep 0.8; echo FIRST"), st("second", "echo SECOND")], expect_rc=0)
    assert p.stdout.index("FIRST") < p.stdout.index("SECOND")


def test_pass_block_keeps_only_the_tail(tmp_path):
    p = run(tmp_path, [st("noisy", "seq 1 100", tail=3)], expect_rc=0)
    assert "\n98\n99\n100\n" in p.stdout and "\n97\n" not in p.stdout


def test_stage_pipefail_is_on(tmp_path):
    run(tmp_path, [st("p", "false | cat")], expect_rc=1)


def test_a_stage_that_cannot_start_is_a_failure(tmp_path):
    p = run(tmp_path, [st("x", "exit 127")], expect_rc=1)
    assert "rc=127" in p.stdout


def test_timeout_kills_a_dead_stage(tmp_path):
    p = run(tmp_path, [st("hang", "sleep 60", timeout_s=1)], expect_rc=1)
    assert p.wall < 10 and "timeout" in p.stdout


def test_heartbeat_prints_while_ordered_output_waits(tmp_path):
    p = run(tmp_path, [st("slow", "sleep 2.5")], top={"heartbeat_s": 1}, expect_rc=0)
    assert "… still running: slow" in p.stdout


def test_group_wrapper_spans_inner_stages_and_inner_stages_overlap(tmp_path):
    group = {"name": "db", "wrapper": "env WRAPPED=yes bash -c {inner}",
             "stages": [st("t1", 'echo "t1 sees $WRAPPED"; sleep 0.7'), st("t2", 'echo "t2 sees $WRAPPED"; sleep 0.7')]}
    p = run(tmp_path, [group], expect_rc=0)
    assert "t1 sees yes" in p.stdout and "t2 sees yes" in p.stdout
    assert p.wall < 1.6
    assert "stage runner [db]: PASS" in p.stdout


def test_group_failure_fails_the_outer_run_with_the_inner_block(tmp_path):
    group = {"name": "db", "wrapper": "bash -c {inner}", "stages": [st("t", "echo INNER-BAD; exit 4")]}
    p = run(tmp_path, [group], expect_rc=1)
    assert "INNER-BAD" in p.stdout and p.stdout.splitlines()[-1].startswith("stage runner: FAIL db")


def test_wrapper_that_fails_before_running_inner_fails_the_group(tmp_path):
    group = {"name": "db", "wrapper": "false {inner}", "stages": [st("t", "true")]}
    run(tmp_path, [group], expect_rc=1)


def _git_repo(path: Path) -> None:
    for cmd in (["init", "-q"], ["config", "user.email", "t@example.com"], ["config", "user.name", "t"]):
        subprocess.run(["git", "-C", str(path), *cmd], check=True)
    (path / "tracked.txt").write_text("one\n")
    subprocess.run(["git", "-C", str(path), "add", "tracked.txt"], check=True)
    subprocess.run(["git", "-C", str(path), "commit", "-qm", "init"], check=True)


def test_tree_guard_passes_when_the_mutation_is_in_an_exclusive_stage(tmp_path):
    repo = tmp_path / "r"; repo.mkdir(); _git_repo(repo)
    p = run(tmp_path, [st("regen", "echo two > tracked.txt", exclusive=True), st("a", "true"), st("b", "true")],
            top={"tree_guard": True}, cwd=repo, expect_rc=0)
    assert p.timings["verdict"] == "pass"


def test_tree_guard_fails_when_a_stage_after_the_barrier_changes_the_tree(tmp_path):
    repo = tmp_path / "r"; repo.mkdir(); _git_repo(repo)
    p = run(tmp_path, [st("barrier", "true", exclusive=True), st("sneaky", "echo two > tracked.txt")],
            top={"tree_guard": True}, cwd=repo, expect_rc=1)
    assert "tree guard FAILED" in p.stdout and "declared exclusive" in p.stdout
    assert p.stdout.splitlines()[-1].startswith("stage runner: FAIL") and "tree guard" in p.stdout.splitlines()[-1]
    # #552: the failure names the path that changed, not only the two hashes.
    assert "stage runner: tree guard:   now  M tracked.txt" in p.stdout.splitlines()


def test_tree_guard_names_a_status_line_that_went_away(tmp_path):
    repo = tmp_path / "r"; repo.mkdir(); _git_repo(repo)
    (repo / "tracked.txt").write_text("dirty before the run\n")
    p = run(tmp_path, [st("barrier", "true", exclusive=True), st("tidy", "git checkout -q -- tracked.txt")],
            top={"tree_guard": True}, cwd=repo, expect_rc=1)
    assert "stage runner: tree guard:   was  M tracked.txt" in p.stdout.splitlines()


def test_tree_guard_caps_the_path_list_and_counts_the_rest(tmp_path):
    repo = tmp_path / "r"; repo.mkdir(); _git_repo(repo)
    for i in range(45):
        (repo / f"f{i:02d}.txt").write_text("x\n")
    subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
    subprocess.run(["git", "-C", str(repo), "commit", "-qm", "many"], check=True)
    p = run(tmp_path, [st("barrier", "true", exclusive=True), st("touch", "for f in f*.txt; do echo y >> $f; done")],
            top={"tree_guard": True}, cwd=repo, expect_rc=1)
    listed = [ln for ln in p.stdout.splitlines() if ln.startswith("stage runner: tree guard:   ")]
    assert len(listed) == 41 and listed[-1] == "stage runner: tree guard:   ... and 5 more"


def test_tree_guard_catches_a_commit_by_a_stage(tmp_path):
    repo = tmp_path / "r"; repo.mkdir(); _git_repo(repo)
    p = run(tmp_path, [st("c", "echo two > tracked.txt && git commit -qam x")], top={"tree_guard": True},
            cwd=repo, expect_rc=1)
    assert "tree guard FAILED" in p.stdout
    assert "stage runner: tree guard:   committed M tracked.txt" in p.stdout.splitlines()


@pytest.mark.parametrize("manifest,needle", [
    ({"version": 1, "stages": [st("a", "true"), st("a", "true")]}, "duplicate"),
    ({"version": 1, "stages": [st("a", "true", needs=["zzz"])]}, "not a stage here"),
    ({"version": 1, "stages": [st("a", "true", needs=["b"]), st("b", "true", needs=["a"])]}, "cycle"),
    ({"version": 1, "stages": [st("a", "true", needs=["b"]), st("b", "true", exclusive=True)]}, "cycle"),
    ({"version": 1, "stages": [st("a", "true", tial=3)]}, "unknown stage key"),
    ({"version": 1, "bogus": 1, "stages": [st("a", "true")]}, "unknown key"),
    ({"version": 2, "stages": [st("a", "true")]}, "version must be 1"),
    ({"version": 1, "stages": []}, "non-empty"),
    ({"version": 1, "stages": [{"name": "g", "wrapper": "no inner", "stages": [st("a", "true")]}]}, "{inner}"),
    ({"version": 1, "stages": [{"name": "bad name", "cmd": "true"}]}, "name"),
])
def test_manifest_errors_exit_2_before_anything_runs(tmp_path, manifest, needle):
    (tmp_path / "m.json").write_text(json.dumps(manifest))
    p = subprocess.run([sys.executable, str(RUNNER), "--manifest", str(tmp_path / "m.json")],
                       capture_output=True, text=True)
    assert p.returncode == 2 and needle in p.stderr, p.stderr


def test_missing_manifest_exits_2(tmp_path):
    p = subprocess.run([sys.executable, str(RUNNER), "--manifest", str(tmp_path / "nope.json")], capture_output=True, text=True)
    assert p.returncode == 2 and "cannot read manifest" in p.stderr


def test_only_runs_the_named_stage_with_its_prerequisites(tmp_path):
    p = run(tmp_path, [st("a", "echo A"), st("b", "echo B", needs=["a"]), st("c", "echo C")], "--only", "b", expect_rc=0)
    assert "A" in p.stdout and "B" in p.stdout and "── stage c" not in p.stdout


def test_list_commands_includes_group_wrapper_and_inner_commands(tmp_path):
    m = {"version": 1, "stages": [st("a", "cmd-a"), {"name": "g", "wrapper": "wrap {inner}", "stages": [st("i", "cmd-inner")]}]}
    (tmp_path / "m.json").write_text(json.dumps(m))
    p = subprocess.run([sys.executable, str(RUNNER), "--manifest", str(tmp_path / "m.json"), "--list-commands"],
                       capture_output=True, text=True)
    assert p.stdout.split("\n")[:3] == ["cmd-a", "wrap {inner}", "cmd-inner"]


def test_stage_args_turns_timings_into_landing_batch_words(tmp_path):
    p = run(tmp_path, [st("a", "sleep 0.2"), st("b", "true")], expect_rc=0, env={"AUTOCODER_LOADAVG_FILE": str(tmp_path / "none")})
    q = subprocess.run([sys.executable, str(RUNNER), "--stage-args", str(tmp_path / "t.json")], capture_output=True, text=True)
    assert q.stdout.split() == ["--stage", "a=0", "--stage", "b=0"]


# ── host load columns (issue: host overload separable from slow code) ─────────────────────────
def test_load_columns_are_recorded_per_stage_and_printed(tmp_path):
    la = tmp_path / "loadavg"
    la.write_text("12.50 8.00 4.00 1/900 1\n")
    p = run(tmp_path, [st("a", f"sleep 0.3; echo '41.20 30.00 20.00 2/900 1' > {la}"), st("b", "true", needs=["a"])],
            expect_rc=0, env={"AUTOCODER_LOADAVG_FILE": str(la)})
    s = p.timings["stages"]
    assert s["a"]["load1_start"] == 12.5 and s["a"]["load1_end"] == 41.2
    assert s["b"]["load1_start"] == 41.2 and s["b"]["load1_end"] == 41.2
    assert s["a"]["host_exclusive_wait_s"] is None
    assert "load 12.50->41.20" in p.stdout and "load 41.20->41.20" in p.stdout
    q = subprocess.run([sys.executable, str(RUNNER), "--stage-args", str(tmp_path / "t.json")], capture_output=True, text=True)
    assert q.stdout.split() == ["--stage", "a=0", "--stage", "b=0",
                                "--stage-load", "a=12.50:41.20", "--stage-load", "b=41.20:41.20"]


def test_load_columns_are_null_and_silent_when_the_host_has_none(tmp_path):
    p = run(tmp_path, [st("a", "true")], expect_rc=0, env={"AUTOCODER_LOADAVG_FILE": str(tmp_path / "missing")})
    assert p.timings["stages"]["a"]["load1_start"] is None and p.timings["stages"]["a"]["load1_end"] is None
    assert "load " not in p.stdout
    q = subprocess.run([sys.executable, str(RUNNER), "--stage-args", str(tmp_path / "t.json")], capture_output=True, text=True)
    assert q.stdout.split() == ["--stage", "a=0"]


def test_stage_args_reads_a_timings_file_from_before_the_load_columns(tmp_path):
    old = tmp_path / "old.json"
    old.write_text(json.dumps({"v": 1, "verdict": "pass", "wall_s": 3, "stages": {
        "build": {"seconds": 1.4, "status": "pass"}, "skipped": {"seconds": None, "status": "skipped"}}}))
    q = subprocess.run([sys.executable, str(RUNNER), "--stage-args", str(old)], capture_output=True, text=True)
    assert q.returncode == 0 and q.stdout.split() == ["--stage", "build=1"]


# ── host-exclusive stages: one at a time host-wide, the gate ahead of a preflight ──────────────
def wait_until(cond, timeout=20.0):
    t0 = time.monotonic()
    while not cond():
        assert time.monotonic() - t0 < timeout, "condition not met in time"
        time.sleep(0.05)


def budget_env(tmp_path, role=None):
    env = {"AUTOCODER_PREFLIGHT_DIR": str(tmp_path / "budget"), "AUTOCODER_HOST_EXCLUSIVE_POLL_S": "0.1",
           "AUTOCODER_HOST_EXCLUSIVE_WAIT_MAX_S": "30", "AUTOCODER_LOADAVG_FILE": str(tmp_path / "no-loadavg")}
    if role:
        env["AUTOCODER_HOST_EXCLUSIVE_ROLE"] = role
    return env


def test_host_exclusive_must_be_a_boolean(tmp_path):
    p = run(tmp_path, [st("types", "true", host_exclusive="yes")], expect_rc=2)
    assert "host_exclusive must be true or false" in p.stderr


def test_host_exclusive_is_listed(tmp_path):
    p = run(tmp_path, [st("types", "true", host_exclusive=True), st("lint", "true")], "--list", expect_rc=0)
    assert "types\tstage, host-exclusive\t" in p.stdout and "lint\tstage\t" in p.stdout


def test_host_exclusive_stages_of_two_runners_never_overlap_and_the_wait_is_reported_apart(tmp_path):
    order, go_file = tmp_path / "order", tmp_path / "go"
    lock_dir = tmp_path / "budget" / "exclusive"
    # Runner one holds the lock until go_file exists, so the test decides how long runner two waits.
    stage = (f"echo start-$AUTOCODER_STAGE_NAME-$RUNNER_TAG >> {order}; until [ -e {go_file} ]; do sleep 0.05; done; "
             f"sleep 0.3; echo end-$AUTOCODER_STAGE_NAME-$RUNNER_TAG >> {order}")
    results = {}

    def go(tag, name):
        results[tag] = run(tmp_path, [st("types", stage, host_exclusive=True)], expect_rc=0, name=name,
                           env={**budget_env(tmp_path, "gate"), "RUNNER_TAG": tag})   # gate: it leaves the wants marker

    t1 = threading.Thread(target=go, args=("one", "r1"))
    t2 = threading.Thread(target=go, args=("two", "r2"))
    try:
        t1.start(); wait_until(lambda: order.exists() and "start-types-one" in order.read_text())
        t2.start(); wait_until(lambda: list(lock_dir.glob("types.lock.wants.*")))   # runner two is in line
        time.sleep(2.2)   # over 2 s, so runner two's whole-second wait (date +%s) is always >= 1
    finally:
        go_file.touch()   # a failed wait must not leave runner one's loop holding the lock
    t1.join(); t2.join()
    lines = order.read_text().split()
    assert lines[0] == "start-types-one" and lines[1] == "end-types-one", lines   # never interleaved
    assert lines[2] == "start-types-two" and lines[3] == "end-types-two", lines
    waited = results["two"].timings["stages"]["types"]["host_exclusive_wait_s"]
    assert waited is not None and waited >= 1, results["two"].stdout
    # The helper counts whole seconds (date +%s), so a lock taken at once still reads 1 when a second
    # boundary falls between its start and the take (#469): runner one waited behind nothing, at most one tick.
    assert results["one"].timings["stages"]["types"]["host_exclusive_wait_s"] <= 1
    assert "waited" in results["two"].stdout and "for the host lock" in results["two"].stdout, results["two"].stdout
    assert "stage types: PASS" in results["two"].stdout


def test_gate_role_is_admitted_ahead_of_a_waiting_preflight(tmp_path):
    order = tmp_path / "order"
    lib = RUNNER.parent / "preflight-budget.sh"
    env = budget_env(tmp_path)
    go_file, lock_dir = tmp_path / "go", tmp_path / "budget" / "exclusive"
    holder = subprocess.Popen(["bash", str(lib), "exclusive", "--name", "types", "--role", "preflight", "--",
                               "sh", "-c", f"echo holder >> {order}; until [ -e {go_file} ]; do sleep 0.05; done"],
                              env={**os.environ, **env})
    wait_until(lambda: (lock_dir / "types.lock.holder").exists())
    out = {}

    def go(tag, role):
        out[tag] = run(tmp_path, [st("types", f"echo {tag} >> {order}", host_exclusive=True)], expect_rc=0, name=tag,
                       env=budget_env(tmp_path, role))

    tp = threading.Thread(target=go, args=("preflight", "preflight"))
    tg = threading.Thread(target=go, args=("gate", "gate"))
    tp.start(); time.sleep(1.0)   # the preflight is in line first (its wait is not observable from outside the run dir)
    tg.start(); wait_until(lambda: list(lock_dir.glob("types.lock.wants.*")))   # the gate's marker is
    go_file.touch(); tp.join(); tg.join(); holder.wait()
    assert order.read_text().split() == ["holder", "gate", "preflight"]
    assert "the gate wants it next" in out["preflight"].stdout   # the preflight's stage tail carries the helper's line


def test_host_exclusive_wait_is_not_counted_against_the_stage_timeout(tmp_path):
    lib = RUNNER.parent / "preflight-budget.sh"
    env = budget_env(tmp_path)
    go_file, lock_dir = tmp_path / "go", tmp_path / "budget" / "exclusive"
    holder = subprocess.Popen(["bash", str(lib), "exclusive", "--name", "types", "--role", "preflight", "--",
                               "sh", "-c", f"until [ -e {go_file} ]; do sleep 0.05; done"], env={**os.environ, **env})
    wait_until(lambda: (lock_dir / "types.lock.holder").exists())
    res = {}
    t = threading.Thread(target=lambda: res.update(p=run(tmp_path, [st("types", "sleep 0.2", host_exclusive=True, timeout_s=1)],
                                                         expect_rc=0, env=env)))
    t.start(); wait_until(lambda: list(lock_dir.glob("types.lock.wants.*"))); time.sleep(1.3)   # held past the stage's timeout
    go_file.touch(); t.join(); holder.wait()
    p = res["p"]
    assert p.timings["stages"]["types"]["host_exclusive_wait_s"] >= 1
    assert "exceeded its 1 s timeout" not in p.stdout


def test_conflicting_stages_never_overlap(tmp_path):
    p = run(tmp_path, [st("a", "sleep 0.6", conflicts=["b"]), st("b", "sleep 0.6"), st("c", "sleep 0.6")], expect_rc=0)
    s = p.timings["stages"]
    a_end, b_end = s["a"]["start_s"] + s["a"]["seconds"], s["b"]["start_s"] + s["b"]["seconds"]
    assert s["b"]["start_s"] >= a_end - 0.1 or s["a"]["start_s"] >= b_end - 0.1
    assert abs(s["c"]["start_s"] - min(s["a"]["start_s"], s["b"]["start_s"])) < 0.3  # c overlaps one of them


def test_conflict_with_an_unknown_stage_is_a_manifest_error(tmp_path):
    (tmp_path / "m.json").write_text(json.dumps({"version": 1, "stages": [st("a", "true", conflicts=["zz"])]}))
    p = subprocess.run([sys.executable, str(RUNNER), "--manifest", str(tmp_path / "m.json")], capture_output=True, text=True)
    assert p.returncode == 2 and "conflicts with" in p.stderr


def test_peak_memory_of_a_stage_is_measured(tmp_path):
    p = run(tmp_path, [st("hog", "python3 -c \"b = bytearray(150*1024*1024); import time; time.sleep(2.2)\"")], expect_rc=0)
    assert p.timings["stages"]["hog"]["peak_rss_mib"] >= 100
    assert "peak" in p.stdout


def test_peak_memory_counts_a_nested_runners_stages(tmp_path):
    """A group's inner stages run in sessions of their own; the group's peak must still include them."""
    inner = st("hog", "python3 -c \"b = bytearray(150*1024*1024); import time; time.sleep(2.2)\"")
    p = run(tmp_path, [{"name": "g", "wrapper": "bash -c {inner}", "stages": [inner]}], expect_rc=0)
    assert p.timings["stages"]["g"]["peak_rss_mib"] >= 100


def test_default_tail_applies_to_stages_without_their_own(tmp_path):
    p = run(tmp_path, [st("a", "seq 1 100"), st("b", "seq 1 100", tail=2)], top={"default_tail": 4}, expect_rc=0)
    assert "\n97\n98\n99\n100\n" in p.stdout and "\n99\n100\n" in p.stdout and "\n96\n" not in p.stdout


# ── #560: the same-tree retest of a red tree re-runs only the stages that failed ──────────────
def _retest_stages(log):
    return [
        st("disk", f"echo disk >> {log}", exclusive=True),
        st("build", f"echo build >> {log}"),
        st("unit", f"echo unit >> {log}; env | grep -cE '^AUTOCODER_GATE_RETEST_(STAGES|PASSED)=' || true", needs=["build"]),
        st("lint", f"echo lint >> {log}"),
    ]


def test_retest_runs_only_failed_stages_and_does_not_repeat_a_passed_barrier(tmp_path):
    log = tmp_path / "runs"
    env = {"AUTOCODER_GATE_RETEST_STAGES": "unit", "AUTOCODER_GATE_RETEST_PASSED": "disk,build,lint",
           "AUTOCODER_GATE_RETEST_DIR": str(tmp_path)}
    p = run(tmp_path, _retest_stages(log), env=env, expect_rc=0)
    assert log.read_text().split() == ["build", "unit"], p.stdout
    assert "retest of the stage(s) that failed on the first run of this tree: unit; barrier stage(s) disk" in p.stdout
    assert "── stage disk: PASS on the first run of this tree, not repeated" in p.stdout
    assert p.timings["stages"]["disk"]["status"] == "pass"
    assert "lint" not in p.timings["stages"]
    # the selection is not inherited by the stages themselves (a nested runner, a test of the gate)
    unit_block = p.stdout.split("── stage unit: PASS")[1]
    assert unit_block.splitlines()[1].strip() == "0", p.stdout


def test_retest_runs_a_barrier_that_did_not_pass_on_the_first_run(tmp_path):
    log = tmp_path / "runs"
    env = {"AUTOCODER_GATE_RETEST_STAGES": "unit", "AUTOCODER_GATE_RETEST_PASSED": "build,lint",
           "AUTOCODER_GATE_RETEST_DIR": str(tmp_path)}
    p = run(tmp_path, _retest_stages(log), env=env, expect_rc=0)
    assert log.read_text().split() == ["disk", "build", "unit"], p.stdout


def test_retest_selection_is_ignored_in_another_worktree(tmp_path):
    log = tmp_path / "runs"
    env = {"AUTOCODER_GATE_RETEST_STAGES": "unit", "AUTOCODER_GATE_RETEST_DIR": str(tmp_path / "elsewhere")}
    p = run(tmp_path, _retest_stages(log), env=env, expect_rc=0)
    assert sorted(log.read_text().split()) == ["build", "disk", "lint", "unit"], p.stdout
    assert p.stdout.splitlines()[0].startswith("stage runner: 4 stage(s)"), p.stdout  # no selection line first


def test_retest_naming_an_unknown_stage_runs_every_stage(tmp_path):
    log = tmp_path / "runs"
    p = run(tmp_path, _retest_stages(log), env={"AUTOCODER_GATE_RETEST_STAGES": "nope"}, expect_rc=0)
    assert sorted(log.read_text().split()) == ["build", "disk", "lint", "unit"], p.stdout
    assert "the retest names stage(s) nope that" in p.stdout


def test_explicit_only_wins_over_the_retest_selection(tmp_path):
    log = tmp_path / "runs"
    p = run(tmp_path, _retest_stages(log), "--only", "lint", env={"AUTOCODER_GATE_RETEST_STAGES": "unit"}, expect_rc=0)
    assert log.read_text().split() == ["disk", "lint"], p.stdout  # the barrier comes with it, as --only does


def test_stage_status_prints_each_stage_and_its_status(tmp_path):
    run(tmp_path, [st("a", "true"), st("b", "false")], top={"on_failure": "finish"}, expect_rc=1)
    out = subprocess.run([sys.executable, str(RUNNER), "--stage-status", str(tmp_path / "t.json")],
                         capture_output=True, text=True, check=True).stdout
    assert out.splitlines() == ["a\tpass", "b\tfail"]


def test_retest_does_not_bring_the_stages_before_a_passed_barrier(tmp_path):
    # [build, gate(exclusive), unit]: unit needs gate, gate needs build. Bringing build without the barrier
    # running would start build beside unit, dropping the order the barrier gave them.
    log = tmp_path / "runs"
    stages = [st("build", f"echo build >> {log}"), st("gate", f"echo gate >> {log}", exclusive=True),
              st("unit", f"echo unit >> {log}")]
    env = {"AUTOCODER_GATE_RETEST_STAGES": "unit", "AUTOCODER_GATE_RETEST_PASSED": "build,gate",
           "AUTOCODER_GATE_RETEST_DIR": str(tmp_path)}
    p = run(tmp_path, stages, env=env, expect_rc=0)
    assert log.read_text().split() == ["unit"], p.stdout
