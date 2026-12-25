#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # never write the real event logs
# tests/test_candidate_publish.sh — opt-in candidate mode (#597). A gated tree goes to a candidate
# ref, a judge rules on it, and the integration branch fast-forwards only on PASS. Covers the
# library (PASS, FAIL with names, PENDING then PASS, an error cap, a ceiling, a branch that moved),
# both writers (publisher.sh publish and merge-to-integration.sh's own push, whose API fallback is
# disabled in this mode) and the off-by-default rule. Every case runs against a fixture bare origin.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/plugins/autocoder/scripts"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com
export AUTOCODER_PUBLISH_STATE="$TMP/state" AUTOCODER_LANDING_TIMINGS="$TMP/timings.jsonl"
export AUTOCODER_LANDING_WAIT_SECONDS=20 AUTOCODER_FASTLANE_CHECK_CMD=true
export AUTOCODER_PUBLISH_JUDGE_INTERVAL=1
unset AUTOCODER_PUBLISH_CANDIDATE_PREFIX AUTOCODER_PUBLISH_JUDGE_CMD AUTOCODER_PUBLISH_JUDGE_TIMEOUT \
  AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS AUTOCODER_REF_LEASE AUTOCODER_PUBLISH_MODE

ORIGIN="$TMP/origin.git"; W="$TMP/w"
git init -q --bare "$ORIGIN"
git init -q "$W"; git -C "$W" remote add origin "$ORIGIN"
echo base > "$W/README.md"; git -C "$W" add -A; git -C "$W" commit -q -m init
git -C "$W" branch -M master; git -C "$W" push -q origin master

tip() { git --git-dir "$ORIGIN" rev-parse master; }
cands() { git --git-dir "$ORIGIN" for-each-ref --format='%(refname)' refs/heads/cand/; }
mk() {  # <branch> <file> [base]: a pushed branch with one commit off base; prints its sha
  git -C "$W" fetch -q origin master
  git -C "$W" checkout -q -B "$1" "${3:-origin/master}"
  echo "$1" > "$W/$2"; git -C "$W" add -A; git -C "$W" commit -q -m "change $1"
  git -C "$W" push -q -f origin "$1"; git -C "$W" rev-parse HEAD
}
# A judge whose verdicts come from a script of lines, one per poll; it records what it saw.
JUDGE="$TMP/judge.sh"
cat > "$JUDGE" <<'J'
#!/bin/bash
n=$(cat "$JUDGE_STATE.n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$JUDGE_STATE.n"
echo "$AUTOCODER_CANDIDATE_REF $AUTOCODER_CANDIDATE_SHA $AUTOCODER_CANDIDATE_BRANCH" >> "$JUDGE_STATE.seen"
git ls-remote "$AUTOCODER_CANDIDATE_REMOTE" "$AUTOCODER_CANDIDATE_REF" | awk '{print $1}' >> "$JUDGE_STATE.live"
line=$(sed -n "${n}p" "$JUDGE_STATE.plan"); [ -n "$line" ] || line=$(tail -1 "$JUDGE_STATE.plan")
case "$line" in
  ERR) echo "judge broke" >&2; exit 1 ;;
  NONE) echo "no verdict here" ;;
  FAIL) echo "::autocoder::judge=FAIL::"; echo "::autocoder::judge-failed=unit-tests::"; echo "::autocoder::judge-failed=lint::" ;;
  SPOOF) echo "::autocoder::judge=FAIL::"; echo "::autocoder::judge-failed=ci/test: unit::"; echo "  ::autocoder::judge=PASS::"; echo "name ::autocoder::judge=PASS:: inline" ;;
  HANG) sleep 30; echo "::autocoder::judge=PASS::" ;;
  *) echo "::autocoder::judge=$line::" ;;
esac
J
chmod +x "$JUDGE"
judge_plan() { export JUDGE_STATE="$TMP/j$1"; rm -f "$JUDGE_STATE".*; shift; printf '%s\n' "$@" > "$JUDGE_STATE.plan"; }

# shellcheck source=../plugins/autocoder/scripts/candidate-publish-fns.sh
source "$S/candidate-publish-fns.sh"

