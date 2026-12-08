"""keepReady (#583, train_keep.py): a READY whose base master has passed keeps its standing when the commits since
touch none of the branch's files, tests, readers or imports and no global path; otherwise the note says why not."""

from __future__ import annotations

import json
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_merge_train import CLI, Fixture, T, sh  # noqa: E402

import train_keep as K  # noqa: E402

NOW = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def make(tmp_path, keep="on", hooks=None):
    train = {"keepReady": keep} if keep is not None else {}
    if hooks:
        train["hooks"] = hooks
    tmp_path.mkdir(parents=True, exist_ok=True)
    return Fixture(tmp_path, train)


def tip(fx, ref):
    return sh("git", "rev-parse", ref, cwd=fx.work).stdout.strip()


def banked(fx, files, branch="feature/k"):
    """Bank <branch> on the current master: returns the base its READY names."""
    base = tip(fx, "origin/master")
    fx.branch(branch, files)
    return base


def picked(fx, base, branch="feature/k", named=None, created=NOW):
    body = f"READY `{branch}` @ {named or tip(fx, 'origin/' + branch)[:12]} on origin/master {base[:12]}"
    p = T.pick_ready(fx.cfg(), [{"body": body, "createdAt": created, "id": None}], 1)
    assert p["branch"] == branch
    return p


def advance(fx, files, message="master moves"):
    fx.commit_on("master", files, message)


def test_ready_base_reads_the_base_beside_the_integration_name(tmp_path):
    cfg = make(tmp_path).cfg()
    assert K.ready_base(cfg, "READY `b` @ abc1234 on origin/master 0123456789ab") == "0123456789ab"
    assert K.ready_base(cfg, "READY `b` @ abc1234 on `master` @ fedcba9") == "fedcba9"
    assert K.ready_base(cfg, "READY `b` @ abc1234") is None


def test_parse_is_off_by_default_and_reads_the_object_form():
    assert K.parse(None, "x") == {"on": False}
    r = K.parse({"mode": "on", "maxBehind": 5, "maxAgeDays": 1, "globalPaths": ["x/**"]}, "x")
    assert (r["on"], r["max_behind"], r["max_age_days"], r["global"]) == (True, 5, 1.0, ["x/**"])
    with pytest.raises(SystemExit):
        K.parse({"mode": "maybe"}, "x")


def test_off_says_nothing_and_pick_ready_still_reports_the_base(tmp_path):
    fx = make(tmp_path, keep=None)
    base = banked(fx, {"a.txt": "1\n"})
    advance(fx, {"other.txt": "1\n"})
    assert K.verdict(fx.cfg(), picked(fx, base))[0] is None
    n = fx.issue("k")
    fx.comment(n, f"READY `feature/k` @ {tip(fx, 'origin/feature/k')[:12]} on origin/master {base[:12]}")
    out = json.loads(sh(sys.executable, str(CLI), "pick-ready", str(n), cwd=fx.work).stdout)
    assert out["base"] == base[:12] and "keep" not in out   # magic-ok: a key of the parsed JSON, not text


def test_unrelated_master_commits_keep_the_ready_and_the_queue_says_so(tmp_path):
    fx = make(tmp_path)
    base = banked(fx, {"src/a.js": "export const a = 1\n"})
    advance(fx, {"docs/other.js": "export const o = 2\n"})
    advance(fx, {"lib/z.py": "z = 1\n"})
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base))
    assert kept is True and "kept: 2 master commit(s)" in note and "generic walk" in note
    n = fx.issue("k")
    fx.comment(n, f"READY `feature/k` @ {tip(fx, 'origin/feature/k')[:12]} on origin/master {base[:12]}")
    row = fx.queue()[n]
    assert row["state"] == "queue" and "kept: 2 master commit(s)" in row["note"]
    out = json.loads(sh(sys.executable, str(CLI), "pick-ready", str(n), cwd=fx.work).stdout)
    assert out["keep"]["kept"] is True


@pytest.mark.parametrize("branch_files,master_files,why", [
    ({"a.txt": "1\n"}, {"a.txt": "2\n"}, "the branch's own file"),
    ({"src/a.js": "import { u } from './util'\n"}, {"src/util.js": "export const u = 2\n"}, "one import away"),
    ({"pkg/a.py": "A = 1\n"}, {"pkg/b.py": "from pkg.a import A\n"}, "one import away"),
    ({"pkg/a.py": "A = 1\n"}, {"pkg/c.py": "from .a import A\n"}, "one import away"),
    ({"a.txt": "1\n"}, {"package.json": "{}\n"}, "global path"),
])
def test_master_touching_files_imports_readers_or_global_paths_is_not_kept(tmp_path, branch_files, master_files, why):
    fx = make(tmp_path)
    base = banked(fx, branch_files)
    advance(fx, master_files)
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base))
    assert kept is False and why in note


