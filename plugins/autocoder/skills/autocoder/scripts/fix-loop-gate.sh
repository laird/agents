#!/usr/bin/env bash
#
# fix-loop-gate.sh — pure-script pre-LLM gate for the fix-loop cron tick.
#
# Decides whether there is autonomous work to do, and if so, atomically
# claims one issue via `issue_claim`. Candidates are tried by tier (#484: hotfix
# or P0, then security or dependencies, then the rest), then in priority order
# (priority bugs, then enhancements); the first successful claim wins. Exits
# 0 + writes a work plan (path: `work-plan.sh path`, private to the worktree)
# when work was claimed. Exits 1 (silently) when the queue is empty or every
# candidate's claim failed — caller skips the LLM invocation entirely.
#
# Work-plan JSON shape:
#   {"phase":"triage", "issues":[1,2,3]}        # unprioritized exist
#   {"phase":"fix",    "issue":42, "priority":"P0"}  # ready priority bug
#   {"phase":"enhance","issue":17}              # approved enhancement
#   {"phase":"regression"}                      # queue empty, run tests
#   {"phase":"fix","issue":42,"priority":"P1","resume":true,"in_flight":false}
#                                               # this worktree's own claim (#182);
#                                               # in_flight: this very session is
#                                               # still working it (#130)
#
# Exit codes:
#   0   work claimed (work-plan written)
#   1   no work available (idle tick — caller should not invoke Claude)
#   2   configuration error (e.g. missing issue source)
#
# Abandoned claims (#203): a `working` issue is also a candidate, ranked after
# fresh issues of the same priority. It is taken over only when every claim on
# it is abandoned (see claim-takeover-fns.sh); live claims are always respected.
#
# Overlapping areas (#227): with `.autocoder.json` `claims.avoid_overlap` set to
# `prefer` or `strict`, a candidate whose declared areas overlap an in-flight
# `working` issue's is tried last, or not at all (touches-fns.sh).
#
# Race safety:
#   File backend: atomic claim via `issue_claim` (rename open/NNN.md →
#                 working/NNN.md). Loser of the rename race gets exit 1;
#                 we then try the next candidate, so N workers ticking
#                 together claim N different issues instead of N-1 idling.
#   GitHub, Jira, ADO: `issue_claim` is a label-add that always succeeds,
#                 so every racer "wins" it. The gate settles the race itself,
#                 before any Claude session starts: after the label-add it
#                 posts `🔒 claim <worker-id> <epoch-ms> [start=<s>] wt=<path>`
#                 (claim-owner.sh, #202), reads the comments
#                 back, and keeps the issue only when the earliest live claim
#                 (smallest epoch-ms, worker-id breaking ties) is its own.
#                 Every reader sorts the same comments the same way, so one
#                 racer keeps the issue. Claims older than
#                 AUTOCODER_CLAIM_WINDOW_S are settled races and are ignored.
#                 A loser moves to the next candidate WITHOUT `issue_release`:
#                 the label is shared, and removing it would strip the
#                 winner's lock. The marker deliberately differs from
#                 /autocoder:fix's `[autocoder-claim]`, which aborts when it
#                 counts more than one; that detector still runs downstream.
#                 If the comment or the read-back fails, the gate keeps the
#                 claim, as it did before the read-back existed.
#
# Failure after claiming (#204): an EXIT trap releases a claim the gate took but
# never handed off (an error or a signal), with a 🔓 comment, and only when this
# worker's claim is the live one. See release_pending_claim.
#
# Environment:
#   AUTOCODER_WORK_JSON        work-plan path (default: this worktree's git dir,
#                              autocoder-work.json; see work-plan.sh, #574). Every
#                              plan carries "worktree":"<path>", and readers refuse
#                              a plan written for another worktree.
#   AUTOCODER_CLAIM_MAX_TRIES  claim attempts per tick before giving up
#                              (default 10), so a backend whose claims all fail
#                              does not scan hundreds of issues per tick.
#   AUTOCODER_WORKER_ID        worker id in claim comments (default
#                              <hostname>-<owner pid>; see claim-owner.sh)
#   AUTOCODER_OWNER_PID        the long-lived process that owns this worker's
#                              claims, exported by claude-worker-loop.sh
#   AUTOCODER_CLAIM_WINDOW_S   age in seconds past which a claim comment no
#                              longer competes (default 120)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The plan is private to this worktree and names it; it is replaced atomically,
# so a reader never sees half of one (#574).
WORK_JSON="$(bash "${SCRIPT_DIR}/work-plan.sh" path)"
write_plan() { AUTOCODER_WORK_JSON="$WORK_JSON" bash "${SCRIPT_DIR}/work-plan.sh" write; }
MAX_TRIES="${AUTOCODER_CLAIM_MAX_TRIES:-10}"
CLAIM_WINDOW_S="${AUTOCODER_CLAIM_WINDOW_S:-120}"

# Source backend dispatch (defines issue_list, issue_update, ...)
# With no issue source configured, issue-config.sh exits 1 from inside this `source`,
# and 1 means "idle" to a caller, which would sleep forever on a misconfigured
# worktree. The trap makes it 2 (#667). Off the terminal it never prompts.
trap 'exit 2' EXIT
# shellcheck source=issue-fns.sh
source "${SCRIPT_DIR}/issue-fns.sh" </dev/null >/dev/null
trap - EXIT

# Heartbeat (#686): `claiming` while the gate picks, then `working` with the plan's issue on exit 0 and
# GATE_HB_STATE (default `idle`) on any other exit. A failed write is one warning, never a changed exit.
GATE_HB_STATE=""
gate_heartbeat() { :; }
if [ -f "${SCRIPT_DIR}/worker-heartbeat-lib.sh" ]; then
  # shellcheck source=worker-heartbeat-lib.sh
  source "${SCRIPT_DIR}/worker-heartbeat-lib.sh"
  gate_heartbeat() {
    local hb_issue=""
    if [ "$1" -eq 0 ]; then
      hb_issue=$(sed -n 's/.*"issue": *\([0-9][0-9]*\).*/\1/p' "$WORK_JSON" 2>/dev/null | head -n 1) || hb_issue=""
      heartbeat_write working "issue=$hb_issue"
    else
      heartbeat_write "${GATE_HB_STATE:-idle}" issue=
    fi
  }
  heartbeat_write claiming
fi
trap 'gate_heartbeat "$?"' EXIT