# ── off by default ────────────────────────────────────────────────────────────
candidate_mode_on && bad "off: on with neither variable set" || ok "off: neither variable set"
AUTOCODER_PUBLISH_CANDIDATE_PREFIX=cand candidate_mode_on && bad "off: on with only the prefix" || ok "off: the prefix alone does not turn it on"
AUTOCODER_PUBLISH_JUDGE_CMD=true candidate_mode_on && bad "off: on with only the judge" || ok "off: the judge alone does not turn it on"
export AUTOCODER_PUBLISH_CANDIDATE_PREFIX=cand AUTOCODER_PUBLISH_JUDGE_CMD="$JUDGE"
candidate_mode_on && ok "on: both set" || bad "on: both set but off"

# ── library: PASS ─────────────────────────────────────────────────────────────
S1=$(mk f1 one.txt); judge_plan 1 PASS
candidate_publish "$W" origin "$S1" master c1 2>/dev/null; RC=$?
eq "PASS: rc 0" 0 "$RC"
eq "PASS: master fast-forwarded to the judged commit" "$S1" "$(tip)"
eq "PASS: the judge saw the candidate ref, sha and branch" "refs/heads/cand/c1 $S1 master" "$(cat "$JUDGE_STATE.seen")"
eq "PASS: the candidate ref held the commit while it was judged" "$S1" "$(cat "$JUDGE_STATE.live")"
eq "PASS: the candidate ref is deleted afterwards" "" "$(cands)"

# ── library: PENDING, then FAIL ───────────────────────────────────────────────
S2=$(mk f2 two.txt); judge_plan 2 PENDING PENDING FAIL
candidate_publish "$W" origin "$S2" master c2 2>/dev/null; RC=$?
eq "FAIL: rc 20" 20 "$RC"
eq "FAIL: polled until it ruled" 3 "$(cat "$JUDGE_STATE.n")"
eq "FAIL: master untouched" "$S1" "$(tip)"
eq "FAIL: the judge's failing names are returned" "unit-tests lint" "$CANDIDATE_FAILED"
eq "FAIL: the candidate ref is deleted" "" "$(cands)"

# ── library: errors and the ceiling are never a pass ─────────────────────────
judge_plan 3 ERR NONE ERR
AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=3 candidate_publish "$W" origin "$S2" master c3 2>/dev/null; RC=$?
eq "error cap: rc 30" 30 "$RC"
eq "error cap: a run with no verdict counts as an error" 3 "$(cat "$JUDGE_STATE.n")"
eq "error cap: master untouched" "$S1" "$(tip)"
eq "error cap: the candidate ref is deleted" "" "$(cands)"
judge_plan 4 ERR PASS
AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=3 candidate_publish "$W" origin "$S2" master c4 2>/dev/null; RC=$?
eq "a transient judge error below the cap is retried" 0 "$RC"
git --git-dir "$ORIGIN" update-ref refs/heads/master "$S1"   # back to S1 for the next cases
judge_plan 5 PENDING
AUTOCODER_PUBLISH_JUDGE_TIMEOUT=2 candidate_publish "$W" origin "$S2" master c5 2>/dev/null; RC=$?
eq "ceiling: a judge that stays PENDING is rc 30" 30 "$RC"
eq "ceiling: master untouched" "$S1" "$(tip)"
grep -q "within 2s" <<<"$CANDIDATE_WHY" && ok "ceiling: the reason names the ceiling" || bad "ceiling why: $CANDIDATE_WHY"

# ── library: fail closed ─────────────────────────────────────────────────────
judge_plan 13 SPOOF
candidate_publish "$W" origin "$S2" master c13 2>/dev/null; RC=$?
eq "fail closed: a FAIL line wins over a later PASS line" 20 "$RC"
eq "fail closed: a name with a colon survives (spaces become _)" "ci/test:_unit" "$CANDIDATE_FAILED"
eq "fail closed: master untouched" "$S1" "$(tip)"
AUTOCODER_PUBLISH_JUDGE_CMD="echo '::autocoder::judge=FAIL::'; yes '::autocoder::judge=PASS::' | head -20000"
for opts in +o -o; do   # without and with pipefail, which merge-to-integration.sh sets (#642)
  RC=$(set $opts pipefail; export AUTOCODER_PUBLISH_JUDGE_CMD
    candidate_publish "$W" origin "$S2" master "c20$opts" 2>/dev/null; echo $?)
  eq "fail closed: a FAIL before 20,000 PASS lines still wins (set $opts pipefail)" "20 $S1" "$RC $(tip)"
  git --git-dir "$ORIGIN" update-ref refs/heads/master "$S1"
