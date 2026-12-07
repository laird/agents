"""merge train run (train_run.py, merge-train-run.py): assembly, the gate, publish and close-out, and the
red-batch rules, over a real git fixture repo, the file issue backend and a SCRIPTED gate.

The scripted gate (`gate.sh`, written per fixture) stands in for merge-to-integration.sh and keeps its
contract: exit 0 plus a `merged into` line mean the tree landed (here: a fast-forward push to master);
anything else is red, with an `::error::` line. A member is bad when it adds a file under `bad/`; the red
line names no path unless the fixture asks it to. `infra.script` lists outcomes consumed one per gate
(`infra` = an INFRASTRUCTURE refusal). A tree with no change against master gets the real gate's empty-rebase
line ("dropped every commit as already upstream") and exit 1, as merge-to-integration.sh prints it. `gates.log` records, per gate, the files the tree adds to master.
With `squash` present the gate lands the way merge-to-integration.sh lands a branch that holds merge
commits (every train does): ONE squash commit on master, no member tip in its history; `squash-omit`
lists paths left out of that commit (a landing that did not carry a member's work).
"""

from __future__ import annotations

import dataclasses
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest
import time

SCRIPTS = Path(__file__).resolve().parent.parent / "plugins" / "autocoder" / "scripts"
sys.path.insert(0, str(SCRIPTS))
import train_lib as T  # noqa: E402
import train_run as R  # noqa: E402

ISSUES_FILE = SCRIPTS / "issues-file.py"
CLI = SCRIPTS / "merge-train-run.py"

GATE = r"""#!/bin/bash
cd "$FX_WORK" || exit 9
git fetch -q origin "$1" || { echo "::error::gate: cannot fetch $1"; exit 9; }
TIP=$(git rev-parse FETCH_HEAD)
git fetch -q origin master
changed=$(git diff --name-only origin/master "$TIP" | sort | tr '\n' ' ')
printf '%s\n' "$changed" >> "$FX_STATE/gates.log"
printf '%s|%s\n' "${AUTOCODER_LANDING_BATCH:-}" "${AUTOCODER_LANDING_MEMBERS:-}" >> "$FX_STATE/gate-env.log"
printf '%s\n' "${AUTOCODER_LANDING_REPO:-}" >> "$FX_STATE/gate-repo.log"
if [ -s "$FX_STATE/infra.script" ]; then
  first=$(head -1 "$FX_STATE/infra.script"); sed -i 1d "$FX_STATE/infra.script"
  # pass: no scripted outcome for this gate (the line is consumed; the gate judges the tree as usual)
  if [ "$first" = pass ]; then :; fi
  # flaky: the failing files passed on a second run of the same tree (merge-to-integration.sh's FLAKY refusal)
  if [ "$first" = flaky ]; then
    echo "❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s))."
    echo "   Re-running the files that failed on the same tree first: AUTOCODER_GATE_RETEST_FILES=\"t_flaky.test\" (a pass means the failure did not reproduce: flaky, nobody's)"
    echo "merge-to-integration: FLAKY -- t_flaky.test failed on the integrated tree 73ed0986 and passed on a second run of the same tree: the failure did not reproduce, so it is nobody's. NOT pushing."
    echo "::error::FLAKY: \`t_flaky.test\` failed on the integrated tree 73ed0986 and passed on a second run of the same tree"
    exit 3
  fi
  if [ "$first" = infra ]; then
    # a stage's refusal: the real gate's EXIT trap records its own gate-end, so this stub does too
    printf '{"v":1,"ts":"%s","issue":0,"event":"gate-end","detail":{"outcome":"escalated"}}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$AUTOCODER_ISSUE_EVENTS"
    echo "::error::check-disk-space: INFRASTRUCTURE -- full disk (/tmp)"; exit 1
  fi
  # killed: the whole gate dies by SIGKILL (an OOM kill of its scope) with no verdict line and no trap
  if [ "$first" = killed ]; then kill -KILL $$; fi
  # noverdict (#523): the runner prints its stages and exits 1 with no verdict line of its own
  if [ "$first" = noverdict ]; then echo "stage: build ok"; echo "stage: tests running"; exit 1; fi
  # hang (#523): a gate a coordinator stops from outside; it prints an early ❌ line (not a verdict) and waits
  if [ "$first" = hang ]; then
    echo "❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s))."
    touch "$FX_STATE/hanging"; sleep 60 & wait; exit 1
  fi
  # red-base: the plugin's refusal on a red base (the files that failed on the integrated tree fail on master alone too)
  if [ "$first" = red-base ]; then
    echo "❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s))."
    echo "   t_shared.test: fails on origin/master too (red base, not this change's)"
    echo "merge-to-integration: RED-BASE -- origin/master (c44669ae) fails alone too with the same 1 named failure(s) in t_shared.test: red master, not this change's."
    echo "❌ origin/master fails alone too (tree 8eda80f4, the same 1 named failure(s)), and AUTOCODER_MERGE_ON_RED_BASE=0 forbids landing on a red base. NOT pushing."
    exit 2
  fi
  # retest-red-base (#7130): no RED-BASE line (the gate's own comparison of the two runs' named failures
  # disagreed: its summary lines differ only by their wall time), yet every retested file fails on the base too
  if [ "$first" = retest-red-base ]; then
    echo "❌ The integrated tree 73ed0986 names failure(s) origin/master alone does not, so this change broke it (at least these). NOT pushing."
    echo "   t_shared.test: fails on origin/master too (red base, not this change's)"
    echo "   this change only: ::error::run-gate-stages: FAIL (stage runner rc 1; fail wall 1084.7 s; failed: db-tests)"
    echo "   base only:        ::error::run-gate-stages: FAIL (stage runner rc 1; fail wall 78.8 s; failed: db-tests)"
    echo "::error::tests fail on the integrated tree 73ed0986 with failure(s) origin/master alone (tree 8eda80f4) does not have, so this change broke it"
    exit 2
  fi
  # retest-mixed (#7130): one retested file is the base's, another is the change's: the change's red, attributed as before
  if [ "$first" = retest-mixed ]; then
    echo "   t_shared.test: fails on origin/master too (red base, not this change's)"
    echo "   t_mine.test: passes on origin/master (this change's)"
    echo "::error::tests: 1 failed"
    exit 2
  fi
  # land-red-base: the plugin landed anyway on a red base (the default once a sentinel proved green)
  if [ "$first" = land-red-base ]; then
    echo "merge-to-integration: RED-BASE -- origin/master (c44669ae) fails alone too with the same 1 named failure(s) in t_shared.test: red master, not this change's."
    echo "⚠️  origin/master fails alone too (tree 8eda80f4) with the same 1 named failure(s): the integration branch is red independent of this change."
  fi
fi
if [ -z "$changed" ]; then
  # merge-to-integration.sh's own line for a rebase that drops every commit as already upstream
  echo "❌ Rebasing $1 (${TIP:0:8}) dropped every commit as already upstream, but origin/master ($(git rev-parse --short=8 origin/master)) does not carry its change. NOT closing."
  exit 1
fi
# combo (#527): a contract test that fails only when BOTH paths in combo are in the tree, and prints the whole
# registry (the paths in registry) on its error line, so the text names many members
if [ -s "$FX_STATE/combo" ]; then
  n=0; for f in $(cat "$FX_STATE/combo"); do git cat-file -e "$TIP:$f" 2>/dev/null && n=$((n+1)); done
  if [ "$n" -ge 2 ]; then echo "::error::registry snapshot differs: $(cat "$FX_STATE/registry")"; exit 1; fi
fi
bad=$(git diff --name-only origin/master "$TIP" | grep '^bad/' | head -1)
if [ -n "$bad" ]; then
  if [ -e "$FX_STATE/name-path" ]; then echo "::error::lint: $bad is wrong"; else echo "::error::tests: 1 failed"; fi
  exit 1
fi
if [ -e "$FX_STATE/squash" ]; then
  git checkout -q --detach origin/master
  git merge -q --squash "$TIP" >/dev/null
  if [ -s "$FX_STATE/squash-omit" ]; then while read -r p; do git rm -q --cached "$p"; rm -f "$p"; done < "$FX_STATE/squash-omit"; fi
  git -c user.name=g -c user.email=g@x commit -qm "squash of $1 (the branch contained merge commits)"
  PUB=$(git rev-parse HEAD)
  git push -q origin HEAD:refs/heads/master || { echo "::error::push rejected"; exit 1; }
  git checkout -q master
else
  git push -q origin "$TIP":refs/heads/master || { echo "::error::push rejected"; exit 1; }
  PUB=$TIP
fi
echo "✅ Issue #0 merged into 'master' and verified: tests passed on the published tree ${PUB:0:8}."
"""

TIMINGS_STUB = """#!/bin/bash
echo "$@" >> "$FX_STATE/timings.log"
echo "${AUTOCODER_LANDING_REPO:-}" >> "$FX_STATE/timings-repo.log"
"""


def sh(*cmd, cwd=None, check=True):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise AssertionError(f"{cmd} failed: {r.stdout}{r.stderr}")
    return r


class Fx:
    def __init__(self, root: Path, train=None):
        self.root = root
        self.origin, self.work, self.issues, self.state = root / "origin.git", root / "work", root / "issues", root / "state"
        self.state.mkdir()
        for k, v in {"ISSUE_DIR_PATH": str(self.issues), "XDG_STATE_HOME": str(root / "xdg"), "AUTOCODER_TRAIN_SCRATCH": str(root / "scratch"),
                     "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
                     "AUTOCODER_ISSUE_EVENTS": str(root / "events.jsonl"), "FX_WORK": str(self.work), "FX_STATE": str(self.state)}.items():
            os.environ[k] = v
        sh("git", "init", "-q", "--bare", str(self.origin))
        sh("git", "init", "-q", "-b", "master", str(self.work))
        (self.work / "README.md").write_text("base\n")
        sh("git", "add", "-A", cwd=self.work)
        sh("git", "commit", "-q", "-m", "init", cwd=self.work)
        sh("git", "remote", "add", "origin", str(self.origin), cwd=self.work)
        sh("git", "push", "-q", "origin", "master", cwd=self.work)
        sh("git", "fetch", "-q", "origin", cwd=self.work)
        sh("git", "update-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/master", cwd=self.work)
        (self.work / ".git/info/exclude").write_text(".autocoder.json\n")
        (root / "gate.sh").write_text(GATE)
        (root / "timings.sh").write_text(TIMINGS_STUB)
        self.train = {"gate": f"bash {root / 'gate.sh'} {{train}} {{sha}}", "gateLogDir": str(root / "gatelogs"),
                      "timingsCmd": f"bash {root / 'timings.sh'}", "size": 8, "branchOwnership": "any", **(train or {})}   # fixture branches carry no issue number
        self.write_config()

    def write_config(self):
        (self.work / ".autocoder.json").write_text(json.dumps({"issueSource": "file", "issueDir": str(self.issues), "train": self.train}))

    def rc(self):
        return R.load_run_config(self.work)

    def member(self, n, bad=False, labels=(), title=None, message=None, extra=None, body=""):
        """A READY issue whose branch adds files/m<n>.txt (and bad/m<n>.txt when bad, and the paths of `extra`);
        `labels` beside ready-for-review; `body` is the issue's."""
        name = f"feature/m{n}"
        sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=self.work)
        files = {f"files/m{n}.txt": f"{n}\n", **({f"bad/m{n}.txt": "x\n"} if bad else {}), **(extra or {})}
        for p, c in files.items():
            (self.work / p).parent.mkdir(parents=True, exist_ok=True)
            (self.work / p).write_text(c)
        sh("git", "add", "-A", cwd=self.work)
        sh("git", "commit", "-q", "-m", message or f"work {n}", cwd=self.work)
        sh("git", "push", "-q", "-f", "origin", name, cwd=self.work)
        sh("git", "checkout", "-q", "master", cwd=self.work)
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", title or f"m{n}", "--body", body, "--label", "ready-for-review", *[x for lb in labels for x in ("--label", lb)], cwd=self.work)
        issue = json.loads(r.stdout)["number"]
        sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `{name}`", cwd=self.work)
        return issue

    def members(self, n, bad=()):
        return [self.member(i, bad=i in bad) for i in range(n)]

    def run(self, **kw):
        cyc = R.Cycle(self.rc(), log=lambda m: None)
        code, _ = cyc.run(**kw)
        return code, cyc

    def gates(self):
        p = self.state / "gates.log"
        return [ln.split() for ln in p.read_text().splitlines()] if p.exists() else []

    def landed(self, n):
        sh("git", "fetch", "-q", "origin", cwd=self.work)
        return R.tip_landed(self.rc().cfg, T.git(self.work, "rev-parse", f"origin/feature/m{n}").stdout.strip()) if sh(
            "git", "rev-parse", "--verify", "-q", f"origin/feature/m{n}", cwd=self.work, check=False).returncode == 0 else True

    def on_master(self, n):
        return (self.work / f"files/m{n}.txt").exists() or sh("git", "cat-file", "-e", f"origin/master:files/m{n}.txt", cwd=self.work, check=False).returncode == 0

    def state_of(self, issue):
        return json.loads(T.tracker(self.rc().cfg, "issue_get", str(issue)).stdout)["state"]

    def comments(self, issue):
        return "\n".join(c["body"] for c in T.ready_comments(json.loads(T.tracker(self.rc().cfg, "issue_get", str(issue)).stdout)))

    def dropped(self):
        p = self.rc().cfg.state_dir / "dropped.tsv"
        return [ln.split("\t") for ln in p.read_text().splitlines()] if p.exists() else []


@pytest.fixture
def fx(tmp_path):
    return Fx(tmp_path)


# ── the acceptance cases of the red-batch rules ─────────────────────────────────────────
def test_a_green_batch_of_eight_lands_in_one_gate(fx):
    issues = fx.members(8)
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 1 and len(fx.gates()[0]) == 8
    assert all(fx.on_master(i) for i in range(8))
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 8
    assert all("landed on `master`" in fx.comments(i) for i in issues)
    assert fx.dropped() == []
    assert R.State(fx.rc()).limit() == 9          # grew by one after a green batch


def test_the_gate_learns_the_batch_id_and_members_it_gates(fx):
    # merge-to-integration.sh writes its landing-timings batch row under this id with these members, so a
    # train's gate is one batch row, not a solo row of the gate issue beside the train's
    issues = fx.members(3)
    code, _ = fx.run()
    assert code == 0
    envs = (fx.state / "gate-env.log").read_text().splitlines()
    assert len(envs) == 1
    batch, members = envs[0].split("|")
    assert re.fullmatch(r"train-\d{8}T\d{6}Z-1", batch) and members == ",".join(map(str, issues))


def test_each_bisection_gate_names_only_the_members_it_gates(fx):
    # the record keeps the held-out half at `gating`, so the members come from the gated set, never the record
    issues = [str(i) for i in fx.members(8, bad={7})]
    code, _ = fx.run()
    assert code == 0
    gated = [ln.split("|")[1] for ln in (fx.state / "gate-env.log").read_text().splitlines()]
    assert gated[0] == ",".join(issues)
    assert all(set(g.split(",")) < set(issues) for g in gated[1:])          # every later gate is a strict subset
    assert len(gated) >= 2 and issues[7] not in gated[-1].split(",")         # the last gate is a good set; the culprit is found by elimination
    assert all(sorted(g.split(","), key=int) == g.split(",") for g in gated)


def test_one_bad_member_in_the_last_position_is_found_in_three_further_gates_and_seven_land(fx):
    issues = fx.members(8, bad={7})
    code, cyc = fx.run()
    assert code == 0
    assert 1 + 3 >= len(fx.gates())               # the full batch, then at most three partial gates
    assert [fx.on_master(i) for i in range(8)] == [True] * 7 + [False]
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 7 + ["OPEN"]
    assert "returned" in fx.comments(issues[7])
    assert [d[0] for d in fx.dropped()] == [str(issues[7])]
    assert R.State(fx.rc()).limit() == 4          # halved after a red batch


@pytest.mark.parametrize("pos", [0, 3, 4])
def test_one_bad_member_anywhere_is_found_and_every_good_member_lands(fx, pos):
    issues = fx.members(8, bad={pos})
    fx.run()
    assert [fx.on_master(i) for i in range(8)] == [i != pos for i in range(8)]
    assert [d[0] for d in fx.dropped()] == [str(issues[pos])]
    assert len(fx.gates()) <= 1 + 6               # sound halving: never more than twice the depth


def test_two_bad_members_are_both_found_and_the_rest_land(fx):
    issues = fx.members(8, bad={1, 5})
    fx.run()
    assert [fx.on_master(i) for i in range(8)] == [i not in (1, 5) for i in range(8)]
    assert sorted(d[0] for d in fx.dropped()) == sorted(str(issues[i]) for i in (1, 5))
    assert {fx.state_of(issues[i]) for i in (1, 5)} == {"OPEN"}
    assert all(fx.state_of(issues[i]) == "CLOSED" for i in (0, 2, 3, 4, 6, 7))


def test_an_infrastructure_red_is_regated_once_and_nobody_is_dropped(fx):
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("infra\n")
    fx.run()
    assert len(fx.gates()) == 2 and fx.gates()[0] == fx.gates()[1]     # the SAME set, once more
    assert fx.dropped() == []
    assert all(fx.on_master(i) for i in range(4)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 4


def test_two_infrastructure_rereds_end_the_cycle_with_everyone_back_in_the_queue_unfaulted(fx):
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 2            # never a third, never a bisect
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert R.State(fx.rc()).limit() == 8                 # an infrastructure red says nothing about the batch size
    # #450: the members were never gated, so the cycle leaves no `launched` marker that reads "awaiting its gate"
    launched = fx.rc().cfg.launched
    assert not launched.exists() or launched.read_text().strip() == ""
    q = {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}
    assert [q[i] for i in issues] == ["queue"] * 4


def _withdraw_after_plan(fx, monkeypatch, issues):
    """The plan lists every member, then the READY label comes off `issues` before the gate starts (#519)."""
    real = T.plan_train

    def plan_then_withdraw(cfg, rows, limit, **kw):
        out = real(cfg, rows, limit, **kw)
        for i in issues:
            sh(sys.executable, str(ISSUES_FILE), "update", str(i), "--remove-label", "ready-for-review", cwd=fx.work)
        return out

    monkeypatch.setattr(T, "plan_train", plan_then_withdraw)
    return real


def _launched_issues(fx):
    p = fx.rc().cfg.launched
    return {ln.split()[0] for ln in p.read_text().splitlines() if ln.strip()} if p.exists() else set()


def test_a_ready_withdrawn_between_list_and_launch_is_not_gated_and_its_tip_is_taken_again(fx, monkeypatch):
    issues = fx.members(3)
    real = _withdraw_after_plan(fx, monkeypatch, [issues[1]])
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0 and len(fx.gates()) == 1
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)   # the others still gate and land
    assert any(f"#{issues[1]} feature/m1: withdrawn between list and launch (label `ready-for-review` removed)" in ln for ln in logs)
    assert str(issues[1]) not in _launched_issues(fx)                    # no "launched at this tip" marker
    assert all(d[0] != str(issues[1]) for d in fx.dropped())             # nor a drop at this tip
    # re-banked at the same tip, it is planned again, not refused as launched or dropped
    monkeypatch.setattr(T, "plan_train", real)
    sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--add-label", "ready-for-review", cwd=fx.work)
    q = {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}
    assert q[issues[1]] == "queue"
    code, _ = fx.run()
    assert code == 0 and fx.on_master(1)