# The claim names the process that outlives it (the worker loop or the agent
# session), never this gate's own pid: the gate exits seconds after claiming,
# and a claim signed by a dead pid cannot be told apart from an orphan (#202).
# shellcheck source=claim-owner.sh
source "${SCRIPT_DIR}/claim-owner.sh"
# shellcheck source=git-net-fns.sh
source "${SCRIPT_DIR}/git-net-fns.sh"   # bounded origin calls: a stall must not hang the tick (#220, #625)
OWNER_PID="$(claim_owner_pid "$$")"
WORKER_ID="$(claim_owner_id "$OWNER_PID")"
OWNER_EXTRA="$(claim_owner_extra "$OWNER_PID")"

if [ -z "${ISSUE_SOURCE:-}" ]; then
  echo "fix-loop-gate: ISSUE_SOURCE not set" >&2
  exit 2
fi

# The branch policy (#612: the `branch` block of .autocoder.json) decides which
# branches are an issue's claim. An invalid block is a configuration error: exit
# 2 naming the key, never a fall back to the default names (#622).
# shellcheck source=branch-policy-fns.sh
source "${SCRIPT_DIR}/branch-policy-fns.sh"
# Only exit 2 is the resolver's verdict on the block; any other failure (python
# itself failing to run) is not a configuration error and is left to the steps
# that need python, which have their own handling.
BRANCH_POLICY_RC=0; branch_policy_check || BRANCH_POLICY_RC=$?
if [ "$BRANCH_POLICY_RC" -eq 2 ]; then
  echo "fix-loop-gate: the \`branch\` block in .autocoder.json is invalid (see above); fix it before the gate can claim work" >&2
  exit 2
elif [ "$BRANCH_POLICY_RC" -ne 0 ]; then
  echo "fix-loop-gate: could not run the branch-policy check (exit ${BRANCH_POLICY_RC}); carrying on" >&2
fi

# ── 0. Resume this worktree's own claim before claiming anything new (#182) ──
# A worker compacted, cleared or restarted mid-issue would otherwise claim fresh
# work and strand its own `working` issue. AUTOCODER_RESUME_OWN_CLAIM=0 disables.
# Sourced only when present: a partial script tree (#142) then loses resume rather
# than the whole gate dying under `set -e`.
worker_state_set() { :; }
if [ -f "${SCRIPT_DIR}/worker-state-fns.sh" ]; then
  # shellcheck source=worker-state-fns.sh
  source "${SCRIPT_DIR}/worker-state-fns.sh"
  if [ "${AUTOCODER_RESUME_OWN_CLAIM:-1}" = 1 ]; then
    RESUME_RC=0
    RESUME_PLAN="$(worker_resume_plan)" || RESUME_RC=$?
    # A merge job that bounced this worktree's issue back to `working` (#207) is
    # still ours, but the record above was cleared when the issue went to `merging`,
    # and its live branch keeps every other worker off it. Re-record it and resume
    # it through the same path (#208). Runs before the snapshot and classify(), which
    # drop issues with a live branch (#210). bounce-resume.sh fails toward "none".
    # Only when nothing is held: a record worker_resume_plan kept through a backend
    # hiccup (exit 1, file still present) must not be overwritten by a bounce.
    if [ "$RESUME_RC" -eq 1 ] && [ ! -f "$(worker_state_file 2>/dev/null || echo /nonexistent/x)" ] \
       && [ -f "${SCRIPT_DIR}/bounce-resume.sh" ] \
       && BOUNCED="$(bash "${SCRIPT_DIR}/bounce-resume.sh" find 2>/dev/null)"; then
      read -r BOUNCED_NUM BOUNCED_KIND <<< "$BOUNCED"
      echo "fix-loop-gate: #${BOUNCED_NUM} was bounced back to this worktree (${BOUNCED_KIND}); resuming it" >&2
      worker_state_set "$BOUNCED_NUM"
      RESUME_RC=0
      RESUME_PLAN="$(worker_resume_plan)" || RESUME_RC=$?
    fi
    # The time of the first failed read of the held issue, kept beside the record.
    UNREADABLE_STAMP="$(worker_state_file 2>/dev/null || echo /nonexistent/x).unreadable"
    case "$RESUME_RC" in
      0) rm -f "$UNREADABLE_STAMP"; printf '%s\n' "$RESUME_PLAN" | write_plan; exit 0 ;;
      2) rm -f "$UNREADABLE_STAMP"; exit 1 ;;   # holding an issue that cannot resume this tick: never claim over it
      1) # issue_get failed and the record was kept (#362). Falling through
         # would claim fresh work and overwrite it. A cleared record (the
         # claim has ended) is not this case: the file is gone, so claim.
         # The backends report "no such issue" and a tracker outage alike, so the
         # hold is bounded: a held issue that stays unreadable (deleted, moved, or
         # left from another issueSource) is dropped after
         # AUTOCODER_RESUME_UNREADABLE_MAX_S (default 1800 s), and the gate claims.
         if [ -f "$(worker_state_file 2>/dev/null || echo /nonexistent/x)" ]; then
           UNREADABLE_NOW=$(date +%s)
           UNREADABLE_SINCE=$(cat "$UNREADABLE_STAMP" 2>/dev/null || true)
           UNREADABLE_SINCE="${UNREADABLE_SINCE//[^0-9]/}"
           UNREADABLE_SINCE="${UNREADABLE_SINCE#"${UNREADABLE_SINCE%%[!0]*}"}"   # no leading zeros: $(( )) reads them as octal
           if [ -z "$UNREADABLE_SINCE" ]; then
             UNREADABLE_SINCE=$UNREADABLE_NOW
             echo "$UNREADABLE_SINCE" > "$UNREADABLE_STAMP" 2>/dev/null || true
           fi
           UNREADABLE_MAX="${AUTOCODER_RESUME_UNREADABLE_MAX_S:-1800}"
           UNREADABLE_MAX="${UNREADABLE_MAX//[^0-9]/}"
           if [ $(( UNREADABLE_NOW - UNREADABLE_SINCE )) -lt "${UNREADABLE_MAX:-1800}" ]; then
             echo "fix-loop-gate: resume read failed; holding the record and not claiming" >&2
             exit 1
           fi
           echo "fix-loop-gate: the held issue has been unreadable for $(( UNREADABLE_NOW - UNREADABLE_SINCE ))s; dropping the record and claiming" >&2
           worker_state_clear
         fi
         rm -f "$UNREADABLE_STAMP"
         ;;
    esac
  fi
