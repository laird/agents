"""The fixture of the merge train runner's tests (tests/test_train_run_*.py, one per train_run module, #576).

merge train run (train_run.py, merge-train-run.py): assembly, the gate, publish and close-out, and the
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


def tips(fx, n):
    return [T.git(fx.work, "rev-parse", f"origin/feature/m{i}").stdout.strip() for i in range(n)]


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


def _batch_rows(fx):
    p = fx.state / "timings.log"
    return [ln for ln in p.read_text().splitlines() if ln.startswith("batch ")] if p.exists() else []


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


def _events(kind):
    p = Path(os.environ["AUTOCODER_ISSUE_EVENTS"])
    rows = [json.loads(ln) for ln in p.read_text().splitlines()] if p.exists() else []
    return [e for e in rows if e.get("event") == kind]


@pytest.fixture
def nudge_env():
    yield
    os.environ.pop("AUTOCODER_TRAIN_NUDGE_CMD", None)
