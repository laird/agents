#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_merge_train_join.sh — a solo merge job that arrives while a merge train is live joins the
# next train instead of landing alone (#460, #387 option 3).
#
# Landing a solo READY between a train's gate and its push makes the train re-sync and re-gate. So
# merge-to-integration.sh asks `merge-train.py next-train` once its turn has come, before it fetches or
# checks anything out. An owned (--own-issue) non-lane READY the next plan would take lands nothing: the job
# says why, puts the issue back in the open queue (the next train lists it there) and exits 0. A lane-labelled
# READY still lands at once, and so does every job while no train is live, no daemon runs, or without
# --own-issue. AUTOCODER_TRAIN_JOIN=0 turns the check off; a train's own gate (AUTOCODER_LANDING_BATCH) never asks.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/plugins/autocoder/scripts"
MTI="$SCRIPT_DIR/merge-to-integration.sh"
ISSUES_PY="$SCRIPT_DIR/issues-file.py"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d)
trap 'release_locks; rm -rf "$TMP"' EXIT
export ISSUE_SOURCE=file
export AUTOCODER_TMP="$TMP/tmp"; mkdir -p "$AUTOCODER_TMP"
export ISSUE_DIR_PATH="$TMP/issues"
export AUTOCODER_GATE_CACHE_DIR="$TMP/gate-cache"
export AUTOCODER_MERGE_EVENTS="$TMP/events.jsonl"
export AUTOCODER_ISSUE_EVENTS="$TMP/issue-events.jsonl"   # this test's own: the suite's shared log has other tests' events
export AUTOCODER_SPOT_CHECK_RATE=0
export AUTOCODER_TRAIN_STATE="$TMP/train-state"; mkdir -p "$AUTOCODER_TRAIN_STATE"
export AUTOCODER_TRAIN_GATE_DIRS="$TMP/gates"; mkdir -p "$TMP/gates"
export CLAUDE_CODE_SHIP_BRANCH=master
unset AUTOCODER_MERGE_ON_RED_BASE AUTOCODER_SCOPED_REGATE AUTOCODER_LANDING_BATCH AUTOCODER_TRAIN_JOIN

# A live train is a runner holding the state dir's lease (train_run.Lease, an flock); a running daemon holds
# daemon.lock the same way. hold_lock <file> holds one from a sleeper; release_locks drops them all.
LOCK_PIDS=()
hold_lock() {
  python3 - "$1" <<'HOLD' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o644)
for _ in range(100):
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        time.sleep(0.05)
else:
    sys.exit(1)
time.sleep(300)
HOLD
  LOCK_PIDS+=($!)
  for _ in $(seq 1 50); do python3 -c '
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
try:
    fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
except OSError:
    sys.exit(0)
sys.exit(1)' "$1" 2>/dev/null && return 0; sleep 0.1; done
  echo "fixture: could not take $1" >&2; return 1
}
release_locks() { local p; for p in "${LOCK_PIDS[@]}"; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; LOCK_PIDS=(); }

mkdir -p "$TMP/issues"/{open,working,blocked,closed}
git init --bare -q -b master "$TMP/origin.git"
git init -q -b master "$TMP/worker"
cd "$TMP/worker" || exit 1
git config user.email t@example.com; git config user.name T
git remote add origin "$TMP/origin.git"
# The checkout's own tracker config: the file backend in this temp dir, never the real one.
printf '{"issueSource": "file", "issueDir": "%s", "train": {"branchOwnership": "issue"}}\n' "$TMP/issues" > .autocoder.json
echo ".autocoder.json" >> .git/info/exclude
echo base > README.md; mkdir -p src; echo base > src/a.sh; echo base > src/b.sh
git add -A; git commit -q -m init; git push -q origin master master:master-green
git fetch -q origin

new_issue() {  # <title> <label>... → number
  local title="$1"; shift
  python3 "$ISSUES_PY" create --title "$title" --body "Body." $(printf -- '--label %s ' "$@") | python3 -c 'import json,sys; print(json.load(sys.stdin)["number"])'
}
work_branch() {  # <branch> <file>
  git checkout -q -b "$1" master
  echo "change for $1" > "$2"; git add "$2"; git commit -qm "work on $1"
  git push -q origin "$1"; git checkout -q master; git fetch -q origin
}
labels_of() { python3 "$ISSUES_PY" get "$1" | python3 -c 'import json,sys; print(" ".join(sorted(l["name"] for l in json.load(sys.stdin)["labels"])))'; }
origin_master() { git -C "$TMP/origin.git" rev-parse master; }