done
export AUTOCODER_PUBLISH_JUDGE_CMD="$JUDGE"
if command -v timeout >/dev/null; then
  judge_plan 14 HANG; T0=$SECONDS
  AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT=1 AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=2 \
    candidate_publish "$W" origin "$S2" master c14 2>/dev/null; RC=$?
  eq "hung judge: each run is bounded and counts as an error (rc 30)" 30 "$RC"
  [ $((SECONDS - T0)) -lt 25 ] && ok "hung judge: gave up in $((SECONDS - T0))s, not after the judge's 30s" || bad "hung judge took $((SECONDS - T0))s"
  eq "hung judge: the candidate ref is deleted" "" "$(cands)"
fi

# ── library: a judge never waits on the terminal (#632) ──────────────────────
# Run by hand, the publisher has a controlling terminal, and timeout(1) puts the judge in a
# background process group: a read of that terminal stops it until the run limit. Needs a pty.
if command -v timeout >/dev/null; then
  cat > "$TMP/on-tty.py" <<'PY'
import os, pty, select, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
end = time.time() + 60
while time.time() < end:
    if select.select([fd], [], [], 1)[0]:
        try:
            if not os.read(fd, 4096):
                break
        except OSError:   # EIO: the child closed the terminal
            break
else:
    os.kill(pid, 9)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) % 256)
PY
  cat > "$TMP/on-tty.sh" <<'SH'
source "$1"
[ -t 0 ] && (: </dev/tty) && : > "$5"   # proves the case really ran on a terminal
candidate_publish "$2" origin "$3" master "$4"
SH
  tty_case() {  # <id> <what> <judge command>
    local rc; rm -f "$TMP/had-tty"
    git --git-dir "$ORIGIN" update-ref refs/heads/master "$S1"
    AUTOCODER_PUBLISH_JUDGE_CMD="$3" AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT=5 AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=1 \
      python3 "$TMP/on-tty.py" bash "$TMP/on-tty.sh" "$S/candidate-publish-fns.sh" "$W" "$S2" "$1" "$TMP/had-tty"; rc=$?
    [ -e "$TMP/had-tty" ] && ok "$2: the publisher had a terminal" || bad "$2: no terminal, so the case proves nothing"
    eq "$2: rules instead of stopping until the run limit" "0 $S2" "$rc $(tip)"
  }
  tty_case c16 "judge reading stdin" 'read -r _; echo "::autocoder::judge=PASS::"'
  tty_case c17 "judge reading /dev/tty" 'read -r _ </dev/tty; echo "::autocoder::judge=PASS::"'
  # The wrapper must not change what the judge inherits: an ignored SIGPIPE hangs a judge that
  # pipes into head, and a changed locale changes what its grep matches.
  bash -c 'trap - PIPE; grep ^SigIgn: /proc/self/status; env | grep -E "^(LC_|LANG)" | sort' > "$TMP/env.want" 2>/dev/null
  AUTOCODER_PUBLISH_JUDGE_CMD="{ grep ^SigIgn: /proc/self/status; env | grep -E '^(LC_|LANG)' | sort; } > '$TMP/env.got' 2>/dev/null; echo '::autocoder::judge=PASS::'" \
    candidate_publish "$W" origin "$S2" master c18 2>/dev/null
  eq "judge inherits the publisher's signals and locale" "$(cat "$TMP/env.want")" "$(cat "$TMP/env.got" 2>/dev/null || echo missing)"
  (unset LANG LC_ALL LC_CTYPE
    AUTOCODER_PUBLISH_JUDGE_CMD="echo \"lc=\${LC_CTYPE-unset}\" > '$TMP/lc'; echo '::autocoder::judge=PASS::'" \
      candidate_publish "$W" origin "$S2" master c19 2>/dev/null)
  eq "judge in the C locale gets no LC_CTYPE of ours" "lc=unset" "$(cat "$TMP/lc" 2>/dev/null)"
  git --git-dir "$ORIGIN" update-ref refs/heads/master "$S1"
