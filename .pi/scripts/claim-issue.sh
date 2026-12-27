#!/usr/bin/env bash
# claim-issue.sh — /fix's claim, selection and branch setup (#289, step 2 of #242).
#
# Picks the issue /fix works next, locks it, puts the worktree on its issue
# branch and posts the work-started comment. The branch name comes from
# `.autocoder.json` `branch.pattern` (default feature/issue-<N>; #621). This was
# inline bash in commands/fix.md; it moved here so the protocol stays short and
# the claim path can be tested.
#
# Usage:
#   claim-issue.sh --out FILE [--base integration|parent] [ISSUE_NUMBER]
#
#   ISSUE_NUMBER  work this issue ("/fix 350"); empty or absent = pick the
#                 highest-priority claimable issue.
#   --out FILE    where to write the hand-back variables (required).
#   --base        integration (default): branch from origin/$INTEGRATION_BRANCH.
#                 parent: pull the current branch from origin and branch from it
#                 (the Antigravity local-merge flow; sets PARENT_BRANCH).
#
# Environment in: INTEGRATION_BRANCH (falls back to origin/HEAD, then main),
#   AUTOCODER_IGNORE_DEPENDENCIES=1 to start an issue whose dependencies are open.
#   The issue backend comes from .autocoder.json via issue-fns.sh.
#
# Hand-back: FILE is a bash fragment of `NAME=value` lines quoted with
# printf %q, so titles and bodies with quotes or newlines survive. The caller
# runs `source FILE`. Written on every exit. Variables:
#   CLAIM_STATUS      claimed | idle | closed | refused | conflict
#   ISSUE_NUM ISSUE_TITLE ISSUE_BODY ISSUE_PRIORITY
#   RESUMING          true when this worktree resumed its own claim (#182)
#   FIX_BRANCH        the issue branch (feature/issue-<N> unless `branch.pattern` says otherwise)
#   INTEGRATION_BRANCH  the resolved integration branch
#   PARENT_BRANCH     the branch the work started from (--base parent only)
#
# Exit codes (and stdout messages) are the ones the inline block had:
#   0  claimed: on FIX_BRANCH, `working` held, start comment posted
#   0  idle: nothing claimable; prints IDLE_NO_WORK_AVAILABLE (CLAIM_STATUS=idle)
#   0  closed: the named issue is already closed; nothing written (CLAIM_STATUS=closed, #449)
#   1  refused or failed: not found, dependencies open, another agent's lock,
#      lost race, fetch/branch failure. Any claim this run took is released.
#   2  resumed claim whose rebase onto the integration branch conflicts: the
#      worktree is mid-rebase on FIX_BRANCH, `working` is kept; resolve and go on.

OUT=""
BASE_MODE="integration"
SPECIFIED_ISSUE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out|--base)
      [ $# -ge 2 ] || { echo "claim-issue.sh: $1 needs a value" >&2; exit 1; }
      if [ "$1" = --out ]; then OUT="$2"; else BASE_MODE="$2"; fi
      shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    -*) echo "claim-issue.sh: unknown option $1" >&2; exit 1 ;;
    *) SPECIFIED_ISSUE="$1"; shift ;;
  esac
done
if [ -z "$OUT" ]; then
  echo "claim-issue.sh: --out FILE is required" >&2
  exit 1
fi
case "$BASE_MODE" in integration|parent) ;; *)
  echo "claim-issue.sh: --base must be integration or parent" >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=issue-fns.sh
source "${SCRIPT_DIR}/issue-fns.sh"
# shellcheck source=landed-ready-fns.sh
[ -f "${SCRIPT_DIR}/landed-ready-fns.sh" ] && source "${SCRIPT_DIR}/landed-ready-fns.sh"
# shellcheck source=branch-policy-fns.sh
source "${SCRIPT_DIR}/branch-policy-fns.sh"
# shellcheck source=human-hold.sh
[ -f "${SCRIPT_DIR}/human-hold.sh" ] && source "${SCRIPT_DIR}/human-hold.sh"
# A person holding an issue (#615, the `assignment` policy): never claimed. No policy: nothing is read.
HH_ON=0
if declare -F human_hold_configured >/dev/null && human_hold_configured 2>/dev/null; then
  HH_ON=1
  # Ask for the swarm's own login once: human_hold_act runs in a subshell, where its cache is lost.
  if [ -z "${AUTOCODER_BOT_LOGIN+x}" ]; then
    _hh_self_login
    [ -n "$_HH_SELF" ] && export AUTOCODER_BOT_LOGIN="$_HH_SELF"
  fi
