#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_branch_readers.sh — the scripts that read an issue number back out of a
# branch name agree with the branch-naming policy (#623, sub-task of #612).
#
# With a custom `branch` block (a `pattern` plus an `accept` list), a branch cut by
# that pattern is recovered as its issue by worktree-issue.sh, quota-failover-lib.sh,
# ctl-core.sh (autocoder-ctl status), dispatch-issue.sh, bounce-resume.sh and the
# merge train's READY reader (train_lib.branch_owned). An invalid block stops each
# of them instead of reading every branch as "no issue". Private temp repo with its
# own .autocoder.json (issueSource: file), so nothing reaches the real tracker.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1: '$2' not in: $3"; fi; }

T=$(mktemp -d)
trap 'git -C "$T/proj" worktree prune 2>/dev/null; rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export TMPDIR="$T"
unset AUTOCODER_CONFIG AUTOCODER_AGENT ISSUE_BACKEND ISSUE_DIR
export ISSUE_SOURCE=file ISSUE_DIR_PATH="$T/issues"

mkdir -p "$ISSUE_DIR_PATH"/{open,working,blocked,closed}
add_issue() {
  printf -- '---\nnumber: %s\ntitle: Issue %s\npriority: P2\nlabels: [bug]\nstatus: open\n---\nBody.\n' "$1" "$1" \
    > "$ISSUE_DIR_PATH/open/$(printf %03d "$1").md"
}
for n in 1 2 3 5; do add_issue "$n"; done
fi_() { python3 "$SCRIPTS/issues-file.py" "$@" >/dev/null; }
fi_ claim 1; fi_ claim 3; fi_ claim 5

R="$T/proj"
git init -q "$R"
git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
git -C "$R" branch -M master
CUSTOM='"branch":{"pattern":"wip/T{issue}","enhancementPattern":"wip/T{issue}-e","accept":["^legacy/(?<issue>[0-9]+)$"]}'
config() { printf '{"issueSource":"file","issueDir":"%s"%s}\n' "$ISSUE_DIR_PATH" "${1:+,$1}" > "$R/.autocoder.json"; }
config "$CUSTOM"
# The worktrees carry no .autocoder.json of their own: they read the main worktree's.
git -C "$R" worktree add -q -b wip/T1 "$R-wt-1"       # the writer's pattern, claimed
git -C "$R" worktree add -q -b legacy/2 "$R-wt-2"     # matched by `accept`, open
git -C "$R" worktree add -q -b wip/T3-e "$R-wt-3"     # the enhancement pattern, claimed
git -C "$R" worktree add -q -b misc "$R-wt-4"         # names no issue
TAB=$'\t'

# ── worktree-issue.sh ──────────────────────────────────────────────────────
OUT=$(bash "$SCRIPTS/worktree-issue.sh" --project "$R" 2>&1); RC=$?
assert_eq "worktree-issue exits 0 with a custom block" "0" "$RC"
has "wip/T1 is #1 (writer pattern)"            "$R-wt-1${TAB}wip/T1${TAB}1${TAB}claimed" "$OUT"
has "legacy/2 is #2 (accept)"                  "$R-wt-2${TAB}legacy/2${TAB}2${TAB}open" "$OUT"
has "wip/T3-e is #3 (enhancement pattern)"     "$R-wt-3${TAB}wip/T3-e${TAB}3${TAB}claimed" "$OUT"
has "misc names no issue"                      "$R-wt-4${TAB}misc${TAB}-${TAB}none" "$OUT"
OUT=$(bash "$SCRIPTS/worktree-issue.sh" --project "$R" --orphan-claims 2>&1)
assert_eq "only #5 is an orphan: #1 and #3 are held on their custom branches" "5${TAB}-" "$OUT"

# ── quota-failover-lib.sh ──────────────────────────────────────────────────
q() { bash -c 'source "$1/quota-failover-lib.sh" && quota_issue_of_worktree "$2"' _ "$SCRIPTS" "$1"; }
assert_eq "quota: wip/T1 worktree is #1"   "1" "$(q "$R-wt-1")"
assert_eq "quota: legacy/2 worktree is #2" "2" "$(q "$R-wt-2")"
assert_eq "quota: wip/T3-e worktree is #3" "3" "$(q "$R-wt-3")"
assert_eq "quota: misc names nothing"      ""  "$(q "$R-wt-4")"

# ── autocoder-ctl status (ctl-core.sh) ─────────────────────────────────────
mkdir -p "$R/.autocoder/swarm"
jq -n --arg w1 "$R-wt-1" --arg w2 "$R-wt-2" --arg w4 "$R-wt-4" '{version: 1, session: "s1", mux: "tmux", workers: [
  {number: 1, worktree: $w1, tmuxTarget: null, state: "running"},
  {number: 2, worktree: $w2, tmuxTarget: null, state: "running"},
  {number: 4, worktree: $w4, tmuxTarget: null, state: "running"}]}' > "$R/.autocoder/swarm/s1.json"
printf '#!/bin/bash\nexit 2\n' > "$T/idle"; chmod +x "$T/idle"
ctl() { (cd "$R" && AUTOCODER_CTL_IDLE_CMD="$T/idle" bash "$SCRIPTS/autocoder-ctl.sh" status --json 2>/dev/null); }
OUT=$(ctl)
assert_eq "ctl status: worker issues are 1, 2, none" "1,2,null" \
  "$(jq -r '[.detail.workers[].issue | tostring] | join(",")' <<<"$OUT" 2>/dev/null)"

