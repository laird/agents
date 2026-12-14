#!/bin/bash
# tests/test_worker_progress_watchdog.sh — pins worker-progress-watchdog.sh: one fixture transcript per
# verdict (progressing, long-but-honest, looping, context-saturated, overspending, overbudget, unknown),
# the stable JSON row shape, the evidence packet bound, and the pre-check stage repetition source.
# Transcripts are generated here (Claude Code JSONL: assistant tool_use turns with usage, user
# tool_result turns) at fixed times against a fixed --now, so no clock enters a verdict.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worker-progress-watchdog.sh"
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 — expected '$2', got '$3'"; fi; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REPO="$T/repo"; mkdir -p "$REPO"; git -C "$REPO" init -q -b main
NOW=1800000000                       # fixed "now" (epoch)
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# gen <file> <spec-json>: write a transcript. spec: calls [[name,args,error?]], turns, last_occupancy,
# spend_per_turn, compaction, text. Every event lands inside the 90-minute window.
gen() {
  python3 - "$1" "$2" "$NOW" <<'PY'
import datetime as dt, json, sys
path, spec, now = sys.argv[1], json.loads(sys.argv[2]), int(sys.argv[3])
def ts(off): return dt.datetime.fromtimestamp(now - off, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
out, n = [], len(spec["calls"])
for i, c in enumerate(spec["calls"]):
    off = 3000 - i * 60
    last = i == n - 1
    occ = spec.get("last_occupancy", 20000) if last else 20000
    out.append({"type": "assistant", "timestamp": ts(off), "message": {
        "usage": {"input_tokens": 100, "cache_read_input_tokens": occ - 100, "cache_creation_input_tokens": 0,
                  "output_tokens": spec.get("spend_per_turn", 500)},
        "content": [{"type": "text", "text": spec.get("text", "working")},
                    {"type": "tool_use", "id": "t%d" % i, "name": c[0], "input": c[1]}]}})
    out.append({"type": "user", "timestamp": ts(off - 5), "message": {"content": [
        {"type": "tool_result", "tool_use_id": "t%d" % i, "is_error": bool(c[2]) if len(c) > 2 else False,
         "content": "exit 1: stage typecheck failed\nTS2345 line" if len(c) > 2 and c[2] else "ok"}]}})
if spec.get("compaction"):
    out.append({"type": "system", "subtype": "compact_boundary", "timestamp": ts(600)})
open(path, "w").write("\n".join(json.dumps(e) for e in out) + "\n")
PY
}
claims() { # claims <issue> <priority> <commit_age_s> <transcript>
  python3 - "$1" "$2" "$3" "$4" "$NOW" <<'PY'
import datetime as dt, json, sys
issue, prio, age, tr, now = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
iso = lambda o: dt.datetime.fromtimestamp(now - o, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print(json.dumps([{"issue": int(issue), "priority": prio, "claimed_at": iso(86400), "last_comment_at": iso(age),
                   "ready_at": "", "last_commit_at": iso(age), "dirty_files": 3, "transcript": tr}]))
PY
}
run() { # run <claims-file> [config-json]
  [ -n "${2:-}" ] && echo "{\"workers\":{\"progress\":$2}}" > "$REPO/.autocoder.json" || rm -f "$REPO/.autocoder.json"
  bash "$SCRIPT" --repo "$REPO" --claims "$1" --now "$NOW" --json 2>&1
}
verdict() { printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["verdict"])' 2>/dev/null; }
field() { printf '%s' "$1" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]$2)" 2>/dev/null; }

VARIED='[["Read",{"file_path":"/a"}],["Bash",{"command":"ls"}],["Edit",{"file_path":"/b"}],["Bash",{"command":"git diff"}]]'
SAME='[["Bash",{"command":"npm test"},true],["Bash",{"command":"npm test"},true],["Bash",{"command":"npm test"},true],["Bash",{"command":"npm test"},true]]'
OLD=$((3 * 3600)); FRESH=600

# PROGRESSING: a commit 10 minutes ago, varied calls.
gen "$T/p.jsonl" "{\"calls\":$VARIED}"; claims 1 P2 $FRESH "$T/p.jsonl" > "$T/p.claims"
out=$(run "$T/p.claims"); eq "progressing: recent commit" PROGRESSING "$(verdict "$out")"

# LONG_BUT_HONEST: no artifact for 3 hours, varied calls, no repetition.
gen "$T/h.jsonl" "{\"calls\":$VARIED}"; claims 2 P2 $OLD "$T/h.jsonl" > "$T/h.claims"
out=$(run "$T/h.claims"); eq "long-but-honest: no artifact, no repetition" LONG_BUT_HONEST "$(verdict "$out")"

# LOOPING: no artifact and one failing command four times.
gen "$T/l.jsonl" "{\"calls\":$SAME,\"text\":\"retrying the tests\"}"; claims 3 P2 $OLD "$T/l.jsonl" > "$T/l.claims"
out=$(run "$T/l.claims"); eq "looping: same failing call x4" LOOPING "$(verdict "$out")"
eq "looping: row keys are the stable contract" "context_pct,evidence,issue,last_artifact_at,packet,tokens_per_hour,verdict" \
  "$(printf '%s' "$out" | python3 -c 'import json,sys; print(",".join(sorted(json.load(sys.stdin)[0])))')"
packet=$(field "$out" '["packet"]')
case "$packet" in *"4x Bash"*) pass "packet counts the repeated call" ;; *) fail "packet counts the repeated call — $packet" ;; esac
case "$packet" in *"retrying the tests"*) pass "packet carries the worker's last words" ;; *) fail "packet carries the last words" ;; esac
eq "packet is bounded to 40 lines" True "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)[0]["packet"]) <= 40)')"