def test_a_withdrawn_member_is_left_out_of_the_bisection_after_a_red_first_gate(fx, monkeypatch):
    issues = fx.members(4, bad=(0,))
    _withdraw_after_plan(fx, monkeypatch, [issues[1]])
    code, cyc = fx.run()
    assert code == 0
    assert not any("files/m1.txt" in g for g in fx.gates())        # never in any gate, bisection included
    assert not fx.on_master(1) and fx.on_master(2) and fx.on_master(3) and not fx.on_master(0)
    assert str(issues[1]) not in cyc.returned_total and str(issues[1]) not in _launched_issues(fx)
    assert all(d[0] != str(issues[1]) for d in fx.dropped())
    assert R.State(fx.rc()).batch()["history"][-1]["size"] == 3    # the set gated, not the set planned


def _hold(fx, issue, reason="coordinator hold"):
    p = fx.rc().cfg.overrides
    p.parent.mkdir(parents=True, exist_ok=True)
    with open(p, "a") as f:
        f.write(f"hold {issue} {reason}\n")


def test_a_hold_written_after_a_red_first_gate_keeps_the_member_out_of_the_retrain_of_the_rest(fx, monkeypatch):
    # #524: the red names m0 and returns it; a hold for m2 lands before the rest is re-trained. The re-train gates
    # m1 and m3 only, and m2 waits in the queue at its tip: not gated, not dropped, not marked launched
    issues = fx.members(4, bad={0})
    (fx.state / "name-path").write_text("")
    real = R.Cycle._return_to_owner

    def return_then_hold(self, m, *a, **kw):
        real(self, m, *a, **kw)
        _hold(fx, issues[2])

    monkeypatch.setattr(R.Cycle, "_return_to_owner", return_then_hold)
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0
    gates = fx.gates()
    assert len(gates) == 2 and sorted(gates[1]) == ["files/m1.txt", "files/m3.txt"]
    assert fx.on_master(1) and fx.on_master(3) and not fx.on_master(2)
    assert any(f"#{issues[2]} feature/m2: held during the cycle (coordinator hold); not gated" in ln for ln in logs)
    assert str(issues[2]) not in _launched_issues(fx) and all(d[0] != str(issues[2]) for d in fx.dropped())
    assert {r["issue"]: r["state"] for r in T.plan_queue(fx.rc().cfg)}[issues[2]] == "hold"


def test_a_ready_label_removed_before_an_infra_regate_drops_the_member_from_the_regate(fx, monkeypatch):
    # #524: the first gate is an infrastructure red; m1's READY comes off before the re-gate, which leaves it out
    issues = fx.members(3)
    (fx.state / "infra.script").write_text("infra\n")
    real = R.Cycle.run_gate

    def gate_then_withdraw(self, *a, **kw):
        out = real(self, *a, **kw)
        if self.gates == 1:
            sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--remove-label", "ready-for-review", cwd=fx.work)
        return out

    monkeypatch.setattr(R.Cycle, "run_gate", gate_then_withdraw)
    code, _ = fx.run()
    assert code == 0
    gates = fx.gates()
    assert len(gates) == 2 and "files/m1.txt" in gates[0] and sorted(gates[1]) == ["files/m0.txt", "files/m2.txt"]
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)


def test_a_member_held_during_a_red_retrain_is_not_bisected_or_returned(fx, monkeypatch, tmp_path):
    # #524 review: the re-train of the rest leaves out a member held since the plan; when that re-train is red, the
    # bisection that follows must not put the held member back into a gate
    members = [{**m, "status": "planned"} for m in _five(fx)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members}
    red_log = tmp_path / "red.log"
    red_log.write_text(RED_ONE_FILE)
    cyc.record["lastRed"] = {"train": "train/x", "line": "::error::vitest: 1 failed", "log": str(red_log)}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: (returned.append(m["issue"]), m.update(status="returned")))

    def fake_gate(ms, first=False, replan=False):
        if replan and members[0]["status"] != "held":
            members[0]["status"] = "held"                            # what refresh_members does to a held member
            ms = [m for m in ms if m is not members[0]]
            gated.append([m["issue"] for m in ms])
            return "red"
        gated.append([m["issue"] for m in ms])
        return "green"

    monkeypatch.setattr(cyc, "gate_set", fake_gate)
    cyc.bisect_or_attribute(members)
    assert returned[0] == "102"                                    # the direct hit, returned first
    others = {"101", "102", "103", "104"}                          # every member but the held #100
    assert set().union(*map(set, gated)) <= others and set(returned) <= others


def test_refresh_members_drops_held_and_withdrawn_members_and_puts_a_new_first_row_ahead(fx):
    issues = fx.members(4)
    members = [{"issue": str(i), "branch": f"feature/m{k}", "tip": "0" * 40, "status": "planned"} for k, i in enumerate(issues)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members}
    _hold(fx, issues[0])
    with open(fx.rc().cfg.overrides, "a") as f:
        f.write(f"first {issues[3]}\n")
    sh(sys.executable, str(ISSUES_FILE), "update", str(issues[1]), "--remove-label", "ready-for-review", cwd=fx.work)
    kept = cyc.refresh_members(members)
    assert [m["issue"] for m in kept] == [str(issues[3]), str(issues[2])]
    assert members[0]["status"] == "held" and members[1]["status"] == "withdrawn"


def test_a_member_returned_for_a_conflict_at_the_first_assembly_is_not_bisected_or_returned_again(fx, monkeypatch):
    """#521: a member the first assembly returned (a conflict the plan's merge check did not see) is out of the cycle:
    a red first gate's bisection never re-assembles it, so it is returned once, not once per half that held it."""
    issues = fx.members(4, bad=(0,))
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tip = T.git(fx.work, "rev-parse", "origin/feature/m1").stdout.strip()
    real = T.merge_into

    def conflict_at_assembly(cfg, scratch, ref, message=None, phase="plan"):
        if phase == "assemble" and ref == tip:
            return "conflict", "files/m1.txt"
        return real(cfg, scratch, ref, message=message, phase=phase)

    monkeypatch.setattr(T, "merge_into", conflict_at_assembly)
    code, cyc = fx.run()
    assert code == 0
    assert cyc.returned_total.count(str(issues[1])) == 1             # returned at assembly, and only then
    assert not any("files/m1.txt" in g for g in fx.gates())
    assert fx.comments(issues[1]).count("returned:") == 1
    assert fx.on_master(2) and fx.on_master(3) and not fx.on_master(0)
    assert R.State(fx.rc()).batch()["history"][-1]["size"] == 3      # the set gated


def _bisect_with(fx, monkeypatch, tmp_path, verdict_of):
    """Bisect five planned members with a fake gate: verdict_of(issues, members) returns the verdict and may mark
    members returned (a conflict at assembly). Returns (gated sets, returned issues)."""
    members = [{**m, "status": "planned"} for m in _five(fx)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.record = {"members": members, "lastRed": {"train": "train/x", "line": "::error::tests: 1 failed", "log": str(tmp_path / "red.log")}}
    (tmp_path / "red.log").write_text("::error::tests: 1 failed\n")
    gated, returned = [], []

    def ret(m, why, cause, log_path, drop=True):
        returned.append(m["issue"])
        m["status"] = "returned"

    monkeypatch.setattr(cyc, "_return_to_owner", ret)

    def fake_gate(ms, first=False, replan=False):
        ids = tuple(m["issue"] for m in ms)
        gated.append(ids)
        return verdict_of(ids, ms)

    monkeypatch.setattr(cyc, "gate_set", fake_gate)
    cyc.bisect(members)
    return gated, returned


def test_a_half_whose_every_member_conflicts_does_not_convict_the_other_half(fx, monkeypatch, tmp_path):
    # #528: half a (#100 #101 #102) conflicts at assembly, every member returned; the red may have been theirs, so
    # half b is gated on its own: green, it lands and nobody in it is returned
    def verdict(ids, ms):
        if ids == ("100", "101", "102"):
            for m in ms:
                m["status"] = "returned"
            return "conflicted"
        return "green"

    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, verdict)
    assert gated == [("100", "101", "102"), ("103", "104")] and returned == []


def test_a_half_that_lost_one_member_to_a_conflict_gates_the_other_half_rather_than_inferring_it(fx, monkeypatch, tmp_path):
    # the same flaw with a partial loss: #101 conflicts in half a, the rest of a is green; b is gated alone, and
    # because b is red it is bisected (never including the returned #101)
    def verdict(ids, ms):
        if ids == ("100", "101", "102"):
            ms[1]["status"] = "returned"
            return "green"
        return "red" if "104" in ids else "green"

    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, verdict)
    assert gated[:2] == [("100", "101", "102"), ("103", "104")]
    assert returned == ["104"] and set().union(*map(set, gated[2:])) <= {"103", "104"}


def test_a_fully_gated_green_half_still_convicts_the_other_half_by_inference(fx, monkeypatch, tmp_path):
    gated, returned = _bisect_with(fx, monkeypatch, tmp_path, lambda ids, ms: "red" if "104" in ids else "green")
    assert gated[0] == ("100", "101", "102") and ("103", "104") not in gated   # b split without a gate of its own
    assert returned == ["104"]


def test_a_first_set_every_member_of_which_conflicts_at_assembly_gates_nothing_and_keeps_the_limit(fx, monkeypatch):
    """#522: when the first assembly returns every member for a conflict, no gate ran: the batch is not green and the
    limit stays where it was; each member is returned once."""
    issues = fx.members(2)
    real = T.merge_into

    def conflict_at_assembly(cfg, scratch, ref, message=None, phase="plan"):
        if phase == "assemble":
            return "conflict", "files/x.txt"
        return real(cfg, scratch, ref, message=message, phase=phase)

    monkeypatch.setattr(T, "merge_into", conflict_at_assembly)
    before = R.State(fx.rc()).limit()
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and fx.gates() == []
    assert sorted(cyc.returned_total) == sorted(str(i) for i in issues)
    assert any("every planned member conflicted at assembly" in ln for ln in logs)
    assert R.State(fx.rc()).limit() == before
    assert R.State(fx.rc()).batch()["history"][-1]["verdict"] == "conflicted"


def test_a_train_every_member_of_which_was_withdrawn_gates_nothing_and_keeps_the_limit(fx, monkeypatch):
    issues = fx.members(2)
    _withdraw_after_plan(fx, monkeypatch, issues)
    before = R.State(fx.rc()).limit()
    logs = []
    code, _ = R.Cycle(fx.rc(), log=logs.append).run()
    assert code == 0 and fx.gates() == []
    assert any("every planned member was held or withdrawn between list and launch" in ln for ln in logs)
    assert R.State(fx.rc()).limit() == before and _launched_issues(fx) == set()


def test_a_closed_item_is_withdrawn_and_a_tracker_that_cannot_answer_keeps_it(fx, monkeypatch):
    issue = fx.member(0)
    cfg = fx.rc().cfg
    assert T.withdrawn(cfg, issue) == ""
    real = T.tracker
    monkeypatch.setattr(T, "tracker", lambda c, *a, **kw: (_ for _ in ()).throw(RuntimeError("down")))
    assert T.withdrawn(cfg, issue) == ""
    monkeypatch.setattr(T, "tracker", real)
    sh(sys.executable, str(ISSUES_FILE), "close", str(issue), cwd=fx.work)
    assert T.withdrawn(cfg, issue) == "the issue is closed"


def test_a_regate_at_the_same_tip_keeps_one_launched_row(fx):
    state = R.State(fx.rc())
    for _ in range(3):
        state.launched("7", "abc1234567")
    assert fx.rc().cfg.launched.read_text() == "7 abc1234567\n"


def test_abandon_clears_the_launched_markers_of_the_undecided_members(fx):
    rc = fx.rc()
    state = R.State(rc)
    state.save_cycle({"members": [{"issue": "7", "branch": "feature/a", "tip": "abc1234567ff", "status": "gating"},
                                  {"issue": "8", "branch": "feature/b", "tip": "def1234567ff", "status": "landed"}]})
    state.launched("7", "abc1234567")
    state.launched("8", "def1234567")
    r = sh(sys.executable, str(CLI), "--repo", str(fx.work), "abandon")
    assert "cleared 1 launched marker(s) of #7" in r.stdout
    assert rc.cfg.launched.read_text() == "8 def1234567\n" and not state.cycle_path.exists()


def test_a_flaky_red_is_regated_once_and_everyone_lands_with_the_limit_untouched(fx):
    # the gate re-ran the failing files on the same tree and they passed: nobody's red, the same set once more
    issues = fx.members(4)
    (fx.state / "infra.script").write_text("flaky\n")
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 2 and fx.gates()[0] == fx.gates()[1]     # the SAME set, once more; never a bisection
    assert fx.dropped() == [] and cyc.returned_total == []
    assert all(fx.on_master(i) for i in range(4)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 4
    assert R.State(fx.rc()).limit() == 9                                 # the landing was green: the limit grew as after any green
    rows = [ln.split() for ln in (fx.state / "timings.log").read_text().splitlines()]
    assert any(r[:1] == ["batch"] and "aborted" in r and "flaky" in r for r in rows)   # the wasted pass is a flaky row, not a red


def test_two_flaky_reds_end_the_cycle_with_everyone_in_the_queue_unfaulted(fx):
    issues = fx.members(4)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("flaky\nflaky\n")
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 2            # never a third, never a bisect
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert cyc.returned_total == []
    assert R.State(fx.rc()).limit() == 8                 # a flaky red says nothing about the batch size
    note = fx.comments(report)
    assert "flaky red twice" in note and "t_flaky.test" in note and "file the flake" in note


def test_an_infrastructure_red_inside_a_bisection_is_not_the_red_a_later_return_cites(fx):
    # the set is red for a bad member; the first half's gate is refused as INFRASTRUCTURE, re-gated green; the bad
    # member is then red by inference and its return must cite the set's red, never the INFRASTRUCTURE line (#382)
    issues = fx.members(3, bad={2})
    (fx.state / "infra.script").write_text("pass\ninfra\n")
    code, _ = fx.run()
    assert code == 0
    gated = [ln.split("|")[1] for ln in (fx.state / "gate-env.log").read_text().splitlines()]
    assert len(gated) == 3 and gated[1] == gated[2] == ",".join(str(i) for i in issues[:2])   # the half: infra, then green
    assert [fx.on_master(i) for i in range(3)] == [True, True, False]
    assert fx.state_of(issues[2]) == "OPEN"
    returned = fx.comments(issues[2])
    assert "returned" in returned and "tests: 1 failed" in returned and "INFRASTRUCTURE" not in returned
    assert [d[0] for d in fx.dropped()] == [str(issues[2])]


def test_a_red_base_refusal_ends_the_cycle_with_everyone_in_the_queue_unfaulted_and_names_the_integration_branch(fx):
    issues = fx.members(4)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1            # never a re-gate, never a bisect: the same base fails the same way
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(4))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 4
    assert R.State(fx.rc()).limit() == 8                 # a red base says nothing about the batch size
    note = fx.comments(report)
    assert "red `master`, not a member's" in note and "nobody dropped, held out or re-gated" in note
    assert "RED-BASE -- origin/master" in note and "Open or cite the issue for red `master`" in note
    assert all("returned:" not in fx.comments(i) for i in issues)


def test_a_red_base_gate_re_offers_a_member_dropped_earlier_for_the_same_failing_file(fx):
    # #516: a member returned for t_shared.test, later proved red on master alone, is offered again at its tip
    # without a re-bank and is told so; a drop that named another file stays.
    issues = fx.members(2)
    prior, other = fx.member(5), fx.member(6)
    cfg = fx.rc().cfg
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    tp, to = T.short_tip(cfg, "feature/m5"), T.short_tip(cfg, "feature/m6")
    (cfg.state_dir / "dropped.tsv").write_text(f"{prior}\t{tp}\t2026\tdefect\tt_shared.test\n{other}\t{to}\t2026\tdefect\tt_other.test\n")
    (fx.state / "infra.script").write_text("red-base\n")
    code, _ = fx.run()
    assert code == 0 and all(fx.state_of(i) == "OPEN" for i in issues)
    assert T.drops_left(cfg, prior, tp) == 0 and T.drops_left(cfg, other, to) == 1
    assert "re-offered at" in fx.comments(prior) and "re-offered at" not in fx.comments(other)


def test_a_return_records_the_failing_test_files_with_the_drop(fx):
    st = R.State(fx.rc())
    st.drop("7", "abc1234567", "the gate\tfailed", ["tests/a.test", "tests/b.test"])
    assert fx.dropped() == [["7", "abc1234567", fx.dropped()[0][2], "the gate failed", "tests/a.test tests/b.test"]]


def test_while_a_red_master_is_open_a_cycle_lands_only_the_hotfix_and_the_hold_lifts_when_the_red_closes(fx):
    """#7179 (ask 4): a red tracker state, one ordinary READY and one hotfix: only the hotfix lands; the ordinary member
    is told `held: red master #N` once and stays in the queue unfaulted; after the red closes, the next cycle lands it."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12", "--body", "", "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    hot = fx.member(1, labels=("hotfix",))
    code, _ = fx.run()
    assert code == 0
    assert fx.on_master(1) and not fx.on_master(0)
    assert [fx.state_of(hot), fx.state_of(ordinary)] == ["CLOSED", "OPEN"]
    assert fx.dropped() == []
    note = fx.comments(ordinary)
    assert f"held: red master #{red}" in note and "returned:" not in note
    code, _ = fx.run()                                    # a second cycle while the red is open: told once, still held
    assert not fx.on_master(0) and fx.comments(ordinary).count("held: red master") == 1
    sh(sys.executable, str(ISSUES_FILE), "close", str(red), "--comment", "fixed", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"


def test_release_on_landed_lifts_the_hold_on_the_next_cycle_once_the_hotfix_gate_was_green(fx):
    """#428: the first cycle still holds the ordinary READY (the fix is not on the tip yet) and lands only the
    hotfix. The next cycle sees that commit on the tip with a green gate log, logs the lift naming the sha,
    and lands the ordinary member without the red issue closing."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.train["redHold"] = {"releaseOn": "landed"}
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12", "--body", "", "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    hot = fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{red}")
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert [fx.state_of(hot), fx.state_of(ordinary)] == ["CLOSED", "OPEN"]
    assert not any(ln.startswith("hold lifted:") for ln in logs)
    logs.clear()
    code, _ = cyc.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"
    lifted = [ln for ln in logs if ln.startswith("hold lifted: fix landed ") and ln.endswith("(CI verdict pending)")]
    assert len(lifted) == 1
    sha = lifted[0].split("fix landed ", 1)[1].split(" ", 1)[0]
    subjects = sh("git", "log", "-n", "20", "--format=%H %s", "origin/master", cwd=fx.work).stdout
    assert f"{sha} hotfix/m1: fix #{red}" in subjects