CODE=$(new_issue "an ordinary change" ready-for-review P2)
work_branch "feature/issue-${CODE}" src/a.sh
python3 "$ISSUES_PY" comment "$CODE" --body "READY on \`feature/issue-${CODE}\`" >/dev/null
python3 "$ISSUES_PY" claim "$CODE" >/dev/null
HOT=$(new_issue "a hotfix" ready-for-review hotfix P1)
work_branch "hotfix/${HOT}-urgent" src/b.sh
python3 "$ISSUES_PY" comment "$HOT" --body "READY on \`hotfix/${HOT}-urgent\`" >/dev/null

hold_lock "$AUTOCODER_TRAIN_STATE/lease.lock" && hold_lock "$AUTOCODER_TRAIN_STATE/daemon.lock" \
  && ok "fixture: a runner holds the train's lease and a daemon runs" || bad "fixture: locks"
printf '901\tfeature/issue-901\tabc1234567\n' > "$AUTOCODER_TRAIN_STATE/current.tsv"

# ── a non-lane READY mid-cycle: lands nothing, parks, says why ──────────────────────────
BEFORE=$(origin_master)
OUT=$(bash "$MTI" --feature "feature/issue-${CODE}" --issue "$CODE" --integration master --test-cmd "true" --own-issue 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "the job exits 0 when it joins the next train" || bad "join: exit $RC: $(tail -5 <<<"$OUT")"
[ "$(origin_master)" = "$BEFORE" ] && ok "nothing landed beside the live train" || bad "the job landed while a train was live"
grep -q "🚂 Issue #${CODE}: waiting for the next merge train, not landing alone: a merge train is gating #901" <<<"$OUT" \
  && ok "the log says it waits for the next train, and why" || bad "no join line: $(tail -5 <<<"$OUT")"
L=$(labels_of "$CODE")
case " $L " in *" merging "*|*" working "*|*" awaiting-integration "*) bad "the issue still carries a lock label: $L" ;; *) ok "the issue is back in the open queue ($L)" ;; esac
case " $L " in *" ready-for-review "*) ok "its ready label stays" ;; *) bad "ready label lost: $L" ;; esac
[ "$(python3 "$ISSUES_PY" get "$CODE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["state"])')" = OPEN ] \
  && ok "the issue stays open" || bad "the issue is not open"
python3 "$ISSUES_PY" get "$CODE" | grep -q "Waiting for the next merge train" && ok "the issue is told" || bad "no comment on the issue"
grep -q '"outcome": *"joined-train"\|outcome=joined-train\|"joined-train"' "$AUTOCODER_MERGE_EVENTS" 2>/dev/null \
  && ok "the attempt is recorded as joined-train" || bad "attempt event: $(tail -2 "$AUTOCODER_MERGE_EVENTS" 2>/dev/null)"
jq -e --argjson n "$CODE" 'select(.issue == $n and .event == "released")' "$AUTOCODER_ISSUE_EVENTS" >/dev/null 2>&1 \
  && bad "the join was recorded as a released claim" || ok "the join records no released claim (a hand-off, not a release)"
ls "$AUTOCODER_TMP"/autocoder-merge-worktree-* >/dev/null 2>&1 && bad "a merge worktree was left behind" || ok "no merge worktree was created"

# the train's own queue says the same of a listed non-lane READY, and never of a lane item
OTHER=$(new_issue "another change" ready-for-review P2)
work_branch "feature/issue-${OTHER}" src/o.sh
python3 "$ISSUES_PY" comment "$OTHER" --body "READY on \`feature/issue-${OTHER}\`" >/dev/null
Q=$(python3 "$SCRIPT_DIR/merge-train.py" --repo "$TMP/worker" --no-fetch queue --status-line 2>/dev/null)
grep -qE "2 waiting for the next train \(#(${CODE},#${OTHER}|${OTHER},#${CODE}): a train is live\)" <<<"$Q" \
  && ok "the queue's status line names the joined READY and another non-lane READY as waiting, not the lane item" \
  || bad "status line: $(head -1 <<<"$Q")"