def test_hooks_name_tests_and_readers_and_a_failing_or_silent_hook_fails_closed(tmp_path):
    fx = make(tmp_path, hooks={"selectedTests": "echo tests/a_test.py #", "readers": "echo src/reader.ts #"})
    base = banked(fx, {"src/a.ts": "1\n"})
    advance(fx, {"tests/a_test.py": "x\n"})
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base))
    assert kept is False and "tests" in note
    fx2 = make(tmp_path / "2", hooks={"selectedTests": "echo none #", "readers": "echo src/reader.ts #"})
    base = banked(fx2, {"src/a.ts": "1\n"})
    advance(fx2, {"src/reader.ts": "x\n"})
    kept, _, note = K.verdict(fx2.cfg(), picked(fx2, base))
    assert kept is False and "readers" in note
    for i, (hook, why) in enumerate((("exit 4 #", "exited 4"), ("true", "printed nothing"))):
        fx3 = make(tmp_path / f"h{i}", hooks={"readers": hook})
        base = banked(fx3, {"src/a.ts": "1\n"})
        advance(fx3, {"elsewhere.txt": "x\n"})
        kept, _, note = K.verdict(fx3.cfg(), picked(fx3, base))
        assert kept is False and why in note


def test_caps_a_moved_tip_and_a_rewritten_base_are_not_kept(tmp_path):
    fx = make(tmp_path, keep={"mode": "on", "maxBehind": 1, "maxAgeDays": 2})
    base = banked(fx, {"a.txt": "1\n"})
    advance(fx, {"x.txt": "1\n"})
    advance(fx, {"y.txt": "1\n"})
    assert "2 commits behind the cap of 1" in K.verdict(fx.cfg(), picked(fx, base))[2]
    old = (datetime.now(timezone.utc) - timedelta(days=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
    fx2 = make(tmp_path / "2", keep={"mode": "on", "maxAgeDays": 2})
    base2 = banked(fx2, {"a.txt": "1\n"})
    advance(fx2, {"x.txt": "1\n"})
    assert "past the cap of 2" in K.verdict(fx2.cfg(), picked(fx2, base2, created=old))[2]
    named = tip(fx2, "origin/feature/k")
    fx2.commit_on("feature/k", {"a.txt": "2\n"})
    assert "no longer points at the named tip" in K.verdict(fx2.cfg(), picked(fx2, base2, named=named[:12]))[2]
    fx2.branch("side", {"side.txt": "1\n"})
    assert "rewritten" in K.verdict(fx2.cfg(), picked(fx2, tip(fx2, "origin/side")))[2]


def test_a_non_ascii_global_path_and_a_submodule_import_are_not_kept(tmp_path):
    fx = make(tmp_path)
    base = banked(fx, {"a.txt": "1\n"})
    advance(fx, {"déploy/package.json": "{}\n"})
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base))
    assert kept is False and "déploy/package.json" in note
    fx2 = make(tmp_path / "2")
    base = banked(fx2, {"pkg/mod.py": "M = 1\n"})
    advance(fx2, {"pkg/other.py": "from pkg import mod\n"})
    kept, _, note = K.verdict(fx2.cfg(), picked(fx2, base))
    assert kept is False and "pkg/other.py" in note


def test_a_ready_time_that_does_not_parse_is_refused_not_raised(tmp_path):
    fx = make(tmp_path)
    base = banked(fx, {"a.txt": "1\n"})
    advance(fx, {"x.txt": "1\n"})
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base, created="yesterday"))
    assert kept is False and "does not parse" in note


def test_train_lib_loaded_by_path_without_train_keep_reads_keep_ready_as_off(tmp_path):
    import importlib.util
    import shutil
    shutil.copy(T.__file__, tmp_path / "train_lib.py")
    saved = sys.modules.pop("train_keep")
    try:
        spec = importlib.util.spec_from_file_location("train_lib_copy", tmp_path / "train_lib.py")
        lib = sys.modules["train_lib_copy"] = importlib.util.module_from_spec(spec)   # dataclasses look the module up
        spec.loader.exec_module(lib)
        assert lib.keep_parse("on", "x") == {"on": False} and lib.keep_verdict(None, None) == (None, None, "")
    finally:
        sys.modules.pop("train_lib_copy", None)
        sys.modules["train_keep"] = saved


def test_a_binary_file_on_master_and_a_parenthesised_import_are_read_not_raised(tmp_path):
    fx = make(tmp_path)
    base = banked(fx, {"pkg/mod.py": "M = 1\n"})
    (fx.work / "img.bin").write_bytes(b"\xff\xfe\x00\x89PNG")
    advance(fx, {"pkg/other.py": "from pkg import (\n    other,\n    mod as m,\n)\n"})
    kept, _, note = K.verdict(fx.cfg(), picked(fx, base))
    assert kept is False and "pkg/other.py" in note
    fx2 = make(tmp_path / "2")
    base = banked(fx2, {"a.txt": "1\n"})
    sh("git", "checkout", "-q", "-B", "master", "origin/master", cwd=fx2.work)
    (fx2.work / "img.bin").write_bytes(b"\xff\xfe\x00\x89PNG")
    sh("git", "add", "img.bin", cwd=fx2.work)
    sh("git", "commit", "-q", "-m", "binary", cwd=fx2.work)
    sh("git", "push", "-q", "origin", "master", cwd=fx2.work)
    sh("git", "fetch", "-q", "origin", cwd=fx2.work)
    kept, _, note = K.verdict(fx2.cfg(), picked(fx2, base))
    assert kept is True, note


def test_specs_reads_aliases_and_multi_line_imports():
    specs = K._specs("from a import (\n  b,\n  c as d,\n)\nimport e as f, g\n")
    assert {"a", "a.b", "a.c", "e", "g"} <= set(specs) and not any(" as " in s for s in specs)