def _ci_gh(fx, runs):
    """A `gh` that prints `runs` for `run list` and fails anything else. Returns the saved PATH."""
    bindir = fx.root / "bin"
    bindir.mkdir(exist_ok=True)
    (fx.state / "ci-runs.json").write_text(json.dumps(runs))
    (bindir / "gh").write_text(
        "#!/bin/bash\n"
        "if [ \"$1\" = run ] && [ \"$2\" = list ]; then cat \"$FX_STATE/ci-runs.json\"; exit 0; fi\n"
        "echo \"unexpected gh $*\" >&2; exit 1\n")
    os.chmod(bindir / "gh", 0o755)
    saved = os.environ.get("PATH", "")
    os.environ["PATH"] = str(bindir) + os.pathsep + saved
    return saved


def _lifted_red(fx, *, close_on_green=None, body=""):
    """One cycle lands the hotfix and leaves the ordinary READY held, then lifted on the next plan (#428)."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    hold = {"releaseOn": "landed"}
    if close_on_green is not None:
        hold["closeOnGreenCi"] = close_on_green
    fx.train["redHold"] = hold
    fx.write_config()
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "Red master: tests/x.test.ts fails at abcdef12",
           "--body", body, "--label", "P0", "--label", "bug", cwd=fx.work)
    red = json.loads(r.stdout)["number"]
    ordinary = fx.member(0)
    fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{red}")
    code, _ = R.Cycle(fx.rc(), log=lambda m: None).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    return red, ordinary


def _tick(fx, runs):
    saved = _ci_gh(fx, runs)
    logs = []
    try:
        verdict = R.Daemon(fx.rc(), log=logs.append, interval=0, once=True, sleep=lambda s: None).tick()
    finally:
        os.environ["PATH"] = saved
    return verdict, logs


def test_no_ci_verdict_yet_leaves_the_lifted_hold_up_and_the_ordinary_member_lands(fx):
    """#429: a run still in progress is not a verdict. The lift stands and the daemon plans the queue."""
    red, ordinary = _lifted_red(fx)
    verdict, logs = _tick(fx, [{"databaseId": 42, "conclusion": "", "name": "CI", "status": "in_progress", "headBranch": "master"}])
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(ordinary) == "CLOSED" and fx.state_of(red) == "OPEN"
    assert any("CI verdict pending" in ln for ln in logs)
    assert not any(ln.startswith("hold back:") for ln in logs)


def test_a_red_ci_verdict_on_the_lifted_tip_puts_the_hold_back(fx):
    """#429: a red run on the fix tip (the red names no job, so every run counts) re-holds the queue."""
    red, ordinary = _lifted_red(fx)
    runs = [{"databaseId": 42, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle"
    assert not fx.on_master(0) and fx.state_of(ordinary) == "OPEN" and fx.state_of(red) == "OPEN"
    assert any(ln.startswith("hold back: CI red on ") and "(run 42)" in ln for ln in logs)
    rows = T.plan_queue(fx.rc().cfg)
    assert rows and {r["issue"]: r["state"] for r in rows}[ordinary] == "held"
    assert "hold back: CI red on " in T.status_line(rows, when="W") and "(run 42)" in T.status_line(rows, when="W")
    held = next(r for r in rows if r["issue"] == ordinary)
    assert "until CI on that landed tip is green" in held["note"]


def test_a_completed_red_run_puts_the_hold_back_while_another_run_is_still_going(fx):
    """A sibling workflow still in progress must not hide a completed red (#429)."""
    red, ordinary = _lifted_red(fx)
    runs = [
        {"databaseId": 42, "conclusion": "failure", "name": "test", "status": "completed", "headBranch": "master"},
        {"databaseId": 43, "conclusion": "", "name": "deploy", "status": "in_progress", "headBranch": "master"},
    ]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert any("(run 42)" in ln and ln.startswith("hold back:") for ln in logs)


def test_a_later_named_job_still_red_puts_the_hold_back(fx):
    """ci-watch names every failed job. A green first job must not close the issue while a later one is red."""
    red, ordinary = _lifted_red(fx, close_on_green=True, body="job `unit`\njob `lint`\n")
    runs = [{"databaseId": 11, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "unit", "status": "completed", "conclusion": "success"},
                      {"name": "lint", "status": "completed", "conclusion": "failure"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN" and fx.state_of(ordinary) == "OPEN"
    assert any("job `lint`" in ln for ln in logs)
    assert "run 11" not in fx.comments(red)


def test_a_red_ci_on_a_different_job_does_not_put_the_hold_back(fx):
    """The red names `unit`. A red `lint` with `unit` green is not that job, so the lift stands (#429)."""
    red, ordinary = _lifted_red(fx, body="ci-job: unit\n")
    runs = [{"databaseId": 9, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "lint", "status": "completed", "conclusion": "failure"},
                      {"name": "unit", "status": "completed", "conclusion": "success"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert not any(ln.startswith("hold back:") for ln in logs)
    assert any("stays open (closeOnGreenCi false)" in ln for ln in logs)


def test_a_red_ci_on_the_job_the_red_named_puts_the_hold_back(fx):
    red, ordinary = _lifted_red(fx, body="ci-job: unit\n")
    runs = [{"databaseId": 11, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "lint", "status": "completed", "conclusion": "success"},
                      {"name": "unit", "status": "completed", "conclusion": "failure"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert any("(run 11, job `unit`)" in ln for ln in logs)
    assert "job `unit`" in T.status_line(T.plan_queue(fx.rc().cfg), when="W")


def test_a_green_ci_verdict_leaves_the_tracking_issue_open_by_default(fx):
    red, ordinary = _lifted_red(fx)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.on_master(0) and fx.state_of(red) == "OPEN"
    assert "run 77" not in fx.comments(red)
    assert any("stays open (closeOnGreenCi false)" in ln for ln in logs)
    fx.member(2)   # a READY that arrives after the verdict: the status line must not still say pending
    line = T.status_line(T.plan_queue(fx.rc().cfg), when="W")
    assert "CI green, run 77" in line and "CI verdict pending" not in line


def test_a_green_ci_verdict_closes_the_tracking_issue_when_close_on_green_ci_is_set(fx):
    red, ordinary = _lifted_red(fx, close_on_green=True)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned"
    assert fx.state_of(red) == "CLOSED" and "run 77" in fx.comments(red) and "`CI`" in fx.comments(red)
    assert any(f"closed #{red}" in ln for ln in logs)


def _two_reds_one_hotfix(fx, *, close_on_green=True, bodies=("", "")):
    """Two open reds whose hotfix commit cites both, so they share one lifted sha."""
    fx.train["redMaster"] = {"label": "P0", "titlePrefix": "Red master:"}
    fx.train["redHold"] = {"releaseOn": "landed", "closeOnGreenCi": close_on_green}
    fx.write_config()
    reds = []
    for name, body in zip(("a", "b"), bodies):
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"Red master: tests/{name}.test.ts fails at abcdef12",
               "--body", body, "--label", "P0", "--label", "bug", cwd=fx.work)
        reds.append(json.loads(r.stdout)["number"])
    ordinary = fx.member(0)
    fx.member(1, labels=("hotfix",), message=f"hotfix/m1: fix #{reds[0]} #{reds[1]}")
    code, _ = R.Cycle(fx.rc(), log=lambda m: None).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert fx.state_of(reds[0]) == "OPEN" and fx.state_of(reds[1]) == "OPEN"
    return reds[0], reds[1], ordinary


def test_a_green_ci_closes_every_red_the_hotfix_cites(fx):
    """One sha, two open reds. Recording the verdict on the first must not skip the second (#429)."""
    red_a, red_b, ordinary = _two_reds_one_hotfix(fx)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned" and fx.on_master(0) and fx.state_of(ordinary) == "CLOSED"
    assert fx.state_of(red_a) == "CLOSED" and fx.state_of(red_b) == "CLOSED"
    assert "run 77" in fx.comments(red_a) and "run 77" in fx.comments(red_b)
    assert any(f"closed #{red_a}" in ln for ln in logs) and any(f"closed #{red_b}" in ln for ln in logs)


def test_a_failed_close_is_retried_for_the_red_a_sibling_already_recorded(fx, monkeypatch):
    """A sibling's success record must not mark the sha judged while this red's close did not land."""
    red_a, red_b, _ordinary = _two_reds_one_hotfix(fx)
    real = R.Reporter.say

    def flaky(self, issue, body, close=False):
        if close and int(issue) == red_a and not getattr(flaky, "tripped", False):
            flaky.tripped = True
            return False
        return real(self, issue, body, close=close)

    monkeypatch.setattr(R.Reporter, "say", flaky)
    runs = [{"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"}]
    _tick(fx, runs)
    assert fx.state_of(red_a) == "OPEN" and fx.state_of(red_b) == "CLOSED"
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle"  # the ordinary member already landed; the retry is the watch, not a new cycle
    assert fx.state_of(red_a) == "CLOSED" and "run 77" in fx.comments(red_a)
    assert any(f"closed #{red_a}" in ln for ln in logs)


def test_a_skipped_or_cancelled_sibling_run_does_not_hide_a_green_verdict(fx):
    """A completed success plus a skipped or cancelled run is green (ci-watch.sh). It must close."""
    red, _ordinary = _lifted_red(fx, close_on_green=True)
    runs = [
        {"databaseId": 77, "conclusion": "success", "name": "CI", "status": "completed", "headBranch": "master"},
        {"databaseId": 78, "conclusion": "skipped", "name": "deploy", "status": "completed", "headBranch": "master"},
        {"databaseId": 79, "conclusion": "cancelled", "name": "again", "status": "completed", "headBranch": "master"},
    ]
    verdict, logs = _tick(fx, runs)
    assert verdict == "cycle:0:planned" and fx.state_of(red) == "CLOSED"
    assert "run 77" in fx.comments(red) and any(f"closed #{red}" in ln for ln in logs)


def test_a_green_named_job_closes_that_red_while_its_siblings_job_stays_red(fx):
    """Two reds, one sha. The red job re-holds; the green job still closes and does not lift the other."""
    red_unit, red_lint, ordinary = _two_reds_one_hotfix(fx, bodies=("ci-job: unit\n", "ci-job: lint\n"))
    runs = [{"databaseId": 11, "conclusion": "failure", "name": "CI", "status": "completed", "headBranch": "master",
             "jobs": [{"name": "unit", "status": "completed", "conclusion": "failure"},
                      {"name": "lint", "status": "completed", "conclusion": "success"}]}]
    verdict, logs = _tick(fx, runs)
    assert verdict == "idle" and not fx.on_master(0) and fx.state_of(ordinary) == "OPEN"
    assert fx.state_of(red_unit) == "OPEN" and fx.state_of(red_lint) == "CLOSED"
    assert "run 11" in fx.comments(red_lint) and "run 11" not in fx.comments(red_unit)
    assert any("job `unit`" in ln for ln in logs) and any(f"closed #{red_lint}" in ln for ln in logs)


def test_close_on_green_ci_must_be_a_bool(fx):
    fx.train["redHold"] = {"releaseOn": "landed", "closeOnGreenCi": "yes"}
    fx.write_config()
    with pytest.raises(SystemExit, match="closeOnGreenCi"):
        T.load_config(fx.work)
    fx.train["redHold"] = {"releaseOn": "landed"}
    fx.write_config()
    assert T.load_config(fx.work).close_on_green_ci is False


def test_a_retest_that_proves_every_failing_file_red_on_the_base_is_a_red_base_whatever_the_gate_concluded(fx):
    """#7130 (train 253): the gate compared the two runs' named failures, found its own summary lines unequal (a wall
    time), called the red the change's and did not print the RED-BASE line; the per-file retest had said the file
    fails on master alone. The train reads the retest: nobody is returned, the limit stays, the report and the
    project's redBase hook name the files, the ledger's batch row carries cause red-integration."""
    issues = fx.members(3)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.train["hooks"] = {"redBase": 'printf "%s|%s|%s|%s\\n" "$AUTOCODER_TRAIN_BRANCH" "$AUTOCODER_RED_BASE_FILES" "$AUTOCODER_TRAIN_INTEGRATION" "$AUTOCODER_RED_BASE_LINE" >> "$FX_STATE/redbase.log"'}
    fx.write_config()
    (fx.state / "infra.script").write_text("retest-red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1            # no bisection, no re-gate
    assert fx.dropped() == [] and not any(fx.on_master(i) for i in range(3))
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 3
    assert all("returned:" not in fx.comments(i) for i in issues)
    st = R.State(fx.rc())
    assert st.limit() == 8 and st.batch()["history"][-1]["verdict"] == "red-base"
    note = fx.comments(report)
    assert "red `master`, not a member's" in note and "red base: t_shared.test" in note
    hook = (fx.state / "redbase.log").read_text().splitlines()
    assert len(hook) == 1 and hook[0].startswith("train/") and "|t_shared.test|master|red base: t_shared.test" in hook[0]
    rows = (fx.state / "timings.log").read_text()
    assert "--verdict red --cause red-integration" in rows


def test_a_retest_with_one_file_still_the_changes_is_the_changes_red_and_is_attributed_as_before(fx):
    issues = fx.members(1)
    (fx.state / "infra.script").write_text("retest-mixed\n")
    code, _ = fx.run()
    assert code == 0
    assert [d[0] for d in fx.dropped()] == [str(issues[0])] and "returned:" in fx.comments(issues[0])
    assert R.State(fx.rc()).batch()["history"][-1]["verdict"] == "red"


def test_retest_red_base_reads_only_a_unanimous_retest():
    red = "   a.test: fails on origin/master too (red base, not this change's)\n"
    own = "   b.test: passes on origin/master (this change's)\n"
    unnamed = "   c.test: not named on origin/master, whose run failed without naming a test file\n"
    assert R.retest_red_base(red + red) == ["a.test"]
    assert R.retest_red_base(red + own) == [] and R.retest_red_base(red + unnamed) == [] and R.retest_red_base("::error::x\n") == []
    assert R.red_base_files(red + "merge-to-integration: RED-BASE -- origin/master (c44669ae) fails alone too with the same 2 named failure(s) in a.test d.test: red master, not this change's.\n") == ["a.test", "d.test"]


def test_a_landing_on_a_red_base_publishes_and_says_the_red_is_the_integration_branchs(fx):
    issues = fx.members(3)
    report = fx.member(9)
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    (fx.state / "infra.script").write_text("land-red-base\n")
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert all(fx.on_master(i) for i in range(3)) and [fx.state_of(i) for i in issues] == ["CLOSED"] * 3
    note = fx.comments(report)
    assert "landed on a RED `master`" in note and "RED-BASE -- origin/master" in note and "not this train's" in note


# ── a hold-out re-gates the remaining members ───────────────────────────────────────────
def test_a_red_that_names_a_member_returns_it_and_regates_the_remaining_members(fx):
    issues = fx.members(5, bad={2})
    (fx.state / "name-path").write_text("")
    fx.run()
    gates = fx.gates()
    assert len(gates) == 2                                       # the full set, then the REMAINING four as a set
    assert "bad/m2.txt" in gates[0] and not any("m2" in f for f in gates[1]) and len(gates[1]) == 4
    assert [fx.on_master(i) for i in range(5)] == [True, True, False, True, True]
    # #450: the failure names `bad/m2.txt` on a lint line, not a failing test file: a path-scan return, which is
    # not dropped at its tip the first time (an innocent member is offered again without a re-bank)
    assert fx.dropped() == []
    note = fx.comments(issues[2])
    assert "the one the failure names" in note and "path scan" in note and "not dropped at this tip" in note
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert q[issues[2]]["state"] == "queue"                       # no dropped row, and its launched marker is gone


def test_a_second_path_scan_return_at_the_same_tip_drops_the_member(fx):
    # #450: sparing a path-scan return once per tip, never forever: a member the scan named rightly would
    # otherwise fail one train per cycle at the same tip.
    issues = fx.members(3, bad={1})
    (fx.state / "name-path").write_text("")
    fx.run()
    assert fx.dropped() == []
    fx.member(5)                                                  # a second member, so the next red is attributed again
    fx.run()
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]
    assert fx.comments(issues[1]).count("not dropped at this tip") == 1


def test_a_path_every_member_touches_names_nobody(fx, tmp_path):
    fx.members(3)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    members = [{"issue": str(i), "branch": f"feature/m{i}", "tip": T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip()} for i in range(3)]
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    assert cyc.named_members(base, members, "::error::tests: files/m1.txt differs") == [members[1]]
    assert cyc.named_members(base, members, "::error::x: README.md and files/m0.txt files/m1.txt files/m2.txt") == []
    # an attribute hook that names nobody does not stop the path scan: the text still names a member (#391)
    cyc.rc.hooks["attribute"] = "cat >/dev/null; exit 0"
    assert cyc.named_members(base, members, "AssertionError: files/m1.txt: expected a to equal b") == [members[1]]
    # a hook that names a member is believed as before
    cyc.rc.hooks["attribute"] = "cat >/dev/null; echo " + members[0]["issue"]
    assert cyc.named_members(base, members, "::error::tests: files/m1.txt differs") == [members[0]]
    del cyc.rc.hooks["attribute"]


# ── attribution ranks direct hits on the failing file above the path scan (#451, #450) ─────
def _on_master(fx, files):
    for p, c in files.items():
        (fx.work / p).parent.mkdir(parents=True, exist_ok=True)
        (fx.work / p).write_text(c)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "base files", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)


def _branch(fx, n, files):
    name = f"feature/d{n}"
    sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=fx.work)
    for p, c in files.items():
        (fx.work / p).parent.mkdir(parents=True, exist_ok=True)
        (fx.work / p).write_text(c)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"d{n}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    return {"issue": str(100 + n), "branch": name, "tip": T.git(fx.work, "rev-parse", name).stdout.strip()}


TEST_FILE = "tests/scripts/health-full-status.test.ts"
RED_ONE_FILE = (f"❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).\n"
                f"   {TEST_FILE}: passes on origin/master (this change's)\n"
                "::error::vitest: 1 failed in tests/scripts/health-full-status.test.ts "
                "(stack: scripts/alpha.ts scripts/beta.ts scripts/gamma.ts)\n")


def _five(fx):
    _on_master(fx, {TEST_FILE: "import { status } from '../../scripts/health-full-status'\nimport { x } from '../../scripts/lib/shared'\n",
                    "scripts/health-full-status.ts": "export const status = 1\n", "scripts/lib/shared.ts": "export const x = 1\n"})
    return [_branch(fx, 0, {"scripts/alpha.ts": "a\n"}), _branch(fx, 1, {"scripts/beta.ts": "b\n"}),
            _branch(fx, 2, {"scripts/health-full-status.ts": "export const status = 2\n"}),
            _branch(fx, 3, {"scripts/gamma.ts": "c\n"}), _branch(fx, 4, {"docs/notes.md": "n\n"})]


def test_a_one_file_red_reaching_one_member_of_five_returns_only_that_member(fx):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    # the path scan alone would name #100, #101 and #103 too: the failure text names their files
    assert hits == [members[2]]
    assert TEST_FILE in why["102"] and "direct hit" in why["102"] and "the source it tests" in why["102"]


def test_two_direct_hits_return_both_and_only_them(fx):
    members = _five(fx)
    members[0] = _branch(fx, 0, {TEST_FILE: "// changed\n", "scripts/alpha.ts": "a\n"})   # changes the test itself
    cyc = R.Cycle(fx.rc(), log=lambda m: None)                                             # #102 changes its source
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[0], members[2]]
    assert "the diff changes it" in why["100"] and "the source it tests" in why["102"]


def test_a_member_that_changes_only_a_file_the_test_imports_is_a_direct_hit(fx):
    members = _five(fx)
    members[2] = _branch(fx, 2, {"scripts/lib/shared.ts": "export const x = 2\n"})
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[2]] and "`scripts/lib/shared.ts`, which it imports" in why["102"]


def test_no_direct_hit_falls_through_to_the_path_scan_and_says_so(fx):
    members = _five(fx)[:4]
    members[2] = _branch(fx, 2, {"scripts/unrelated.ts": "u\n"})
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE.replace("scripts/beta.ts scripts/gamma.ts", ""))
    assert hits == [members[0]]
    assert why["100"].startswith("path scan, not the failing file") and f"no member's diff reaches the failing file `{TEST_FILE}`" in why["100"]


def test_a_direct_hit_every_member_shares_names_nobody_and_the_scan_decides(fx):
    members = _five(fx)[:2]
    members = [_branch(fx, i, {"scripts/lib/shared.ts": f"export const x = {i + 5}\n", f"scripts/own{i}.ts": "o\n"}) for i in range(2)]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, why = cyc.attribute(base, members, RED_ONE_FILE + "::error::at scripts/own1.ts:3\n")
    assert hits == [members[1]] and why["101"].startswith("path scan")
    assert f"every member's diff reaches the failing file `{TEST_FILE}`" in why["101"]


def test_a_hit_on_the_source_by_name_outranks_a_hit_on_an_imported_helper(fx):
    members = _five(fx)
    members[0] = _branch(fx, 0, {"scripts/lib/shared.ts": "export const x = 9\n"})   # imported helper only
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    hits, _ = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[2]]


def test_a_doc_with_the_tests_stem_or_a_path_in_a_comment_is_no_direct_hit(fx):
    _on_master(fx, {"tests/test_config.py": "# see plugins/x/notes.sh for history\nassert 'scripts/lib/data.sh'\n"})
    members = [_branch(fx, 0, {"docs/config.md": "d\n"}), _branch(fx, 1, {"plugins/x/notes.sh": "n\n"}),
               _branch(fx, 2, {"scripts/lib/data.sh": "d\n"}), _branch(fx, 3, {"src/config.py": "c\n"})]
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    red = "   tests/test_config.py: passes on origin/master (this change's)\n::error::pytest: 1 failed\n"
    hits, why = cyc.attribute(base, members, red)
    assert hits == [members[3]] and "`src/config.py`, the source it tests" in why["103"]


def test_the_attribute_hook_is_still_asked_first(fx):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    cyc.rc.hooks["attribute"] = "cat >/dev/null; echo 104"
    hits, why = cyc.attribute(base, members, RED_ONE_FILE)
    assert hits == [members[4]] and why["104"] == "named by the project's attribute hook"
    del cyc.rc.hooks["attribute"]


# ── an attribute hook that fails, prints nothing or narrows is visible (#538) ───────────────
RED_TWO_OWNERS = "::error::snapshot: scripts/alpha.ts scripts/beta.ts differ\n"   # #100's and #101's files


def _red_cycle(fx, tmp_path, monkeypatch, text, hook):
    logs, reports, returned, gated = [], [], [], []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.rc.hooks["attribute"] = hook
    red_log = tmp_path / "red.log"
    red_log.write_text(text)
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    monkeypatch.setattr(cyc.say, "report", reports.append)
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append(m["issue"]))
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False: gated.append(tuple(m["issue"] for m in ms)) or "green")
    return cyc, logs, reports, returned, gated