fi

# ── 0a. A worker waiting to be compacted claims nothing new (#373) ─────────
# The session asked for /compact (compact-request.sh) and would only release a fresh
# claim again. After the resume step on purpose: an issue already held is the same
# context, so it carries on. AUTOCODER_NEXT_FIX_FILE runs every issue in a fresh
# process, so the request means nothing there.
if [ -z "${AUTOCODER_NEXT_FIX_FILE:-}" ] && [ -f "${SCRIPT_DIR}/compact-request.sh" ] \
   && PENDING="$(bash "${SCRIPT_DIR}/compact-request.sh" pending)"; then
  GATE_HB_STATE=compact_requested
  echo "fix-loop-gate: waiting for a requested compaction (${PENDING#compact-request: }); not claiming" >&2
  exit 1
fi

# ── 0b. A manager's dispatch overrides this tick's own pick (dispatch-fns.sh) ──
# Workers run the fix loop by default; a manager steers one by writing a dispatch file
# for its worktree (dispatch-issue.sh) instead of typing into its pane, which would end
# the loop. A fresh file for THIS worktree is taken ahead of the priority pick, and ahead
# of triage (see dispatch_take below); fresh files for other worktrees keep their issues
# out of this tick's candidates, so the target's own tick finds them unclaimed. After the
# resume step on purpose: an issue this worktree already holds comes first, and the
# dispatch waits for the tick after it is done. A stale or unreadable own file is dropped.
DISPATCHED_ELSEWHERE="[]"; D_ISSUE=""; D_BY=""; D_NOTE=""; DISPATCH_DIR=""; DISPATCH_OWN=""
if [ -f "${SCRIPT_DIR}/dispatch-fns.sh" ]; then
  # shellcheck source=dispatch-fns.sh
  source "${SCRIPT_DIR}/dispatch-fns.sh"
  DISPATCH_MAIN="$(dispatch_main_worktree)"; DISPATCH_OWN="$(dispatch_own_name 2>/dev/null || true)"
  if [ -n "$DISPATCH_MAIN" ] && [ -n "$DISPATCH_OWN" ] && DISPATCH_DIR="$(dispatch_dir "$DISPATCH_MAIN")" && [ -d "$DISPATCH_DIR" ]; then
    DISPATCHED_ELSEWHERE="$(dispatch_others_json "$DISPATCH_DIR" "$DISPATCH_OWN")"
    if [ -f "$DISPATCH_DIR/$DISPATCH_OWN" ]; then
      if DISPATCH_ROW="$(dispatch_read "$DISPATCH_DIR/$DISPATCH_OWN")"; then
        IFS=$'\t' read -r D_ISSUE _ D_BY D_NOTE <<< "$DISPATCH_ROW"
      else
        echo "fix-loop-gate: the dispatch for this worktree ($DISPATCH_DIR/$DISPATCH_OWN) is stale or unreadable; dropping it" >&2
        dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
      fi
    fi
  fi
fi

# ── 1. Snapshot all open issues ──────────────────────────────────────────
GATE_START_MS="$(python3 -I -c 'import time; print(int(time.time() * 1000))')"
ALL_JSON="$(mktemp)"; WORKING_JSON=""
# A claim taken below and not yet handed off (#204): see release_pending_claim.
PENDING_CLAIM=""; PENDING_FRESH=1; PENDING_EXCLUDE=""
on_exit() {
  local rc=$?
  set +e
  trap '' HUP INT TERM   # a second signal must not cut the release short
  declare -F release_pending_claim >/dev/null && release_pending_claim "$rc"
  rm -f "$ALL_JSON" ${WORKING_JSON:+"$WORKING_JSON"}
  gate_heartbeat "$rc"
  exit "$rc"
}
trap on_exit EXIT
# A signal must still run the EXIT trap, so a killed gate releases its claim too.
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
issue_list --state open --limit 500 > "$ALL_JSON"

# ── 1b. Issues with a live remote branch are someone's work in flight ────
# /fix treats a pushed branch for the issue (feature/issue-N, or the name the
# branch policy gives it, #612) as the strongest lock, because it
# survives a dropped or not-yet-propagated `working` label. This gate used to
# filter on labels alone, so an issue its owner was actively resuming (#140) or
# working (#153) was claimed by a second worker (#210). One ls-remote per tick;
# fails open to [] when origin is unreachable, as /fix does.
CLAIMED_BY_BRANCH="$(bash "${SCRIPT_DIR}/claimed-issue-numbers.sh" origin 2>/dev/null || true)"
[ -n "$CLAIMED_BY_BRANCH" ] || CLAIMED_BY_BRANCH="[]"

# ── 1c. An issue carrying a train ready label is the train's (#405) ───────
# A worker posted READY and the merge train will land it; the issue stays open
# meanwhile. Without this the gate claimed it every tick and the claim was
# released seconds later. Only with a `train` section in the main worktree's
# `.autocoder.json`; its `readyLabels` default as in train_lib.py.
MAIN_WT="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" || MAIN_WT=""
TRAIN_READY_LABELS="$(jq -c 'if (.train | type) == "object"
  then [.train.readyLabels[]? | strings] | if length > 0 then . else ["ready-for-review"] end
  else [] end' "${MAIN_WT:-.}/.autocoder.json" 2>/dev/null)" || TRAIN_READY_LABELS="[]"
[ -n "$TRAIN_READY_LABELS" ] || TRAIN_READY_LABELS="[]"

# ── 1d. Another host's issues are not this host's to pick (#611) ─────────
# `.autocoder.json` `claims.foreignHostLabels` (main worktree): an issue carrying
# any of them is left for the host it is labelled for, here and in dispatch_take,
# and is not triaged here either: the host it is labelled for triages it.
FOREIGN_HOST_LABELS="$(bash "${SCRIPT_DIR}/foreign-host-labels.sh" "${MAIN_WT:-.}/.autocoder.json" 2>/dev/null)" || FOREIGN_HOST_LABELS="[]"
[ -n "$FOREIGN_HOST_LABELS" ] || FOREIGN_HOST_LABELS="[]"
# A consumer's own blocking labels (#706): `claims.extraBlockingLabels`, kept out
# of the pick and refused on a dispatch exactly like the built-in blocking labels.
EXTRA_BLOCKING_LABELS="$(bash "${SCRIPT_DIR}/extra-blocking-labels.sh" "${MAIN_WT:-.}/.autocoder.json" 2>/dev/null)" || EXTRA_BLOCKING_LABELS="[]"
[ -n "$EXTRA_BLOCKING_LABELS" ] || EXTRA_BLOCKING_LABELS="[]"