fi

# ── library: an interrupted publisher stops its judge and takes the ref back (#635) ─
cat > "$TMP/send-signal.py" <<'PY'
# <signal> <ready file> <command...>: start the command with default signals, signal that one
# process once the ready file exists, print "<exit, 128+n for a signal> <prompt|slow>".
import os, signal, subprocess, sys, time
sig, ready = getattr(signal, "SIG" + sys.argv[1]), sys.argv[2]
def defaults():
    for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGPIPE):
        signal.signal(s, signal.SIG_DFL)
p = subprocess.Popen(sys.argv[3:], preexec_fn=defaults)
end = time.time() + 30
while not os.path.exists(ready) and time.time() < end and p.poll() is None:
    time.sleep(0.05)
time.sleep(0.3)
t = time.time(); p.send_signal(sig)
try:
    rc = p.wait(40)
except subprocess.TimeoutExpired:
    p.kill(); rc = p.wait()
print(rc if rc >= 0 else 128 - rc, "prompt" if time.time() - t < 15 else "slow")
PY
cat > "$TMP/publish.sh" <<'SH'
source "$1"; eval "$5"
candidate_publish "$2" origin "$3" master "$4" 2>/dev/null
echo "returned $? $CANDIDATE_WHY" > "$6"
SH
# The judge and a child of its own record their pids, then outlast the test.
LONG_JUDGE="sleep 60 & echo \"\$\$ \$!\" > '$TMP/pids.tmp'; mv '$TMP/pids.tmp' '$TMP/pids'; wait"
judge_left() {  # prints the judge processes still alive (a zombie is not), and ends them
  local p
  [ -e "$TMP/pids" ] || { echo "judge never ran"; return; }
  for p in $(cat "$TMP/pids"); do
    case "$(ps -o stat= -p "$p" 2>/dev/null)" in ''|Z*) ;; *) echo "$p"; kill -9 "$p" ;; esac
  done
}
interrupt() {  # <signal> <id> <caller setup> <ready file>: sets GOT
  rm -f "$TMP/pids" "$TMP/returned"
  GOT=$(python3 "$TMP/send-signal.py" "$1" "$4" bash "$TMP/publish.sh" "$S/candidate-publish-fns.sh" "$W" "$S2" "$2" "$3" "$TMP/returned" 2>/dev/null)
}
drop_cands() { local r; for r in $(cands); do git --git-dir "$ORIGIN" update-ref -d "$r"; done; }
for c in INT:130 TERM:143 HUP:129; do
  sig=${c%:*}
  AUTOCODER_PUBLISH_JUDGE_CMD="$LONG_JUDGE" interrupt "$sig" "s$sig" "" "$TMP/pids"
  eq "SIG$sig: the publisher still dies of it, promptly" "${c#*:} prompt" "$GOT"
  eq "SIG$sig: the judge and its child are gone" "" "$(judge_left)"
  eq "SIG$sig: the candidate ref is deleted" "" "$(cands)"; drop_cands
done
eq "signal: master untouched" "$S1" "$(tip)"
AUTOCODER_PUBLISH_JUDGE_CMD="trap '' TERM; $LONG_JUDGE" interrupt TERM sdeaf "" "$TMP/pids"
eq "signal: a judge that ignores SIGTERM is killed" "143 prompt " "$GOT $(judge_left)"
eq "signal: its candidate ref is deleted" "" "$(cands)"; drop_cands
rm -f "$TMP/polled"
AUTOCODER_PUBLISH_JUDGE_INTERVAL=60 AUTOCODER_PUBLISH_JUDGE_CMD="echo '::autocoder::judge=PENDING::'; : > '$TMP/polled'" \
  interrupt TERM spoll "" "$TMP/polled"