@pytest.mark.parametrize("hook,said", [("cat >/dev/null; echo 'no map for snapshot' >&2; exit 1", "exited 1"),
                                       ("cat >/dev/null; exit 0", "printed nothing"),
                                       ("cat >/dev/null; echo 999", "named no member of this set")])
def test_a_hook_that_names_nobody_is_logged_and_the_plugins_own_match_decides(fx, tmp_path, monkeypatch, hook, said):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, hook)
    cyc.bisect_or_attribute(members)
    line = next(ln for ln in logs if ln.startswith("attribute hook"))
    assert said in line and "the plugin's own match names #100 #101" in line
    if said == "exited 1":
        assert "stderr `no map for snapshot`" in line
    assert any(ln.startswith("attribution named 2 of 5 (path scan): #100 #101") for ln in logs)
    assert len(reports) == 1 and reports[0].startswith("train/x: attribute hook " + said)
    assert gated[:2] == [("100",), ("101",)]                         # each suspect alone; never the pair together
    assert not any(g == ("100", "101") for g in gated)


def test_a_failing_hooks_output_is_redacted_and_cannot_ping_or_break_the_report(fx, tmp_path, monkeypatch):
    members = _five(fx)
    hook = ("cat >/dev/null; echo 'curl -H Authorization: Bearer abcdef1234567890 https://u:pw@host/x GH_TOKEN=ghp_abcdefghijklmnop "
            "cc @someone see #12 `x`' >&2; exit 2")
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, hook)
    cyc.bisect_or_attribute(members)
    r = reports[0]
    for leak in ("abcdef1234567890", "u:pw@", "ghp_abcdefghijklmnop", "@someone", "#12", "`x`"):
        assert leak not in r, leak
    assert "exited 2" in r and "[redacted]" in r and r.count("`") == 4        # only the two code spans it opens
    assert "@\u200bsomeone" in r and "#\u200b12" in r
    assert "my secret pass" not in R._one_line("DB_PASSWORD='my secret pass' x")
    t = time.time()
    R._one_line("auth" * 50000 + "\n" + "x" * 100000)                       # a huge blob: bounded, not quadratic
    assert time.time() - t < 1


def test_a_hook_that_names_fewer_than_the_plugins_match_is_believed_and_the_rest_are_named(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, "cat >/dev/null; echo 100")
    cyc.bisect_or_attribute(members)
    assert returned == ["100"]
    line = "attribute hook named #100; the plugin's own match also names #101 (path scan, not the failing file) (not returned)"
    assert line in logs and reports == ["train/x: " + line]
    assert any(ln.startswith("attribution named 1 of 5 (the attribute hook): #100") for ln in logs)


def test_a_hook_that_names_what_the_plugin_names_adds_nothing_to_the_report(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, RED_TWO_OWNERS, "cat >/dev/null; printf '100\\n101\\n'")
    cyc.bisect_or_attribute(members)
    assert sorted(returned) == ["100", "101"] and reports == []
    assert not any(ln.startswith("attribute hook") for ln in logs)


def test_a_red_nothing_attributes_says_it_is_bisecting(fx, tmp_path, monkeypatch):
    members = _five(fx)
    cyc, logs, reports, returned, gated = _red_cycle(fx, tmp_path, monkeypatch, "::error::tests: 1 failed\n", "cat >/dev/null; exit 3")
    monkeypatch.setattr(cyc, "bisect", lambda ms: gated.append("bisect"))
    cyc.bisect_or_attribute(members)
    assert "attribution named nobody; bisecting the 5 members" in logs and gated == ["bisect"]
    assert len(reports) == 1 and "exited 3" in reports[0] and "names nobody either" in reports[0]


def test_a_variable_rooted_source_line_is_an_import():
    refs = R.test_file_refs("tests/test_b.sh", 'source "$ROOT/plugins/autocoder/scripts/lib.sh"\n. "${SCRIPTS}/other.sh"\n')
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/lib.sh"})[0] == 2
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/other.sh"})[0] == 2
    assert R.direct_hit("tests/test_b.sh", refs, {"plugins/autocoder/scripts/unrelated.sh"}) is None


def test_failing_test_files_reads_the_retest_lines_else_test_paths_on_error_lines():
    assert R.failing_test_files(RED_ONE_FILE) == [TEST_FILE]
    assert R.failing_test_files("::error::vitest: failed tests/a.test.ts and src/b.ts\nnoise tests/c.test.ts\n") == ["tests/a.test.ts"]
    assert R.failing_test_files("::error::tests: 1 failed\n") == []


def test_the_return_comment_and_log_name_the_failing_file_and_the_evidence(fx, monkeypatch, tmp_path):
    members = _five(fx)
    logs, returned = [], []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    red_log = tmp_path / "red.log"
    red_log.write_text(RED_ONE_FILE)
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::vitest: 1 failed", "log": str(red_log)}}
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append((m["issue"], why)))
    regated = []
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False: regated.append([m["issue"] for m in ms]) or "green")
    cyc.bisect_or_attribute(members)
    assert [r[0] for r in returned] == ["102"]
    assert "the one the failure names" in returned[0][1] and TEST_FILE in returned[0][1] and "direct hit" in returned[0][1]
    assert regated == [["100", "101", "103", "104"]]                # the re-gated set is the other four
    line = next(ln for ln in logs if ln.startswith("returned"))
    assert "#102 (direct hit: the failing file" in line and "re-gating the remaining 4" in line


# ── several named members are suspects, gated alone before anyone is returned (#527) ──────
def test_a_combination_red_naming_six_of_eight_returns_only_the_member_that_reproduces(fx):
    # a registry walk prints six members' paths; the defect is the combination of m1 and m3. Each suspect is gated
    # alone: m0, m1, m2 land, m3 then fails alone on a master that holds m1 and is the only one returned; the rest land
    issues = fx.members(8)
    (fx.state / "combo").write_text("files/m1.txt files/m3.txt\n")
    (fx.state / "registry").write_text(" ".join(f"files/m{i}.txt" for i in range(6)) + "\n")
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    cyc.run()
    assert [fx.on_master(i) for i in range(8)] == [True, True, True, False, True, True, True, True]
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 3 + ["OPEN"] + ["CLOSED"] * 4
    gates = fx.gates()
    assert len(gates) == 6                                       # the train, m0, m1, m2, m3 alone, then the other four
    assert sorted(gates[5]) == sorted(f"files/m{i}.txt" for i in (4, 5, 6, 7))
    note = fx.comments(issues[3])
    assert "among 6 suspects" in note and "reproduces it" in note and f"#{issues[1]}" in note and "combination" in note
    assert any(ln.startswith("the failure names 6 members, so they are suspects") for ln in logs)


def test_suspects_are_gated_alone_and_only_the_reproducing_one_is_returned(fx, monkeypatch, tmp_path):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    red_log = tmp_path / "red.log"
    red_log.write_text("::error::snapshot: scripts/alpha.ts scripts/beta.ts scripts/gamma.ts differ\n")
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append((m["issue"], drop)))
    verdicts = {("100",): "green", ("101",): "red", ("103", "102", "104"): "green"}
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False: gated.append(tuple(m["issue"] for m in ms)) or verdicts[gated[-1]])
    cyc.bisect_or_attribute(members)
    assert gated == [("100",), ("101",), ("103", "102", "104")]  # #103 (not yet gated) goes with the unnamed two
    assert returned == [("101", True)]


def test_suspects_left_when_a_lone_gate_is_infra_stay_in_the_queue_unreturned(fx, monkeypatch, tmp_path):
    members = _five(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    red_log = tmp_path / "red.log"
    red_log.write_text("::error::snapshot: scripts/alpha.ts scripts/beta.ts differ\n")
    cyc.record = {"lastRed": {"train": "train/x", "line": "::error::snapshot", "log": str(red_log)}}
    returned, gated = [], []
    monkeypatch.setattr(cyc, "_return_to_owner", lambda m, why, cause, log_path, drop=True: returned.append(m["issue"]))
    monkeypatch.setattr(cyc, "gate_set", lambda ms, first=False, replan=False: gated.append(tuple(m["issue"] for m in ms)) or "infra")
    cyc.bisect_or_attribute(members)
    assert gated == [("100",)] and returned == []


# ── member accounting survives a failed tracker call ────────────────────────────────────
def test_a_failed_tracker_call_does_not_change_the_member_set(fx, monkeypatch):
    issues = fx.members(4)
    real = T.tracker

    def flaky(cfg, *args, **kw):
        if args[0] in ("issue_comment", "issue_close"):
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", flaky)
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    assert all(fx.on_master(i) for i in range(4))                  # they landed, git says so
    assert sorted(cyc.landed_total) == sorted(str(i) for i in issues)
    st = R.State(fx.rc())
    assert len(st.pending()) >= 4                                   # the closes wait in the retry list
    monkeypatch.setattr(T, "tracker", real)
    assert R.Reporter(fx.rc(), st, lambda m: None).flush() == []
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 4
    assert st.pending() == []


def _comment_bodies(fx, issue):
    return [c["body"] for c in T.ready_comments(json.loads(T.tracker(fx.rc().cfg, "issue_get", str(issue)).stdout))]


def test_a_failed_comment_is_posted_by_the_next_daemon_tick_and_leaves_the_queue(fx, monkeypatch):
    # #529: the write fails once and is queued; no cycle runs after it, yet the next tick delivers it
    issue = fx.members(1)[0]
    real = T.tracker
    fails = {"left": 1}

    def once_down(cfg, *args, **kw):
        if args[0] == "issue_comment" and fails["left"]:
            fails["left"] -= 1
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", once_down)
    st = R.State(fx.rc())
    assert R.Reporter(fx.rc(), st, lambda m: None).say(issue, "returned: the gate failed") is False
    assert [r["issue"] for r in st.pending()] == [str(issue)]
    monkeypatch.setattr(T, "plan_queue", lambda cfg, log=None: [])   # nothing launchable: the tick runs no cycle
    logs = []
    R.Daemon(fx.rc(), log=logs.append, once=True, sleep=lambda s: None).tick()
    assert st.pending() == []
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 1
    assert any("1 queued tracker write(s) now on the tracker" in ln for ln in logs)


def test_a_write_that_exits_0_and_posts_nothing_stays_queued_and_is_named(fx, monkeypatch):
    issue = fx.members(1)[0]
    real = T.tracker

    def swallow(cfg, *args, **kw):
        if args[0] == "issue_comment":
            return subprocess.CompletedProcess(args, 0, "", "")      # a 200 to a request that did nothing
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", swallow)
    st = R.State(fx.rc())
    logs = []
    rep = R.Reporter(fx.rc(), st, logs.append)
    assert rep.say(issue, "returned: the gate failed") is True     # accepted: the caller does not write it again
    assert rep.flush() == [str(issue)] and len(st.pending()) == 1
    assert any(f"still queued, for #{issue}" in ln for ln in logs)
    # a write whose call once succeeded is read again on each flush, never posted again (a tracker that rewrites
    # comment text would otherwise get one copy per tick)
    calls = []
    monkeypatch.setattr(T, "tracker", lambda cfg, *args, **kw: calls.append(args[0]) or real(cfg, *args, **kw))
    assert rep.flush() == [str(issue)] and calls == ["issue_get"]
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 0


def test_an_identical_comment_from_an_earlier_cycle_does_not_stand_in_for_a_failed_write(fx, monkeypatch):
    # #529 review: the same return text reaches one issue in two cycles; the second write fails and must be
    # posted by the retry, not dropped because the first cycle's comment carries the same text
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: the gate failed") is True
    real = T.tracker

    def down(cfg, *args, **kw):
        if args[0] == "issue_comment":
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", down)
    assert rep.say(issue, "returned: the gate failed") is False
    monkeypatch.setattr(T, "tracker", real)
    assert rep.flush() == [] and st.pending() == []
    assert sum("returned: the gate failed" in b for b in _comment_bodies(fx, issue)) == 2


def test_a_write_queued_while_the_tracker_was_unreadable_is_posted_even_with_an_identical_earlier_comment(fx, monkeypatch):
    # #529 review: the tracker is down for both the pre-read and the write; an identical comment from an earlier
    # cycle must not make the retry drop the row unsent. A row from before the count (no `before`) is the same.
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: the gate failed") is True
    real = T.tracker

    def down_get(cfg, *args, **kw):
        if args[0] == "issue_get":
            return subprocess.CompletedProcess(args, 1, "", "down")
        if args[0] == "issue_comment":
            raise RuntimeError("tracker is down")
        return real(cfg, *args, **kw)

    monkeypatch.setattr(T, "tracker", down_get)
    assert rep.say(issue, "returned: the gate failed") is False
    assert st.pending()[0]["before"] is None
    st.save_pending(st.pending() + [{"issue": str(issue), "body": "returned: legacy row", "close": False}])
    monkeypatch.setattr(T, "tracker", real)
    assert rep.flush() == [] and st.pending() == []
    bodies = _comment_bodies(fx, issue)
    assert sum("returned: the gate failed" in b for b in bodies) == 2 and sum("returned: legacy row" in b for b in bodies) == 1


def test_a_write_accepted_but_never_shown_is_dropped_after_the_check_limit(fx, monkeypatch):
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    logs = []
    rep = R.Reporter(fx.rc(), st, logs.append)
    st.save_pending([{"issue": str(issue), "body": "never shown", "close": False, "before": 0, "posted": True,
                      "checks": R.POSTED_CHECKS - 2}])
    assert rep.flush() == [str(issue)]
    assert rep.flush() == [] and st.pending() == []
    assert any("no longer checked" in ln for ln in logs)


def test_a_queued_write_that_already_landed_is_dropped_without_posting_again(fx):
    # the write landed although its call reported a failure (a timeout after the server acted): a retry would
    # post it twice, so the flush reads the issue first
    issue = fx.members(1)[0]
    st = R.State(fx.rc())
    rep = R.Reporter(fx.rc(), st, lambda m: None)
    assert rep.say(issue, "returned: once only") is True
    st.save_pending([{"issue": str(issue), "body": "returned: once only", "close": False, "before": 0}])
    assert rep.flush() == [] and st.pending() == []
    assert sum("returned: once only" in b for b in _comment_bodies(fx, issue)) == 1


def test_a_cycle_left_by_a_dead_process_is_reconciled_against_git(fx):
    issues = fx.members(2)
    cfg = fx.rc().cfg
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(2)]
    fx.land_branch = sh("git", "push", "-q", "origin", f"{tips[0]}:refs/heads/master", cwd=fx.work)   # member 0 landed, then the process died
    st = R.State(fx.rc())
    st.save_cycle({"started": "then", "members": [{"issue": str(issues[i]), "branch": f"feature/m{i}", "tip": tips[i], "status": "gating", "note": ""} for i in range(2)]})
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.reconcile()
    assert fx.state_of(issues[0]) == "CLOSED" and fx.state_of(issues[1]) == "OPEN"
    assert st.cycle() == {} and not (cfg.state_dir / "current.tsv").exists()