# ── 2. Classify in pure python (no LLM) ──────────────────────────────────
# Outputs one of:
#   TRIAGE <n> <n> <n>...       (single line)
#   IDLE                        (single line)
#   an ordered candidate list, one per line, best first:
#     FIX <issue_num> <priority>   (priority bugs, highest priority first)
#     ENHANCE <issue_num>          (then enhancements, highest priority first)
#   ranked by tier first (#484, claim_tiers.py): hotfix or P0, then security or
#   dependencies, then the rest; `.autocoder.json` `tiers` overrides the label sets.
#   Inside a tier the order above is unchanged.
classify() {
  # Note: heredoc IS python stdin; the issues JSON must come via env var
  # (heredoc overrides any `< file` redirect, so we use ALL_JSON_PATH).
  ALL_JSON_PATH="$ALL_JSON" CLAIMED_BY_BRANCH="$CLAIMED_BY_BRANCH" TRAIN_READY_LABELS="$TRAIN_READY_LABELS" DISPATCHED_ELSEWHERE="$DISPATCHED_ELSEWHERE" FOREIGN_HOST_LABELS="$FOREIGN_HOST_LABELS" EXTRA_BLOCKING_LABELS="$EXTRA_BLOCKING_LABELS" \
    CLAIM_TIERS_DIR="$SCRIPT_DIR" TIERS_CONFIG="${MAIN_WT:-.}/.autocoder.json" python3 -I - <<'PY'
import json, os, random, sys
sys.path.insert(0, os.environ["CLAIM_TIERS_DIR"])
try:
    from claim_tiers import load_tiers, tier_key
except Exception as e:  # never let a missing helper stop the gate claiming (#484)
    print(f"fix-loop-gate: claim tier order unavailable ({e}); using plain priority order",
          file=sys.stderr)
    load_tiers = lambda _path: []
    tier_key = lambda _labels, _tiers: (0, 0)

with open(os.environ["ALL_JSON_PATH"]) as f:
    issues = json.load(f)
try:
    claimed_by_branch = set(json.loads(os.environ.get("CLAIMED_BY_BRANCH") or "[]"))
except ValueError:
    claimed_by_branch = set()
try:
    # Issues a fresh dispatch file names for ANOTHER worktree (dispatch-fns.sh): that
    # worker's next tick takes them; this tick keeps off, whatever their priority.
    dispatched_elsewhere = set(json.loads(os.environ.get("DISPATCHED_ELSEWHERE") or "[]"))
except ValueError:
    dispatched_elsewhere = set()
train_ready = set(json.loads(os.environ["TRAIN_READY_LABELS"]))
# Labels marking an issue as another host's (#611): never a candidate here.
foreign_host = set(json.loads(os.environ.get("FOREIGN_HOST_LABELS") or "[]"))
tiers = load_tiers(os.environ["TIERS_CONFIG"])

PRIORITY_LABELS = ("P0", "P1", "P2", "P3")
BLOCKING = {
    "needs-approval", "needs-design", "needs-clarification",
    "too-complex", "blocked-external", "future", "decomposed", "blocked", "awaiting-integration",
    "merging",
} | set(json.loads(os.environ.get("EXTRA_BLOCKING_LABELS") or "[]"))   # #706
WORKING = "working"
PROPOSAL = "proposal"
ENHANCEMENT = "enhancement"

def labels(issue):
    return {l["name"] for l in issue.get("labels", [])}

unprioritized = []
# (tier, tier_sub, is_enhancement, priority_index, rank, tiebreak, kind, number);
# rank 0 = fresh. One list: a tier-2 enhancement goes before a tier-3 bug (#484).
candidates = []
ready_for_train = 0

for issue in issues:
    ls = labels(issue)
    if ls & BLOCKING:
        continue
    if ls & foreign_host:
        continue
    if issue["number"] in dispatched_elsewhere:
        continue
    if WORKING in ls:
        # Someone holds it. A candidate only for taking over an abandoned
        # claim (#203); the shell checks its claims before touching it.
        if (ls & set(PRIORITY_LABELS)) and PROPOSAL not in ls \
                and issue["number"] not in claimed_by_branch:
            p_idx = next(i for i, p in enumerate(PRIORITY_LABELS) if p in ls)
            kind = "enhance" if ENHANCEMENT in ls else "fix"
            # Shuffled within a priority (random tiebreak), so the per-tick
            # check cap cannot starve the same abandoned issue forever.
            candidates.append(tier_key(ls, tiers) + (
                int(kind == "enhance"), p_idx, 1, random.random(), "TAKEOVER", issue["number"]))
        continue

    # After the takeover branch, so a `working` issue keeps today's takeover rule.
    if ls & train_ready:
        ready_for_train += 1
        continue

    has_priority = bool(ls & set(PRIORITY_LABELS))

    if not has_priority:
        # Anything without a priority label is unprioritized work to triage,
        # *unless* it's a proposal (those wait for human approval).
        if PROPOSAL not in ls:
            unprioritized.append(issue["number"])
        continue

    # A live feature/issue-N branch means another worker owns it; triage
    # above is metadata only, but fix/enhance work must not be claimed twice.
    if issue["number"] in claimed_by_branch:
        continue

    # Priority issue: pick its priority index
    p_idx = next(i for i, p in enumerate(PRIORITY_LABELS) if p in ls)

    if PROPOSAL in ls:
        continue  # awaiting human approval

    if ENHANCEMENT in ls:
        candidates.append(tier_key(ls, tiers) + (1, p_idx, 0, 0.0, "ENHANCE", issue["number"]))
    else:
        candidates.append(tier_key(ls, tiers) + (0, p_idx, 0, float(issue["number"]), "FIX", issue["number"]))

if ready_for_train:
    print(f"fix-loop-gate: ready (train): {ready_for_train}", file=sys.stderr)

# Triage takes precedence over fix work
if unprioritized:
    print("TRIAGE " + " ".join(str(n) for n in unprioritized))
    sys.exit(0)

if not candidates:
    print("IDLE")
    sys.exit(0)

# By tier, then bugs before enhancements, then priority; a fresh issue goes
# before a takeover at the same priority.
candidates.sort(key=lambda c: c[:6])
for _, _, is_enh, p_idx, _, _, kind, num in candidates:
    if kind == "TAKEOVER":
        print(f"TAKEOVER {num} {PRIORITY_LABELS[p_idx]} {'enhance' if is_enh else 'fix'}")
    elif is_enh:
        print(f"ENHANCE {num}")
    else:
        print(f"FIX {num} {PRIORITY_LABELS[p_idx]}")
PY
}