# A repeated call WITH a recent artifact is not a loop.
claims 3 P2 $FRESH "$T/l.jsonl" > "$T/l2.claims"
out=$(run "$T/l2.claims"); eq "repetition with a fresh artifact is PROGRESSING" PROGRESSING "$(verdict "$out")"

# CONTEXT_SATURATED outranks LOOPING: 90% occupancy + repetition.
gen "$T/s.jsonl" "{\"calls\":$SAME,\"last_occupancy\":180000}"; claims 4 P2 $OLD "$T/s.jsonl" > "$T/s.claims"
out=$(run "$T/s.claims"); eq "context-saturated outranks looping" CONTEXT_SATURATED "$(verdict "$out")"
eq "context_pct is occupancy over the window" 90.0 "$(field "$out" '["context_pct"]')"
# A compaction in the window with repetition counts too.
gen "$T/sc.jsonl" "{\"calls\":$SAME,\"compaction\":true}"; claims 4 P2 $OLD "$T/sc.jsonl" > "$T/sc.claims"
out=$(run "$T/sc.claims"); eq "compaction in the window + repetition is saturated" CONTEXT_SATURATED "$(verdict "$out")"
# Saturation without a repetition pattern is not a verdict of its own.
gen "$T/sn.jsonl" "{\"calls\":$VARIED,\"last_occupancy\":180000}"; claims 4 P2 $OLD "$T/sn.jsonl" > "$T/sn.claims"
out=$(run "$T/sn.claims"); eq "full context without repetition stays LONG_BUT_HONEST" LONG_BUT_HONEST "$(verdict "$out")"