fi

CLAIM_STATUS="refused"
ISSUE_NUM="" ISSUE_TITLE="" ISSUE_BODY="" ISSUE_PRIORITY="" RESUMING=false FIX_BRANCH="" PARENT_BRANCH=""
WORK=$(mktemp -d "${TMPDIR:-/tmp}/claim-issue.XXXXXX") || { echo "claim-issue.sh: cannot create a temp dir" >&2; exit 1; }
write_handback() {
  local rc=$? v
  {
    for v in CLAIM_STATUS ISSUE_NUM ISSUE_TITLE ISSUE_BODY ISSUE_PRIORITY RESUMING FIX_BRANCH INTEGRATION_BRANCH PARENT_BRANCH; do
      printf '%s=%q\n' "$v" "${!v}"
    done
  } > "$OUT"
  rm -rf "$WORK"
  exit "$rc"
}
trap write_handback EXIT

# The branch-naming policy (#612, #621): `.autocoder.json` `branch`. An invalid block
# stops the claim before any write, naming the key; it never falls back to the defaults.
if ! branch_policy_check; then
  echo "❌ The \`branch\` block in .autocoder.json is invalid (the key is named above). Fix it before claiming work."
  exit 1
fi

# Race check for the GitHub backend (#309). Counts only the claim evidence after the
# last release or block, anchored on this run's own marker (claim-window.sh), so a
# start comment or marker left by an abandoned run cannot refuse the issue forever.
# Sets CLAIM_MARKER_COUNT and PRIOR_STARTED.
CLAIM_ID="claim-id=$$-$(date +%s%N)"
post_claim_marker() {
  issue_comment "$1" --body "🔒 [autocoder-claim] Starting fix for issue #${1} — lock established (${CLAIM_ID})" 2>/dev/null || true
}
# A refusal over a start comment from an earlier run, with no live rival marker, ends
# the claim window the way the gate's release does: label first, then the 🔓 (#402).
# Without the 🔓 that start comment counts in every later window, every later claimant
# refuses for the same reason, and the issue bounces between the gate and the worker.
release_stale_start() {
  issue_comment "$1" --body "🔓 **Releasing claim**

**Reason**: a work-started comment from an earlier run has no release after it, so this run cannot tell whether that work was abandoned; releasing so the next claim starts from a clean window.
**Worker**: \`${CLAIM_ID}\`
**State left behind**: nothing; no work was started by this run." 2>/dev/null || true
}
# The same ending for a thread that could not be read in full (#736): a start comment may be
# in the part that is missing, so the issue is given back rather than worked blind.
release_unread_thread() {
  issue_release "$1" 2>/dev/null || issue_update "$1" --remove-label "working" 2>/dev/null || true
  issue_comment "$1" --body "🔓 **Releasing claim**

**Reason**: the comments could not all be read, so this run cannot tell whether other work on this issue is under way.
**Worker**: \`${CLAIM_ID}\`
**State left behind**: nothing; no work was started by this run." 2>/dev/null || true
}
count_claim_window() {
  local counts
  counts=$(issue_get "$1" 2>/dev/null | "${SCRIPT_DIR}/claim-window.sh" --own "$CLAIM_ID")
  read -r CLAIM_MARKER_COUNT PRIOR_STARTED <<< "${counts:-0 0}"
}

if [ -n "$SPECIFIED_ISSUE" ]; then
  # Specific issue provided - fetch it directly
  echo "🎯 Targeting specific issue #$SPECIFIED_ISSUE"
  issue_get "$SPECIFIED_ISSUE" > "$WORK/top-issue.json" 2>/dev/null

  if [ $? -ne 0 ] || [ ! -s "$WORK/top-issue.json" ]; then
    echo "❌ Error: Issue #$SPECIFIED_ISSUE not found or not accessible"
    exit 1
  fi

  ISSUE_NUM=$(jq -r '.number' "$WORK/top-issue.json")
  ISSUE_TITLE=$(jq -r '.title' "$WORK/top-issue.json")
  ISSUE_BODY=$(jq -r '.body // ""' "$WORK/top-issue.json")

  # A closed issue is finished work, even when named explicitly (#449): a relaunched
  # `/fix N` after the merge job closed N must not put `working` back on it or post a
  # claim marker. Refuse before any write. Every backend reports state OPEN|CLOSED.
  ISSUE_STATE=$(jq -r '.state // "OPEN"' "$WORK/top-issue.json" | tr '[:lower:]' '[:upper:]')
  if [ "$ISSUE_STATE" != "OPEN" ]; then
    echo "ℹ️  Issue #$ISSUE_NUM is already closed (state: $ISSUE_STATE). Nothing to claim; not starting it."
    CLAIM_STATUS="closed"
    exit 0
  fi

  # Dependencies first: an issue whose "Depends on" / "Blocked by" issues (or
  # GitHub's native blocked-by) are still open is not ready, even when named
  # explicitly. Refuse before claiming, so no `working` label is left behind.
  # AUTOCODER_IGNORE_DEPENDENCIES=1 overrides it on purpose.
  if UNMET_DEPS=$(issue_unmet_dependencies "$ISSUE_NUM"); then :; else
    echo "⏳ Issue #$ISSUE_NUM waits on $UNMET_DEPS, still open. Not starting it."
    echo "   Work those first, or set AUTOCODER_IGNORE_DEPENDENCIES=1 to override."
    exit 1
  fi

  # #182: this worktree's own claim, resumed after compaction or a restart. The gate
  # resumes only an issue it recorded for this worktree, still `working` and still
  # ours, and switches to its branch first (or finds none locally or on origin: compacted
  # before the branch was made). Its pushed branch, start comment and claim marker are then ours,
  # so none of the lock checks below may read them as a rival's.
  RESUMING=false
  ISSUE_BRANCH=$(issue_branch_for "$ISSUE_NUM" fix "$ISSUE_TITLE") || exit 1
  if { [ "$(git branch --show-current 2>/dev/null)" = "$ISSUE_BRANCH" ] || \
       { ! git show-ref --verify -q "refs/heads/${ISSUE_BRANCH}" && \
         [ -z "$(issue_remote_branches "$ISSUE_NUM")" ]; }; } && \
     [ "$(cut -d' ' -f1 "$(git rev-parse --absolute-git-dir 2>/dev/null)/autocoder-worker-state" 2>/dev/null)" = "$ISSUE_NUM" ] && \
     jq -e '[.labels[]?.name] | index("working") != null' "$WORK/top-issue.json" >/dev/null 2>&1; then
    RESUMING=true
    echo "🔁 Resuming this worktree's own claim on #$ISSUE_NUM. Re-read the issue's comments and the branch (git log origin/<integration>..HEAD) before continuing; do not redo finished work."
  fi

  # A person holds it (#615): refuse before any write. A resumed claim is this
  # worktree's own. On a `working` issue the working-label signal is left out: it
  # is a hand-off or a rival's claim, which the lock checks below judge (the file
  # backend returns no comments, so its every `working` issue would read as a
  # hand-added label). Its assignee and other signals still count.
  HH_SKIP=""
  jq -e '[.labels[]?.name] | index("working") != null' "$WORK/top-issue.json" >/dev/null 2>&1 \
    && HH_SKIP="working-label-without-claim-comment"
  if [ "$RESUMING" != "true" ] && [ "$HH_ON" -eq 1 ] \
     && HOLD_LINE=$(HH_SKIP="$HH_SKIP" human_hold_act "$ISSUE_NUM" "$(cat "$WORK/top-issue.json")"); then
    echo "🙋 ${HOLD_LINE}. Not starting it."
    echo "   The holder can add the hand-off label (assignment.handoffLabel) or unassign themselves to give it to the swarm."
    exit 1
  fi

  # Remote branch is the strongest lock — check it before the working label.
  # A peer may have pushed the branch before the label propagated, or a manager
  # may have cleared a stale label without realising work was still in flight.
  REMOTE_BRANCH_SPEC=$(issue_remote_branches "$ISSUE_NUM" | head -n 1)
  if [ "$RESUMING" != "true" ] && [ -n "$REMOTE_BRANCH_SPEC" ]; then
    echo "⚠️  Remote branch ${REMOTE_BRANCH_SPEC} already exists — another agent owns this issue."
    echo "    To take over an abandoned branch, delete it from origin first."
    exit 1
  fi

  # Check if issue already has 'working' label (being worked on by another agent)
  IS_WORKING=$(jq -r '.labels | map(.name) | any(. == "working")' "$WORK/top-issue.json")
  if [ "$IS_WORKING" = "true" ]; then
    TARGET_BRANCH="$ISSUE_BRANCH"
    CURRENT_BRANCH=$(git branch --show-current 2>/dev/null || echo "")
    # Only start markers since the last release or block count (#309): an abandoned
    # run's start comment, ended by a 🔓 or a 🚫/🎨 block, is not a live lock.
    # Only a claim that is not visibly ours needs the thread.
    THREAD='{}'
    if [ "$RESUMING" != "true" ] && [ "$CURRENT_BRANCH" != "$TARGET_BRANCH" ] \
       && ! THREAD=$(issue_get_thread "$ISSUE_NUM" 2>/dev/null); then
      # The label may be another agent's, so it is left alone.
      echo "⚠️  Could not read all comments of issue #$SPECIFIED_ISSUE - cannot tell whether another agent is working on it"
      exit 1
    fi
    START_MARKERS=$(printf '%s' "$THREAD" | "${SCRIPT_DIR}/claim-window.sh" --branch "$TARGET_BRANCH" | cut -d' ' -f2)
    START_MARKERS="${START_MARKERS:-0}"
    if [ "$RESUMING" != "true" ] && [ "$START_MARKERS" -gt 0 ] && [ "$CURRENT_BRANCH" != "$TARGET_BRANCH" ]; then
      echo "⚠️  Issue #$SPECIFIED_ISSUE already has a start marker on $TARGET_BRANCH - another agent is working on it"
      echo "Use '/update-issue $SPECIFIED_ISSUE --remove-label working' only after confirming the lock is stale"
      exit 1
    fi
    echo "ℹ️  Issue #$SPECIFIED_ISSUE already has 'working' label; treating it as a pre-claimed handoff"
  else
    issue_claim "$ISSUE_NUM" 2>/dev/null || {
      echo "⚠️  Could not claim issue #$ISSUE_NUM - another agent may have claimed it first"
      exit 1
    }
  fi

  # Extract priority from labels (default to P2 if no priority label)
  ISSUE_PRIORITY=$(jq -r '
    if (.labels | map(.name) | any(. == "P0")) then 0
    elif (.labels | map(.name) | any(. == "P1")) then 1
    elif (.labels | map(.name) | any(. == "P2")) then 2
    elif (.labels | map(.name) | any(. == "P3")) then 3
    else 2
    end
  ' "$WORK/top-issue.json")

  echo "✅ Found issue #$ISSUE_NUM: $ISSUE_TITLE"

  # Claim-then-verify: the claim above (issue_claim or pre-claimed handoff check) is the
  # primary lock. For GitHub backend (non-atomic), post an early marker comment and wait
  # for competing workers to surface before proceeding. A resumed own claim (#182) has
  # no race to settle: its earlier start comment is its own.
  if [ "$RESUMING" = "true" ]; then
    :
  elif [ "${ISSUE_SOURCE:-}" = "github" ]; then
    post_claim_marker "$ISSUE_NUM"
    sleep 3
    count_claim_window "$ISSUE_NUM"
    if [ "$CLAIM_MARKER_COUNT" -gt 1 ] || [ "$PRIOR_STARTED" -gt 0 ]; then
      echo "⚠️  Race: another agent claimed issue #$ISSUE_NUM (markers: $CLAIM_MARKER_COUNT, started: $PRIOR_STARTED since the last release). Releasing and aborting."
      issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
      [ "$CLAIM_MARKER_COUNT" -gt 1 ] || release_stale_start "$ISSUE_NUM"
      exit 1
    fi
  else
    # File backend: check for orphaned start comments from prior abandoned runs.
    sleep 1
    if ! THREAD=$(issue_get_thread "$ISSUE_NUM" 2>/dev/null); then
      echo "⚠️  Could not read all comments of issue #$ISSUE_NUM. Releasing it."
      release_unread_thread "$ISSUE_NUM"
      exit 1
    fi
    PRIOR_STARTED=$(printf '%s' "$THREAD" | jq \
      '[.comments[] | select(.body | test("Automated Fix Started|Implementation Started|Enhancement Implementation Started"))] | length' \
      2>/dev/null || echo "0")
    if [ "$PRIOR_STARTED" -gt 0 ]; then
      echo "⚠️  Issue #$ISSUE_NUM has a prior work-started comment — may be an abandoned run. Releasing and aborting."
      issue_release "$ISSUE_NUM" 2>/dev/null || issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
      release_stale_start "$ISSUE_NUM"
      exit 1
    fi
  fi
else
  # No specific issue - get highest priority issue (using labels only)
  issue_list --state open --limit 100 > "$WORK/all-issues.json"

  # Branch-evidence exclusion (#48): a pushed branch is a claim that survives a lost label.
  CLAIMED_BY_BRANCH=$("${SCRIPT_DIR}/claimed-issue-numbers.sh" origin)
  [ -n "$CLAIMED_BY_BRANCH" ] || CLAIMED_BY_BRANCH="[]"
  echo "ℹ️  Issues with a live remote branch (excluded from claiming): $CLAIMED_BY_BRANCH"

  # Another host's issues (#611): `.autocoder.json` `claims.foreignHostLabels` in the
  # main worktree; an issue carrying one is left for the host it is labelled for.
  FOREIGN_HOST_LABELS=$("${SCRIPT_DIR}/foreign-host-labels.sh")
  [ -n "$FOREIGN_HOST_LABELS" ] || FOREIGN_HOST_LABELS="[]"
  [ "$FOREIGN_HOST_LABELS" = "[]" ] || echo "ℹ️  Another host's labels (excluded from claiming): $FOREIGN_HOST_LABELS"

  # A consumer's own blocking labels (#706): `.autocoder.json` `claims.extraBlockingLabels`
  # in the main worktree, kept out of the pick like the built-in blocking labels below.
  EXTRA_BLOCKING_LABELS=$("${SCRIPT_DIR}/extra-blocking-labels.sh")
  [ -n "$EXTRA_BLOCKING_LABELS" ] || EXTRA_BLOCKING_LABELS="[]"

  # Ranked list of every candidate (retried in order on a race conflict).
  # issue_list --state open has already left out issues whose dependencies
  # ("Depends on: #N" lines, GitHub blocked-by) are not closed (issue-deps.sh).
  # Filter out issues with 'working' label (being worked on by another agent)
  # Also filter out issues with blocking labels (needs human review)
  # Also filter out decomposed parent issues (work on their sub-tasks instead)
  jq -r --argjson claimed "$CLAIMED_BY_BRANCH" --argjson foreign "$FOREIGN_HOST_LABELS" --argjson extra "$EXTRA_BLOCKING_LABELS" '
    [.[] |
    select(
      (.labels | map(.name) | any(. == "P0" or . == "P1" or . == "P2" or . == "P3"))
      and (.labels | map(.name) | any(. == "working") | not)
      and (.labels | map(.name) | any(. == "needs-approval" or . == "needs-design" or . == "needs-clarification" or . == "too-complex" or . == "blocked-external" or . == "future" or . == "decomposed" or . == "awaiting-integration" or . == "merging") | not)
      and ((.number | IN($claimed[])) | not)
      and (.labels | map(.name) | any(IN($foreign[])) | not)
      and (.labels | map(.name) | any(IN($extra[])) | not)
    ) |
    {
      number: .number,
      title: .title,
      body: (.body // ""),
      priority: (
        if (.labels | map(.name) | any(. == "P0")) then 0
        elif (.labels | map(.name) | any(. == "P1")) then 1
        elif (.labels | map(.name) | any(. == "P2")) then 2
        elif (.labels | map(.name) | any(. == "P3")) then 3
        else 4
        end
      ),
      labels: [.labels[].name]
    }] | sort_by(.priority)
  ' "$WORK/all-issues.json" > "$WORK/candidate-issues.json"
  # Tier order (#484), shared with fix-loop-gate.sh: hotfix or P0, then security or
  # dependencies, then the rest; `.autocoder.json` `tiers` overrides the label sets.
  TIERS_MAIN_WT="$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')" || TIERS_MAIN_WT=""
  if python3 "${SCRIPT_DIR}/claim_tiers.py" sort --config "${TIERS_MAIN_WT:-.}/.autocoder.json" \
       < "$WORK/candidate-issues.json" > "$WORK/candidate-issues.tiered.json"; then
    mv "$WORK/candidate-issues.tiered.json" "$WORK/candidate-issues.json"
  else
    echo "⚠️  Could not apply the claim tier order; using plain priority order" >&2
  fi

  CANDIDATE_COUNT=$(jq 'length' "$WORK/candidate-issues.json" 2>/dev/null || echo 0)

  # Try each candidate issue in priority order until we successfully claim one
  ISSUE_CLAIMED=false
  for idx in $(seq 0 $((CANDIDATE_COUNT - 1))); do
    ISSUE_NUM=$(jq -r ".[$idx].number" "$WORK/candidate-issues.json")
    ISSUE_TITLE=$(jq -r ".[$idx].title" "$WORK/candidate-issues.json")
    ISSUE_BODY=$(jq -r ".[$idx].body" "$WORK/candidate-issues.json")
    ISSUE_PRIORITY=$(jq -r ".[$idx].priority" "$WORK/candidate-issues.json")

    if [ "$ISSUE_NUM" = "null" ] || [ -z "$ISSUE_NUM" ]; then
      continue
    fi

    # Remote branch is a stronger lock than the working label: a worker may have pushed
    # the branch before the label propagated, or the label may have been cleaned by a
    # manager who thought the issue was stale. Skip immediately if the branch exists.
    REMOTE_BRANCH_EXISTS=$(issue_remote_branches "$ISSUE_NUM" | head -n 1)
    if [ -n "$REMOTE_BRANCH_EXISTS" ]; then
      echo "⚠️  Remote branch ${REMOTE_BRANCH_EXISTS} already exists — skipping issue #$ISSUE_NUM"
      continue
    fi

    # A person holds it (#615): report it and try the next candidate.
    if [ "$HH_ON" -eq 1 ] && HOLD_LINE=$(human_hold_act "$ISSUE_NUM"); then
      echo "🙋 ${HOLD_LINE} — skipping"
      continue
    fi

    # A landed READY (#456): its branch is already on the integration branch and the
    # issue stays open only until CI is green. Not a failure: say why and move on.
    if declare -F landed_ready_reason >/dev/null \
       && LANDED_WHY="$(landed_ready_reason "$ISSUE_NUM" "$WORK/all-issues.json")"; then
      echo "⏭️  Skipping issue #$ISSUE_NUM: ${LANDED_WHY}"
      continue
    fi

    # Claim-then-verify: claim IMMEDIATELY, then check for race
    issue_claim "$ISSUE_NUM" 2>/dev/null
    claim_rc=$?
    if [ "$claim_rc" -ne 0 ]; then
      echo "⚠️  Lost claim race on issue #$ISSUE_NUM (file backend: atomic rename lost). Trying next issue..."
      continue
    fi

    # For file backend: the atomic rename above is the definitive lock — skip the
    # extended race check. For GitHub backend (non-atomic label add), post an early
    # marker comment NOW so concurrent workers can detect the collision within the
    # settlement window, then sleep long enough for their markers to appear.
    if [ "${ISSUE_SOURCE:-}" = "github" ]; then
      post_claim_marker "$ISSUE_NUM"
      sleep 3

      # Count autocoder-claim markers and work-started comments since the last
      # release (#309). A second marker means two workers raced: both back off and
      # the issue is claimed cleanly next tick. A start comment means a live claim.
      count_claim_window "$ISSUE_NUM"

      if [ "$CLAIM_MARKER_COUNT" -gt 1 ] || [ "$PRIOR_STARTED" -gt 0 ]; then
        echo "⚠️  Race condition on issue #$ISSUE_NUM (markers: $CLAIM_MARKER_COUNT, prior: $PRIOR_STARTED since the last release). Releasing and trying next..."
        issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
        [ "$CLAIM_MARKER_COUNT" -gt 1 ] || release_stale_start "$ISSUE_NUM"
        continue
      fi
    else
      # File backend: brief pause to detect orphaned start comments from prior abandoned runs.
      sleep 1
      if ! THREAD=$(issue_get_thread "$ISSUE_NUM" 2>/dev/null); then
        echo "⚠️  Could not read all comments of issue #$ISSUE_NUM. Releasing it."
        release_unread_thread "$ISSUE_NUM"
        continue
      fi
      PRIOR_STARTED=$(printf '%s' "$THREAD" | jq \
        '[.comments[] | select(.body | test("Automated Fix Started|Implementation Started|Enhancement Implementation Started"))] | length' \
        2>/dev/null || echo "0")
      if [ "$PRIOR_STARTED" -gt 0 ]; then
        echo "⚠️  Issue #$ISSUE_NUM has a prior work-started comment — may be an abandoned run. Releasing and trying next..."
        # File backend: release moves the file back from working/ to open/
        issue_release "$ISSUE_NUM" 2>/dev/null || issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
        release_stale_start "$ISSUE_NUM"
        continue
      fi
    fi

    ISSUE_CLAIMED=true
    break
  done

  if [ "$ISSUE_CLAIMED" != "true" ]; then
    ISSUE_NUM="" ISSUE_TITLE="" ISSUE_BODY="" ISSUE_PRIORITY=""
    echo "ℹ️  No available priority issues found"
    echo "   All issues may be: claimed by other agents, or blocked (needs human review)"
    echo "   Use '/review-blocked' to review and approve blocked issues"

    echo "IDLE_NO_WORK_AVAILABLE"
    CLAIM_STATUS="idle"
    exit 0
  fi
fi

# ── Branch setup ─────────────────────────────────────────────────────────────
# Never start work on the parent branch: a 'working' label with no matching
# issue branch looks like a stale/abandoned lock to peers and to
# /monitor-workers, which then try to reclaim the issue out from under you.
# The name comes from the branch policy (#621): `feature/issue-<n>` by default.
if ! FIX_BRANCH=$(issue_branch_for "$ISSUE_NUM" fix "$ISSUE_TITLE"); then
  echo "❌ Cannot name the branch for #$ISSUE_NUM (the branch policy's reason is above)."
  issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
  exit 1
fi
INTEGRATION_BRANCH="${INTEGRATION_BRANCH:-$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')}"
INTEGRATION_BRANCH="${INTEGRATION_BRANCH:-main}"
if [ "$BASE_MODE" = "parent" ]; then
  # Local-merge flow: branch from the branch this worktree is on, pulled first,
  # and record it — the landing section merges back into PARENT_BRANCH.
  PARENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
  git pull origin "$PARENT_BRANCH" || {
    echo "❌ Cannot pull from origin/${PARENT_BRANCH} — refusing to start work from stale state."
    issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
    exit 1
  }
  BASE_REF="$PARENT_BRANCH"; BASE_DESC="$PARENT_BRANCH"; REBASE_ONTO="$PARENT_BRANCH"
else
  # Branch from the latest shared integration branch (NOT the worktree's current branch).
  # In a parallel-worktree swarm each worktree sits on its own main-wt-N; basing the fix
  # branch on origin/<integration> instead means every fix starts from — and merges back
  # to — the same shared branch, so work converges on main instead of stranding on main-wt-N.
  git fetch origin "$INTEGRATION_BRANCH" || {
    echo "❌ Cannot fetch origin/${INTEGRATION_BRANCH} — refusing to start work from stale state."
    issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
    exit 1
  }
  BASE_REF="origin/${INTEGRATION_BRANCH}"; BASE_DESC="origin/${INTEGRATION_BRANCH}"; REBASE_ONTO="$INTEGRATION_BRANCH"
fi

# Create (or switch to) the fix branch, then pull the latest base into it.
if git checkout -b "$FIX_BRANCH" "$BASE_REF" 2>/dev/null; then
  echo "✅ Created $FIX_BRANCH from ${BASE_DESC}"
elif git checkout "$FIX_BRANCH" 2>/dev/null; then
  # Branch already exists — pull latest integration changes into it before resuming
  echo "ℹ️  Branch $FIX_BRANCH already exists; pulling latest from origin/${REBASE_ONTO}..."
  git pull --rebase origin "$REBASE_ONTO" || {
    if [ "${RESUMING:-false}" = "true" ]; then
      # A resumed claim keeps its lock through a conflict. After a merge job bounced
      # it back (#207/#208) the conflict IS the work: resolve it here, keeping both
      # sides' behaviour, `git rebase --continue`, re-run the tests, and carry on to
      # the review gate and relaunch. Releasing would strand the live branch.
      echo "⚠️  Rebase of $FIX_BRANCH conflicts (resumed claim #${ISSUE_NUM}). Conflicting files:"
      git diff --name-only --diff-filter=U
      echo "   Resolve them keeping both sides' behaviour, run 'git rebase --continue', then continue this issue. Keeping 'working'."
      CLAIM_STATUS="conflict"
      exit 2
    fi
    echo "❌ Rebase of $FIX_BRANCH onto origin/${REBASE_ONTO} failed — resolve conflicts manually."
    issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
    exit 1
  }
else
  echo "❌ Could not create or switch to $FIX_BRANCH."
  issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
  exit 1
fi
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [ "$CURRENT_BRANCH" != "$FIX_BRANCH" ]; then
  echo "❌ Branch switch verification failed (still on $CURRENT_BRANCH)."
  issue_update "$ISSUE_NUM" --remove-label "working" 2>/dev/null || true
  exit 1
fi

# 'working' label was already added during claim-then-verify above

# Post the work-started comment. Together with the branch above, this is the durable
# proof the lock is live — peers and /monitor-workers key off the branch + this comment
# to tell an active lock apart from a stale one. Do not skip it for any issue type.
issue_comment "$ISSUE_NUM" --body "🤖 **Automated Fix Started**

Starting automated fix for this issue.

**Branch**: \`${FIX_BRANCH}\`
**Implementation Started**: $(date)

Fix in progress..." 2>/dev/null || true

echo "✅ Created branch: ${FIX_BRANCH}"
echo "✅ Added 'working' label (concurrency lock)"
echo "✅ Posted GitHub comment"
echo ""
# The claim is recorded for this worktree the way the fix-loop gate records its own
# (worker-state-fns.sh), so a fix loop started later in this worktree, after a `/clear`,
# a restart or a reboot, resumes this issue instead of claiming over it and stranding
# the branch. A record the gate already wrote for this issue (its claim time settles
# races) is kept as it is.
if [ -f "${SCRIPT_DIR}/worker-state-fns.sh" ]; then
  # shellcheck source=worker-state-fns.sh
  source "${SCRIPT_DIR}/worker-state-fns.sh"
  if ! { _f=$(worker_state_file 2>/dev/null) && [ -f "$_f" ] && [ "$(cut -d' ' -f1 "$_f")" = "$ISSUE_NUM" ]; }; then
    worker_state_set "$ISSUE_NUM" "" "$(_worker_session_id)"
  fi
fi
CLAIM_STATUS="claimed"
exit 0