CLASSIFICATION="$(classify)"
read -r PHASE REST <<< "$CLASSIFICATION"

case "$PHASE" in
  IDLE)
    # Truly nothing actionable. Do not spawn Claude. A dispatch for this worktree is
    # still taken below (its issue may be `working` elsewhere in the list's terms: a
    # hand-over of this worktree's own held claim).
    [ -n "$D_ISSUE" ] || exit 1
    CLASSIFICATION=""
    ;;

  TRIAGE)
    # Unprioritized issues exist. Write the list; dispatcher will use
    # Haiku to assign P0–P3. (No atomic claim needed: triage is pure
    # metadata, not work execution.) A dispatch for this worktree comes first:
    # triage is every worker's job and the next tick's; the dispatch is this one's.
    if [ -z "$D_ISSUE" ]; then
      issues_json="[$(echo "$REST" | tr ' ' ',')]"
      printf '{"phase":"triage","issues":%s}\n' "$issues_json" | write_plan
      exit 0
    fi
    CLASSIFICATION=""
    ;;
esac

# ── 2b. Keep off areas another worker is editing (#227) ──────────────────
# `.autocoder.json` `claims.avoid_overlap`: `prefer` tries candidates whose
# declared areas (`Touches:` / Files Affected, see touches-fns.sh) overlap an
# in-flight `working` issue's only after the rest; `strict` skips them; `off`
# (the default) changes nothing and makes no backend call. The config is the main
# worktree's, as for issueSource (issue-config.sh). Runs after the resume step
# and on the branch-filtered list. Fails open: if the in-flight issues cannot be
# listed, candidates keep their order. Hot files (#228) are skipped as described
# in touches-fns.sh.
if [ -f "${SCRIPT_DIR}/touches-fns.sh" ]; then
  # shellcheck source=touches-fns.sh
  source "${SCRIPT_DIR}/touches-fns.sh"
  OVERLAP_MODE="$(touches_mode "${MAIN_WT:-.}/.autocoder.json")"
  if [ "$OVERLAP_MODE" != off ] && [ -n "$CLASSIFICATION" ]; then
    WORKING_JSON="$(mktemp)"
    # Hot files (#228): conflicted recently (merge-events.jsonl); at most one
    # in-flight claim may touch each, under prefer and strict alike.
    # shellcheck source=repo-id-fns.sh
    [ -f "${SCRIPT_DIR}/repo-id-fns.sh" ] && source "${SCRIPT_DIR}/repo-id-fns.sh"
    REPO_ID="$(autocoder_repo_id "$PWD" 2>/dev/null)" || REPO_ID=""
    HOT_FILES="$(touches_hot_files "${MAIN_WT:-.}/.autocoder.json" "$REPO_ID")" || HOT_FILES=""
    if issue_list --state working --limit 500 > "$WORKING_JSON" 2>/dev/null \
       && ORDERED="$(T_HOT="$HOT_FILES" touches_order "$OVERLAP_MODE" "$CLASSIFICATION" "$ALL_JSON" "$WORKING_JSON")"; then
      CLASSIFICATION="$ORDERED"
    else
      echo "fix-loop-gate: cannot check in-flight areas; claiming without claims.avoid_overlap" >&2
    fi
    # strict, or the hot-file rule, skipped every candidate: idle, nothing claimed.
    [ -n "$CLASSIFICATION" ] || exit 1
  fi
fi

# Exit 0 when this worker holds the earliest live claim comment on issue $1.
# The issue JSON goes in a file, not the environment. A long comment thread
# plus the ambient environment exceeds ARG_MAX, and the exec dies after the
# claim comment is already posted (#423). Exit 2: the check did not run.
_claim_json_file() {
  local f
  f=$(mktemp "${TMPDIR:-/tmp}/autocoder-claim-json.XXXXXX") || return 1
  printf '%s' "$1" > "$f" || { rm -f "$f"; return 1; }
  printf '%s\n' "$f"
}

claim_comment_wins() {
  local n="$1" now_ms issue_json json_file rc
  now_ms="$(python3 -I -c 'import time; print(int(time.time() * 1000))')"
  issue_comment "$n" --body "🔒 claim $WORKER_ID $now_ms $OWNER_EXTRA" 2>/dev/null || return 0
  CLAIM_MS="$now_ms"   # recorded with the claim, so a resume can prove it is still ours (#182)
  issue_json="$(issue_get "$n" 2>/dev/null)" || return 0
  # Part of the thread (#736): a rival's claim may be in the rest, so the race is not settled.
  if printf '%s' "$issue_json" | jq -e '.commentsIncomplete == true' >/dev/null 2>&1; then return 2; fi
  json_file=$(_claim_json_file "$issue_json") || return 2
  # A lost race exits 1. Under set -e that must not abort before the file is removed.
  rc=0
  ME="$WORKER_ID" NOW_MS="$now_ms" \
    WINDOW_MS="$((CLAIM_WINDOW_S * 1000))" EXCLUDE="${CLAIM_EXCLUDE:-}" \
    ISSUE_JSON_FILE="$json_file" python3 -I - <<'PY' && rc=0 || rc=$?
import json, os, re, sys

excluded = set()
for line in os.environ.get("EXCLUDE", "").splitlines():
    f = line.split()
    if len(f) >= 2 and f[0].isdigit():
        excluded.add((int(f[0]), f[1]))

try:
    with open(os.environ["ISSUE_JSON_FILE"]) as fh:
        comments = json.loads(fh.read()).get("comments") or []
except (OSError, ValueError):
    sys.exit(0)
now = int(os.environ["NOW_MS"])
oldest = now - int(os.environ["WINDOW_MS"])
claims = []
for c in comments:
    if (c.get("body") or "").lstrip().startswith("🔓"):
        claims = []
        continue
    m = re.match(r"\s*🔒 claim (\S+) (\d+)(?: start=\d+)?(?: wt=[^\n]*)?\s*$", c.get("body") or "")
    if m and int(m.group(2)) >= oldest and (int(m.group(2)), m.group(1)) not in excluded:
        claims.append((int(m.group(2)), m.group(1)))
sys.exit(0 if not claims or min(claims) == (now, os.environ["ME"]) else 1)
PY
  rm -f "$json_file"
  return "$rc"
}

