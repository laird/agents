#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# Grok installs the Claude Code marketplace (.claude-plugin/marketplace.json).
# These checks lock the adapters that make that install usable: stable plugin
# names, loop scheduling, script lookup, and the stop-hook file Grok actually
# loads. A live `grok` (1.0.x) run is optional: skipped when the CLI is absent, when
# it is a version-manager shim that cannot be resolved, or when a call times out (#510).
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

python3 - << 'PY'
import json, sys
mp = json.load(open(".claude-plugin/marketplace.json"))
fail = 0
for entry in mp["plugins"]:
    name, ver = entry["name"], entry["version"]
    man = json.load(open(f"plugins/{name}/.grok-plugin/plugin.json"))
    if man.get("name") != name or man.get("version") != ver:
        print(f"FAIL: {name} grok manifest {man.get('name')} {man.get('version')} != {name} {ver}")
        fail += 1
    else:
        print(f"PASS: {name} .grok-plugin/plugin.json matches the Claude marketplace ({ver})")
    src = entry["source"]
    if src != f"./plugins/{name}":
        print(f"FAIL: {name} marketplace source is {src}")
        fail += 1
sys.exit(fail)
PY
[ $? -eq 0 ] && ok "grok manifests agree with .claude-plugin/marketplace.json" \
  || bad "grok manifests disagree with the Claude marketplace"

if [ -e .grok-plugin/marketplace.json ]; then
  bad "a second marketplace index exists; Grok should read .claude-plugin/marketplace.json"
else
  ok "no separate .grok-plugin marketplace index"
fi

for cmd in fix-loop monitor-loop stop-loop; do
  f="plugins/autocoder/commands/$cmd.md"
  if grep -q 'scheduler_create' "$f"; then
    ok "$cmd schedules or cancels via scheduler_create"
  else
    bad "$cmd does not mention scheduler_create"
  fi
done
grep -q 'scheduler_delete' plugins/autocoder/commands/stop-loop.md \
  && ok "stop-loop deletes Grok schedules" \
  || bad "stop-loop does not call scheduler_delete"
# The Claude Code stop-hook script stays the original one. Grok steps come after it.
python3 - << 'PY'
import pathlib, sys
text = pathlib.Path("plugins/autocoder/commands/stop-loop.md").read_text()
start = text.index('LOOP_STATE_FILE=".claude/fix-loop.local.md"')
start = text.rindex("```bash\n", 0, start)
end = text.index("```", start + 4)
block = text[start:end]
required = [
    'LOOP_STATE_FILE=".claude/fix-loop.local.md"',
    'echo "🛑 Fix loop stopped"',
    'echo "ℹ️  No active fix loop found"',
    'echo "   To restart: /fix-loop"',
]
missing = [line for line in required if line not in block]
if missing or "scheduler_delete" in block or ".grok/" in block:
    print("FAIL: Claude stop-loop script changed:", missing)
    sys.exit(1)
print("PASS: Claude stop-loop script is unchanged")
PY
[ $? -eq 0 ] && ok "Claude stop-loop script unchanged" || bad "Claude stop-loop script changed"
grep -q 'at most 8 times' plugins/autocoder/commands/fix-loop.md \
  && ok "fix-loop records why a Stop hook is not the Grok loop" \
  || bad "fix-loop does not explain the Grok Stop continuation cap"

if [ -e plugins/autocoder/hooks/hooks.json ]; then
  bad "hooks/hooks.json exists; Claude Code would load it beside settings.json"
else
  ok "no hooks/hooks.json, so Claude Code's plugin hooks are unchanged"
fi
python3 - << 'PY'
import json, pathlib, sys
fail = 0
settings = json.load(open("plugins/autocoder/settings.json"))
cmd = settings["hooks"]["Stop"][0]["hooks"][0]["command"]
if cmd != "bash plugins/autocoder/hooks/stop-hook.sh":
    print("FAIL: settings.json Stop command changed:", cmd)
    fail += 1
else:
    print("PASS: settings.json Stop command is unchanged")
for path in list(pathlib.Path("plugins/modernize/agents").glob("*.md")) + list(pathlib.Path(".agent/rules").glob("*.md")):
    text = path.read_text().split("---", 2)[1]
    if "description:" not in text:
        print("FAIL: no description frontmatter in", path)
        fail += 1
if fail == 0:
    print("PASS: modernize agents and Antigravity rules have description frontmatter")
sys.exit(fail)
PY
[ $? -eq 0 ] && ok "hook and agent frontmatter" || bad "hook or agent frontmatter"