# ── adaptive batch size ─────────────────────────────────────────────────────────────────
def test_the_limit_starts_at_eight_grows_after_green_halves_after_red_and_keeps_its_floor_and_ceiling(fx):
    st = R.State(fx.rc())
    assert st.limit() == 8
    assert st.record_batch(8, "green") == (8, 9)
    assert st.record_batch(9, "red") == (9, 4)
    assert st.record_batch(4, "red") == (4, 2)
    assert st.record_batch(2, "red") == (2, 2)                     # floor
    assert st.record_batch(2, "abort") == (2, 2)
    fx.train.update(batchMax=3)
    fx.write_config()
    st = R.State(fx.rc())
    st.record_batch(2, "green"); st.record_batch(3, "green")
    assert st.limit() == 3                                         # ceiling
    assert st.batch()["history"][0]["verdict"] == "green"


def test_the_plan_is_cut_at_the_limit(fx):
    issues = fx.members(6)
    fx.train.update(batchStart=3)
    fx.write_config()
    fx.run()
    assert [len(g) for g in fx.gates()] == [3]
    dropped = {row["issue"]: row["detail"] for row in events_of("plan-dropped")}
    assert set(dropped) == set(issues[3:])
    assert {(d["state"], d["reason"]) for d in dropped.values()} == {("skip", "batch limit (3) reached")}


def test_planner_fault_records_provisional_and_unjudged_candidates(fx, monkeypatch):
    issues = fx.members(2)

    def partial_plan(cfg, rows, limit, on_candidate):
        row = rows[0]
        return [f"train\t{row['issue']}\t{row['branch']}\t{row['tip']}\tprovisional"], "test fault"

    monkeypatch.setattr(T, "plan_train", partial_plan)
    code, _ = fx.run()
    assert code == 2 and fx.gates() == []
    dropped = {row["issue"]: row["detail"] for row in events_of("plan-dropped")}
    assert set(dropped) == set(issues)
    assert {(d["state"], d["reason"]) for d in dropped.values()} == {("skip", "planner stopped: test fault")}


# ── lease, preflight, regeneration, timings ─────────────────────────────────────────────
def test_a_second_train_is_refused_while_the_lease_is_held(fx):
    held = R.Lease(R.State(fx.rc()))
    assert held.acquire()[0]
    fx.members(2)
    code, _ = fx.run()
    assert code == 1 and fx.gates() == []
    held.release()
    assert fx.run()[0] == 0 and len(fx.gates()) == 1


def test_a_failing_preflight_refuses_before_anything_is_planned(fx):
    fx.members(2)
    fx.train["hooks"] = {"preflight": "echo 'node_modules is stale: npm ci'; exit 1"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 1 and fx.gates() == [] and not (fx.root / "scratch").exists()


def test_the_regeneration_hook_runs_on_the_assembled_tree_and_is_committed(fx):
    fx.members(2)
    fx.train["hooks"] = {"regenerate": "ls files | sort | tr '\\n' ' ' > generated.txt"}
    fx.write_config()
    fx.run()
    assert sh("git", "show", "origin/master:generated.txt", cwd=fx.work).stdout.split() == ["m0.txt", "m1.txt"]
    assert "generated.txt" in fx.gates()[0]


def test_the_regeneration_runs_once_on_the_assembled_tree_and_a_post_merge_hook_never_per_candidate(fx):
    """The planner's probes and the assembly's merges run hooks off: a repository post-merge hook that
    regenerates the tree would otherwise run per candidate (27 minutes of planning for a size-6 train,
    measured); the project's regeneration runs ONCE, on the assembled tree."""
    fx.members(3)
    hooks = fx.root / "hooks"
    hooks.mkdir()
    (hooks / "post-merge").write_text('#!/bin/bash\necho hook >> "$FX_STATE/marker"\n')
    (hooks / "post-merge").chmod(0o755)
    sh("git", "config", "core.hooksPath", str(hooks), cwd=fx.work)
    fx.train["hooks"] = {"regenerate": 'echo regen >> "$FX_STATE/marker"'}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and all(fx.on_master(i) for i in range(3))
    assert (fx.state / "marker").read_text().split() == ["regen"]


def test_a_failing_regeneration_blames_nobody_and_gates_nothing(fx):
    issues = fx.members(2)
    fx.train["hooks"] = {"regenerate": "echo 'generator exploded'; exit 3"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and fx.gates() == [] and fx.dropped() == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]


def test_the_assembly_s_chain_merges_carry_the_train_switch_for_merge_drivers(fx):
    """#364: the assembly's merges are chain merges too; a regenerate driver keeps ours under the switch and
    the regenerate hook rewrites the assembled tree once."""
    marker = fx.root / "driver-env"
    probe = fx.root / "probe.sh"
    probe.write_text(f"#!/bin/sh\necho \"${{AUTOCODER_TRAIN_MERGE:-unset}} ${{AUTOCODER_TRAIN_PHASE:-unset}}\" >> '{marker}'\nexit 0\n")
    probe.chmod(0o755)
    sh("git", "config", "merge.probe.driver", f"sh {probe} %O %A %B %P", cwd=fx.work)
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    (fx.work / "gen.txt").write_text("base\n")
    (fx.work / ".gitattributes").write_text("gen.txt merge=probe\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "a generated file under the probe driver", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    issues = []
    for n in range(2):
        name = f"feature/m{n}"
        sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=fx.work)
        (fx.work / "gen.txt").write_text(f"changed by m{n}\n")
        (fx.work / "files").mkdir(exist_ok=True)
        (fx.work / f"files/m{n}.txt").write_text(f"{n}\n")
        sh("git", "add", "-A", cwd=fx.work)
        sh("git", "commit", "-q", "-m", f"work {n}", cwd=fx.work)
        sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
        sh("git", "checkout", "-q", "master", cwd=fx.work)
        r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"m{n}", "--body", "", "--label", "ready-for-review", cwd=fx.work)
        issues.append(json.loads(r.stdout)["number"])
        sh(sys.executable, str(ISSUES_FILE), "comment", str(issues[-1]), "--body", f"READY on `{name}`", cwd=fx.work)
    marker.unlink(missing_ok=True)
    fx.train["hooks"] = {"regenerate": "printf 'regenerated on the assembled tree\\n' > gen.txt"}
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    seen = set(filter(None, marker.read_text().split("\n")))
    assert "1 assemble" in seen, seen                      # m1's merge after m0 conflicted in gen.txt at assembly
    assert seen <= {"1 plan", "1 assemble"}, seen          # every train merge carried the switch; no developer merge ran the driver
    assert sh("git", "show", "origin/master:gen.txt", cwd=fx.work).stdout == "regenerated on the assembled tree\n"
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]


def test_a_regeneration_that_fails_on_one_member_alone_returns_that_member_and_gates_the_rest_in_the_same_cycle(fx):
    """#364: a failed assembled regeneration that names no path is attributed once, by trying each member
    alone; the member whose tree fails alone is returned. #546: the rest, each just shown to regenerate alone,
    are re-assembled and gated in the SAME cycle rather than left for a re-plan on the next tick."""
    issues = fx.members(3)
    fx.train["hooks"] = {"regenerate": "if [ -f files/m1.txt ]; then echo 'generator exploded'; exit 3; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1                    # one gate, this cycle, for the two that passed alone
    assert sorted(fx.gates()[0]) == ["files/m0.txt", "files/m2.txt"]
    assert [str(i) for i in cyc.returned_total] == [str(issues[1])]
    assert [d[0] for d in fx.dropped()] == [str(issues[1])]
    assert "fails on this member's tree alone" in fx.comments(issues[1])
    assert fx.on_master(0) and fx.on_master(2) and not fx.on_master(1)
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "OPEN", "CLOSED"]
    assert cyc.first_verdict == "green"                           # the cycle landed: the daemon follows on at once