eq "signal between polls: does not wait out the interval" "143 prompt" "$GOT"
eq "signal between polls: the candidate ref is deleted" "" "$(cands)"; drop_cands
# A remote that stalls must not hold the publisher: its caller may be SIGKILLed 5 s after the TERM.
REAL_GIT=$(command -v git); mkdir -p "$TMP/slow"
# Each stalled call records "<pid> <args>" first: a stub still alive after the publisher returned is
# a push that would land its ref later (#713).
cat > "$TMP/slow/git" <<STUB
#!/bin/bash
case "\$* " in *push*"\$SLOW_PUSH"*)
  [ -z "\$SLOW_DEAF" ] || trap '' TERM   # a push that ignores SIGTERM, as ssh can
  echo "\$\$ \$*" >> "$TMP/stalled"; : > "$TMP/pushing"; sleep 20 ;; esac
exec "$REAL_GIT" "\$@"
STUB
chmod +x "$TMP/slow/git"
stalled_left() {  # <pattern>: the stalled calls matching it that are still running
  local pid args
  while read -r pid args; do
    case "$args" in *"$1"*)  # a zombie is not running
      case "$(ps -o stat= -p "$pid" 2>/dev/null)" in ''|Z*) ;; *) echo "$pid" ;; esac ;;
    esac
  done < "$TMP/stalled"
}
slow() {  # <push to stall> <id> <ready file>
  rm -f "$TMP/pushing"; : > "$TMP/stalled"; T0=$SECONDS
  SLOW_PUSH="$1" PATH="$TMP/slow:$PATH" AUTOCODER_PUBLISH_JUDGE_CMD="$4" interrupt TERM "$2" "" "$3"
  [ $((SECONDS - T0)) -lt 8 ] && GOT="$GOT soon" || GOT="$GOT after $((SECONDS - T0))s"
}
unstall() {  # end what a slow case left stalled (the delete may carry on), so no later case sees it
  local pid
  for pid in $(stalled_left ""); do pkill -P "$pid" 2>/dev/null; kill "$pid" 2>/dev/null; done
}
slow ":refs/heads/cand/" cslow "$TMP/pushing" true
eq "signal during the candidate push: ends it at once" "143 prompt soon " "$GOT $(cands)"
eq "signal during the candidate push: the push is not left running" "" "$(stalled_left "$S2:refs/heads/cand/")"
unstall
slow ":refs/heads/master" mslow "$TMP/pushing" "echo '::autocoder::judge=PASS::'"
eq "signal during the integration push: ends it at once" "143 prompt soon $S1 " "$GOT $(tip) $(cands)"; drop_cands
eq "signal during the integration push: the push is not left running" "" "$(stalled_left "$S2:refs/heads/master")"
unstall
SLOW_DEAF=1 slow ":refs/heads/cand/" cdeaf "$TMP/pushing" true
eq "signal during a push that ignores SIGTERM: ends it at once" "143 prompt soon " "$GOT $(cands)"
eq "signal during a push that ignores SIGTERM: the push is killed" "" "$(stalled_left "$S2:refs/heads/cand/")"
unstall; drop_cands
slow " :refs/heads/cand/" dslow "$TMP/pids" "$LONG_JUDGE"
eq "signal while the delete stalls: the caller is not held up" "143 prompt soon " "$GOT $(judge_left)"; unstall; drop_cands
# A judge that is still starting can lose the first TERM; left alone it would run on, or hang on the
# output pipe, holding the publisher's lease. Here cd, which runs just before the judge, drops it.
AUTOCODER_PUBLISH_JUDGE_CMD=true interrupt TERM sstart \
  "cd() { trap 'trap - TERM' TERM; echo \$BASHPID > '$TMP/pids'; while :; do sleep 0.2; done; }" "$TMP/pids"
