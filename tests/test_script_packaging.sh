#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_script_packaging.sh — guards that every platform's plugin carries
# the scripts that platform actually runs.
#
# WHY THIS EXISTS:
#   Scripts lived in two trees and only one was ever packaged. `scripts/` held
#   the per-runtime loop drivers; `plugins/autocoder/scripts/` held what the
#   Claude plugin ships. `worker-launch-lib.sh` IS shipped, and it launched
#   Codex and Droid workers via "$repo_root/scripts/codex-fix-loop.sh" — a path
#   that does not exist under an installed plugin, so the launch quietly did
#   nothing. The Codex, Droid and Gemini packages shipped no scripts at all,
#   while their skills told agents to run scripts by repo-relative path.
#
#   Every one of those failures is invisible in the repo, because the files
#   exist — just not where an installed plugin can reach them. Only packaging
#   can catch it, so packaging is what this asserts.
#
# The sets are per platform and genuinely differ; see
# scripts/package-plugin-scripts.py for how each is derived.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

# ── The packaged sets are complete and current ────────────────────────────
if OUT=$(python3 scripts/package-plugin-scripts.py --check 2>&1); then
  ok "every platform package carries the scripts it uses"
else
  bad "packaged scripts are missing or stale:"
  echo "$OUT" | sed 's/^/    /'
fi

# ── A platform must not carry another platform's drivers ──────────────────
# Not tidiness: the sets collapsing into the union is the failure mode that
# hides a genuinely missing script behind "well, everything is everywhere".
check_absent() { # check_absent <dir> <glob> <label>
  local dir="$1" glob="$2" label="$3"
  if compgen -G "$dir/$glob" >/dev/null 2>&1; then
    bad "$label — found $(compgen -G "$dir/$glob" | tr '\n' ' ')"
  else
    ok "$label"
  fi
}
check_absent "codex-plugins/autocoder/scripts" "droid-*.sh"  "codex package carries no droid drivers"
check_absent "codex-plugins/autocoder/scripts" "gemini-*.sh" "codex package carries no gemini drivers"
check_absent ".factory-plugin/plugins/autocoder/scripts" "codex-*.sh"  "droid package carries no codex drivers"
check_absent ".factory-plugin/plugins/autocoder/scripts" "gemini-*.sh" "droid package carries no gemini drivers"
check_absent "skills/autocoder/scripts" "codex-*.sh" "gemini package carries no codex drivers"
check_absent "skills/autocoder/scripts" "droid-*.sh" "gemini package carries no droid drivers"

# ── Each platform's own drivers are present ───────────────────────────────
check_present() { # check_present <dir> <file> <label>
  if [ -f "$1/$2" ]; then ok "$3"; else bad "$3 — $1/$2 missing"; fi
}
check_present "codex-plugins/autocoder/scripts" "codex-fix-loop.sh" "codex package ships its fix loop"
check_present ".factory-plugin/plugins/autocoder/scripts" "droid-fix-loop.sh" "droid package ships its fix loop"
check_present "skills/autocoder/scripts" "gemini-fix-loop.sh" "gemini package ships its fix loop"
check_present "plugins/autocoder/scripts" "claude-worker-loop.sh" "claude package ships its worker loop"
# worker-loop.sh loads worker-loop-adapters/<agent>.sh from its own directory;
# a package with the loop and no adapter stops at "no adapter for ..." (#654).
check_present "codex-plugins/autocoder/scripts" "worker-loop-adapters/codex.sh" "codex package ships the codex loop adapter"
check_present "codex-plugins/autocoder/scripts" "issue-spec.sh" "codex package ships issue-spec.sh, which its adapter runs"
check_absent "codex-plugins/autocoder/scripts" "worker-loop-adapters/claude.sh" "codex package carries no claude adapter"
check_absent "codex-plugins/autocoder/scripts" "worker-loop-adapters/grok.sh" "codex package carries no grok adapter"

# ── The shared launch layer travels with every platform that launches ─────
# worker-launch-lib.sh resolves the loop drivers relative to itself, so the
# driver it names has to be in the same directory it was installed into.
for dir in plugins/autocoder/scripts codex-plugins/autocoder/scripts .factory-plugin/plugins/autocoder/scripts; do
  check_present "$dir" "worker-launch-lib.sh" "$dir ships worker-launch-lib.sh"
done

# ── worker-launch-lib.sh must not hardcode the repo layout ────────────────
# The regression this replaces: "$repo_root/scripts/<driver>" resolves to
# nothing under an installed plugin, killing Codex and Droid launches silently.
if grep -qE '\$repo_root/scripts/(codex|droid)-' plugins/autocoder/scripts/worker-launch-lib.sh; then
  bad "worker-launch-lib.sh still addresses a loop driver via \$repo_root/scripts/"
else
  ok "worker-launch-lib.sh resolves loop drivers relative to itself"
fi

# ── Antigravity's .agent/scripts is a managed mirror, not a hand copy (#153) ──
# Every consumer's SCRIPT_DIR resolver tries .agent/scripts FIRST, so a stale
# issue backend there shadows the current one. The backend layer must be byte
# identical to the plugin's; the declared hand-maintained adaptations must not
# be overwritten by the packager.
for f in issue-fns.sh issues-gh.sh issues-file.py issues-jira.sh issues-ado.sh issue-config.sh issue-deps.sh fix-loop-gate.sh; do
  if cmp -s "plugins/autocoder/scripts/$f" ".agent/scripts/$f"; then
    ok ".agent/scripts/$f matches the plugin copy"
  else
    bad ".agent/scripts/$f missing or differs from plugins/autocoder/scripts/$f"
  fi