def test_a_regeneration_that_fails_again_without_the_returned_member_ends_the_cycle(fx):
    """#546: the rest are re-assembled and regenerated once more; if that fails too (an interaction between
    the members that each passed alone), the cycle ends with them in the queue, nobody else blamed."""
    issues = fx.members(3)
    fx.train["hooks"] = {"regenerate": "if [ -f files/m1.txt ]; then exit 3; fi; "
                                       "if [ -f files/m0.txt ] && [ -f files/m2.txt ]; then exit 4; fi; true"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and fx.gates() == []
    assert [str(i) for i in cyc.returned_total] == [str(issues[1])]
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 3
    assert not fx.on_master(0) and not fx.on_master(2)
    assert cyc.first_verdict == "regen"


def test_a_regeneration_every_member_fails_alone_blames_nobody(fx):
    """Every member failing alone is the regeneration's own failure (as a path every member touches names
    nobody): no member is returned."""
    issues = fx.members(2)
    fx.train["hooks"] = {"regenerate": "echo 'generator exploded'; exit 3"}
    fx.write_config()
    code, cyc = fx.run()
    assert code == 0 and fx.gates() == [] and fx.dropped() == [] and cyc.returned_total == []
    assert [fx.state_of(i) for i in issues] == ["OPEN", "OPEN"]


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


def tips(fx, n):
    return [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(n)]


def test_a_squash_landing_closes_every_member_by_its_content(fx):
    """4.38.0+ lands a train as ONE squash commit, so no member tip is an ancestor of master and no member
    commit is patch-equivalent to one there; the content proof closes them."""
    issues = fx.members(3)
    before = tips(fx, 3)
    (fx.state / "squash").write_text("")
    code, cyc = fx.run()
    assert code == 0 and len(fx.gates()) == 1
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    assert all(sh("git", "merge-base", "--is-ancestor", t, "origin/master", cwd=fx.work, check=False).returncode != 0 for t in before)
    assert all(T.landing_proof(fx.rc().cfg, t) == "content" for t in before)
    assert [fx.state_of(i) for i in issues] == ["CLOSED"] * 3
    assert all("landing proof: content" in fx.comments(i) for i in issues)
    assert all(sh("git", "rev-parse", "--verify", "-q", f"origin/feature/m{n}", cwd=fx.work, check=False).returncode != 0 for n in range(3))
    assert fx.dropped() == [] and R.State(fx.rc()).cycle() == {}


def test_a_squash_landing_that_lacks_a_members_work_leaves_that_member_open_and_in_the_queue(fx):
    issues = fx.members(3)
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m1.txt\n")
    code, cyc = fx.run()
    assert code == 0
    assert [fx.state_of(i) for i in issues] == ["CLOSED", "OPEN", "CLOSED"]
    assert "landed on" not in fx.comments(issues[1])
    assert sh("git", "rev-parse", "--verify", "-q", "origin/feature/m1", cwd=fx.work, check=False).returncode == 0
    assert fx.dropped() == [] and R.State(fx.rc()).cycle() == {}
    first = T.plan_queue(fx.rc().cfg)[0]
    assert str(first["issue"]) == str(issues[1]) and first["state"] in ("queue", "launched")


def _labels_of(fx, issue):
    data = json.loads(T.tracker(fx.rc().cfg, "issue_get", str(issue)).stdout)
    return {lb["name"] if isinstance(lb, dict) else lb for lb in data.get("labels") or []}


def test_a_member_with_a_keep_open_label_is_landed_and_parked_not_closed(fx):
    """#532: `keepOpenOnLandLabels` names labels whose second half happens after the landing (an environment
    apply, an approval). Such a member gets the landing comment, leaves the queue (ready label off) and is
    parked under awaiting-integration; a member without one closes as before."""
    kept = fx.member(0, labels=("needs-azure",))
    plain = fx.member(1)
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": ["needs-azure", "needs-approval"]}))
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.on_master(1)
    assert [fx.state_of(kept), fx.state_of(plain)] == ["OPEN", "CLOSED"]
    assert "landed on `master`" in fx.comments(kept) and "Kept open: `needs-azure`; close it when that half is done." in fx.comments(kept)
    labels = _labels_of(fx, kept)
    assert "awaiting-integration" in labels and "ready-for-review" not in labels and "needs-azure" in labels
    # its newest READY was landed: the planner does not queue it again
    assert all(str(it["issue"]) != str(kept) for it in T.plan_queue(fx.rc().cfg))


def test_a_kept_open_issue_with_a_newer_unlanded_ready_rejoins_the_queue(fx):
    """#532 review: a kept-open member is parked under awaiting-integration, which the planner's list leaves
    out, so a newer READY on a branch the landing did not carry must take the park label off as well."""
    kept = fx.member(0, labels=("needs-azure",))
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": ["needs-azure"]}))
    fx.run()
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    landed = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    sh("git", "checkout", "-q", "-B", "feature/m0-upper", "origin/master", cwd=fx.work)
    (fx.work / "files").mkdir(exist_ok=True)
    (fx.work / "files/upper.txt").write_text("u\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "upper", cwd=fx.work)
    sh("git", "push", "-q", "origin", "feature/m0-upper", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    sh(sys.executable, str(ISSUES_FILE), "comment", str(kept), "--body", "READY on `feature/m0-upper`", cwd=fx.work)
    assert T.reopen_if_newer_ready(fx.rc().cfg, kept, "feature/m0", landed, kept_open=True)
    labels = _labels_of(fx, kept)
    assert "ready-for-review" in labels and "awaiting-integration" not in labels and fx.state_of(kept) == "OPEN"
    assert "re-queued. This issue stayed open" in fx.comments(kept)
    assert any(str(it["issue"]) == str(kept) for it in T.plan_queue(fx.rc().cfg))


def test_keep_open_on_land_labels_default_to_none_and_must_be_a_list(fx, tmp_path):
    assert fx.rc().cfg.keep_open_labels == []
    cfg = json.loads((fx.work / ".autocoder.json").read_text())
    (fx.work / ".autocoder.json").write_text(json.dumps({**cfg, "keepOpenOnLandLabels": "needs-azure"}))
    with pytest.raises(SystemExit, match="keepOpenOnLandLabels"):
        fx.rc()


def test_the_landed_hook_runs_once_after_a_landing_with_the_landing_in_its_environment(fx):
    issues = fx.members(2)
    base = T.git(fx.work, "rev-parse", "origin/master").stdout.strip()
    before = tips(fx, 2)
    fx.train["hooks"] = {"landed": 'printf "%s %s %s %s\\n" "$AUTOCODER_TRAIN_BRANCH" "$AUTOCODER_TRAIN_LANDED" "$AUTOCODER_TRAIN_BASE" "$AUTOCODER_TRAIN_INTEGRATION" >> "$FX_STATE/landed.log"; printf "%s\\n" "$AUTOCODER_TRAIN_MEMBERS" >> "$FX_STATE/landed.log"; pwd >> "$FX_STATE/landed.log"'}
    fx.write_config()
    fx.run()
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    lines = (fx.state / "landed.log").read_text().splitlines()
    head = lines[0].split()
    assert head[0].startswith("train/") and head[1] == T.git(fx.work, "rev-parse", "origin/master").stdout.strip() and head[2] == base and head[3] == "master"
    assert lines[1:3] == [f"{issues[0]}\t{before[0]}\tfeature/m0", f"{issues[1]}\t{before[1]}\tfeature/m1"]
    assert lines[3] == str(fx.work.resolve()) and len(lines) == 4


def test_a_failing_landed_hook_cannot_unland_and_is_reported(fx):
    issues = fx.members(2)
    report = fx.member(9)
    fx.train["hooks"] = {"landed": "echo 'upstream push refused'; exit 4"}
    fx.train["reportIssue"] = str(report)
    fx.write_config()
    code, _ = fx.run()
    assert code == 0 and [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]
    assert "`landed` hook exited 4" in fx.comments(report) and "upstream push refused" in fx.comments(report)


def test_the_landed_hook_runs_on_a_partial_landing_and_names_the_members_apart(fx):
    issues = fx.members(2)
    before = tips(fx, 2)
    (fx.state / "squash").write_text("")
    (fx.state / "squash-omit").write_text("files/m0.txt\n")
    fx.train["hooks"] = {"landed": 'printf "landed=%s\\nunlanded=%s\\n" "$AUTOCODER_TRAIN_MEMBERS" "$AUTOCODER_TRAIN_UNLANDED" >> "$FX_STATE/landed.log"'}
    fx.write_config()
    fx.run()
    assert (fx.state / "landed.log").read_text().splitlines() == [f"landed={issues[1]}\t{before[1]}\tfeature/m1", f"unlanded={issues[0]}\t{before[0]}\tfeature/m0"]


def test_a_row_the_timings_writer_refuses_is_logged_and_the_cycle_goes_on(fx):
    """#505: timing() is best-effort, but a refused row must leave a trace in the cycle's log."""
    refuse = fx.root / "refuse.sh"
    refuse.write_text("#!/bin/bash\necho \"landing-timings: argument --cause: invalid choice: 'bogus'\" >&2\nexit 2\n")
    fx.train["timingsCmd"] = f"bash {refuse}"
    fx.write_config()
    issues = fx.members(2)
    logs = []
    cyc = R.Cycle(fx.rc(), log=logs.append)
    code, _ = cyc.run()
    assert code == 0 and [fx.state_of(i) for i in issues] == ["CLOSED", "CLOSED"]   # never fatal
    refused = [ln for ln in logs if ln.startswith("timings row refused")]
    assert refused and all("invalid choice: 'bogus'" in ln and "(exit 2)" in ln for ln in refused)
    assert any("change --issue" in ln for ln in refused)        # the refused row's own arguments are named


def test_timing_rows_go_through_the_writer(fx):
    fx.members(3)
    fx.run()
    rows = (fx.state / "timings.log").read_text().splitlines()
    assert sum(r.startswith("change --issue") and "--event batched" in r for r in rows) == 3
    assert sum(r.startswith("change --issue") and "--event landed" in r for r in rows) == 3
    # every landed row names the landed commit (the landing report looks the CI verdict up by it)
    assert all(re.search(r"--event landed --batch \S+ --sha [0-9a-f]{40}$", r) for r in rows if "--event landed" in r)
    # the verdict row carries the assembly and gate seconds; a green batch gets a second row with the publish
    # seconds once the close-out is done (the report merges the rows of one id)
    batch = [r for r in rows if r.startswith("batch ")]
    assert len(batch) == 2 and all("--verdict green" in r and "--members" in r for r in batch)
    assert "--assembly-s" in batch[0] and "--gate-s" in batch[0] and "--publish-s" in batch[1]
    assert re.search(r"--assembly-s \d+ --gate-s \d+", batch[0]) and re.search(r"--publish-s \d+ --verdict green$", batch[1])
    plan = [r for r in rows if r.startswith("plan --issue")]
    assert len(plan) == 3 and all("--verdict train --seconds" in r for r in plan)
    # every READY reached the ledger once, stamped with the comment's own time (the file backend keeps minutes)
    ready = [r for r in rows if r.startswith("change --issue") and "--event ready" in r]
    assert len(ready) == 3 and all(re.search(r"--event ready --ts \d{4}-\d\d-\d\dT\d\d:\d\d:00Z$", r) for r in ready)
    fx.run()   # a second cycle sees the same READYs (closed issues are not listed) and writes no second row
    rows2 = (fx.state / "timings.log").read_text().splitlines()
    assert sum(r.startswith("change --issue") and "--event ready" in r for r in rows2) == 3


def test_every_ledger_row_and_the_gate_learn_the_repository_id(fx):
    fx.members(2)
    fx.run()
    rid = T.repo_id(fx.rc().cfg)
    assert rid and re.fullmatch(r"work-[0-9a-f]{8}", rid)
    assert set((fx.state / "timings-repo.log").read_text().split()) == {rid}
    assert set((fx.state / "gate-repo.log").read_text().split()) == {rid}


def _batch_verdicts(fx):
    rows = [ln.split() for ln in (fx.state / "timings.log").read_text().splitlines()]
    return [(r[r.index("--verdict") + 1], r[r.index("--cause") + 1] if "--cause" in r else "") for r in rows if r[:1] == ["batch"] and "--verdict" in r]


def _abandoned_cleanly(fx, issues, limit_before):
    """#523: one gate, nobody returned or dropped, every member open and offered again, the limit unchanged."""
    assert len(fx.gates()) == 1                                         # no re-gate, no re-train of the rest
    assert fx.dropped() == [] and [fx.state_of(i) for i in issues] == ["OPEN"] * len(issues)
    for i in issues:   # nobody told the gate failed or handed the branch back
        assert "gate failed" not in fx.comments(i) and "returned" not in fx.comments(i).lower()
    assert _batch_verdicts(fx) == [("aborted", "other")]
    b = R.State(fx.rc()).batch()
    assert b["limit"] == limit_before and b["history"][-1]["verdict"] == "abandoned"
    launched = fx.rc().cfg.launched
    assert not launched.exists() or launched.read_text().strip() == ""   # offered again at the same tips


def test_a_gate_ended_by_a_signal_is_abandoned_and_the_train_records_the_gate_end_it_could_not(fx):
    # #523 (was infra, re-gated once): a signal with no verdict line is abandoned; the cycle ends at once
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("killed\n")
    fx.run()
    _abandoned_cleanly(fx, issues, limit)
    events = [json.loads(ln) for ln in Path(os.environ["AUTOCODER_ISSUE_EVENTS"]).read_text().splitlines()]
    ends = [e for e in events if e["event"] == "gate-end"]
    assert len(ends) == 1 and ends[0]["issue"] == 0 and ends[0]["detail"]["outcome"] == "aborted"
    assert ends[0]["branch"].startswith("train/") and "signal" in ends[0]["detail"]["reason"] and ends[0]["detail"]["duration_s"] >= 0


def _signalled_members(fx, n=2):
    issues = fx.members(n)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(n)]
    return [{"issue": str(i), "branch": f"feature/m{k}", "tip": t} for k, (i, t) in enumerate(zip(issues, tips))]


def test_a_signalled_waiter_is_judged_red_from_the_gate_s_own_log(fx, tmp_path):
    # #517: the waiter was killed (exit -9) before it relayed the verdict; the gate's own log, named by the
    # wrapper's `gate launched` line, has its full rejection: the verdict is the gate's, not `infra`
    members = _signalled_members(fx)
    own = tmp_path / "own-gate.log"
    own.write_text("❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).\n"
                   "❌ origin/master passes alone, so this change broke it. NOT pushing.\n")
    cap = tmp_path / "capture.log"
    cap.write_text(f"gate launched: issue 0 pid 4242 log {own}\n⏳ waiting on the gate\n")
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    assert cyc.judge(-9, cap, members) == ("red", "❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).")
    # an ❌ line the gate wrote before it decided (killed during its base run) is not a verdict
    own.write_text("❌ Tests fail on the integrated tree 73ed0986 (1 named failure(s)).\n")
    assert cyc.judge(-9, cap, members)[0] == "abandoned"
    # no own log at all: no verdict, abandoned (#523)
    cap.write_text("⏳ waiting on the gate\n")
    assert cyc.judge(-9, cap, members) == ("abandoned", "the gate ended by signal (exit -9) with no verdict")


def test_a_signalled_waiter_is_judged_green_from_the_gate_s_own_log_by_merge_launch_s_name(fx, tmp_path, monkeypatch):
    # #517: no `gate launched` line; the own log is merge-launch.sh's autocoder-merge-<repo-id>-<issue>.log, written
    # since the gate started. A `merged into` line counts only with the members' tips on the integration branch.
    monkeypatch.setenv("AUTOCODER_TMP", str(tmp_path / "merge-tmp"))
    (tmp_path / "merge-tmp").mkdir()
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.gate_t0 = __import__("time").time()
    own = tmp_path / "merge-tmp" / f"autocoder-merge-{cyc.repo_id}-0.log"
    cyc.gate_ident = ("train/t-1", "")
    own.write_text("Feature: train/t-1\n✅ Issue #0 merged into 'master' and verified: tests passed on the published tree 0123abcd.\n")
    cap = tmp_path / "capture.log"
    cap.write_text("⏳ waiting on the gate\n")
    assert cyc.judge(-9, cap, members)[0] == "abandoned"      # the members are not on master: a `merged into` alone is no landing
    sh("git", "checkout", "-q", "-B", "land", "origin/master", cwd=fx.work)
    for m in members:
        sh("git", "merge", "-q", "--no-edit", m["tip"], cwd=fx.work)
    sh("git", "push", "-q", "origin", "land:master", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    assert cyc.judge(-9, cap, members) == ("green", "")
    # a log of the same name that names another train is another gate's, never read
    cyc.gate_ident = ("train/t-2", "fedcba9876543210")
    assert cyc.gate_own_log("") is None
    cyc.gate_ident = ("train/t-1", "")
    # the same name written before this gate started is an earlier gate's log, never read
    os.utime(own, (cyc.gate_t0 - 600, cyc.gate_t0 - 600))
    assert cyc.gate_own_log("") is None


def test_a_gate_that_exits_1_with_no_verdict_line_is_abandoned_not_red(fx):
    # #523: stages printed, exit 1, no `::error::` / `❌` / landing line: no return comments, no second gate
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("noverdict\n")
    fx.run()
    _abandoned_cleanly(fx, issues, limit)


def test_a_real_error_line_with_exit_1_is_still_red(fx, tmp_path):
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cap = tmp_path / "capture.log"
    cap.write_text("stage: tests\n::error::tests: 1 failed\n")
    assert cyc.judge(1, cap, members) == ("red", "::error::tests: 1 failed")
    cap.write_text("stage: tests\n")
    assert cyc.judge(1, cap, members) == ("abandoned", "the gate exited 1 with no verdict line")


def test_stop_gate_marks_the_running_gate_abandoned_and_ends_its_process_group(fx):
    # #523: a coordinator stops a running gate; its early ❌ line is not read as a red, nobody is returned
    import threading, time as _t
    issues = fx.members(3)
    limit = R.State(fx.rc()).limit()
    (fx.state / "infra.script").write_text("hang\n")
    state = R.State(fx.rc())
    out = {}

    def stopper():
        deadline = _t.time() + 60
        while _t.time() < deadline and not ((fx.state / "hanging").exists() and (state.dir / R.GATE_PID).exists()):
            _t.sleep(0.1)
        if not (state.dir / R.GATE_PID).exists():
            out["res"] = (99, "the gate never started within 60s")
            return
        out["pid"] = int((state.dir / R.GATE_PID).read_text().split()[0])
        out["res"] = R.stop_gate(state, "plan was wrong", grace=5)

    th = threading.Thread(target=stopper)
    th.start()
    fx.run()
    th.join(70)
    assert out["res"][0] == 0, out["res"]
    _abandoned_cleanly(fx, issues, limit)
    with pytest.raises(ProcessLookupError):
        os.killpg(out["pid"], 0)                                      # the gate's whole group is gone (its sleep too)
    assert not (state.dir / R.GATE_STOP).exists() and not (state.dir / R.GATE_PID).exists()
    assert R.stop_gate(state, "again")[0] == 1                        # no gate running: refused, no marker left
    assert not (state.dir / R.GATE_STOP).exists()


def test_stop_gate_refuses_a_pidfile_whose_process_is_not_the_gate_it_recorded(fx):
    # #523 review: a daemon killed mid-gate leaves gate.pid behind; a later process reusing the pid (here: a live
    # group leader with a different start time) must never be signalled, and no marker is left
    state = R.State(fx.rc())
    state.dir.mkdir(parents=True, exist_ok=True)
    p = subprocess.Popen(["sleep", "30"], start_new_session=True)
    try:
        (state.dir / R.GATE_PID).write_text(f"{p.pid} not-its-start-time\n")
        code, msg = R.stop_gate(state, "x", grace=1)
        assert code == 1 and "not the gate" in msg and p.poll() is None
        assert not (state.dir / R.GATE_STOP).exists()
        (state.dir / R.GATE_PID).write_text(f"{p.pid}\n")          # no start time recorded: refused too
        assert R.stop_gate(state, "x", grace=1)[0] == 1 and p.poll() is None
        (state.dir / R.GATE_PID).write_text(f"{p.pid} {R._proc_start(p.pid)}\n")
        assert R.stop_gate(state, "x", grace=5)[0] == 0
        assert p.wait(10) is not None and (state.dir / R.GATE_STOP).exists()
    finally:
        if p.poll() is None:
            p.kill()


def test_a_stop_marker_from_an_earlier_gate_is_never_read(fx, tmp_path):
    members = _signalled_members(fx)
    cyc = R.Cycle(fx.rc(), log=lambda m: None)
    cyc.state.dir.mkdir(parents=True, exist_ok=True)
    R._write_json(cyc.state.dir / R.GATE_STOP, {"reason": "old"})
    cyc.gate_t0 = __import__("time").time() + 600                     # this gate started after the marker
    cap = tmp_path / "capture.log"
    cap.write_text("::error::tests: 1 failed\n")
    assert cyc.judge(1, cap, members)[0] == "red"
    assert not (cyc.state.dir / R.GATE_STOP).exists()                  # removed unread
    R._write_json(cyc.state.dir / R.GATE_STOP, {"reason": "manager: host needed"})
    cyc.gate_t0 = __import__("time").time() - 5
    assert cyc.judge(1, cap, members) == ("abandoned", "stopped from outside: manager: host needed")


def test_a_member_landed_after_an_infra_cycle_is_closed_out_not_planned_again(fx):
    # #517: the gate's waiter was killed, the cycle ended `infra`, and the gate's push went through afterwards;
    # the next cycle finds the member's tip on master and closes it out with the landing sha before planning
    issues = fx.members(2)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 2 and len(fx.gates()) == 2
    assert {r["issue"] for r in R.State(fx.rc()).undecided()} == {str(i) for i in issues}
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    tip0 = T.git(fx.work, "rev-parse", "origin/feature/m0").stdout.strip()
    sh("git", "push", "-q", "origin", f"{tip0}:refs/heads/master", cwd=fx.work)       # the late landing
    code, _ = fx.run()
    assert code == 0
    assert fx.state_of(issues[0]) == "CLOSED"
    assert f"landed on `master` as `{tip0[:10]}`" in fx.comments(issues[0])
    assert fx.gates()[2:] == [["files/m1.txt"]]                                     # only the other member was planned
    assert fx.state_of(issues[1]) == "CLOSED" and fx.on_master(1)
    assert R.State(fx.rc()).undecided() == []


def test_a_gate_that_recorded_its_own_end_gets_no_second_gate_end_from_the_train(fx):
    fx.members(2)
    (fx.state / "infra.script").write_text("infra\n")
    fx.run()
    events = [json.loads(ln) for ln in Path(os.environ["AUTOCODER_ISSUE_EVENTS"]).read_text().splitlines()]
    assert [e["detail"]["outcome"] for e in events if e["event"] == "gate-end"] == ["escalated"]


def test_the_gate_command_defaults_to_the_plugin_gate_contract(fx):
    fx.train.pop("gate")
    fx.train.update(gateIssue="42", testCmd="make test")
    fx.write_config()
    cmd = R.Cycle(fx.rc(), log=lambda m: None).gate_command("train/x", "abc123")
    assert "merge-to-integration.sh" in cmd and "--feature train/x" in cmd and "--feature-sha abc123" in cmd
    assert "--issue 42" in cmd and "--integration master" in cmd and "--test-cmd 'make test'" in cmd


def test_the_gate_budget_leaves_undecided_members_in_the_queue(fx):
    issues = fx.members(8, bad={0})
    fx.train["maxGates"] = 2
    fx.write_config()
    fx.run()
    assert len(fx.gates()) <= 3 and fx.dropped() == []             # nobody faulted for want of budget
    assert any(fx.state_of(i) == "OPEN" for i in issues)


def test_the_cli_reports_and_pins_the_limit(fx):
    def run(*a):
        return sh(sys.executable, str(CLI), "--repo", str(fx.work), *a).stdout.strip()
    assert run("limit") == "8"
    assert run("limit", "--set", "50") == "16"                     # clamped to the ceiling
    assert "batch limit 16" in run("status")
    assert "cleared" in run("abandon")


def test_the_publisher_batch_marker_brackets_a_cycle(fx, tmp_path, monkeypatch):
    stub = tmp_path / "publisher.sh"
    stub.write_text('#!/bin/bash\necho "$1 $2 $3" >> "$FX_STATE/publisher.log"\n')
    monkeypatch.setenv("AUTOCODER_TRAIN_PUBLISHER", str(stub))
    fx.members(2)
    fx.run()
    rows = (fx.state / "publisher.log").read_text().splitlines()
    assert rows[0].startswith("batch-begin --pid") and rows[-2].startswith("batch-end --force")
    assert rows[-1] == "drain --branch master"                     # the fast lane lands right behind the batch
    assert len(fx.gates()) == 1                                    # the cycle itself pushes nothing to the integration branch


def test_the_fast_lane_is_drained_between_gate_passes_not_only_at_the_cycle_end(fx, tmp_path, monkeypatch):
    # a red set bisects over several passes; a documents-only commit must not wait for the whole cycle (#379)
    stub = tmp_path / "publisher.sh"
    stub.write_text('#!/bin/bash\necho "$1 $2 $3" >> "$FX_STATE/publisher.log"\n')
    monkeypatch.setenv("AUTOCODER_TRAIN_PUBLISHER", str(stub))
    fx.members(4, bad={3})
    fx.run()
    rows = (fx.state / "publisher.log").read_text().splitlines()
    drains = [i for i, r in enumerate(rows) if r == "drain --branch master"]
    # four members, the last bad: the set is red (a drain follows that pass), the first half lands, the second
    # half's first member lands alone and the bad one is red by inference (no gate): one pass that did not
    # land, followed by a drain, plus the cycle's own drain at the end
    assert len(fx.gates()) == 3
    assert len(drains) == 2
    assert drains[0] < rows.index(next(r for r in rows if r.startswith("batch-end")))   # the first drain came before the batch ended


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


# ── an empty landing is terminal: nothing to land, nobody bisected ──────────────────────
def gen_member(fx, n, paths):
    """A READY issue whose branch changes only <paths> (generated files on master)."""
    name = f"feature/g{n}"
    sh("git", "checkout", "-q", "-B", name, "origin/master", cwd=fx.work)
    for p in paths:
        (fx.work / p).write_text(f"edited by g{n}\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"gen work {n}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", f"g{n}", "--body", "", "--label", "ready-for-review", cwd=fx.work)
    issue = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `{name}`", cwd=fx.work)
    return issue


def generated_on_master(fx, attrs=True):
    """gen/a.txt and gen/b.txt on master, merged by the `regen` driver when <attrs>, and a regenerate hook
    that puts them back from the base (what a project's regeneration does to a hand edit of a generated file)."""
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    (fx.work / "gen").mkdir(exist_ok=True)
    (fx.work / "gen/a.txt").write_text("generated\n")
    (fx.work / "gen/b.txt").write_text("generated\n")
    if attrs:
        (fx.work / ".gitattributes").write_text("gen/* merge=regen\n")
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "generated files", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    hook = fx.root / "regen.sh"
    hook.write_text("#!/bin/bash\ngit checkout -q \"$AUTOCODER_TRAIN_BASE\" -- gen/\n")
    fx.train["hooks"] = {**fx.train.get("hooks", {}), "regenerate": f"bash {hook}"}
    fx.write_config()


def test_an_empty_rebase_ends_the_train_as_nothing_to_land_without_a_bisect(fx):
    generated_on_master(fx, attrs=False)          # not classified at the queue: the gate is where it shows
    issues = [gen_member(fx, 0, ["gen/a.txt"]), gen_member(fx, 1, ["gen/b.txt"])]
    code, cyc = fx.run()
    assert code == 0
    assert len(fx.gates()) == 1 and fx.gates()[0] == []          # one gate, of a tree with no change; never a second
    assert [fx.state_of(i) for i in issues] == ["OPEN"] * 2       # nothing closed
    assert all("landed nothing (regenerate-only or already on the integration branch)" in fx.comments(i) for i in issues)
    assert all("not bisected" in fx.comments(i) for i in issues)
    assert sorted(d[0] for d in fx.dropped()) == sorted(str(i) for i in issues)
    assert all(d[3].startswith("landed nothing") for d in fx.dropped())
    assert R.State(fx.rc()).limit() == 8                           # an empty landing says nothing about the batch size
    assert cyc.returned_total == [] and cyc.landed_total == []
    rows = [ln.split() for ln in (fx.state / "timings.log").read_text().splitlines()]
    assert any(r[:1] == ["batch"] and "aborted" in r and "other" in r for r in rows)
    # the queue never offers these tips again: a train dropped them
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert {q[i]["state"] for i in issues} == {"train-dropped"}
    # and a second cycle plans nothing and gates nothing
    fx.run()
    assert len(fx.gates()) == 1


def test_an_empty_half_in_a_bisection_puts_the_other_half_red_by_inference(fx):
    generated_on_master(fx, attrs=False)
    g = [gen_member(fx, 0, ["gen/a.txt"]), gen_member(fx, 1, ["gen/b.txt"])]
    bad = fx.member(2, bad=True)
    fx.run()
    gates = fx.gates()
    assert gates[0] and gates[1] == []                             # the set is red; the first half (the two gen members) is empty
    assert fx.state_of(bad) == "OPEN" and "returned" in fx.comments(bad)
    assert {d[0]: d[3].split(" (")[0].split(" with")[0] for d in fx.dropped()} == {str(g[0]): "landed nothing", str(g[1]): "landed nothing", str(bad): "the gate failed"}
    assert len(gates) == 2                                         # the bad member alone is red by inference, no third gate


def test_a_regenerate_only_item_is_told_once_per_tip_and_never_planned(fx):
    fx.train["regeneratedMergeDrivers"] = ["regen"]
    fx.train["regeneratedAdvice"] = "Change the source and regenerate."
    generated_on_master(fx)
    gen = gen_member(fx, 0, ["gen/a.txt"])
    ok = fx.member(1)
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]   # the gen member is not in the train
    assert fx.on_master(1) and fx.state_of(ok) == "CLOSED" and fx.state_of(gen) == "OPEN"
    told = fx.comments(gen)
    assert told.count("regenerate-only") == 1 and "`gen/a.txt`" in told and "Change the source and regenerate." in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(gen).count("regenerate-only") == 1 and len(fx.gates()) == 1
    assert fx.dropped() == []                                      # never trained, so never dropped: the queue state keeps it out
    q = {r["issue"]: r for r in T.plan_queue(fx.rc().cfg)}
    assert q[gen]["state"] == "regenerate-only"


# ── the READY's named sha and the branch's current tip (readyTip, train_lib.followed_tip) ──
def named_member(fx, n, body_extra=""):
    """fx.member(n), but the READY names the branch's tip as enqueue.sh and a prebank block do."""
    issue = fx.member(n)
    tip = T.git(fx.work, "rev-parse", "--short=10", f"origin/feature/m{n}").stdout.strip()
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY `feature/m{n}` @ {tip}{body_extra}", cwd=fx.work)
    return issue, tip


def land_sibling(fx, path="README.md", text="sibling\n"):
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx.work)
    (fx.work / path).parent.mkdir(parents=True, exist_ok=True)
    (fx.work / path).write_text(text)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", "sibling", cwd=fx.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)


def rebase_member(fx, n):
    name = f"feature/m{n}"
    sh("git", "checkout", "-q", "-B", name, f"origin/{name}", cwd=fx.work)
    sh("git", "rebase", "-q", "origin/master", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    return T.git(fx.work, "rev-parse", "--short=10", f"origin/{name}").stdout.strip()


def test_a_rebased_tip_with_the_readys_patches_is_trained_and_the_issue_is_told_once(fx):
    issue, old = named_member(fx, 0)
    land_sibling(fx)
    new = rebase_member(fx, 0)
    code, cyc = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(issue) == "CLOSED"
    assert [m["tip"][:10] for m in cyc.record["members"]] == [new]
    told = fx.comments(issue)
    assert told.count(f"READY named `{old}`, taking the rebased tip `{new}`: same patches") == 1
    assert "No new READY is needed for a rebase or fast-forward of the same work." in told
    assert (fx.rc().cfg.state_dir / "followed-tip.tsv").read_text().startswith(f"{issue}\t{new}\t")


def test_a_tip_with_other_work_is_told_tip_moved_once_and_never_trained_until_a_ready_names_it(fx):
    moved, old = named_member(fx, 0)
    ok = fx.member(1)
    sh("git", "checkout", "-q", "-B", "feature/m0", "origin/feature/m0", cwd=fx.work)
    (fx.work / "files/m0.txt").write_text("fixed\n")
    sh("git", "commit", "-q", "-am", "an unbanked fix", cwd=fx.work)
    sh("git", "push", "-q", "origin", "feature/m0", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    new = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]    # m0 is not in the train
    assert fx.state_of(ok) == "CLOSED" and fx.state_of(moved) == "OPEN" and not fx.on_master(0)
    told = fx.comments(moved)
    assert told.count("`tip-moved`") == 1 and f"carries work the READY at `{old}` did not name" in told and "re-post READY at this tip" in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(moved).count("`tip-moved`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []
    sh(sys.executable, str(ISSUES_FILE), "comment", str(moved), "--body", f"READY `feature/m0` @ {new} (banked)", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and fx.state_of(moved) == "CLOSED"
    assert T.git(fx.work, "cat-file", "-p", "origin/master:files/m0.txt").stdout == "fixed\n"   # the banked tip, not the READY's


def test_a_tip_that_conflicts_with_the_integration_branch_is_told_once_and_planned_at_its_rebased_tip(fx):
    """The queue's merge-tree prefilter holds a branch that conflicts with the integration branch out of the plan
    as `conflict`; before this the owner learned nothing (only an assembly-time conflict was returned with a comment),
    so the branch sat in the queue until a person noticed. Now the cycle tells the issue once per tip, and a
    rebased tip is judged afresh."""
    issue, old = named_member(fx, 0)
    ok = fx.member(1)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # the sibling took m0's file
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]    # m0 is not in the train
    assert fx.state_of(ok) == "CLOSED" and fx.state_of(issue) == "OPEN"
    assert T.git(fx.work, "cat-file", "-p", "origin/master:files/m0.txt").stdout != "0\n"   # m0's content never landed
    told = fx.comments(issue)
    assert told.count("`conflict`") == 1 and "files/m0.txt" in told and f"`{old}`" in told and "Rebase onto" in told
    fx.run()                                                       # a second cycle: no second comment, still not planned
    assert fx.comments(issue).count("`conflict`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []
    sh("git", "checkout", "-q", "-B", "feature/m0", "origin/master", cwd=fx.work)   # the owner's rebase: m0 resolved over master
    (fx.work / "files/m0.txt").write_text("master wrote this first\n0\n")
    sh("git", "commit", "-q", "-am", "work 0, rebased over the sibling", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", "feature/m0", cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    new = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY `feature/m0` @ {new} (rebased)", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.state_of(issue) == "CLOSED" and fx.comments(issue).count("`conflict`") == 1


def test_a_lone_conflict_is_told_by_an_idle_daemon_tick_once_per_tip(fx, nudge_env):
    """#575: with nothing else launchable the daemon idles before any cycle runs, and the cycle was the only teller,
    so a READY whose tip conflicts with the integration branch was never told. The idle tick tells it once per tip,
    with the #564 nudge and `hold-told` event a cycle's tell carries."""
    calls = _fake_nudge(fx)
    issue, old = named_member(fx, 0)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # the sibling took m0's file
    tick = lambda: R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert tick() == "idle" and fx.gates() == []
    told = fx.comments(issue)
    assert told.count("`conflict`") == 1 and "files/m0.txt" in told and f"`{old}`" in told and "Rebase onto" in told
    assert len(calls()) == 1 and f"--issue {issue} " in calls()[0]
    assert [(e["detail"]["kind"], e["detail"]["tip"]) for e in _events("hold-told") if e["issue"] == issue] == [("conflict", old)]
    assert tick() == "idle" and fx.comments(issue).count("`conflict`") == 1 and len(calls()) == 1   # nothing told twice
    fx.member(1)                                                               # a later cycle does not tell it again
    fx.run()
    assert fx.comments(issue).count("`conflict`") == 1 and fx.state_of(issue) == "OPEN" and len(calls()) == 1


def test_the_plan_reads_a_tip_pushed_while_the_preflight_ran(fx):
    """The cycle fetches once when it opens, then runs the project's preflight, which can take minutes. A
    push in that window (the worker's rebase after a sibling landed) must be the tip the plan classifies,
    so the plan fetches again right before it: here the preflight hook pushes the rebase and leaves the planning
    clone's tracking ref at the old tip, as a push from another clone would (without the second fetch the plan
    takes the old tip and the landed tree lacks the sibling's base)."""
    issue, old = named_member(fx, 0)
    land_sibling(fx)
    hook = fx.root / "preflight-pushes-a-rebase.sh"
    hook.write_text(f"""#!/bin/bash
set -e
cd "{fx.work}"
old=$(git rev-parse origin/feature/m0)
git checkout -q -B feature/m0 origin/feature/m0 && git rebase -q origin/master && git push -q -f origin feature/m0
git rev-parse --short=10 HEAD > "{fx.state}/pushed-tip"
git checkout -q master
git update-ref refs/remotes/origin/feature/m0 "$old"   # as a push from another clone leaves this one: stale until it fetches
""")
    fx.train["hooks"] = {"preflight": f"bash {hook}"}
    fx.write_config()
    fetched_before = T.git(fx.work, "rev-parse", "--short=10", "origin/feature/m0").stdout.strip()
    assert fetched_before == old                                   # the clone still holds the old tip when the cycle opens
    code, cyc = fx.run()
    new = (fx.state / "pushed-tip").read_text().strip()         # the branch is deleted once landed, so read the hook's record
    assert new != old and code == 0
    assert [m["tip"][:10] for m in cyc.record["members"]] == [new]     # the plan took the rebased tip, not the one fetched at open
    assert fx.on_master(0) and fx.state_of(issue) == "CLOSED"
    assert f"taking the rebased tip `{new}`" in fx.comments(issue)


# ── a READY's branch must belong to the issue (train_lib.branch_owned) ───────────────────────
def test_a_cycle_tells_a_foreign_branch_once_per_tip_and_plans_a_declared_stack(tmp_path):
    """With `branchOwnership: issue` (the default) the fixture's `feature/m<n>` branches belong to nobody: the
    cycle tells each such item once, plans none of them, and a READY whose `stack:` line declares the branch
    for the issue is planned like any other."""
    fx = Fx(tmp_path, {"branchOwnership": "issue"})
    foreign = fx.member(0)
    declared = fx.member(1)
    sh(sys.executable, str(ISSUES_FILE), "comment", str(declared), "--body",
       f"READY `feature/m1` @ {T.git(fx.work, 'rev-parse', '--short=10', 'origin/feature/m1').stdout.strip()}\nstack: `feature/m1` carries #{declared}", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and len(fx.gates()) == 1 and fx.gates()[0] == ["files/m1.txt"]   # m0 is not in the train
    assert fx.state_of(declared) == "CLOSED" and fx.state_of(foreign) == "OPEN" and not fx.on_master(0)
    told = fx.comments(foreign)
    assert told.count("`foreign-branch`") == 1 and f"`feature/m0` does not belong to #{foreign}" in told and f"stack: `feature/m0` carries #{foreign}" in told
    fx.run()   # a second cycle: no second comment, still not planned
    assert fx.comments(foreign).count("`foreign-branch`") == 1 and len(fx.gates()) == 1 and fx.dropped() == []


def test_a_cycle_tells_a_no_branch_ready_once_per_ready(fx):
    """#531: a READY naming no branch on the remote was skipped with no word on the issue. The cycle tells it
    once per READY, naming a bare name the branch pattern refused; a new READY is told again."""
    fx.member(0)
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", "bare", "--body", "", "--label", "ready-for-review", cwd=fx.work)
    bare = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(bare), "--body", "READY `issue-9-stacked`", cwd=fx.work)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0)
    told = fx.comments(bare)
    assert told.count("`no-branch`") == 1 and "`issue-9-stacked` did not match the branch pattern (no `/`)" in told
    fx.run()   # a second cycle, same READY: no second comment
    assert fx.comments(bare).count("`no-branch`") == 1
    # the record is keyed by the READY's time: one told for an earlier READY does not silence this one
    rec = fx.rc().cfg.state_dir / "no-branch.tsv"
    row = rec.read_text().split("\t")
    assert row[0] == str(bare) and row[1].endswith("Z")
    rec.write_text(f"{bare}\t2000-01-01T00:00:00Z\t{row[2]}")
    fx.run()
    assert fx.comments(bare).count("`no-branch`") == 2


def test_a_resumed_close_out_names_no_commit_in_its_landed_row(fx):
    # The process died after member 0 landed; another landing moved the integration branch before the resume, so the
    # branch's tip is not the commit member 0 landed in. The ledger row names no commit rather than the wrong one.
    issues = fx.members(2)
    tips = [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(2)]
    sh("git", "push", "-q", "origin", f"{tips[0]}:refs/heads/master", cwd=fx.work)
    sh("git", "checkout", "-q", "--detach", tips[0], cwd=fx.work)
    (fx.work / "later.txt").write_text("x")
    sh("git", "add", "later.txt", cwd=fx.work)
    sh("git", "-c", "user.name=t", "-c", "user.email=t@e.x", "commit", "-q", "-m", "#999: a later landing", cwd=fx.work)
    sh("git", "push", "-q", "origin", "HEAD:refs/heads/master", cwd=fx.work)
    st = R.State(fx.rc())
    st.save_cycle({"started": "then", "members": [{"issue": str(issues[i]), "branch": f"feature/m{i}", "tip": tips[i], "status": "gating", "note": ""} for i in range(2)]})
    sh("git", "fetch", "-q", "origin", cwd=fx.work)
    R.Cycle(fx.rc(), log=lambda m: None).reconcile()
    rows = [ln for ln in (fx.state / "timings.log").read_text().splitlines() if "--event landed" in ln]
    assert len(rows) == 1 and "--sha" not in rows[0]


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


# ── a plan never drops a labelled item silently (every item has a row, the tick's list is compared, a ledger event) ──
def short_read_for(real, issue):
    """A tracker whose `issue_get` of <issue> comes back short: exit 0 and no comment, the shape a read under transport
    pressure can take; every other call is the real tracker's."""
    def fake(cfg, *args, **kw):
        if args[0] == "issue_get" and str(args[1]) == str(issue):
            r = real(cfg, *args, **kw)
            body = json.loads(r.stdout)
            body["comments"], body["body"] = [], ""
            return subprocess.CompletedProcess(args, 0, json.dumps(body), "")
        return real(cfg, *args, **kw)
    return fake


def events_of(kind):
    """The lifecycle ledger's rows of one event kind."""
    p = Path(os.environ["AUTOCODER_ISSUE_EVENTS"])
    rows = [json.loads(ln) for ln in p.read_text().splitlines() if ln.strip()] if p.exists() else []
    return [e for e in rows if e.get("event") == kind]


def test_a_cycle_gives_a_short_read_an_unread_row_logs_the_ticks_differences_and_writes_plan_dropped_events(fx, monkeypatch):
    issues = fx.members(3)
    monkeypatch.setattr(T, "tracker", short_read_for(T.tracker, issues[0]))
    logged = []
    cyc = R.Cycle(fx.rc(), log=logged.append)
    code, _ = cyc.run(launchable=[*issues, 9999])        # the tick listed the three and one the listing no longer returns
    assert code == 0 and len(fx.gates()) == 1
    assert [fx.on_master(i) for i in range(3)] == [False, True, True]   # the two readable members landed; the unread one waits
    assert any(f"plan: #{issues[0]}: unread: issue_get exit 0, 0 comment(s) read; not planned this cycle" in m for m in logged), logged
    assert any("plan: #9999: unlisted: launchable at the tick, absent from the plan's listing (3 listed now, 4 launchable then)" in m for m in logged), logged
    assert any(m.startswith("launchable at the tick but not launchable in this plan: ") and f"#{issues[0]} (unread)" in m and "#9999 (unlisted)" in m for m in logged), logged
    assert any(f"plan skip: #{issues[0]} -: unread: the READY could not be read: issue_get exited 0 with 0 comment(s) read; not planned this cycle" in m for m in logged), logged
    assert any("plan skip: #9999 -: unlisted: launchable at the tick" in m for m in logged), logged
    plan = R.State(fx.rc()).plan()
    assert plan["launchable_at_tick"] == [*issues, 9999] and {s["issue"] for s in plan["skips"]} == {str(issues[0]), "9999"}
    assert {r["issue"]: r["state"] for r in plan["rows"]}[issues[0]] == "unread" and {r["issue"]: r["state"] for r in plan["rows"]}[9999] == "unlisted"
    dropped = {e["issue"]: e["detail"] for e in events_of("plan-dropped")}
    assert dropped[issues[0]]["state"] == "unread" and "issue_get exited 0 with 0 comment(s) read" in dropped[issues[0]]["reason"]
    assert dropped[9999]["state"] == "unlisted" and "absent from the plan's own listing" in dropped[9999]["reason"]
    assert all(event["cycle"] == plan["cycle"] and event["previous_cycle"] is None for event in dropped.values())
    assert set(dropped) == {issues[0], 9999}                        # the planned members are not dropped candidates


def test_an_unread_item_is_planned_by_the_next_cycle_once_its_read_is_whole(fx, monkeypatch):
    issues = fx.members(2)
    real = T.tracker
    monkeypatch.setattr(T, "tracker", short_read_for(real, issues[1]))
    code, _ = fx.run()
    assert code == 0 and fx.on_master(0) and not fx.on_master(1)
    monkeypatch.setattr(T, "tracker", real)
    code, _ = fx.run()
    assert code == 0 and fx.on_master(1)


def test_a_cycle_run_without_a_tick_list_compares_nothing_and_still_records_an_unread_row(fx, monkeypatch):
    issues = fx.members(2)
    monkeypatch.setattr(T, "tracker", short_read_for(T.tracker, issues[0]))
    logged = []
    code, _ = R.Cycle(fx.rc(), log=logged.append).run()
    assert code == 0 and fx.on_master(1) and not fx.on_master(0)
    assert not any(m.startswith("launchable at the tick") for m in logged)
    assert [e["issue"] for e in events_of("plan-dropped")] == [issues[0]]
    assert R.State(fx.rc()).plan()["launchable_at_tick"] is None


def test_a_plan_that_admits_an_item_the_tick_did_not_list_says_so(fx):
    issues = fx.members(2)
    logged = []
    code, _ = R.Cycle(fx.rc(), log=logged.append).run(launchable=[issues[0]])
    assert code == 0
    assert any(m.startswith("launchable in this plan but not at the tick: ") and f"#{issues[1]}" in m for m in logged), logged
    assert events_of("plan-dropped") == []


def test_the_daemon_hands_its_launchable_list_to_the_cycle(fx):
    issues = fx.members(2)
    seen = []

    class Watch:
        record = {}

        def run(self, size=None, launchable=None):
            seen.append(launchable)
            return 0, []
    d = R.Daemon(fx.rc(), log=lambda m: None, interval=1, max_ticks=1, sleep=lambda s: None, cycle=Watch)
    assert d.loop() == 0
    assert seen == [sorted(issues)] or seen == [issues]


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


def _batch_rows(fx):
    p = fx.state / "timings.log"
    return [ln for ln in p.read_text().splitlines() if ln.startswith("batch ")] if p.exists() else []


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
        assert d.poll() is not None and d.returncode == 0           # the daemon had exited when --stop returned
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


def _reattach_fixture(fx, issues, script):
    """#559: a cycle record whose `gate` entry names a live process (a sleep in its own process group) and a gate log;
    `script(log, proc)` runs at the cycle's first look and plays the gate's end (it writes the log and ends the proc)."""
    state = R.State(fx.rc())
    state.dir.mkdir(parents=True, exist_ok=True)
    tips = {i: T.git(fx.work, "rev-parse", f"origin/feature/m{n}").stdout.strip() for n, i in enumerate(issues)}
    proc = subprocess.Popen(["sleep", "60"], start_new_session=True)
    start = R._proc_start(proc.pid)
    log = fx.root / "reattached-g1.log"
    log.write_text("stage: tests running\n")
    (state.dir / R.GATE_PID).write_text(f"{proc.pid} {start}\n")
    members = [{"issue": str(i), "branch": f"feature/m{n}", "tip": tips[i], "status": "gating", "note": ""} for n, i in enumerate(issues)]
    state.save_cycle({"started": R.now_iso(), "limit": 8, "members": members, "sets": [], "trainBranches": [],
                      "gate": {"pid": proc.pid, "start": start, "pidfile": str(state.dir / R.GATE_PID), "log": str(log),
                               "train": "train/reattached", "sha": "1" * 40, "tag": "g1", "startedAt": R.now_iso(),
                               "members": [str(i) for i in issues], "followerStopped": {"ts": R.now_iso(), "signal": "SIGTERM"}}})
    logs, looks = [], []
    cyc = R.Cycle(fx.rc(), log=logs.append)

    def sleep(_s):
        if not looks:
            script(log, proc)
            proc.wait()
        looks.append(1)
    cyc.sleep = sleep
    return state, cyc, logs, proc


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


# ── #555: a short batch waits, bounded, for the pre-checks in flight before its plan ─────────
def _fill_fixture(fx, wait=600, poll=30):
    """fillCmd prints $FX_STATE/inflight (the pre-checks in flight) after a header line the cycle must ignore."""
    fx.train.update({"fillCmd": f'echo "issue state started"; cat "{fx.state}/inflight" 2>/dev/null; true',
                     "fillWaitSeconds": wait, "fillPollSeconds": poll})
    fx.write_config()


def _fill_cycle(fx, on_sleep=None):
    """A cycle whose clock is moved only by its own sleeps; `on_sleep(slept_so_far)` runs after each."""
    logged, now, slept = [], [1000.0], []
    cyc = R.Cycle(fx.rc(), log=logged.append)
    cyc.clock = lambda: now[0]

    def sleep(s):
        slept.append(s)
        now[0] += s
        if on_sleep:
            on_sleep(slept)
    cyc.sleep = sleep
    return cyc, logged, slept


def test_a_short_batch_waits_for_a_pre_check_in_flight_and_takes_it_once_it_clears(fx):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running prebank\n")
    late = []

    def on_sleep(slept):
        if len(slept) == 2:   # the pre-check passes: its change posts READY and leaves the in-flight list
            late.append(fx.member(1))
            (fx.state / "inflight").write_text("")
    cyc, logged, slept = _fill_cycle(fx, on_sleep)
    code, _ = cyc.run(launchable=[first])
    assert code == 0
    assert slept == [30, 30]
    assert any("fill: 1 launchable of a batch limit of 8; waiting up to 600s for the pre-check(s) in flight of #4242" in m for m in logged), logged
    assert any(m == "fill: waited 60s for #4242 (clear); planning" for m in logged), logged
    assert len(fx.gates()) == 1 and fx.on_master(0) and fx.on_master(1)        # the late change rode this train
    assert cyc.fill == {"for": [4242], "seconds": 60, "end": "clear"}
    assert R.State(fx.rc()).plan()["fill"] == cyc.fill
    rows = _batch_rows(fx)
    assert "--fill-wait-s 60 --fill-for 4242" in rows[0]
    assert all("--fill-wait-s" not in r for r in rows[1:])                      # the publish row carries no second wait


def test_a_pre_check_that_never_clears_holds_the_batch_only_to_the_bound(fx):
    first = fx.member(0)
    _fill_fixture(fx, wait=100, poll=30)
    (fx.state / "inflight").write_text("4242 running\n#4243 queued\n")
    cyc, logged, slept = _fill_cycle(fx)
    code, _ = cyc.run(launchable=[first])
    assert code == 0 and fx.on_master(0) and len(fx.gates()) == 1
    assert slept == [30, 30, 30, 10]                                             # the last sleep stops at the bound
    assert cyc.fill == {"for": [4242, 4243], "seconds": 100, "end": "bound"}
    assert any(m == "fill: waited 100s for #4242 #4243 (bound); still in flight: #4242 #4243; planning" for m in logged), logged
    assert "--fill-wait-s 100 --fill-for 4242,4243" in _batch_rows(fx)[0]


@pytest.mark.parametrize("case", ["full", "unset", "off", "no-tick-list", "only-launchable", "command-fails"])
def test_no_fill_wait_when_the_batch_is_full_the_command_is_unset_or_nothing_else_is_in_flight(fx, case):
    issues = fx.members(2)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    if case == "unset":
        fx.train.pop("fillCmd")
    elif case == "off":
        fx.train["fillWaitSeconds"] = 0
    elif case == "only-launchable":
        (fx.state / "inflight").write_text(f"{issues[0]} running\n")             # in flight, and already launchable
    elif case == "command-fails":
        fx.train["fillCmd"] = "echo 4242 running; exit 3"
    fx.write_config()
    cyc, logged, slept = _fill_cycle(fx)
    kw = {} if case == "no-tick-list" else {"launchable": issues}
    code, _ = cyc.run(**kw, size=2 if case == "full" else None)
    assert code == 0 and fx.on_master(0) and fx.on_master(1)
    assert slept == [] and cyc.fill is None
    assert not any(m.startswith("fill: ") for m in logged), logged
    assert all("--fill-wait-s" not in r for r in _batch_rows(fx))
    if case == "command-fails":
        assert any(m.startswith("fill command exited 3; nothing is waited for") for m in logged), logged


@pytest.mark.parametrize("marker", ["daemon.stop", "daemon.pause"])
def test_a_daemon_stop_or_pause_ends_the_fill_wait_and_the_cycle_gates_what_it_has(fx, marker):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    cyc, logged, slept = _fill_cycle(fx, lambda s: (cyc.state.dir / marker).write_text("held\n"))
    code, _ = cyc.run(launchable=[first])
    assert code == 0 and fx.on_master(0)
    assert slept == [30] and cyc.fill["end"] == "stop"


def test_the_fill_config_keys_are_read_with_their_defaults(fx):
    rc = fx.rc()
    assert (rc.fill_cmd, rc.fill_wait, rc.fill_poll) == ("", 0, 30)
    _fill_fixture(fx, wait=900, poll=15)
    rc = fx.rc()
    assert rc.fill_cmd.startswith("echo ") and (rc.fill_wait, rc.fill_poll) == (900, 15)


def test_the_fill_wait_runs_before_the_preflight(fx):
    first = fx.member(0)
    _fill_fixture(fx)
    (fx.state / "inflight").write_text("4242 running\n")
    order = []
    cyc, logged, slept = _fill_cycle(fx, lambda s: (fx.state / "inflight").write_text(""))
    real = cyc.preflight
    cyc.preflight = lambda: (order.append(("preflight", len(slept))), real())[1]
    assert cyc.run(launchable=[first])[0] == 0
    assert order == [("preflight", 1)]                                           # after the one sleep of the wait


def test_a_re_attached_first_gate_writes_its_cycles_fill_wait_on_its_batch_row(fx):
    issue = fx.member(0, bad=True)

    def red(log, proc):
        log.write_text(log.read_text() + "::error::tests: 1 failed\n")
        proc.kill()
    state, cyc, logs, proc = _reattach_fixture(fx, [issue], red)
    c = state.cycle()
    c["fill"] = {"for": [4242], "seconds": 90, "end": "clear"}
    state.save_cycle(c)
    assert cyc.run()[0] == 0
    rows = _batch_rows(fx)
    assert sum("--fill-wait-s 90 --fill-for 4242" in r for r in rows) == 1 and "--verdict red" in rows[0]


# ── #562: a candidate skipped for a conflict with the train so far is told once ─────────
def _ready_branch(fx, name, files, title):
    """A READY issue whose branch `name` writes `files` ({path: content}) on top of origin/master (or the branch)."""
    base = f"origin/{name}" if sh("git", "rev-parse", "--verify", "-q", f"origin/{name}", cwd=fx.work, check=False).returncode == 0 else "origin/master"
    sh("git", "checkout", "-q", "-B", name, base, cwd=fx.work)
    for p, c in files.items():
        (fx.work / p).parent.mkdir(parents=True, exist_ok=True)
        (fx.work / p).write_text(c)
    sh("git", "add", "-A", cwd=fx.work)
    sh("git", "commit", "-q", "-m", f"{name} {len(files)}", cwd=fx.work)
    sh("git", "push", "-q", "-f", "origin", name, cwd=fx.work)
    sh("git", "checkout", "-q", "master", cwd=fx.work)
    if title is None:
        return None
    r = sh(sys.executable, str(ISSUES_FILE), "create", "--title", title, "--body", "", "--label", "ready-for-review", cwd=fx.work)
    issue = json.loads(r.stdout)["number"]
    sh(sys.executable, str(ISSUES_FILE), "comment", str(issue), "--body", f"READY on `{name}`", cwd=fx.work)
    return issue


def test_a_candidate_that_conflicts_with_a_train_member_is_told_once_per_tip_and_members(fx):
    a = _ready_branch(fx, "feature/ta", {"shared.txt": "a\n", "files/a.txt": "a\n"}, "a")
    c = _ready_branch(fx, "feature/tc", {"files/c.txt": "c\n"}, "c")            # on the train, never touches shared.txt
    b = _ready_branch(fx, "feature/tb", {"shared.txt": "b\n"}, "b")             # conflicts with a, not with master
    (fx.state / "infra.script").write_text("infra\ninfra\n")                   # the cycle ends with a and c still queued
    code, _ = fx.run()
    assert code == 0
    told = fx.comments(b)
    assert told.count("`train-conflict`") == 1
    assert f"conflicts in `shared.txt` with #{a}, already on this cycle's train" in told   # c never touched it: not named
    assert f"#{a} #{c}" in told and "rebase onto it" in told and "judged again at the next plan" in told
    assert "`train-conflict`" not in fx.comments(a) + fx.comments(c)
    rows = [ln.split("\t") for ln in (fx.rc().cfg.state_dir / "train-conflict.tsv").read_text().splitlines()]
    assert [r[:3] for r in rows] == [[str(b), rows[0][1], str(a)]]

    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()                                                                     # the same tip and members: no second comment
    assert fx.comments(b).count("`train-conflict`") == 1

    _ready_branch(fx, "feature/tb", {"shared.txt": "b2\n"}, None)              # a new tip that still conflicts with a
    sh(sys.executable, str(ISSUES_FILE), "comment", str(b), "--body", "READY on `feature/tb`", cwd=fx.work)
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert fx.comments(b).count("`train-conflict`") == 2


def test_conflict_skip_reads_the_files_and_members_judge_candidate_writes():
    assert T.conflict_skip("conflicts with master plus the train so far in a.txt,b/c.txt (merge-tree prefilter; no merge driver owns the path)"
                           "; train members that touched it: #12 #7") == (["a.txt", "b/c.txt"], ["12", "7"])
    assert T.conflict_skip("conflicts with master plus the train so far in a.txt (merge-tree prefilter; no merge driver owns the path)") == (["a.txt"], [])
    assert T.conflict_skip("does not merge clean onto master plus the train so far (a.txt)") is None
    assert T.conflict_skip("queue-held: x") is None


# ── #564: a told `conflict` hold nudges the owner's pane; every tell writes a `hold-told` event ─────────
NUDGE_STUB = """#!/bin/bash
# records its arguments, one call per line, and exits with the next code in $FX_STATE/nudge.codes (default 0)
printf '%s\\n' "$*" >> "$FX_STATE/nudge.calls"
code=0
if [ -s "$FX_STATE/nudge.codes" ]; then code=$(head -1 "$FX_STATE/nudge.codes"); sed -i 1d "$FX_STATE/nudge.codes"; fi
exit "$code"
"""


def _fake_nudge(fx, codes=()):
    stub = fx.root / "nudge.sh"
    stub.write_text(NUDGE_STUB)
    (fx.state / "nudge.codes").write_text("".join(f"{c}\n" for c in codes))
    os.environ["AUTOCODER_TRAIN_NUDGE_CMD"] = str(stub)
    return lambda: (fx.state / "nudge.calls").read_text().splitlines() if (fx.state / "nudge.calls").exists() else []


@pytest.fixture
def nudge_env():
    yield
    os.environ.pop("AUTOCODER_TRAIN_NUDGE_CMD", None)


def _held_conflict(fx):
    issue, old = named_member(fx, 0)
    fx.member(1)
    land_sibling(fx, path="files/m0.txt", text="master wrote this first\n")   # m0 now conflicts with master
    return issue, old


def _events(kind):
    p = Path(os.environ["AUTOCODER_ISSUE_EVENTS"])
    rows = [json.loads(ln) for ln in p.read_text().splitlines()] if p.exists() else []
    return [e for e in rows if e.get("event") == kind]


def test_a_conflict_tell_nudges_the_owner_once_and_a_busy_pane_is_retried_on_the_next_tick(fx, nudge_env):
    calls = _fake_nudge(fx, codes=[1, 0])                                   # busy at the tell, idle a tick later
    issue, old = _held_conflict(fx)
    code, _ = fx.run()
    assert code == 0 and fx.comments(issue).count("`conflict`") == 1
    assert len(calls()) == 1
    first = calls()[0]
    assert f"--issue {issue} " in first and "files/m0.txt" in first and f"`{old}`" in first and "Rebase onto `master`" in first
    assert "--repo " in first
    tick = lambda: R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    tick()                                                                   # the busy pane is tried again: sent
    assert len(calls()) == 2
    rows = [ln.split("\t") for ln in (fx.rc().cfg.state_dir / "nudged.tsv").read_text().splitlines()]
    assert [r[:3] for r in rows] == [[str(issue), old, "sent"]]
    tick()
    fx.run()                                                                 # neither a tick nor a cycle nudges this tip again
    assert len(calls()) == 2 and fx.comments(issue).count("`conflict`") == 1
    told = [e for e in _events("hold-told") if e["issue"] == issue]
    assert [(e["detail"]["kind"], e["detail"]["tip"], e["branch"]) for e in told] == [("conflict", old, "feature/m0")]


def test_a_nudge_that_raises_is_logged_and_never_fails_the_tick(fx, nudge_env, monkeypatch):
    _fake_nudge(fx)
    _held_conflict(fx)
    monkeypatch.setattr(R, "_nudge_one", lambda *a: (_ for _ in ()).throw(RuntimeError("boom")))
    said = []
    code, _ = R.Cycle(fx.rc(), log=said.append).run()
    assert code == 0 and any("conflict nudge failed (RuntimeError: boom)" in m for m in said)
    d = R.Daemon(fx.rc(), log=said.append, interval=0, once=True, sleep=lambda s: None)
    assert d.tick() == "idle"


def test_a_missing_pane_is_final_for_the_tip_and_never_retried(fx, nudge_env):
    calls = _fake_nudge(fx, codes=[2])
    issue, old = _held_conflict(fx)
    fx.run()
    R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert len(calls()) == 1
    assert (fx.rc().cfg.state_dir / "nudged.tsv").read_text().split("\t")[:3] == [str(issue), old, "no-pane"]


def test_train_nudge_off_sends_nothing_and_still_tells_once(fx, nudge_env):
    calls = _fake_nudge(fx)
    fx.train["nudge"] = "off"
    fx.write_config()
    issue, old = _held_conflict(fx)
    fx.run()
    R.Daemon(fx.rc(), log=lambda m: None, interval=0, once=True, sleep=lambda s: None).tick()
    assert calls() == [] and fx.comments(issue).count("`conflict`") == 1
    assert [e["detail"]["kind"] for e in _events("hold-told") if e["issue"] == issue] == ["conflict"]


def test_a_train_conflict_tell_writes_its_event_and_nudges_nobody(fx, nudge_env):
    calls = _fake_nudge(fx)
    a = _ready_branch(fx, "feature/ta", {"shared.txt": "a\n"}, "a")
    b = _ready_branch(fx, "feature/tb", {"shared.txt": "b\n"}, "b")
    (fx.state / "infra.script").write_text("infra\ninfra\n")
    fx.run()
    assert fx.comments(b).count("`train-conflict`") == 1 and calls() == []
    told = [e["detail"] for e in _events("hold-told") if e["issue"] == b]
    assert [(d["kind"], d["members"]) for d in told] == [("train-conflict", str(a))] and told[0]["tip"]


def test_the_nudge_text_fills_train_nudgeText_and_falls_back_on_a_bad_template(fx):
    rc = fx.rc()
    row = {"issue": "7", "branch": "feature/x", "tip": "abc1234567", "note": "needs rebase (conflicts in a.txt,b/c.txt; merge-tree prefilter)"}
    said = []
    default = R.nudge_text(rc, row, said.append)
    assert "`feature/x` @ `abc1234567`" in default and "a.txt, b/c.txt" in default and said == []
    rc = dataclasses.replace(rc, nudge_text="#{issue} {branch} {tip} {integration}: {files}")
    assert R.nudge_text(rc, row, said.append) == "#7 feature/x abc1234567 master: a.txt, b/c.txt"
    for bad in ("{nope}", "-x {issue}", "{", "{issue.real}", "{files[x]}", "Enter", "  "):
        said.clear()
        assert R.nudge_text(dataclasses.replace(rc, nudge_text=bad), row, said.append) == default and len(said) == 1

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
