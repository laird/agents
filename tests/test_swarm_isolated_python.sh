#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# The swarm manifest library runs its inline Python isolated (#676). Swarm
# scripts source it from inside the user's repository, so a json.py there used to
# be imported in place of the standard library one.
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { echo "PASS  $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL  $1" >&2; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$2', got '$3'"; fi; }

TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

# A repository holding stand-ins that record their import.
R="$TMP/repo"; mkdir "$R"
for m in json tempfile datetime; do
  printf 'open("%s", "w").close()\nraise ImportError("stand-in %s.py was imported")\n' "$TMP/imported" "$m" > "$R/$m.py"
done
cd "$R" || exit 1

# The stand-ins must be able to fail this test: plain python3 does import them.
python3 -c 'import json' 2>/dev/null
[ -e "$TMP/imported" ] && ok "control: python3 without -I imports the stand-in json.py" \
  || bad "control: the stand-in json.py was not imported, so this test proves nothing"
rm -f "$TMP/imported"

source "$SCRIPT_DIR/swarm-manifest-lib.sh"
M="$TMP/swarm/s.json"
write_swarm_manifest "$M" s "$R" repo claude tmux file env "" "" list master \
  '[{"number": 1, "worktree": "/w/1", "state": "paused"}]' '{"pid": 42}' paused 2>/dev/null
[ -s "$M" ] && ok "writes a manifest" || bad "wrote no manifest"
eq "reads the manager entry" "42" "$(manifest_manager_field "$M" pid 2>&1)"
manifest_set_state "$M" running 2>/dev/null
manifest_update_worker_state "$M" 1 running 2>/dev/null
eq "updates the swarm and worker states" "running|running" \
  "$(python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["state"], d["workers"][0]["state"], sep="|")' "$M" 2>&1)"
eq "builds a JSON array" '["a", "b"]' "$(printf '"a"\n"b"\n' | json_array_from_lines 2>&1)"
[ -n "$(now_utc_iso 2>/dev/null)" ] && ok "prints the time" || bad "printed no time"

[ ! -e "$TMP/imported" ] && ok "no stand-in was imported" || bad "a stand-in module was imported"

echo; echo "Tests: $FAIL failed, $PASS passed, $((PASS+FAIL)) total"
[ "$FAIL" -eq 0 ]