# ── Release a claim the gate cannot hand off (#204) ─────────────────────
# Between claiming an issue and writing the work plan the gate can hit a backend
# error or be killed. Nothing would then work the issue, yet its `working` label
# and claim marker (which names the long-lived owner, not this gate) would keep
# every other worker off it. The EXIT trap releases such a claim, with a comment,
# but only when this worker's claim is the live one: on a best-effort backend the
# label is shared, and removing it after losing the race would strip the winner's
# lock. "Live" uses the rule claim_comment_wins settles races by: the earliest
# claim marker inside the window as of this gate's start, with claims being taken
# over excluded. With no marker at all, a fresh claim is still ours (we added the
# label); a takeover is not (the label was already there). If the issue cannot be
# read back, the claim is left for the takeover rules (#203).

# own_claim_is_live <issue-json> → exit 0 when releasing cannot strip a winner.
own_claim_is_live() {
  local json_file rc
  json_file=$(_claim_json_file "$1") || return 1
  # A non-zero check must not abort under set -e before the file is removed.
  rc=0
  ME="$WORKER_ID" FRESH="$PENDING_FRESH" EXCLUDE="$PENDING_EXCLUDE" \
    ISSUE_JSON_FILE="$json_file" \
    OLDEST_MS="$((GATE_START_MS - CLAIM_WINDOW_S * 1000))" python3 -I - <<'PY' && rc=0 || rc=$?
import json, os, re, sys

excluded = set()
for line in os.environ.get("EXCLUDE", "").splitlines():
    f = line.split()
    if len(f) >= 2 and f[0].isdigit():
        excluded.add((int(f[0]), f[1]))
try:
    with open(os.environ["ISSUE_JSON_FILE"]) as fh:
        comments = json.loads(fh.read()).get("comments") or []
except (OSError, ValueError):
    sys.exit(1)
oldest = int(os.environ["OLDEST_MS"])
claims = []
for c in comments:
    # A release (🔓, #204 and /fix's explicit release) ends every claim before it.
    if (c.get("body") or "").lstrip().startswith("🔓"):
        claims = []
        continue
    m = re.match(r"\s*🔒 claim (\S+) (\d+)(?: start=\d+)?(?: wt=[^\n]*)?\s*$", c.get("body") or "")
    if m and int(m.group(2)) >= oldest and (int(m.group(2)), m.group(1)) not in excluded:
        claims.append((int(m.group(2)), m.group(1)))
if not claims:
    sys.exit(0 if os.environ["FRESH"] == "1" else 1)
sys.exit(0 if min(claims)[1] == os.environ["ME"] else 1)
PY
  rm -f "$json_file"
  return "$rc"
}