eq "signal while the judge is starting: it is ended even if it dropped the first TERM" "143 prompt " "$GOT $(judge_left)"; drop_cands
# The same lost TERM when the trap runs after the wait loop's check, just before wait starts:
# nothing else would end the job, so the trap itself resends the TERM until the job is gone.
cat > "$TMP/gap.sh" <<'SH'
source "$1"
gap() {
  local _cand_sig="" _cand_pid="" _cand_reader="" _cand_traps="" t0=$SECONDS
  ( trap 'trap - TERM' TERM; for i in $(seq 100); do sleep 0.1; done ) & _cand_pid=$!
  sleep 0.2                  # the job has its TERM-dropping trap by now
  _cand_on_signal TERM       # the trap, run in the gap before the wait
  wait "$_cand_pid"; echo "$? $((SECONDS - t0 < 4))"
}
gap
SH
eq "signal just before the wait: the trap resends the dropped TERM" "143 1" "$(bash "$TMP/gap.sh" "$S/candidate-publish-fns.sh")"
# A stop request that arrives while the verdict is being read: nothing is pushed any more.
cat > "$TMP/late.sh" <<'SH'
source "$1"; trap 'echo stopped >/dev/null' TERM
tr() { kill -TERM $$; command tr "$@"; }   # candidate_publish reads the judge's output with tr
AUTOCODER_PUBLISH_JUDGE_CMD="echo '::autocoder::judge=PASS::'" candidate_publish "$2" origin "$3" master clate 2>/dev/null; echo "$?"
SH
eq "signal after the verdict, before the push: nothing lands" "30 $S1 " "$(bash "$TMP/late.sh" "$S/candidate-publish-fns.sh" "$W" "$S2") $(tip) $(cands)"; drop_cands
git --git-dir "$ORIGIN" update-ref refs/heads/master "$S1"

# The caller's own handling still decides what the signal does.
AUTOCODER_PUBLISH_JUDGE_CMD="$LONG_JUDGE" interrupt TERM strap "trap 'echo ran >> \"$TMP/caller\"' TERM" "$TMP/pids"
eq "caller's trap: runs once, and the caller carries on" "0 prompt ran" "$GOT $(cat "$TMP/caller" 2>/dev/null)"
grep -q '^returned 30 .*SIGTERM' "$TMP/returned" 2>/dev/null && ok "caller's trap: rc 30, and the reason names the signal" \
  || bad "caller's trap: $(cat "$TMP/returned" 2>&1)"
eq "caller's trap: judge gone, ref deleted" "" "$(judge_left)$(cands)"; drop_cands
AUTOCODER_PUBLISH_JUDGE_CMD=": > '$TMP/pids'; sleep 2; echo '::autocoder::judge=FAIL::'" interrupt HUP signore "trap '' HUP" "$TMP/pids"
grep -q '^returned 20 ' "$TMP/returned" 2>/dev/null && ok "a signal the caller ignores stays ignored" || bad "ignored HUP: $GOT $(cat "$TMP/returned" 2>&1)"
drop_cands
judge_plan 20 FAIL
TRAPS=$(trap 'echo "it'\''s mine"' TERM; trap '' HUP; trap - INT
  trap -p INT TERM HUP > "$TMP/t1"; candidate_publish "$W" origin "$S2" master c20 2>/dev/null
  trap -p INT TERM HUP > "$TMP/t2"; cmp "$TMP/t1" "$TMP/t2" 2>&1 && echo same)
eq "the caller's traps are as they were afterwards" same "$TRAPS"
# A verdict from a process that outlives the judge's shell still counts (fail closed).
AUTOCODER_PUBLISH_JUDGE_CMD="(sleep 1; echo '::autocoder::judge=FAIL::') & echo '::autocoder::judge=PASS::'" \
  candidate_publish "$W" origin "$S2" master c21 2>/dev/null; RC=$?
eq "a late FAIL line still wins" "20 $S1" "$RC $(tip)"

# Output that was cut short (a full disk) may have lost a FAIL line: an error, never a pass.
(cat() { head -1; return 1; }
  AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=1 AUTOCODER_PUBLISH_JUDGE_CMD="printf '::autocoder::judge=PASS::\n::autocoder::judge=FAIL::\n'" \
    candidate_publish "$W" origin "$S2" master c22 2>/dev/null); RC=$?
eq "truncated judge output is an error, not a PASS" "30 $S1" "$RC $(tip)"
(set -m; AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=1 AUTOCODER_PUBLISH_JUDGE_CMD="echo '::autocoder::judge=PASS::'; exit 1" \
  candidate_publish "$W" origin "$S2" master c23 2>/dev/null; echo "$? $-" > "$TMP/monitor"); RC=$(cat "$TMP/monitor")