# ── no daemon to launch the next train, or readyStates without open: lands ─────────────
NOD=$(new_issue "no daemon" ready-for-review P2)
work_branch "feature/issue-${NOD}" src/n.sh
python3 "$ISSUES_PY" comment "$NOD" --body "READY on \`feature/issue-${NOD}\`" >/dev/null
python3 "$ISSUES_PY" claim "$NOD" >/dev/null
OUT=$(python3 "$SCRIPT_DIR/merge-train.py" --repo "$TMP/worker" --no-fetch next-train --issue "$NOD" --branch "feature/issue-${NOD}" 2>&1); RC=$?
[ "$RC" -eq 0 ] && grep -q "^join" <<<"$OUT" && ok "next-train answers join with a train and a daemon" || bad "next-train: $RC $OUT"
cp .autocoder.json "$TMP/cfg.bak"
python3 - <<'PY'
import json; c = json.load(open(".autocoder.json")); c["train"]["readyStates"] = ["working"]; json.dump(c, open(".autocoder.json", "w"))
PY
OUT=$(python3 "$SCRIPT_DIR/merge-train.py" --repo "$TMP/worker" --no-fetch next-train --issue "$NOD" --branch "feature/issue-${NOD}" 2>&1); RC=$?
[ "$RC" -eq 1 ] && grep -q "readyStates. does not list .open." <<<"$OUT" && ok "readyStates without open: land" || bad "readyStates: $RC $OUT"
cp "$TMP/cfg.bak" .autocoder.json
# without --own-issue, exit 0 means landed: such a job never joins
BEFORE=$(origin_master)
OUT=$(bash "$MTI" --feature "feature/issue-${NOD}" --issue "$NOD" --integration master --test-cmd "true" 2>&1); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$BEFORE" ] && ok "a job without --own-issue lands as before" || bad "unowned: exit $RC: $(tail -5 <<<"$OUT")"

# ── a lane-labelled READY mid-cycle still lands at once ─────────────────────────────────
BEFORE=$(origin_master)
OUT=$(bash "$MTI" --feature "hotfix/${HOT}-urgent" --issue "$HOT" --integration master --test-cmd "true" 2>&1); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$BEFORE" ] && ok "a lane-labelled READY lands while the train is live" \
  || bad "lane item: exit $RC, landed=$([ "$(origin_master)" != "$BEFORE" ] && echo yes || echo no): $(tail -5 <<<"$OUT")"
grep -q "waiting for the next merge train" <<<"$OUT" && bad "the lane item was held" || ok "the lane item was not held"

# ── the switch off, and a train's own gate: land as before ──────────────────────────────
BEFORE=$(origin_master)
OUT=$(AUTOCODER_TRAIN_JOIN=0 bash "$MTI" --feature "feature/issue-${OTHER}" --issue "$OTHER" --integration master --test-cmd "true" 2>&1); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$BEFORE" ] && ok "AUTOCODER_TRAIN_JOIN=0 lands as before" || bad "switch off: exit $RC: $(tail -5 <<<"$OUT")"

GATEI=$(new_issue "a train's gate issue" ready-for-review P2)
work_branch "feature/issue-${GATEI}" src/c.sh
python3 "$ISSUES_PY" comment "$GATEI" --body "READY on \`feature/issue-${GATEI}\`" >/dev/null
BEFORE=$(origin_master)
OUT=$(AUTOCODER_LANDING_BATCH=train-1 AUTOCODER_LANDING_MEMBERS="$GATEI" bash "$MTI" --feature "feature/issue-${GATEI}" --issue "$GATEI" --integration master --test-cmd "true" 2>&1); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$BEFORE" ] && ok "a train's own gate never joins a train" || bad "train gate: exit $RC: $(tail -5 <<<"$OUT")"

# ── the train ends: the next plan lists the joined READY ────────────────────────────────
release_locks
Q=$(python3 "$SCRIPT_DIR/merge-train.py" --repo "$TMP/worker" --no-fetch queue 2>/dev/null)
awk -F'\t' -v n="$CODE" '$3 == n && $2 == "queue"' <<<"$Q" | grep -q . && ok "the next train's queue lists the joined READY as launchable" \
  || bad "joined READY not listed: $Q"
hold_lock "$AUTOCODER_TRAIN_STATE/lease.lock" || bad "fixture: lease again"
OUT=$(python3 "$SCRIPT_DIR/merge-train.py" --repo "$TMP/worker" --no-fetch next-train --issue "$CODE" --branch "feature/issue-${CODE}" 2>&1); RC=$?
[ "$RC" -eq 1 ] && grep -q "no train daemon runs" <<<"$OUT" && ok "a live train with no daemon: land" || bad "no daemon: $RC $OUT"
release_locks

# ── no live train: the READY's branch lands as a solo job again ─────────────────────────
BEFORE=$(origin_master)
OUT=$(bash "$MTI" --feature "feature/issue-${CODE}" --issue "$CODE" --integration master --test-cmd "true" --own-issue 2>&1); RC=$?
[ "$RC" -eq 0 ] && [ "$(origin_master)" != "$BEFORE" ] && ok "with no live train the same READY lands" || bad "no train: exit $RC: $(tail -5 <<<"$OUT")"
grep -q "waiting for the next merge train" <<<"$OUT" && bad "held with no live train" || ok "not held with no live train"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