# release_pending_claim <exit-status> — called from the EXIT trap.
release_pending_claim() {
  local n="$PENDING_CLAIM" rc="$1" json f held
  [ -n "$n" ] || return 0
  PENDING_CLAIM=""
  # The file backend's claim is an atomic rename: if it succeeded, the issue is ours.
  if [ "$ISSUE_SOURCE" != file ]; then
    if ! json="$(issue_get_thread "$n" 2>/dev/null)"; then
      echo "fix-loop-gate: cannot read #${n} back; leaving its claim for the takeover rules" >&2
      return 0
    fi
    own_claim_is_live "$json" || return 0
  fi
  echo "fix-loop-gate: exiting (status ${rc}) before handing off #${n}; releasing its claim" >&2
  # Label first, then the 🔓: a racer that reads the 🔓 and wins re-adds the label,
  # and that must come after our removal or the issue is handed off unlabelled.
  issue_release "$n" 2>/dev/null || issue_update "$n" --remove-label working 2>/dev/null || true
  issue_comment "$n" --body "🔓 **Releasing claim**

**Reason**: the fix-loop gate exited (status ${rc}) after claiming this issue and before handing it to a worker session.
**Worker**: \`${WORKER_ID}\`
**State left behind**: nothing; no work was started.

Releasing the \`working\` lock so another agent can pick this up." 2>/dev/null || true
  # worker_state_set may already have recorded the claim, and a record of a
  # released issue would make the next tick try to resume it.
  if declare -F worker_state_file >/dev/null && f="$(worker_state_file 2>/dev/null)" && [ -f "$f" ]; then
    read -r held _ < "$f" || true
    [ "$held" != "$n" ] || worker_state_clear
  fi
  return 0
}

# ── Take over an abandoned claim (#203) ──────────────────────────────────
# A `working` issue whose every claim is abandoned (claim-takeover-fns.sh: owner
# dead on this host, or no branch after the grace period) is taken over instead
# of being backed off from forever. The race between takers is settled exactly as
# on a fresh claim, with the abandoned claims excluded so they cannot win it.
# Only comment-based backends carry claim markers; the file backend is skipped.
TAKEOVER_MAX="${AUTOCODER_TAKEOVER_MAX_CHECKS:-5}"
takeover_checks=0
if [ -f "${SCRIPT_DIR}/claim-takeover-fns.sh" ]; then
  # shellcheck source=claim-takeover-fns.sh
  source "${SCRIPT_DIR}/claim-takeover-fns.sh"
fi
if [ -f "${SCRIPT_DIR}/landed-ready-fns.sh" ]; then
  # shellcheck source=landed-ready-fns.sh
  source "${SCRIPT_DIR}/landed-ready-fns.sh"
fi
# A person holding an issue (#615, the `assignment` policy in .autocoder.json): not
# claimed, not taken over, reported once per tick. No policy: nothing is read.
HH_ON=0
if [ -f "${SCRIPT_DIR}/human-hold.sh" ]; then
  # shellcheck source=human-hold.sh
  source "${SCRIPT_DIR}/human-hold.sh"
  if human_hold_configured 2>/dev/null; then
    HH_ON=1
    # Ask for the swarm's own login once: human_hold_act runs in a subshell, where its cache is lost.
    if [ -z "${AUTOCODER_BOT_LOGIN+x}" ]; then
      _hh_self_login
      [ -z "$_HH_SELF" ] || export AUTOCODER_BOT_LOGIN="$_HH_SELF"
    fi
  fi
fi
# held_by_human <issue> → exit 0 (and report it) when a person holds it.
held_by_human() {
  local line
  [ "$HH_ON" -eq 1 ] || return 1
  line="$(human_hold_act "$1")" || return 1
  echo "fix-loop-gate: ${line}" >&2
}

# take_over_abandoned <issue> → exit 0 when this worker now holds the issue.
take_over_abandoned() {
  local n="$1" json abandoned list
  [ "$ISSUE_SOURCE" != file ] || return 1
  declare -F claims_abandoned >/dev/null || return 1
  [ "$takeover_checks" -lt "$TAKEOVER_MAX" ] || return 1
  takeover_checks=$((takeover_checks + 1))
  json="$(issue_get_thread "$n" 2>/dev/null)" || return 1
  abandoned="$(claims_abandoned "$json" "$n")" || return 1
  # From here our claim marker may be on the issue: release it if the gate fails (#204).
  PENDING_CLAIM="$n"; PENDING_FRESH=0; PENDING_EXCLUDE="$abandoned"
  race_rc=0
  CLAIM_EXCLUDE="$abandoned" claim_comment_wins "$n" || race_rc=$?
  if [ "$race_rc" -eq 1 ]; then
    # A lost race moves on WITHOUT releasing: the label is the winner's now.
    PENDING_CLAIM=""
    return 1
  elif [ "$race_rc" -ne 0 ]; then
    echo "fix-loop-gate: claim race check on #${n} failed (status ${race_rc}); releasing the claim" >&2
    release_pending_claim "$race_rc"
    return 1
  fi
  issue_claim "$n" 2>/dev/null || true   # a released rival may have dropped the label (#204)
  list="$(printf '%s\n' "$abandoned" | sed -E 's/^[0-9]+ ([^ ]+) (.*)$/- `\1`: \2/')"
  issue_comment "$n" --body "♻️ **Taking over an abandoned claim**

This issue was \`working\`, but every claim on it was abandoned:
${list}

\`${WORKER_ID}\` has claimed it and will carry the work on." 2>/dev/null || true
  return 0
}

# ── Take this worktree's dispatch (#0b) ─────────────────────────────────
# dispatch_take <issue> <by> <note>: exits 0 with the work plan (`"dispatched": true`)
# when the issue is claimed or resumed; returns 1 otherwise, the file removed unless the
# tracker could not answer (then the next tick retries). A `working` issue is taken only
# as a RESUME of this worktree's own held claim: its branch exists for this worktree (a
# reboot, a re-prompt after /clear, a manager handing a worker its own issue back); one
# held on another worker's branch is dropped as someone else's. A fresh issue goes
# through the same claim and race rules as a priority pick.
dispatch_take() {
  local n="$1" by="$2" note="$3" json state ls phase prio plan rc session
  json="$(issue_get_thread "$n" 2>/dev/null)" || { echo "fix-loop-gate: dispatched #${n} cannot be read from the tracker; keeping the dispatch for the next tick" >&2; return 1; }
  state="$(printf '%s' "$json" | jq -r '(.state // "") | ascii_upcase' 2>/dev/null)"
  ls="$(printf '%s' "$json" | jq -r '[.labels[]?.name] | join(" ")' 2>/dev/null)"
  local blocked="" l
  for l in $ls; do case " needs-approval needs-design needs-clarification too-complex blocked-external future decomposed blocked awaiting-integration merging proposal " in *" $l "*) blocked="$l" ;; esac; done
  # A consumer's own blocking label (#706, claims.extraBlockingLabels): dropped the same way.
  local extra
  extra="$(printf '%s' "$json" | jq -r --argjson x "${EXTRA_BLOCKING_LABELS:-[]}" '[.labels[]?.name | select(IN($x[]))] | join(", ")' 2>/dev/null)" || extra=""
  [ -z "$extra" ] || blocked="$extra"
  # Another host's issue (#611): the dispatch is dropped by name, like a blocking label.
  local foreign
  foreign="$(printf '%s' "$json" | jq -r --argjson f "${FOREIGN_HOST_LABELS:-[]}" '[.labels[]?.name | select(IN($f[]))] | join(", ")' 2>/dev/null)" || foreign=""
  [ -z "$foreign" ] || blocked="$foreign (a label for another host, claims.foreignHostLabels)"
  if [ "$state" != OPEN ] || [ -n "$blocked" ]; then
    echo "fix-loop-gate: dispatched #${n} dropped: ${blocked:+carries $blocked}${blocked:-is $state, not open}" >&2
    dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
    return 1
  fi
  case " $ls " in
    *" working "*)
      # Branch evidence: a branch for #n, local or on origin, under the branch policy
      # or the older `issue-<N>` rule (issues_in_branches --claims, #622). An origin
      # that cannot be asked (down, or a git_net timeout) keeps the dispatch for the
      # next tick instead of dropping this worktree's own held claim as someone
      # else's (#627). A checkout with no origin remote has no branch there.
      local held=0 lr=0 refs=""
      if git for-each-ref --format='%(refname:short)' refs/heads 2>/dev/null \
           | issues_in_branches --claims 2>/dev/null | awk -v n="$n" '$1 == n {found=1} END {exit !found}'; then
        held=1
      elif git remote get-url origin >/dev/null 2>&1; then
        refs=$(git_net ls-remote --heads origin 2>/dev/null) || lr=$?
        if [ "$lr" -ne 0 ]; then
          echo "fix-loop-gate: dispatched #${n} is \`working\` and origin cannot be asked for its branch (status ${lr}); keeping the dispatch for the next tick" >&2
          return 1
        fi
        if printf '%s\n' "$refs" | sed 's#.*refs/heads/##' \
             | issues_in_branches --claims 2>/dev/null | awk -v n="$n" '$1 == n {found=1} END {exit !found}'; then
          held=1
        fi
      fi
      if [ "$held" -eq 1 ]; then
        worker_state_set "$n" "" "$(_worker_session_id)"
        plan="$(worker_resume_plan)"; rc=$?
        case "$rc" in
          0) echo "fix-loop-gate: resuming dispatched #${n} (by ${by}: ${note}), this worktree's own held claim" >&2
             dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
             printf '%s\n' "$plan" | sed 's/}$/,"dispatched":true}/' | write_plan
             exit 0 ;;
          2) echo "fix-loop-gate: dispatched #${n} is this worktree's held claim but the tree is dirty; keeping the dispatch for the next tick" >&2
             return 1 ;;
          *) echo "fix-loop-gate: dispatched #${n} is \`working\` but no longer this worktree's claim; dropping the dispatch" >&2
             dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
             return 1 ;;
        esac
      fi
      echo "fix-loop-gate: dispatched #${n} is \`working\` on a branch this worktree does not hold (someone else's claim); dropping the dispatch" >&2
      dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
      return 1 ;;
  esac
  if held_by_human "$n"; then
    echo "fix-loop-gate: dispatched #${n} dropped: a person holds it" >&2
    dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
    return 1
  fi
  CLAIM_MS=""
  issue_claim "$n" 2>/dev/null || { echo "fix-loop-gate: dispatched #${n} could not be claimed; dropping the dispatch" >&2; dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"; return 1; }
  PENDING_CLAIM="$n"; PENDING_FRESH=1; PENDING_EXCLUDE=""
  if [ "$ISSUE_SOURCE" != file ]; then
    race_rc=0
    claim_comment_wins "$n" || race_rc=$?
    if [ "$race_rc" -eq 1 ]; then
      PENDING_CLAIM=""
      echo "fix-loop-gate: dispatched #${n} lost its claim race; dropping the dispatch" >&2
      dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
      return 1
    elif [ "$race_rc" -ne 0 ]; then
      echo "fix-loop-gate: claim race check on #${n} failed (status ${race_rc}); releasing the claim" >&2
      release_pending_claim "$race_rc"
      dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
      return 1
    fi
    issue_claim "$n" 2>/dev/null || true
  fi
  session=""
  [ -z "${AUTOCODER_NEXT_FIX_FILE:-}" ] && session="${CLAUDE_CODE_SESSION_ID:-}"
  worker_state_set "$n" "$CLAIM_MS" "$session"
  case " $ls " in *" enhancement "*) phase=enhance ;; *) phase=fix ;; esac
  prio="$(printf '%s' "$json" | jq -r '[.labels[]?.name | select(test("^P[0-3]$"))] | sort | .[0] // "P2"' 2>/dev/null || echo P2)"
  if [ "$phase" = fix ]; then
    printf '{"phase":"fix","issue":%s,"priority":"%s","dispatched":true}\n' "$n" "$prio" | write_plan
  else
    printf '{"phase":"enhance","issue":%s,"dispatched":true}\n' "$n" | write_plan
  fi
  PENDING_CLAIM=""   # handed off: the work plan names it
  dispatch_remove "$DISPATCH_DIR" "$DISPATCH_OWN"
  echo "fix-loop-gate: taking dispatched #${n} (by ${by}: ${note}) ahead of the priority pick" >&2
  exit 0
}
if [ -n "$D_ISSUE" ]; then
  dispatch_take "$D_ISSUE" "$D_BY" "$D_NOTE" || true
  # A dropped dispatch on an otherwise idle or triage tick leaves no candidate to walk.
  [ -n "$CLASSIFICATION" ] || exit 1
fi

# Walk the candidates in order; a lost race means "try the next one".
tries=0
while read -r PHASE ISSUE_NUM PRIORITY KIND <&3; do
  case "$PHASE" in
    FIX|ENHANCE|TAKEOVER) ;;
    *)
      echo "fix-loop-gate: unexpected classification '$PHASE'" >&2
      exit 2
      ;;
  esac

  CLAIM_MS=""
  held_by_human "$ISSUE_NUM" && continue
  if [ "$PHASE" = TAKEOVER ]; then
    take_over_abandoned "$ISSUE_NUM" || continue
    if [ "$KIND" = enhance ]; then PHASE=ENHANCE; else PHASE=FIX; fi
  else
    [ "$tries" -lt "$MAX_TRIES" ] || break
    # A landed READY (#456): a hotfix lane landed its branch and the issue waits, open,
    # for green CI. Only a ready- or lane-labelled candidate is read (landed-ready-fns.sh).
    if declare -F landed_ready_reason >/dev/null \
       && LANDED_WHY="$(landed_ready_reason "$ISSUE_NUM" "$ALL_JSON")"; then
      echo "fix-loop-gate: #${ISSUE_NUM} skipped: ${LANDED_WHY}" >&2
      continue
    fi
    tries=$((tries + 1))
    issue_claim "$ISSUE_NUM" 2>/dev/null || continue
    # Ours until the work plan is written; the EXIT trap releases it if we fail first.
    PENDING_CLAIM="$ISSUE_NUM"; PENDING_FRESH=1; PENDING_EXCLUDE=""
    if [ "$ISSUE_SOURCE" != file ]; then
      # A lost race (1) moves on WITHOUT releasing: the label is the winner's now.
      # Any other status means the check did not run. Release, or the claim
      # comment just posted keeps the issue locked (#423).
      race_rc=0
      claim_comment_wins "$ISSUE_NUM" || race_rc=$?
      if [ "$race_rc" -eq 1 ]; then
        PENDING_CLAIM=""
        continue
      elif [ "$race_rc" -ne 0 ]; then
        echo "fix-loop-gate: claim race check on #${ISSUE_NUM} failed (status ${race_rc}); releasing the claim" >&2
        release_pending_claim "$race_rc"
        continue
      fi
      # An earlier claimer that failed and released (#204) may have removed the
      # shared label after our label-add: make sure the issue we won is labelled.
      issue_claim "$ISSUE_NUM" 2>/dev/null || true
    fi
  fi

  SESSION_ID=""
  [ -z "${AUTOCODER_NEXT_FIX_FILE:-}" ] && SESSION_ID="${CLAUDE_CODE_SESSION_ID:-}"
  worker_state_set "$ISSUE_NUM" "$CLAIM_MS" "$SESSION_ID"
  if [ "$PHASE" = "FIX" ]; then
    printf '{"phase":"fix","issue":%s,"priority":"%s"}\n' \
      "$ISSUE_NUM" "$PRIORITY" | write_plan
  else
    printf '{"phase":"enhance","issue":%s}\n' "$ISSUE_NUM" | write_plan
  fi
  PENDING_CLAIM=""   # handed off: the work plan names it
  exit 0
done 3<<< "$CLASSIFICATION"

# Every candidate tried lost its claim (or the backend errored). Re-run on
# the next tick.
exit 1