case "$RC" in "30 "*m*) ok "job control on: a failing judge is still an error, and job control stays on" ;; *) bad "job control: $RC" ;; esac
eq "job control on: master untouched" "$S1" "$(tip)"
RC=$(set -eo pipefail; trap - INT QUIT TERM HUP; judge_plan 24 PASS; candidate_publish "$W" origin "$S1" master c24 2>/dev/null; echo "rc $?")
eq "works under set -e and pipefail" "rc 0" "$RC"

# ── library: PASS, but the branch moved (never a force push) ─────────────────
S3=$(mk f3 three.txt "$S1"); S4=$(mk f4 four.txt "$S1")
git --git-dir "$ORIGIN" update-ref refs/heads/master "$S3"
judge_plan 6 PASS
candidate_publish "$W" origin "$S4" master c6 2>/dev/null; RC=$?
eq "moved: PASS on a commit that no longer fast-forwards is rc 10" 10 "$RC"
eq "moved: master is not forced" "$S3" "$(tip)"
eq "moved: the candidate ref is deleted" "" "$(cands)"

# ── publisher.sh ──────────────────────────────────────────────────────────────
pub() { bash "$S/publisher.sh" "$@" --repo "$W" --branch master 2>"$TMP/err"; }
S5=$(mk f5 five.txt "$S3"); judge_plan 7 FAIL
OUT=$(pub publish --sha "$S5" --issues 51); RC=$?
eq "publisher FAIL: rc 7" 7 "$RC"
eq "publisher FAIL: master untouched" "$S3" "$(tip)"
grep -q '^judge-failed: unit-tests lint$' <<<"$OUT" && ok "publisher FAIL: names what failed" || bad "publisher FAIL out: $OUT"
grep -q 'basis=fail .*cause=defect' <<<"$OUT" && ok "publisher FAIL: result line says fail/defect" || bad "publisher FAIL result: $OUT"
grep -q '"issue":51,"event":"returned".*"cause":"defect"' "$AUTOCODER_LANDING_TIMINGS" \
  && ok "publisher FAIL: the member is recorded as returned" || bad "timings: $(cat "$AUTOCODER_LANDING_TIMINGS")"
# A fast-lane document that rode in the judged tree is returned with it.
git -C "$W" checkout -q -B d1 "$S3"; mkdir -p "$W/docs"; echo note > "$W/docs/note.md"
git -C "$W" add -A; git -C "$W" commit -q -m doc; git -C "$W" push -q -f origin d1; D1=$(git -C "$W" rev-parse HEAD)
mkdir -p "$AUTOCODER_PUBLISH_STATE/fastlane"; ENTRY="$AUTOCODER_PUBLISH_STATE/fastlane/1-77-doc.entry"
printf 'issue=77\nsha=%s\nbranch=master\nstatus=pending\nenqueued_at=1\n' "$D1" > "$ENTRY"
judge_plan 15 FAIL
pub publish --sha "$S5" --issues 55 >/dev/null; RC=$?
eq "publisher FAIL: rc 7 with a fast-lane entry aboard" 7 "$RC"
eq "publisher FAIL: the entry is failed, not left to fail every later publish" "failed" "$(sed -n 's/^status=//p' "$ENTRY")"
grep -q '^reason=judge FAIL.*unit-tests lint' "$ENTRY" && ok "publisher FAIL: the entry carries the judge's names" || bad "entry: $(cat "$ENTRY")"
printf 'issue=78\nsha=%s\nbranch=master\nstatus=pending\nenqueued_at=1\n' "$D1" > "$ENTRY"
judge_plan 8 ERR
OUT=$(AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=1 pub publish --sha "$S5" --issues 52); RC=$?
eq "publisher unjudged: a fast-lane entry stays queued" "pending" "$(sed -n 's/^status=//p' "$ENTRY")"
rm -f "$ENTRY"
eq "publisher unjudged: rc 8" 8 "$RC"
grep -q 'basis=unjudged .*cause=infra' <<<"$OUT" && ok "publisher unjudged: infrastructure, never a pass" || bad "publisher unjudged: $OUT"
judge_plan 9 PENDING PASS
OUT=$(pub publish --sha "$S5" --issues 53); RC=$?
eq "publisher PASS: rc 0" 0 "$RC"
eq "publisher PASS: master is the judged commit" "$S5" "$(tip)"
grep -q 'landed=1 .*basis=judged' <<<"$OUT" && ok "publisher PASS: basis=judged" || bad "publisher PASS: $OUT"
eq "publisher: no candidate ref left behind" "" "$(cands)"
S6=$(mk f6 six.txt "$S5")
OUT=$(AUTOCODER_PUBLISH_JUDGE_CMD="" pub publish --sha "$S6" --issues 54); RC=$?
eq "publisher off: lands directly with the judge unset" "0 $S6" "$RC $(tip)"
grep -q 'basis=tested' <<<"$OUT" && ok "publisher off: today's basis" || bad "publisher off: $OUT"

