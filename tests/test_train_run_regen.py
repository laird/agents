"""merge train runner tests (train_run_regen.py): regeneration attribution (#557, #561) and lockfile checks (#547).

The fixture (Fx, the scripted gate) is train_run_fx.py."""

from __future__ import annotations

import re
import time

import pytest

from train_run_fx import Fx, fx, Path, R, sh, T, tips  # noqa: F401 - `fx` is the fixture


# ── #557: the attribution's cost: halving, one toolchain prepare, timed passes ──────────
COUNTING_REGEN = 'echo regen >> "$FX_STATE/regens"; '


def regens(fx):
    p = fx.state / "regens"
    return len(p.read_text().split()) if p.exists() else 0


def attribute_directly(fx, n, fail_when, search="halving"):
    return attribute_directly_with(fx, n, fail_when, search=search)


def attribute_directly_with(fx, n, fail_when, search="halving", prepare='echo prep >> "$FX_STATE/preps"', regen_needs=None):
    """attribute_regeneration on n members, called as regenerate() calls it after a failed assembly: the scratch
    already prepared, every member's tip in the repo. `fail_when` is the hook's failing test. Returns (the
    returned issues, the log lines, the issues, the hook runs)."""
    issues = fx.members(n)
    fx.train["attributeSearch"] = search
    fx.train["hooks"] = {"prepareScratch": prepare}
    fx.write_config()
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    c = cyc.cfg
    T.git(c.repo, "fetch", "-q", c.remote)
    scratch = T.scratch_prepare(c)
    base = T.git(c.repo, "rev-parse", c.ref, check=True).stdout.strip()
    members = [{"issue": str(i), "tip": t, "branch": f"feature/m{k}"} for k, (i, t) in enumerate(zip(issues, tips(fx, n)))]
    hook = COUNTING_REGEN + (f"if ! {regen_needs}; then echo 'no toolchain'; exit 9; fi; " if regen_needs else "") \
        + f"if {fail_when}; then echo 'generator exploded'; exit 3; fi; true"
    returned = cyc.attribute_regeneration(hook, scratch, base, members)
    return [m["issue"] for m in returned], logs, [str(i) for i in issues], regens(fx)


def test_halving_finds_the_culprit_among_six_in_fewer_regenerations_than_one_per_member(fx):
    returned, logs, issues, runs = attribute_directly(fx, 6, "[ -f files/m4.txt ]")
    assert returned == [issues[4]]
    # first half passes, then #3 alone passes, then #4 alone fails, then the base alone passes: 4, not 6
    assert runs == 4, logs
    assert any(f"#{issues[4]} alone fails the regeneration" in ln for ln in logs), logs
    assert any(ln.startswith("regeneration attribution (halving) took ") and "over 4 regeneration(s) for 6 member(s); returned #" + issues[4] in ln
               for ln in logs), logs


def test_halving_follows_the_first_half_when_it_fails(fx):
    returned, logs, issues, runs = attribute_directly(fx, 6, "[ -f files/m0.txt ]")
    assert returned == [issues[0]]
    assert runs == 3, logs           # #0 #1 #2 together fails, #0 alone fails, the base alone passes


def test_every_attribution_pass_logs_its_elapsed_time(fx):
    _, logs, _, runs = attribute_directly(fx, 6, "[ -f files/m4.txt ]")
    passes = [ln for ln in logs if re.search(r"(fails|passes) the regeneration \(\d+s\)$", ln)]
    assert len(passes) == runs == 4, logs


def test_the_toolchain_is_prepared_once_per_attribution_not_once_per_member(fx):
    for search in ("halving", "serial"):
        (fx.state / "preps").unlink(missing_ok=True)
        attribute_directly(fx, 6, "[ -f files/m4.txt ]", search=search)
        assert (fx.state / "preps").read_text().split() == ["prep"], search
        for i in range(6):                      # the next round makes fresh members
            sh("git", "push", "-q", "origin", "--delete", f"feature/m{i}", cwd=fx.work)


def test_an_interaction_neither_half_reproduces_names_nobody(fx):
    returned, logs, _, _ = attribute_directly(fx, 6, "[ -f files/m1.txt ] && [ -f files/m4.txt ]")
    assert returned == []
    assert any("an interaction between members" in ln for ln in logs), logs