# ── dispatch-issue.sh ──────────────────────────────────────────────────────
# A `working` issue whose branch the target is on is the reboot path, not someone
# else's claim: the custom name must count as the issue's branch.
OUT=$(cd "$R" && bash "$SCRIPTS/dispatch-issue.sh" 1 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch: #1 to the worktree on wip/T1 is allowed" "0" "$RC"
OUT=$(cd "$R" && bash "$SCRIPTS/dispatch-issue.sh" 5 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch: working #5 to a worktree on #1's branch is refused" "1" "$RC"
has "dispatch: the refusal names the other claim" "someone else holds it" "$OUT"
bash "$SCRIPTS/dispatch-issue.sh" --clear "$R-wt-1" >/dev/null 2>&1 || (cd "$R" && bash "$SCRIPTS/dispatch-issue.sh" --clear "$R-wt-1" >/dev/null 2>&1)

# ── bounce-resume.sh ───────────────────────────────────────────────────────
# A bounce on #5, whose local branch is cut by the custom pattern, is found.
git -C "$R" branch -q wip/T5 master
(cd "$R" && bash -c 'source "$1/issue-fns.sh" && issue_comment 5 --body "<!-- autocoder-bounce kind=conflict worktree=$2 sha=abc sig=0123abcd -->"' _ "$SCRIPTS" "$R") >/dev/null 2>&1
OUT=$(cd "$R" && bash "$SCRIPTS/bounce-resume.sh" find "$R" 2>/dev/null); RC=$?
assert_eq "bounce-resume finds #5 on wip/T5" "5 conflict/0" "$OUT/$RC"
# A branch matched only by `accept` (no glob lists it) is found too.
add_issue 6; fi_ claim 6
git -C "$R" branch -q -D wip/T5
git -C "$R" branch -q legacy/6 master
(cd "$R" && bash -c 'source "$1/issue-fns.sh" && issue_comment 6 --body "<!-- autocoder-bounce kind=gate worktree=$2 sha=abc sig=0123abce -->"' _ "$SCRIPTS" "$R") >/dev/null 2>&1
OUT=$(cd "$R" && bash "$SCRIPTS/bounce-resume.sh" find "$R" 2>/dev/null); RC=$?
assert_eq "bounce-resume finds #6 on the accept-only legacy/6" "6 gate/0" "$OUT/$RC"

# ── the READY reader: train_lib.branch_owned / branch_names_issue ──────────
PYOUT=$(cd "$R" && python3 - "$SCRIPTS" "$R" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import train_lib as T
cfg = T.load_config(sys.argv[2])
own = lambda b, n: T.branch_owned(cfg, "READY", b, n)
print(own("wip/T12", 12), own("wip/T12-e", 12), own("legacy/12", 12), own("wip/T120", 12), own("wip/T12", 13))
PY
)
assert_eq "READY reader: custom names belong to their issue, not to 13 or 120" "True True True False False" "$PYOUT"

# ── no branch block: the default forms still resolve ───────────────────────
config ""
git -C "$R-wt-1" checkout -q -b feature/issue-1
git -C "$R-wt-2" checkout -q -b fix/2-login
git -C "$R-wt-3" checkout -q -b enhancement/issue-3-auto
assert_eq "defaults: quota reads feature/issue-1"          "1" "$(q "$R-wt-1")"
assert_eq "defaults: quota reads fix/2-login"              "2" "$(q "$R-wt-2")"
assert_eq "defaults: quota reads enhancement/issue-3-auto" "3" "$(q "$R-wt-3")"
git -C "$R-wt-4" checkout -q -b feature/issue-120
assert_eq "defaults: feature/issue-120 is not 12"          "120" "$(q "$R-wt-4")"

# ── an invalid block stops the readers ─────────────────────────────────────
config '"branch":{"pattern":"wip/no-number"}'
OUT=$(bash "$SCRIPTS/worktree-issue.sh" --project "$R" 2>&1); RC=$?
assert_eq "worktree-issue refuses an invalid block" "1" "$RC"
has "worktree-issue names the key" "branch.pattern" "$OUT"
q "$R-wt-1" >/dev/null 2>"$T/err"; RC=$?
assert_eq "quota: an invalid block returns 2" "2" "$RC"
OUT=$(ctl)
assert_eq "ctl status fails on an invalid block" "false" "$(jq -r .ok <<<"$OUT" 2>/dev/null)"
OUT=$(cd "$R" && bash "$SCRIPTS/dispatch-issue.sh" 1 --worktree "$R-wt-1" 2>&1); RC=$?
assert_eq "dispatch refuses an invalid block with exit 2" "2" "$RC"
OUT=$(cd "$R" && bash "$SCRIPTS/bounce-resume.sh" find "$R" 2>&1); RC=$?
assert_eq "bounce-resume exits 2 on an invalid block" "2" "$RC"
PYOUT=$(cd "$R" && python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import train_lib as T; T.load_config(sys.argv[2])' "$SCRIPTS" "$R" 2>&1); RC=$?
assert_eq "train_lib refuses to load an invalid block" "1" "$RC"
has "train_lib names the key" "branch.pattern" "$PYOUT"

echo ""
echo "Tests: $FAIL failed, $PASS passed, $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