# Idle sentinel resolves a Grok install when the Claude cache has nothing.
G=$(mktemp -d)
trap 'rm -rf "$G"' EXIT
mkdir -p "$G/autocoder-bbbb2222/scripts"
cat > "$G/autocoder-bbbb2222/scripts/idle-sentinel.sh" << 'EOF'
#!/bin/bash
echo "grok-sentinel $*"
EOF
chmod +x "$G/autocoder-bbbb2222/scripts/idle-sentinel.sh"
OUT=$(AUTOCODER_PLUGIN_CACHE="/no/such/cache" AUTOCODER_GROK_PLUGINS="$G" \
  bash plugins/autocoder/scripts/idle-sentinel-shim.sh --once 2>/dev/null || true)
case "$OUT" in
  "grok-sentinel --once") ok "idle sentinel shim finds a Grok install" ;;
  *) bad "idle sentinel shim output: $OUT" ;;
esac

# ── Live grok (optional) ─────────────────────────────────────────────────────
# The live run swaps HOME for an empty one. A version-manager shim (mise, asdf)
# under an empty HOME has no installed tool, so it downloads one (#510: mise
# fetched a 210 MB grok and the suite hung for an hour). So resolve the real
# binary first, with the real HOME, and bound every live call with a timeout.
# Anything unresolvable, or a call that times out, is a WARN and a skip.
GROK_TIMEOUT="${AUTOCODER_GROK_TIMEOUT:-120}"