def test_a_failure_the_base_reproduces_names_nobody(fx):
    returned, logs, _, _ = attribute_directly(fx, 4, "true")
    assert returned == []
    assert any("the base alone fails the regeneration too" in ln for ln in logs), logs



def test_a_prepare_hook_whose_ignored_output_a_reset_removes_is_run_for_every_pass(fx):
    # #595: the reset drops ignored files too, so ignored toolchain output must also trigger a prepare per pass
    ignore = 'x="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$x")"; grep -qx toolchain.out "$x" 2>/dev/null || echo toolchain.out >> "$x"; '
    returned, logs, issues, runs = attribute_directly_with(fx, 4, "[ -f files/m3.txt ]",
                                               prepare=ignore + 'echo prep >> "$FX_STATE/preps"; echo tool > toolchain.out',
                                               regen_needs="[ -f toolchain.out ]")
    assert any("prepareScratch leaves changes a reset undoes" in ln for ln in logs), logs
    assert len((fx.state / "preps").read_text().split()) == 1 + runs
    assert returned == [issues[3]], logs


@pytest.mark.parametrize("search", ["halving", "serial"])
def test_a_member_that_does_not_merge_alone_is_left_out_of_the_search(fx, monkeypatch, search):
    real = T.merge_into
    skip = {}

    def merge_into(cfg, scratch, tip, *a, **kw):
        if tip == skip.get("tip"):
            return "conflict", "files/m2.txt"
        return real(cfg, scratch, tip, *a, **kw)

    monkeypatch.setattr(T, "merge_into", merge_into)
    real_members = Fx.members

    def members(self, n, bad=()):
        out = real_members(self, n, bad)
        skip["tip"] = tips(self, n)[2]
        return out

    monkeypatch.setattr(Fx, "members", members)
    # m2 would fail the regeneration, but it never merges alone, so it is never this failure's
    returned, logs, issues, _ = attribute_directly(fx, 6, "[ -f files/m2.txt ] || [ -f files/m5.txt ]", search=search)
    assert returned == [issues[5]], logs
    assert any(f"#{issues[2]} does not merge alone" in ln for ln in logs), logs


@pytest.mark.parametrize("culprit", [0, 2, 3, 5])
def test_halving_and_serial_return_the_same_member_for_one_culprit(fx, culprit):
    found = {}
    for search in ("halving", "serial"):
        (fx.state / "regens").unlink(missing_ok=True)
        returned, _, issues, runs = attribute_directly(fx, 6, f"[ -f files/m{culprit}.txt ]", search=search)
        found[search] = ([issues.index(i) for i in returned], runs)
        for i in range(6):
            sh("git", "push", "-q", "origin", "--delete", f"feature/m{i}", cwd=fx.work)
    assert found["halving"][0] == found["serial"][0] == [culprit]
    assert found["serial"][1] == 6 and found["halving"][1] < 6, found


def test_the_attribution_search_is_a_setting_and_a_wrong_value_falls_back_with_a_warning(fx, capsys):
    assert fx.rc().attribute_search == "halving"
    fx.train["attributeSearch"] = "Serial"
    fx.write_config()
    assert fx.rc().attribute_search == "serial"
    fx.train["attributeSearch"] = "parallel"
    fx.write_config()
    assert fx.rc().attribute_search == "halving"      # --stop and --status still load the config
    assert "train.attributeSearch must be one of halving, serial, not 'parallel'" in capsys.readouterr().err


def test_a_half_that_does_not_merge_together_falls_back_to_each_member_alone(fx, monkeypatch):
    """The culprit m0 sits in the first half, whose members merge alone but not together: the search must not
    pass that half over and name nobody."""
    real = T.merge_into
    tip = {}

    def merge_into(cfg, scratch, t, *a, **kw):
        if t == tip.get(1) and (Path(scratch) / "files/m0.txt").exists():   # m1 onto a tree that holds m0
            return "conflict", "files/shared.txt"
        return real(cfg, scratch, t, *a, **kw)

    real_members = Fx.members

    def members(self, n, bad=()):
        out = real_members(self, n, bad)
        tip.update(enumerate(tips(self, n)))
        return out

    monkeypatch.setattr(T, "merge_into", merge_into)
    monkeypatch.setattr(Fx, "members", members)
    returned, logs, issues, _ = attribute_directly(fx, 4, "[ -f files/m0.txt ]")
    assert returned == [issues[0]], logs
    assert any("do not merge together" in ln and "trying the remaining 4 alone" in ln for ln in logs), logs


