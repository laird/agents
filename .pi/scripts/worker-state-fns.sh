#!/bin/bash
# worker-state-fns.sh — remember which issue THIS worktree holds, so a worker that
# was compacted, cleared or restarted mid-issue resumes it instead of claiming new
# work and stranding its own `working` lock (#182).
#
# The record lives in the worktree's own git dir (per worktree, never committed,
# survives compaction and restarts):
#   $(git rev-parse --absolute-git-dir)/autocoder-worker-state
#     →  "<issue> [<claim-ms>] [<session-id>]"
# <claim-ms> is the timestamp of this worktree's `🔒 claim <id> <ms> [start=<s>] wt=<path>`
# comment (owner fields since #202; older markers end at <ms>), written
# by the gate on GitHub/Jira/ADO; the file backend's atomic claim leaves no comment.
# <session-id> is $CLAUDE_CODE_SESSION_ID when the gate runs inside a Claude Code
# session for inline /loop dispatch. It is never recorded in shell-loop mode
# (AUTOCODER_NEXT_FIX_FILE set): there every tick is a fresh process that cannot be
# mid-issue, even if it inherited a session id from whatever launched the wrapper.
#
# In-flight (#130): when the recorded session is the session running this tick, the
# issue is held by THIS session, so the plan is marked "in_flight": true, the
# checkout is left alone, and the caller must not re-run /fix's claim steps. It is a
# statement about who holds the claim, not proof that work is running: the caller
# carries on if work is under way, and picks the issue back up if not. So an id that
# changes on compaction degrades to the #182 resume, and one that survives a restart
# makes the restarted session pick the work up; neither stalls the issue.
#
# A recorded issue is resumed only when ALL hold:
#   - it is OPEN and still carries `working`;
#   - it is still ours: no `🔒 claim` comment was posted after our claim's race
#     window, so an issue released and since re-claimed elsewhere is not taken back;
#   - this worktree is, or can be switched (clean tree) onto, its issue branch
#     (feature/issue-N unless `.autocoder.json` `branch.pattern` says otherwise), or
#     that branch does not exist yet (compacted before /fix created it). /fix treats
#     a pre-claimed issue as a resume only from its own branch.
# A checked-out branch alone is never enough: it cannot show who owns the issue now.
# When the claim has ended (closed, `merging`, parked, blocked, released, re-claimed)
# the record is cleared and the next tick claims fresh work.
#
# Requires issue-fns.sh to be sourced (issue_get_thread). Sources branch-policy-fns.sh
# itself, for the issue's branch name (#621).
# shellcheck source=branch-policy-fns.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/branch-policy-fns.sh"

worker_state_file() {
  local gd
  gd=$(git rev-parse --absolute-git-dir 2>/dev/null) || return 1
  printf '%s/autocoder-worker-state\n' "$gd"
}

# worker_state_set <issue> [<claim-ms>] [<session-id>]
# Empty fields are written as "-" so the positions survive `read`.
worker_state_set() {
  local f
  f=$(worker_state_file) || return 0
  printf '%s %s %s\n' "$1" "${2:--}" "${3:--}" > "$f" 2>/dev/null || true
  rm -f "$f.unreadable"   # a new record starts the unreadable clock afresh (#362)
}

worker_state_clear() {
  local f
  f=$(worker_state_file) || return 0
  rm -f "$f" "$f.unreadable"
}

# _worker_session_id → this tick's Claude Code session, or nothing in shell-loop mode.
_worker_session_id() {
  [ -n "${AUTOCODER_NEXT_FIX_FILE:-}" ] && return 0
  printf '%s' "${CLAUDE_CODE_SESSION_ID:-}"
}