# resolve_grok: print the real grok binary, or print nothing (reason on stderr).
resolve_grok() {
  local found real
  found="${AUTOCODER_GROK_BIN:-$(command -v grok 2>/dev/null)}"
  [ -n "$found" ] || { echo "grok not on PATH" >&2; return 0; }
  real=$(readlink -f "$found" 2>/dev/null || echo "$found")
  case "$found:$real" in
    */mise/shims/*|*/mise/command-wrappers/*|*:*/mise)
      if command -v mise >/dev/null 2>&1 && real=$(mise which grok 2>/dev/null) && [ -x "$real" ]; then
        echo "$real"
      else
        echo "grok at $found is a mise shim and 'mise which grok' found no installed binary" >&2
      fi ;;
    */shims/*)
      echo "grok at $found is a version-manager shim; set AUTOCODER_GROK_BIN to the real binary" >&2 ;;
    *) echo "$found" ;;
  esac
}

# run_grok <bin> <args...>: one bounded live call. Exit 124 means it timed out;
# 137 means it ignored TERM and timeout's -k killed it, which is a timeout too.
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
run_grok() {
  local bin="$1"; shift
  [ -n "$TIMEOUT_CMD" ] || return 125
  # -k: a grok that ignores TERM is killed 5s later, so the bound holds.
  HOME="$ISO" "$TIMEOUT_CMD" -k 5 "$GROK_TIMEOUT" "$bin" "$@"
}

# Self-tests of the guard, with stubs (no real grok, no network).
STUB=$(mktemp -d)
mkdir -p "$STUB/mise/shims" "$STUB/bin" "$STUB/nomise" "$STUB/asdf/shims"
printf '#!/bin/bash\nsleep 30\n' > "$STUB/bin/grok"; chmod +x "$STUB/bin/grok"
printf '#!/bin/bash\nexit 0\n' > "$STUB/mise/shims/grok"; chmod +x "$STUB/mise/shims/grok"
printf '#!/bin/bash\nexit 0\n' > "$STUB/asdf/shims/grok"; chmod +x "$STUB/asdf/shims/grok"
printf '#!/bin/bash\n[ "$1 $2" = "which grok" ] && { echo "%s/bin/grok"; exit 0; }\nexit 1\n' "$STUB" > "$STUB/mise/mise"
chmod +x "$STUB/mise/mise"
printf '#!/bin/bash\nexit 1\n' > "$STUB/nomise/mise"; chmod +x "$STUB/nomise/mise"
[ "$(PATH="$STUB/mise:$PATH" AUTOCODER_GROK_BIN="$STUB/mise/shims/grok" resolve_grok 2>/dev/null)" = "$STUB/bin/grok" ] \
  && ok "a mise shim resolves to the installed binary through 'mise which'" \
  || bad "a mise shim did not resolve through 'mise which'"
[ -z "$(PATH="$STUB/nomise:$PATH" AUTOCODER_GROK_BIN="$STUB/mise/shims/grok" resolve_grok 2>/dev/null)" ] \
  && ok "a mise shim with nothing installed is skipped, not run" \
  || bad "a mise shim with nothing installed would be run"
[ -z "$(AUTOCODER_GROK_BIN="$STUB/asdf/shims/grok" resolve_grok 2>/dev/null)" ] \
  && ok "another version-manager shim is skipped, not run" \
  || bad "an asdf-style shim would be run"
[ "$(AUTOCODER_GROK_BIN="$STUB/bin/grok" resolve_grok 2>/dev/null)" = "$STUB/bin/grok" ] \
  && ok "a plain grok binary is used as is" || bad "a plain grok binary was not used"
if [ -n "$TIMEOUT_CMD" ]; then
  ISO="$STUB"; T0=$(date +%s)
  GROK_TIMEOUT=1 run_grok "$STUB/bin/grok" plugin list; RC=$?
  [ "$RC" -eq 124 ] && [ $(( $(date +%s) - T0 )) -lt 10 ] \
    && ok "a hanging grok call is cut off by the timeout" \
    || bad "a hanging grok call was not cut off (rc=$RC)"
fi
if [ -n "$TIMEOUT_CMD" ]; then
  printf '#!/bin/bash\ntrap "" TERM\nsleep 30\n' > "$STUB/bin/stubborn"; chmod +x "$STUB/bin/stubborn"
  ISO="$STUB"; T0=$(date +%s)
  GROK_TIMEOUT=1 run_grok "$STUB/bin/stubborn" plugin list 2>/dev/null; RC=$?
  [ "$RC" -eq 137 ] && [ $(( $(date +%s) - T0 )) -lt 15 ] \
    && ok "a grok that ignores TERM is killed after the grace period" \
    || bad "a TERM-ignoring grok was not killed (rc=$RC)"
fi
rm -rf "$STUB"

WHY_FILE=$(mktemp)
GROK_BIN=$(resolve_grok 2> "$WHY_FILE"); GROK_WHY=$(cat "$WHY_FILE"); rm -f "$WHY_FILE"
if [ -z "$GROK_BIN" ]; then
  [ "$GROK_WHY" = "grok not on PATH" ] || echo "WARN: live grok checks skipped: $GROK_WHY"
  ok "live grok checks skipped ($GROK_WHY)"
elif [ -z "$TIMEOUT_CMD" ]; then
  echo "WARN: live grok checks skipped: no timeout(1) or gtimeout to bound them"
  ok "live grok checks skipped (no timeout command)"
else
  ISO=$(mktemp -d)
  LIVE_RC=0
  run_grok "$GROK_BIN" plugin marketplace add "$ROOT" >/dev/null || LIVE_RC=$?
  [ "$LIVE_RC" -eq 0 ] && { run_grok "$GROK_BIN" plugin install autocoder --trust >/dev/null || LIVE_RC=$?; }
  [ "$LIVE_RC" -eq 0 ] && { run_grok "$GROK_BIN" plugin install modernize --trust >/dev/null || LIVE_RC=$?; }
  [ "$LIVE_RC" -eq 0 ] && { run_grok "$GROK_BIN" plugin list --json > "$ISO/list.json" || LIVE_RC=$?; }
  if [ "$LIVE_RC" -eq 124 ] || [ "$LIVE_RC" -eq 137 ]; then
    echo "WARN: live grok checks skipped: a grok call took longer than ${GROK_TIMEOUT}s"
    ok "live grok checks skipped (timed out)"
  elif [ "$LIVE_RC" -ne 0 ]; then
    bad "live grok call failed (exit $LIVE_RC)"
  else
    python3 - "$ISO/list.json" << 'PY'
import json, sys
names = sorted(p["name"] for p in json.load(open(sys.argv[1])))
if names != ["autocoder", "modernize"]:
    print("FAIL: installed names", names)
    sys.exit(1)
print("PASS: grok installed autocoder and modernize by manifest name")
PY
    [ $? -eq 0 ] && ok "live grok install names" || bad "live grok install names"
    mkdir -p "$ISO/proj"
    INSPECT_RC=0
    (cd "$ISO/proj" && run_grok "$GROK_BIN" inspect --json > "$ISO/inspect.json") || INSPECT_RC=$?
    if [ "$INSPECT_RC" -eq 124 ] || [ "$INSPECT_RC" -eq 137 ]; then
      echo "WARN: live grok inspect skipped: it took longer than ${GROK_TIMEOUT}s"
      ok "live grok inspect skipped (timed out)"
    else
      python3 - "$ISO/inspect.json" << 'PY'
import json, sys
d = json.load(open(sys.argv[1]))
skills = {s["name"] for s in d.get("skills") or []}
need = {"fix", "fix-loop", "monitor-loop", "stop-loop", "assess"}
missing = need - skills
agents = {a["name"] for a in d.get("agents") or []}
if missing:
    print("FAIL: missing commands", sorted(missing))
    sys.exit(1)
if "modernize:architect" not in agents:
    print("FAIL: modernize:architect not in", sorted(agents))
    sys.exit(1)
print("PASS: grok inspect lists the loop commands and modernize:architect")
PY
      [ $? -eq 0 ] && ok "live grok inspect" || bad "live grok inspect"
    fi
  fi
  rm -rf "$ISO"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