def test_a_prepare_hook_whose_output_a_reset_removes_is_run_for_every_pass(fx):
    returned, logs, issues, runs = attribute_directly_with(fx, 4, "[ -f files/m3.txt ]",
                                               prepare='echo prep >> "$FX_STATE/preps"; echo tool > toolchain.out',
                                               regen_needs="[ -f toolchain.out ]")
    assert any("prepareScratch leaves changes a reset undoes" in ln for ln in logs), logs
    assert len((fx.state / "preps").read_text().split()) == 1 + runs
    assert returned == [issues[3]], logs     # the hook exits 9 without toolchain.out: a lost toolchain would fail #0 first


@pytest.mark.parametrize("search", ["halving", "serial"])
def test_a_toolchain_that_breaks_mid_attribution_names_nobody(fx, search):
    """Every member fails alone (a broken generator) and prepareScratch fails on the second pass: the failure is
    the toolchain's, never a member that does not merge, so serial's all-fail rule is not skewed into blame."""
    prepare = ('n=$(cat "$FX_STATE/preps" 2>/dev/null | wc -l); echo prep >> "$FX_STATE/preps"; '
               'echo tool > toolchain.out; [ "$n" -ne 2 ]')
    returned, logs, _, _ = attribute_directly_with(fx, 4, "true", search=search, prepare=prepare)
    assert returned == [], logs
    assert any("the scratch toolchain is not working" in ln and "naming nobody" in ln for ln in logs), logs


def test_a_six_member_train_returns_the_culprit_by_halving_and_lands_the_rest(fx):
    issues = fx.members(6)
    fx.train["hooks"] = {"regenerate": COUNTING_REGEN + "if [ -f files/m4.txt ]; then echo 'generator exploded'; exit 3; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert [str(i) for i in cyc.returned_total] == [str(issues[4])]
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 4 + ["OPEN", "CLOSED"]
    assert regens(fx) == 1 + 4 + 1   # the assembled tree, the attribution's 4, the re-assembly without #4


# ── #547: a lockfile that does not install the tree ─────────────────────────────────────
STALE_LOCK = {"package-lock.json": '{"stale": true}\n'}
SYNCED_LOCK = {"package-lock.json": '{"synced": true}\n'}
# a stand-in for `npm ci --ignore-scripts --dry-run`: fails, in npm's words, on a lockfile that is not in sync
LOCK_CHECK = ("grep -q synced package-lock.json || { echo 'npm error `npm ci` can only install packages when your package.json and "
              "package-lock.json are in sync.'; echo 'npm error Missing: left-pad@1.3.0 from lock file'; exit 1; }")


def test_a_member_whose_lockfile_check_fails_alone_is_returned_before_the_train_is_assembled(fx):
    """#547: the check runs on the member merged onto the base alone, before assembly; the member goes back with the
    check's own words and the rest are assembled, regenerated once and gated, with no attribution pass."""
    issues = [fx.member(0), fx.member(1, extra=STALE_LOCK), fx.member(2)]
    fx.train["lockfileChecks"] = {"package-lock.json": LOCK_CHECK}
    fx.train["hooks"] = {"regenerate": 'echo run >> "$FX_STATE/regen-runs"; if grep -qs stale package-lock.json; then exit 1; fi; true'}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and sorted(fx.gates()[0]) == ["files/m0.txt", "files/m2.txt"]
    assert [str(i) for i in cyc.returned_total] == [str(issues[1])]
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]
    said = fx.comments(issues[1])
    assert "Missing: left-pad@1.3.0 from lock file" in said and "before the train was assembled" in said
    assert "dependency-bot" not in said                                # no bot note for a worker's branch
    assert (fx.state / "regen-runs").read_text().split() == ["run"]    # one regeneration, on the assembled tree
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "OPEN", "CLOSED"]