# What counts as a worker's own free-text claim (a comment it wrote by hand rather
# than the gate's `🔒 claim <pane> <ms>` marker): a first line that starts with the
# word "Claim", or a line that opens with a `who:`, `branch:` or `acceptance:`
# field. An Oniguruma regex, matched case-insensitively; AUTOCODER_CLAIM_COMMENT_PATTERN
# replaces it. A comment that merely mentions one of those words mid-sentence does not match.
_WORKER_CLAIM_PATTERN_DEFAULT='\A\s*claim\b|(?:\A|\n)\s*[*_]*(who|branch|acceptance)[*_]*\s*:'

# jq definitions shared by the ownership test and the "whose claim" report. Both
# read comments in the order the backend lists them, so "after ours" is positional:
# the gate's machine claim carrying our recorded ms marks our place, and only
# comments below it can be somebody else's claim.
#
# Autocoder's own bookkeeping is never a free-text claim (#624): claim-issue.sh's race
# marker and the work-started comment that /fix, start-issue-work.sh and the
# enhancement flow post once the gate has claimed. The work-started comment carries a
# "**Branch**:" line, which the pattern above matches, so without this the session
# that holds the issue disowned it on its next tick and claimed new work over it.
# Matched on the comment's first line only, so a hand-written claim that quotes one of
# these titles still counts.
#
# An agent may also write that note in its own words (#735), so the title cannot be the
# only test. A comment is our own note when all of these hold:
#   - every `branch:` field in it names the branch this worktree has checked out for the
#     issue (env.OWN, see _worker_own_branch). Git checks a branch out in one worktree
#     of a clone only, but another clone can be on the same name, hence the rest;
#   - it was posted within 60 minutes of our claim. /monitor-workers calls a claim stale
#     after that, so a later one may be a takeover. No comment time: not our note;
#   - it does not open with "Claim", release or block the issue, say it takes over, or
#     have a `who:` field, with or without markdown around the word.
# A custom pattern decides alone.
_WORKER_CLAIM_JQ='
  def machine: "^\\s*🔒 claim \\S+ (?<ms>[0-9]+)( start=[0-9]+)?( wt=[^\\n]*)?\\s*$";
  def bookkeeping: "\\A\\s*(🔒 \\[autocoder-claim\\]|\\S{0,2}\\s*\\*\\*(Automated Fix Started|Enhancement Implementation Started|Implementation Started)\\*\\*\\s*(\\n|\\z))";
  def epoch_ms:
    capture("^(?<d>\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d)(\\.\\d+)?(Z|(?<s>[+-])(?<h>\\d\\d):?(?<m>\\d\\d))$")
    | ((.d + "Z" | fromdateiso8601)
       - (if .s == null then 0 else ((.h | tonumber) * 3600 + (.m | tonumber) * 60) * (if .s == "-" then -1 else 1 end) end)) * 1000;
  def own_note($t):
    env.OWN != ""
    and (([.at | epoch_ms?] | first) as $at | $at != null and $at <= $t + 3600000)
    and (.body
         | (test("\\A[\\W_]*(claim|claiming|re-?claim(ing)?|releasing)(?![a-z])|\\A\\s*(🔓|🚫|🎨)|\\A[^\\n]*\\b(tak(e|en|ing) over|took over|takeover)\\b|(?:\\A|\\n)(?:[^\\w\\n]|_)*who(?:[^\\w\\n]|_)*:"; "i") | not)
           and ([match("(?:\\A|\\n)(?:[^\\w\\n]|_)*branch(?:[^\\w\\n]|_)*:[\\s*_]*`?([^\\s`,;]*)"; "gi") | .captures[0].string]
                | length > 0 and all(. == env.OWN)));
  def comments: [.comments[]? | {body: (.body // ""), who: ((.author | objects | .login) // (.user | objects | .login) // ""), at: (.createdAt // .created_at // "")}];
  def free_text_after_ours($t; $p):
    comments as $c
    | ($c | map([.body | capture(machine)? | .ms | tonumber] | first)) as $ms
    | ($ms | index($t)) as $mine
    | if $mine == null then empty
      else $c[$mine + 1:] | map(select((((.body | test(bookkeeping)) or own_note($t)) | not) and (.body | test($p; "i")))) | .[]
      end;
'

# _worker_own_branch <issue-json> → the branch checked out here (or being rebased here,
# when HEAD is detached), if it is this issue's branch. Nothing otherwise, and nothing
# under a custom AUTOCODER_CLAIM_COMMENT_PATTERN, which replaces the default rules.
_worker_own_branch() {
  local cur n f
  [ -z "${AUTOCODER_CLAIM_COMMENT_PATTERN:-}" ] || return 0
  cur=$(git branch --show-current 2>/dev/null) || return 0
  if [ -z "$cur" ]; then
    for f in rebase-merge/head-name rebase-apply/head-name; do
      f=$(git rev-parse --git-path "$f" 2>/dev/null) && [ -f "$f" ] || continue
      cur=$(cat "$f" 2>/dev/null); cur="${cur#refs/heads/}"
      break
    done
  fi
  [ -n "$cur" ] || return 0
  n=$(printf '%s' "$1" | jq -r '.number // empty' 2>/dev/null) || return 0
  [ -n "$n" ] || return 0
  if printf '%s\n' "$cur" | issues_in_branches --claims 2>/dev/null \
       | awk -v n="$n" '$1 == n {f = 1} END {exit !f}'; then
    printf '%s' "$cur"
  fi
}

# _worker_still_ours <issue-json> <recorded-ms> → exit 0 when the issue is open,
# `working`, and nobody has claimed it since our claim's race settled. Racers that
# lost to us posted within the gate's claim window (AUTOCODER_CLAIM_WINDOW_S) and
# their comments stay on the issue, so only a claim AFTER that window — a re-claim
# once ours was released — means it is no longer ours. A free-text claim comment
# (see _WORKER_CLAIM_PATTERN_DEFAULT) listed after our own claim marker is another
# holder at once: a live worker claims by hand, not with the machine marker. With
# no recorded claim (the file backend's atomic claim leaves no comment) the label
# alone decides.
_worker_still_ours() {
  local own
  own=$(_worker_own_branch "$1") || own=""
  printf '%s' "$1" | MS="$2" OWN="$own" WINDOW_MS="$(( ${AUTOCODER_CLAIM_WINDOW_S:-120} * 1000 ))" \
    PAT="${AUTOCODER_CLAIM_COMMENT_PATTERN:-$_WORKER_CLAIM_PATTERN_DEFAULT}" jq -e "$_WORKER_CLAIM_JQ"'
    ((.state | ascii_upcase) == "OPEN")
    and ([.labels[]?.name] | index("working") != null)
    and (env.MS == ""
         or (([.comments[]?.body // ""
               | capture(machine)?.ms | tonumber]
              | all(. <= ((env.MS | tonumber) + (env.WINDOW_MS | tonumber))))
             and ([free_text_after_ours(env.MS | tonumber; env.PAT)] | length == 0)))
  ' >/dev/null 2>&1
}

# _worker_later_claimer <issue-json> <recorded-ms> → one line naming whose claim
# came after ours, for the message a record-only release prints. Empty when none.
_worker_later_claimer() {
  local who own
  own=$(_worker_own_branch "$1") || own=""
  who=$(printf '%s' "$1" | MS="$2" OWN="$own" PAT="${AUTOCODER_CLAIM_COMMENT_PATTERN:-$_WORKER_CLAIM_PATTERN_DEFAULT}" \
    jq -r "$_WORKER_CLAIM_JQ"'
      (if env.MS == "" then empty else free_text_after_ours(env.MS | tonumber; env.PAT) end)
      | "\(if .who == "" then "a worker" else .who end): \(.body | split("\n")[0] | .[0:80])"
    ' 2>/dev/null | head -n 1)
  if [ -n "$who" ]; then printf '%s' "$who"; return 0; fi
  printf '%s' "$1" | MS="$2" jq -r '
    [.comments[]?.body // "" | capture("^\\s*🔒 claim (?<pane>\\S+) (?<ms>[0-9]+)")?
     | select(env.MS != "" and ((.ms | tonumber) > (env.MS | tonumber)))]
    | last | select(. != null) | "\(.pane) (machine claim)"
  ' 2>/dev/null | head -n 1
}

# worker_resume_plan → exit 0 and print a work-plan JSON line when this worktree
# holds an open, `working` issue it can resume now; exit 2 when it holds one but
# cannot resume it this tick (dirty tree), so the caller must not claim new work
# over it; exit 1 when it holds nothing.
worker_resume_plan() {
  local state_file n="" ms="" sess="" json target phase prio in_flight=false
  state_file=$(worker_state_file) || return 1
  [ -f "$state_file" ] || return 1
  read -r n ms sess < "$state_file" || true
  n="${n//[^0-9]/}"; ms="${ms//[^0-9]/}"
  [ "$sess" = "-" ] && sess=""
  [ -n "$n" ] || { worker_state_clear; return 1; }

  json=$(issue_get_thread "$n" 2>/dev/null) || return 1   # backend hiccup: keep the record for the next tick
  if ! _worker_still_ours "$json" "$ms"; then
    worker_state_clear
    return 1
  fi

  # This very session holds it: report that, and never switch its checkout.
  if [ -n "$sess" ] && [ "$sess" = "$(_worker_session_id)" ]; then
    in_flight=true
  fi

  # The issue's branch per `.autocoder.json` `branch` (#621): an existing one first,
  # else the name the policy cuts. An invalid policy is a config error the gate
  # reports; keep the record for the tick after it is fixed.
  target=$(issue_branch_for "$n" fix "$(printf '%s' "$json" | jq -r '.title // ""' 2>/dev/null)") || return 2
  if [ "$in_flight" = false ] && [ "$(git branch --show-current 2>/dev/null)" != "$target" ]; then
    local have_local=0 have_remote=0
    git show-ref --verify -q "refs/heads/${target}" && have_local=1
    git fetch -q origin "+refs/heads/${target}:refs/remotes/origin/${target}" 2>/dev/null && have_remote=1
    if [ "$have_local" -eq 0 ] && [ "$have_remote" -eq 0 ]; then
      : # Claimed, but compacted before /fix made the branch: resume, and /fix creates it.
    elif [ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]; then
      # Mid-edit on something else. Still ours, so neither resume nor claim new work.
      echo "worker-state: holding #${n} but the tree is dirty; not switching to ${target}" >&2
      return 2
    elif ! { [ "$have_local" -eq 1 ] && git checkout -q "$target" 2>/dev/null; } \
         && ! { [ "$have_local" -eq 0 ] && git checkout -q -b "$target" "origin/${target}" 2>/dev/null; }; then
      # The branch is checked out in another worktree: this worktree cannot carry
      # the issue on, so let it go rather than retry it every tick.
      echo "worker-state: cannot switch to ${target}; dropping the record for #${n}" >&2
      worker_state_clear
      return 1
    fi
  fi

  if printf '%s' "$json" | jq -e '[.labels[]?.name] | index("enhancement") != null' >/dev/null 2>&1; then
    phase=enhance
  else
    phase=fix
  fi
  prio=$(printf '%s' "$json" | jq -r '[.labels[]?.name | select(test("^P[0-3]$"))] | sort | .[0] // "P2"' 2>/dev/null || echo P2)
  # Whoever resumes it now is working it: record this session (empty outside one).
  worker_state_set "$n" "$ms" "$(_worker_session_id)"
  if [ "$phase" = fix ]; then
    printf '{"phase":"fix","issue":%s,"priority":"%s","resume":true,"in_flight":%s}\n' "$n" "$prio" "$in_flight"
  else
    printf '{"phase":"enhance","issue":%s,"resume":true,"in_flight":%s}\n' "$n" "$in_flight"
  fi
  return 0
}