done
for f in start-parallel-agents.sh end-parallel-agents.sh regression-test.sh idle-sentinel.sh; do
  if grep -qiE 'antigravity|GEMINI\.md|AGENT ADAPTATION' ".agent/scripts/$f" 2>/dev/null; then
    ok ".agent/scripts/$f keeps its Antigravity adaptation"
  else
    bad ".agent/scripts/$f lost its Antigravity adaptation (packager overwrote a 'local' script?)"
  fi
done
if python3 - <<'PYCHK'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("pk", "scripts/package-plugin-scripts.py")
pk = importlib.util.module_from_spec(spec); spec.loader.exec_module(pk)
ag = pk.PLATFORMS["antigravity"]
sys.exit(0 if ag["package"] == ".agent/scripts" and ag.get("adopt") else 1)
PYCHK
then ok "antigravity is a packager platform that adopts its existing scripts"
else bad "antigravity platform missing from the packager, or not adopting"; fi

# ── A package may not keep a script its platform no longer needs (#648) ────
# sync() used to copy only, so a script that left a platform's set stayed in its
# package, frozen at an old version (probe-codex-goals.sh in Gemini and Droid).
# Exercised on a scratch copy of the packager's inputs, never on this checkout.
EXTRA_TMP=$(mktemp -d "${TMPDIR:-/tmp}/pkg-extras.XXXXXX")
trap 'rm -rf "$EXTRA_TMP"' EXIT
while IFS='|' read -r verdict msg; do
  case "$verdict" in
    ok)  ok "$msg" ;;
    bad) bad "$msg" ;;
    *)   bad "extras check crashed: $verdict${msg:+|$msg}" ;;
  esac
done < <(python3 - "$EXTRA_TMP" <<'PYEXTRA' 2>&1
import contextlib, importlib.util, io, shutil, sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("pk", "scripts/package-plugin-scripts.py")
pk = importlib.util.module_from_spec(spec); spec.loader.exec_module(pk)
real, tmp = pk.ROOT, Path(sys.argv[1])

# Copy every directory and file the packager reads or writes, then point it there.
rels = set(pk.SOURCE_POOLS) | {pk.PI_PROMPT_DIR, pk.PI_SKILL_DIR}
rels |= set(pk.PI_SKILLS.values()) | set(pk.SHARED_COMMANDS) | set(pk.SHARED_COMMANDS.values())
for p in pk.PLATFORMS.values():
    rels |= {p["package"], *p["content"]} | ({p["mirror"]} if "mirror" in p else set())
for rel in sorted(rels):
    src, dst = real / rel, tmp / rel
    if src.is_dir():
        shutil.copytree(src, dst, dirs_exist_ok=True)
    elif src.is_file():
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
pk.ROOT = tmp

def run(fn):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        rc = fn()
    return rc, out.getvalue()

def say(cond, msg, detail=""):
    # One line per verdict: the shell loop reads one verdict per line.
    tail = " / ".join(l.strip() for l in detail.strip().splitlines()[-6:])
    print(f"{'ok' if cond else 'bad'}|{msg}" + ("" if cond else f" — {tail}"))

rc, out = run(pk.check)
say(rc == 0, "scratch copy of the packages starts clean", out)

gemini = tmp / pk.PLATFORMS["gemini"]["package"]
agent = tmp / pk.PLATFORMS["antigravity"]["package"]
shutil.copy2(tmp / "plugins/autocoder/scripts/probe-codex-goals.sh", gemini / "probe-codex-goals.sh")
(gemini / "NOTES.md").write_text("a note, not a script\n")
(agent / "README.md").write_text("package readme\n")

rc, out = run(pk.check)
say(rc == 1 and "EXTRA    skills/autocoder/scripts/probe-codex-goals.sh" in out,
    "--check reports and fails on a script the platform does not need", out)
say("NOTES.md" not in out and "README.md" not in out,
    "--check ignores files without a script suffix", out)
say(not any(n in out for n in pk.PLATFORMS["antigravity"]["local"] + pk.PLATFORMS["antigravity"]["own"]),
    "--check does not report Antigravity's local or own scripts", out)

rc, out = run(pk.sync)
say(not (gemini / "probe-codex-goals.sh").exists(), "a sync removes the extra script", out)
say((gemini / "NOTES.md").exists() and (agent / "README.md").exists(),
    "a sync keeps non-script files", out)
kept = [n for n in pk.PLATFORMS["antigravity"]["local"] + pk.PLATFORMS["antigravity"]["own"]
        if (real / ".agent/scripts" / n).exists() and not (agent / n).exists()]
say(not kept, "a sync keeps Antigravity's local and own scripts", f"removed: {kept}")

rc, out = run(pk.check)
say(rc == 0, "--check passes after the sync", out)

# #654: a package with worker-loop.sh carries its platform's adapters, kept
# current, and no other platform's.
codex = tmp / pk.PLATFORMS["codex"]["package"]
(codex / "worker-loop-adapters/codex.sh").unlink()
shutil.copy2(tmp / "plugins/autocoder/scripts/worker-loop-adapters/claude.sh",
             codex / "worker-loop-adapters/claude.sh")
rc, out = run(pk.check)
say(rc == 1 and "MISSING  codex-plugins/autocoder/scripts/worker-loop-adapters/codex.sh" in out,
    "--check fails when a package with worker-loop.sh lacks its adapter", out)
say("EXTRA    codex-plugins/autocoder/scripts/worker-loop-adapters/claude.sh" in out,
    "--check reports another platform's adapter as extra", out)
rc, out = run(pk.sync)
say((codex / "worker-loop-adapters/codex.sh").is_file()
    and not (codex / "worker-loop-adapters/claude.sh").exists(),
    "a sync restores the platform's adapter and removes the other", out)
rc, out = run(pk.check)
say(rc == 0, "--check passes after the adapter sync", out)
PYEXTRA
)

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