def test_a_lockfile_check_runs_in_the_lockfiles_own_directory_and_a_passing_member_lands(fx):
    issues = [fx.member(0, extra={"web/package-lock.json": '{"synced": true}\n'})]
    fx.train["lockfileChecks"] = {"package-lock.json": f'pwd >> "$FX_STATE/check-cwd"; {LOCK_CHECK}'}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and cyc.returned_total == []
    assert (fx.state / "check-cwd").read_text().strip().endswith("/web")
    assert [fx.state_of(i) for i in issues] == ["CLOSED"]


def test_a_lockfile_check_that_is_not_installed_admits_the_member(fx):
    issues = [fx.member(0, extra=STALE_LOCK)]
    fx.train["lockfileChecks"] = {"package-lock.json": "no-such-package-manager-547 ci --dry-run"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and cyc.returned_total == []
    assert [fx.state_of(i) for i in issues] == ["CLOSED"]


def test_a_lockfile_sync_regeneration_failure_tries_the_lockfile_members_first_and_alone(fx):
    """#547: with no check configured, the assembled regeneration fails naming a lockfile-sync error; the member that
    changes a lockfile is tried alone FIRST and, failing, is returned without a solo run for each other member."""
    issues = [fx.member(0), fx.member(1), fx.member(2, extra=STALE_LOCK), fx.member(3)]
    fx.train["lockfileChecks"] = {}
    fx.train["hooks"] = {"regenerate": 'echo run >> "$FX_STATE/regen-runs"; if grep -qs stale package-lock.json; then '
                                       "echo 'npm error Missing: left-pad@1.3.0 from lock file'; exit 1; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and sorted(fx.gates()[0]) == ["files/m0.txt", "files/m1.txt", "files/m3.txt"]
    assert [str(i) for i in cyc.returned_total] == [str(issues[2])]
    # assembled (fails), the lockfile member alone (fails), the base alone (passes), the rest re-assembled (passes):
    # 4, not 1 + 4 + 1
    assert len((fx.state / "regen-runs").read_text().split()) == 4
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED", "OPEN", "CLOSED"]


def test_a_lockfile_sync_failure_on_a_base_that_fails_alone_blames_nobody(fx):
    """#547: the lockfile-first shortcut stops early only when the base alone passes; a regeneration the base fails too
    is the regeneration's own failure: nobody is returned, and no search follows."""
    issues = [fx.member(0), fx.member(1, extra=STALE_LOCK)]
    fx.train["lockfileChecks"] = {}
    fx.train["hooks"] = {"regenerate": 'echo run >> "$FX_STATE/regen-runs"; echo "npm error Missing: left-pad@1.3.0 from lock file"; exit 1'}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and fx.gates() == [] and cyc.returned_total == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]
    # assembled, the lockfile member alone, the base alone: the base failing too ends it, with no search after
    assert len((fx.state / "regen-runs").read_text().split()) == 3


def test_a_lockfile_check_that_fails_for_another_reason_admits_the_member(fx):
    """#547: no registry, no auth, an engines mismatch: a check failing without saying the lockfile is out of sync is
    not the member's, so the member is admitted unchecked."""
    issues = [fx.member(0, extra=STALE_LOCK)]
    fx.train["lockfileChecks"] = {"package-lock.json": "echo 'npm error code ENOTFOUND registry.npmjs.org'; exit 1"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and cyc.returned_total == []
    assert [fx.state_of(i) for i in issues] == ["CLOSED"]


def test_a_dependency_bot_branch_whose_lockfile_cannot_install_is_told_a_recreate_will_not_fix_it(fx):
    """#547: the bot regenerates the lockfile from the registry, so a recreate makes the same lockfile; the return says
    so, unlike a stale tip, which a recreate does fix."""
    issues = [fx.member(0), fx.member(1, extra=STALE_LOCK, body="Dependency update\n<!-- depbot-pr 41 -->\n")]
    fx.train["lockfileChecks"] = {"package-lock.json": LOCK_CHECK}
    fx.train["depbot"] = {"enabled": True}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and [str(i) for i in cyc.returned_total] == [str(issues[1])]
    said = fx.comments(issues[1])
    assert "dependency-bot PR #41" in said and "cannot fix this" in said and "hand re-bank" in said
    assert fx.state_of(issues[0]) == "CLOSED"


def test_the_default_lockfile_check_is_npms_and_an_empty_object_turns_it_off(fx):
    assert fx.rc().cfg.lockfile_checks == {"package-lock.json": "npm ci --ignore-scripts --dry-run"}
    fx.train["lockfileChecks"] = {}
    fx.write_config()
    assert fx.rc().cfg.lockfile_checks == {}
    fx.train["lockfileChecks"] = {"sub/package-lock.json": "x"}
    fx.write_config()
    with pytest.raises(SystemExit, match="lockfileChecks"):
        fx.rc()

# ── #561: regeneration attribution, likeliest culprit first, serial in parallel scratches ───────
def _add_to_member(fx, n, files):
    """Add `files` to member n's branch (one more commit, pushed): the READY names the branch, so the plan takes it."""
    name = f"feature/m{n}"
    sh("git", "checkout", "-q", name, cwd=fx.work)
    sh("git", "reset", "-q", "--hard", f"origin/{name}", cwd=fx.work)
    for p, c in files.items():
        (fx.work / p).parent.mkdir(parents=True, exist_ok=True)
        (fx.work / p).write_text(c)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"more {n}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)


def _regen_cycle(fx):
    logs = []
    return R.Cycle(fx.rc(), log=logs.append), logs


def test_halving_searches_a_lockfile_member_first_and_skips_the_confirming_pass(fx):
    """#561: the lockfile member, last in plan order, is put in the first half, which halving knows fails, so
    the culprit is found without the pass that confirms one found in a second half."""
    issues = fx.members(4)
    _add_to_member(fx, 3, {"package-lock.json": "{}\n"})
    fx.train["hooks"] = {"regenerate": COUNTING_REGEN + "if [ -f package-lock.json ]; then echo 'lock drift'; exit 3; fi; true"}
    fx.write_config()
    cyc, logs = _regen_cycle(fx)
    assert cyc.run()[0] == 0
    assert any(ln.endswith(f"a generated path: #{issues[3]}") for ln in logs), logs
    took = [ln for ln in logs if ln.startswith("regeneration attribution (halving) took ")]
    # #m3 #m0 together fails, #m3 alone fails, the base alone passes: three passes, none confirming
    assert took and "over 3 regeneration(s) for 4 member(s); returned #" + str(issues[3]) in took[0], took
    assert [str(i) for i in cyc.returned_total] == [str(issues[3])]
    assert len(fx.gates()) == 1 and [fx.on_master(i) for i in range(4)] == [True, True, True, False]


def test_a_project_regen_path_counts_as_a_likely_culprit(fx):
    issues = fx.members(3)
    _add_to_member(fx, 2, {"schema/api.graphql": "type Q { a: Int }\n"})
    fx.train["regenPaths"] = ["schema/**"]
    fx.train["hooks"] = {"regenerate": "if [ -d schema ]; then exit 3; fi; true"}
    fx.write_config()
    cyc, logs = _regen_cycle(fx)
    assert cyc.run()[0] == 0
    assert any(ln.endswith(f"a generated path: #{issues[2]}") for ln in logs), logs
    assert [str(i) for i in cyc.returned_total] == [str(issues[2])]


def test_serial_runs_members_in_parallel_scratches_and_returns_every_culprit(fx):
    """#561: `attributeParallel` workers, each in its own scratch with its toolchain prepared once, return what
    the one-at-a-time search returns."""
    issues = fx.members(4)
    fx.train.update({"attributeSearch": "serial", "attributeParallel": 3})
    fx.train["hooks"] = {"prepareScratch": 'echo prep >> "$FX_STATE/preps"',
                         "regenerate": f'pwd >> "{fx.state}/regen-dirs"; '
                                       "if [ -f files/m1.txt ] || [ -f files/m3.txt ]; then exit 3; fi; true"}
    fx.write_config()
    cyc, logs = _regen_cycle(fx)
    assert cyc.run()[0] == 0
    scratch = str(fx.rc().cfg.scratch)
    assert {f"{scratch}-attr1", f"{scratch}-attr2"} <= set((fx.state / "regen-dirs").read_text().split())
    assert sorted(str(i) for i in cyc.returned_total) == sorted([str(issues[1]), str(issues[3])])
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1) and not fx.on_master(3)


def test_serial_runs_one_member_at_a_time_at_the_load_cap(fx, monkeypatch):
    fx.members(3)
    fx.train.update({"attributeSearch": "serial", "attributeParallel": 3, "attributeMaxLoad": 2})
    fx.train["hooks"] = {"regenerate": f'pwd >> "{fx.state}/regen-dirs"; if [ -f files/m1.txt ]; then exit 3; fi; true'}
    fx.write_config()
    monkeypatch.setattr(R.os, "getloadavg", lambda: (5.0, 5.0, 5.0))
    cyc, logs = _regen_cycle(fx)
    assert cyc.run()[0] == 0
    assert any("host load 5.0 is at the cap (2); one member at a time" in ln for ln in logs), logs
    assert not any(d.endswith("-attr1") for d in (fx.state / "regen-dirs").read_text().split())


def test_the_attribution_config_keys_are_read_with_their_defaults(fx):
    rc = fx.rc()
    assert (rc.attribute_parallel, rc.attribute_max_load, rc.regen_paths) == (1, 0.0, [])
    fx.train.update({"attributeParallel": 4, "attributeMaxLoad": 12.5, "regenPaths": ["db/schema.*"]})
    fx.write_config()
    rc = fx.rc()
    assert (rc.attribute_parallel, rc.attribute_max_load, rc.regen_paths) == (4, 12.5, ["db/schema.*"])


def test_the_likely_culprit_pattern_skips_tests_and_docs_about_generators(fx):
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    assert all(cyc.regen_likely(p) for p in ["web/package-lock.json", "src/generated/api.ts", "scripts/generate_api.py", "gen/x.go"])
    assert not any(cyc.regen_likely(p) for p in ["tests/test_generator.py", "docs/generating-reports.md", "src/general.py"])


def test_a_worker_hook_never_outlives_the_attribution(fx):
    """#561 review: a pass that fails in one worker waits for the hooks the others are running, so none of them
    writes into a scratch the next pass resets."""
    import threading as th
    fx.members(3)
    fx.train.update({"attributeSearch": "serial", "attributeParallel": 3})
    fx.write_config()
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc._passes_lock, cyc._worker_ready, cyc._prepare_each_pass, cyc._attribution_passes = th.Lock(), set(), False, 0
    started, done = [], []

    def slow_or_broken(hook, scratch, base, subset):
        if scratch == cyc.cfg.scratch:
            raise R._ToolchainBroken("prep failed")
        started.append(scratch)
        time.sleep(0.5)
        done.append(scratch)
        return False, None

    cyc._regeneration_pass = slow_or_broken
    c = cyc.cfg
    T.git(c.repo, "fetch", "-q", c.remote)
    base = T.git(c.repo, "rev-parse", c.ref, check=True).stdout.strip()
    batch = [{"issue": str(k), "tip": base} for k in range(3)]
    with pytest.raises(R._ToolchainBroken):
        cyc._passes_alone("true", c.scratch, base, batch)
    # a worker not yet started is cancelled; every worker that started had finished before the call returned
    assert sorted(map(str, done)) == sorted(map(str, started))
    time.sleep(0.6)
    assert sorted(map(str, done)) == sorted(map(str, started))     # and none started afterwards


def test_a_setting_that_is_not_a_number_warns_and_falls_back(fx, capsys):
    fx.train.update({"attributeParallel": "auto", "regenPaths": "schema/**"})
    fx.write_config()
    rc = fx.rc()
    assert rc.attribute_parallel == 1 and rc.regen_paths == ["schema/**"]
    assert "train.attributeParallel must be a number, not 'auto'; using 1" in capsys.readouterr().err


def test_each_worker_scratch_prepares_its_toolchain_once_per_attribution(fx):
    """#561 review: the main scratch once and each worker scratch once, however many batches run."""
    fx.train["attributeParallel"] = 3
    returned, logs, issues, runs = attribute_directly(fx, 5, "[ -f files/m4.txt ]", search="serial")
    assert returned == [issues[4]] and runs == 5
    assert (fx.state / "preps").read_text().split() == ["prep"] * 3, logs