S7=$(mk f7 seven.txt "$S6"); rm -f "$TMP/pids"
GOT=$(AUTOCODER_PUBLISH_JUDGE_CMD="$LONG_JUDGE" python3 "$TMP/send-signal.py" TERM "$TMP/pids" \
  bash "$S/publisher.sh" publish --sha "$S7" --issues 56 --repo "$W" --branch master 2>/dev/null | tail -1)
eq "publisher SIGTERM: dies of it with the judge gone and the ref deleted" "143 prompt " "$GOT $(judge_left)$(cands)"
eq "publisher SIGTERM: its own cleanup still removes the scratch worktree" 1 "$(git -C "$W" worktree list | wc -l)"
drop_cands

# ── merge-to-integration.sh ──────────────────────────────────────────────────
export ISSUE_SOURCE=file AUTOCODER_SPOT_CHECK_RATE=0 AUTOCODER_MERGE_QUEUE=0
export AUTOCODER_TMP="$TMP/tmp"; mkdir -p "$AUTOCODER_TMP"
export AUTOCODER_GATE_CACHE_DIR="$TMP/gate-cache" AUTOCODER_MERGE_EVENTS="$TMP/events.jsonl"
mkdir -p "$TMP/bin"
cat > "$TMP/bin/python3" <<STUB
#!/bin/bash
case "\$1" in *api-push.py) echo "API FALLBACK CALLED" >> "$TMP/api.log"; exit 1 ;; esac
exec $(command -v python3) "\$@"
STUB
chmod +x "$TMP/bin/python3"
mti() {  # <issue> <branch>
  (cd "$W" && PATH="$TMP/bin:$PATH" bash "$S/merge-to-integration.sh" \
    --feature "$2" --issue "$1" --integration master --test-cmd true 2>&1)
}
BEFORE=$(tip); M1=$(mk feature/issue-59701 m1.txt "$BEFORE"); judge_plan 10 FAIL
OUT=$(mti 59701 feature/issue-59701); RC=$?
eq "merge FAIL: exit 2 (returned to the worker)" 2 "$RC"
eq "merge FAIL: master untouched" "$BEFORE" "$(tip)"
grep -q "judge ruled FAIL (unit-tests lint)" <<<"$OUT" && ok "merge FAIL: names what failed" || bad "merge FAIL out: $(tail -8 <<<"$OUT")"
[ ! -s "$TMP/api.log" ] && ok "merge FAIL: the API fallback is never used" || bad "API fallback ran"
eq "merge FAIL: no candidate ref left behind" "" "$(cands)"
judge_plan 11 ERR
OUT=$(AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS=1 mti 59701 feature/issue-59701); RC=$?
eq "merge unjudged: exit 3 (infrastructure)" 3 "$RC"
eq "merge unjudged: master untouched" "$BEFORE" "$(tip)"
[ ! -s "$TMP/api.log" ] && ok "merge unjudged: the API fallback is never used" || bad "API fallback ran"
judge_plan 12 PENDING PASS
OUT=$(mti 59701 feature/issue-59701); RC=$?
eq "merge PASS: exit 0" 0 "$RC"
eq "merge PASS: master carries the work" "feature/issue-59701" "$(git --git-dir "$ORIGIN" show master:m1.txt)"
eq "merge PASS: the judge ruled on the commit that landed" "$(tip)" "$(awk '{print $2}' "$JUDGE_STATE.seen" | tail -1)"
eq "merge PASS: no candidate ref left behind" "" "$(cands)"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