# OVERSPENDING / OVERBUDGET against a median of 100000 tokens: 4 turns x 100k = 400k (soft 300k, hard 800k).
gen "$T/o.jsonl" "{\"calls\":$VARIED,\"spend_per_turn\":100000}"; claims 5 P2 $FRESH "$T/o.jsonl" > "$T/o.claims"
out=$(run "$T/o.claims" '{"medianCostTokens":100000}'); eq "overspending past 3x the median" OVERSPENDING "$(verdict "$out")"
out=$(run "$T/o.claims" '{"medianCostTokens":1000000}'); eq "under the soft ceiling stays PROGRESSING" PROGRESSING "$(verdict "$out")"
claims 5 P0 $FRESH "$T/o.jsonl" > "$T/o0.claims"
out=$(run "$T/o0.claims" '{"medianCostTokens":100000}'); eq "P0 gets the higher soft ceiling (5x)" PROGRESSING "$(verdict "$out")"
gen "$T/ob.jsonl" "{\"calls\":$VARIED,\"spend_per_turn\":250000}"; claims 6 P2 $FRESH "$T/ob.jsonl" > "$T/ob.claims"
out=$(run "$T/ob.claims" '{"medianCostTokens":100000}'); eq "overbudget past 8x the median" OVERBUDGET "$(verdict "$out")"
out=$(run "$T/ob.claims"); eq "no median configured: ceilings off" PROGRESSING "$(verdict "$out")"

# UNKNOWN: no transcript, and an unparseable one.
claims 7 P2 $OLD "" > "$T/u.claims"
out=$(run "$T/u.claims"); eq "unknown: no transcript path" UNKNOWN "$(verdict "$out")"
claims 7 P2 $OLD "$T/does-not-exist.jsonl" > "$T/u2.claims"
out=$(run "$T/u2.claims"); eq "unknown: transcript missing on disk" UNKNOWN "$(verdict "$out")"
echo "not json at all" > "$T/junk.jsonl"; claims 7 P2 $OLD "$T/junk.jsonl" > "$T/u3.claims"
out=$(run "$T/u3.claims"); eq "unknown: transcript unparseable" UNKNOWN "$(verdict "$out")"

# Pre-check logs: the same stage failing twice in the window is a repetition pattern.
printf 'FAIL typecheck\nFAIL typecheck\n' > "$T/prebank-8.log"; touch -d "@$((NOW - 600))" "$T/prebank-8.log"
gen "$T/pc.jsonl" "{\"calls\":$VARIED}"; claims 8 P2 $OLD "$T/pc.jsonl" > "$T/pc.claims"
out=$(run "$T/pc.claims" "{\"windowMin\":90}"); eq "no verdict logs configured: not a loop" LONG_BUT_HONEST "$(verdict "$out")"
echo "{\"workers\":{\"verdictLogs\":[\"$T/prebank-*.log\"]}}" > "$REPO/.autocoder.json"
out=$(bash "$SCRIPT" --repo "$REPO" --claims "$T/pc.claims" --now "$NOW" --json 2>&1)
eq "same pre-check stage failing twice is LOOPING" LOOPING "$(verdict "$out")"

# A tick judges every claim and never writes the tree.
python3 - "$T" <<'PY'
import json, sys
t = sys.argv[1]
a = json.load(open(t + "/p.claims")) + json.load(open(t + "/l.claims"))
json.dump(a, open(t + "/multi.claims", "w"))
PY
rm -f "$REPO/.autocoder.json"; before=$(git -C "$REPO" status --porcelain | wc -l)
out=$(bash "$SCRIPT" --repo "$REPO" --claims "$T/multi.claims" --now "$NOW" --json 2>&1)
eq "two claims, two rows" 2 "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
eq "the tick writes nothing to the repo" "$before" "$(git -C "$REPO" status --porcelain | wc -l)"
out=$(bash "$SCRIPT" --repo "$REPO" --claims "$T/multi.claims" --now "$NOW" 2>&1)
case "$out" in *"#3 LOOPING"*) pass "text mode names each issue and verdict" ;; *) fail "text mode — $out" ;; esac
bash "$SCRIPT" --bogus >/dev/null 2>&1; eq "unknown option exits 2" 2 $?

echo; echo "Passed: $PASS  Failed: $FAIL"; [ "$FAIL" -eq 0 ]
