#!/bin/bash
# worker-progress-act.sh — carry out the ladder action each worker-progress-watchdog.sh row names (#607, part of #602).
#
# WHY THIS EXISTS (#602):
#   The progress watchdog (#606) judges each claimed issue and the ladder (progress_ladder.py, #604)
#   picks the next action, saving its state before anything is done. The watchdog itself stays
#   read-only. This script is the hand that acts: one action per issue per tick, and every action
#   other than the nudge's pane prompt is a comment on the issue.
#
# THE RUNGS (row `action`; `none`, `status` and `wait` do nothing here):
#   nudge     LOOPING / OVERSPENDING. Posts the manager's diagnosis on the issue and sends the worker's
#             pane one prompt: what it repeats, the concrete next step (another approach, decompose, or
#             label and release), and a deadline of one window. Event `progress-nudged`.
#   refresh   CONTEXT_SATURATED. Writes a handoff from the row's evidence and the diagnosis (posted on
#             the issue and kept in <worktree git dir>/autocoder-progress-handoff.md), then restarts the
#             session fresh in the same worktree on the same model (restart-worker.sh) with
#             `/autocoder:fix N` as its opening prompt. Same issue, claim and branch. Event `progress-refreshed`.
#   restaff   No progress the tick after a nudge or refresh. Releases the claim, posts a handoff comment
#             (diagnosis, branch and its tip), re-dispatches the issue to the same worktree through
#             dispatch-issue.sh and restarts its pane as a fresh worker on the deep tier (managerModel:
#             AUTOCODER_MANAGER_MODEL, MANAGER_MODEL, .autocoder.json, else opus), which stops the original
#             session. Once per issue: this script remembers it, and any later flag of a re-staffed issue
#             (a nudge, refresh or re-staff row: the new claim starts the ladder afresh) escalates instead.
#             Event `progress-restaffed`.
#   escalate  A re-staffed worker flagged again, the hard ceiling, or a P0/P1 at the first flag. Labels
#             the issue (--escalate-label: too-complex, the default, or needs-design) with the diagnosis
#             and the spend through issue_escalate, which releases `working` in the same step; restarts
#             the pane so the stuck session stops (its fresh loop cannot take a blocked issue); and raises
#             it to the operator: the blocking label puts it in /review-blocked, and the project's
#             notify hook (sentinel_notify in .autocoder/sentinel-hooks.sh) is called when it has one.
#             Event `progress-escalated`.
#
# IDEMPOTENCE: each action done is recorded under the issue, its claim and the ladder's `acted_at`
#   (acted-<repo>.json in the watchdog's state directory). A second run over the same rows does nothing.
#
# Usage:
#   worker-progress-watchdog.sh --json | worker-progress-act.sh [options]
#   worker-progress-act.sh --rows FILE [options]
# Options:
#   --rows FILE                the watchdog's --json rows (default: stdin)
#   --issue N                  act on that issue only (repeatable)
#   --diagnosis-file [N=]FILE  the manager's one-paragraph diagnosis; N= binds it to one issue, a bare
#                              FILE serves every row (repeatable). Without one the row's evidence stands in.
#   --escalate-label LABEL     too-complex (default) or needs-design
#   --dry-run                  print what would be done; send nothing, write nothing
#   --json                     one JSON object per row acted on
#   --repo DIR                 the repository (default: this checkout's main worktree)
#   --mux tmux|cmux|herdr      the multiplexer (default: detected)
#   --session NAME             the swarm, passed to restart-worker.sh
#
# Environment (each overridable for tests):
#   AUTOCODER_PROGRESS_SEND      command run as `<cmd> <mux> <pane> <text>` (default: send_agent_prompt)
#   AUTOCODER_PROGRESS_RESTART   restart command (default: restart-worker.sh beside this script)
#   AUTOCODER_PROGRESS_DISPATCH  dispatch command (default: dispatch-issue.sh beside this script)
#   AUTOCODER_PROGRESS_FIX_CMD   the refreshed session's opening command (default: /autocoder:fix)
#   PROGRESS_WATCHDOG_STATE_DIR  as the watchdog's (default ${XDG_STATE_HOME:-~/.local/state}/autocoder/progress-watchdog)
#
# Exit status: 0 every action done (or nothing to do); 1 an action could not be completed (reported on
# its row; what was done is recorded, so a rerun neither repeats a comment nor skips the rest);
# 2 bad usage or unreadable rows.

set -u

SOURCE_PATH="${BASH_SOURCE[0]}"
while [ -L "$SOURCE_PATH" ]; do
  SOURCE_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
  SOURCE_PATH="$(readlink "$SOURCE_PATH")"
  [[ "$SOURCE_PATH" != /* ]] && SOURCE_PATH="$SOURCE_DIR/$SOURCE_PATH"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
# shellcheck source=mux-send-lib.sh
source "$SCRIPT_DIR/mux-send-lib.sh"
# shellcheck source=worker-pane-lib.sh
source "$SCRIPT_DIR/worker-pane-lib.sh"

usage() { sed -n '2,/^set -u$/p' "$SOURCE_PATH" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "worker-progress-act: $*" >&2; exit 2; }

ROWS_FILE=""; ONLY=(); DIAG_ALL=""; DIAG_FOR=(); LABEL="too-complex"; DRY=false; JSON=false
REPO=""; MUX="${AUTOCODER_MUX:-}"; SESSION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --rows|--issue|--diagnosis-file|--escalate-label|--repo|--mux|--session)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --rows) ROWS_FILE="$2" ;;
        --issue) [[ "$2" =~ ^[0-9]+$ ]] || die "--issue takes an issue number, not '$2'"; ONLY+=("$2") ;;
        --diagnosis-file)
          if [[ "$2" =~ ^([0-9]+)=(.+)$ ]]; then DIAG_FOR+=("${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"); f="${BASH_REMATCH[2]}"
          else DIAG_ALL="$2"; f="$2"; fi
          [ -r "$f" ] || die "--diagnosis-file $f cannot be read" ;;
        --escalate-label) LABEL="$2" ;;
        --repo) REPO="$2" ;;
        --mux) MUX="$2" ;;
        --session) SESSION="$2" ;;
      esac
      shift 2 ;;
    --dry-run) DRY=true; shift ;;
    --json) JSON=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1' (--help lists them)" ;;
  esac
done
case "$LABEL" in too-complex|needs-design) ;; *) die "--escalate-label is too-complex or needs-design, not '$LABEL'" ;; esac

if [ -z "$REPO" ]; then
  REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && REPO="$(dirname "$REPO")"
  [ -n "$REPO" ] && [ -d "$REPO" ] || die "not inside a git checkout; name the repository with --repo DIR"
fi
REPO="$(cd "$REPO" && pwd -P)" || die "cannot enter --repo $REPO"

if [ -n "$ROWS_FILE" ] && [ "$ROWS_FILE" != "-" ]; then
  ROWS="$(cat "$ROWS_FILE" 2>/dev/null)" || die "cannot read --rows $ROWS_FILE"
else
  ROWS="$(cat)"
fi
jq -e 'type == "array"' >/dev/null 2>&1 <<<"$ROWS" || die "the rows are not a JSON array (worker-progress-watchdog.sh --json)"

pane_lib_detect_mux
cd "$REPO" || die "cannot enter $REPO"
# shellcheck source=issue-fns.sh
source "$SCRIPT_DIR/issue-fns.sh" 2>/dev/null || die "cannot source issue-fns.sh beside this script"
REPO_ID="$(autocoder_repo_id "$REPO" 2>/dev/null || basename "$REPO")"
STATE_KEY="$(printf '%s' "$REPO_ID" | tr -c 'A-Za-z0-9_-' '_')"
STATE_DIR="${PROGRESS_WATCHDOG_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/progress-watchdog}"
ACTED="$STATE_DIR/acted-$STATE_KEY.json"
RESTART="${AUTOCODER_PROGRESS_RESTART:-$SCRIPT_DIR/restart-worker.sh}"
DISPATCH="${AUTOCODER_PROGRESS_DISPATCH:-$SCRIPT_DIR/dispatch-issue.sh}"
FIX_CMD="${AUTOCODER_PROGRESS_FIX_CMD:-/autocoder:fix}"
WINDOW_MIN="$(PYTHONPATH="$SCRIPT_DIR" python3 -c 'import sys, progress_ladder as pl; print(int(pl.load_config(sys.argv[1])["window_min"]))' "$REPO/.autocoder.json" 2>/dev/null || echo 90)"

config_str() { # config_str <key>: a string from .autocoder.json, else nothing
  python3 -c 'import json,sys
try: v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
except Exception: v = ""
print(v if isinstance(v, str) else "")' "$REPO/.autocoder.json" "$1" 2>/dev/null || true
}
DEEP_MODEL="${AUTOCODER_MANAGER_MODEL:-${MANAGER_MODEL:-}}"
[ -n "$DEEP_MODEL" ] || DEEP_MODEL="$(config_str managerModel)"
[ -n "$DEEP_MODEL" ] || DEEP_MODEL=opus

# ── the record of actions done ───────────────────────────────────────────────
acted_get() { # acted_get <jq filter over the record>: prints the result
  [ -f "$ACTED" ] || { jq -rn "{} | $1"; return; }
  jq -r "$1" "$ACTED" 2>/dev/null || jq -rn "{} | $1"
}
acted_put() { # acted_put <issue> <action> <result>: under this row's key ($key)
  [ "$DRY" = true ] && return 0
  mkdir -p "$STATE_DIR" || return 1
  local cur tmp
  cur="$( [ -f "$ACTED" ] && cat "$ACTED" 2>/dev/null || echo '{}')"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$cur" || cur='{}'
  tmp="$(mktemp "$STATE_DIR/.acted.XXXXXX")" || return 1
  jq --arg n "$1" --arg k "$key|$2" --arg a "$2" --arg r "$3" --arg c "$claim" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .version = 1 | .issues //= {} | .issues[$n] //= {"done": {}, "restaffed": false}
    | .issues[$n].done[$k] = {"action": $a, "result": $r, "at": $at}
    | if $a == "restaff" then .issues[$n].restaffed = true else . end
    | if $a == "escalate" then .issues[$n].escalated_claim = $c else . end' <<<"$cur" > "$tmp" && mv "$tmp" "$ACTED"
}

# ── output ───────────────────────────────────────────────────────────────────
RC=0
report() { # report <issue> <row action> <done action> <result> <detail>
  if [ "$JSON" = true ]; then
    jq -cn --argjson n "$1" --arg row "$2" --arg act "$3" --arg r "$4" --arg d "$5" --argjson dry "$DRY" \
      '{issue: $n, row_action: $row, action: $act, result: $r, detail: $d, dry_run: $dry}'
  else
    local via=""; [ "$2" != "$3" ] && via=" (row said $2)"
    echo "worker-progress-act: #$1 $3$via: $4${5:+ — $5}"
  fi
}

event() { # event <name> <issue> <worktree> key=value...
  local name="$1" n="$2" wt="$3"; shift 3
  AUTOCODER_WORKER="${wt:+$(basename "$wt")}" \
  AUTOCODER_EVENT_BRANCH="$( [ -n "$wt" ] && git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" \
    issue_event "$name" "$n" "$@" 2>/dev/null || true
}

send_pane() { # send_pane <pane> <text>
  if [ -n "${AUTOCODER_PROGRESS_SEND:-}" ]; then
    $AUTOCODER_PROGRESS_SEND "$MUX" "$1" "$2"
  else
    send_agent_prompt "$MUX" "$1" "$2"
  fi
}

restart_pane() { # restart_pane <worktree> <pane> [--prompt TEXT]; extra env comes from the caller
  local wt="$1" pane="$2"; shift 2
  local args=(--worktree "$wt" --mux "$MUX")
  [ -n "$pane" ] && [ "$MUX" = tmux ] && args+=(--pane "$pane")
  [ -n "$SESSION" ] && args+=(--session "$SESSION")
  "$RESTART" "${args[@]}" "$@"
}

one_line() { tr '\n\t' '  ' | sed 's/  */ /g; s/^ //; s/ $//'; }

notify_operator() { # notify_operator <message>: the project's notify hook, if it defines one
  local hooks="$REPO/.autocoder/sentinel-hooks.sh"
  [ -f "$hooks" ] || return 1
  ( # shellcheck disable=SC1090
    source "$hooks" >/dev/null 2>&1; declare -F sentinel_notify >/dev/null 2>&1 && sentinel_notify "$1" )
}

# ── act on each row ──────────────────────────────────────────────────────────
SEEN=" "
while IFS= read -r row; do
  [ -n "$row" ] || continue
  n="$(jq -r '.issue // empty' <<<"$row")"
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  if [ ${#ONLY[@]} -gt 0 ]; then case " ${ONLY[*]} " in *" $n "*) ;; *) continue ;; esac; fi
  case "$SEEN" in *" $n "*) continue ;; esac   # one action per issue per tick
  SEEN="$SEEN$n "

  row_action="$(jq -r '.action // "none"' <<<"$row")"
  case "$row_action" in nudge|refresh|restaff|escalate) ;; *) continue ;; esac
  verdict="$(jq -r '.verdict // "?"' <<<"$row")"
  evidence="$(jq -r '(.evidence // []) | if type == "array" then join("; ") else tostring end' <<<"$row")"
  cost="$(jq -r '.cost // "unknown"' <<<"$row")"
  median="$(jq -r '.median_cost // empty' <<<"$row")"
  spend="$cost tokens since the claim${median:+ (fleet median per landed issue: $median)}"
  wt="$(jq -r '.worktree // empty' <<<"$row")"
  [ -n "$wt" ] || wt="$(worktree_of_issue "$n" || true)"
  pane="$(jq -r '.pane // empty' <<<"$row")"
  [ -n "$pane" ] || { [ -n "$wt" ] && pane="$(pane_of_worktree "$wt" || true)"; }
  claim="$(jq -r '.claimed_at // "-" | tostring' <<<"$row")"
  key="$claim|$(jq -r '.acted_at // .tick // "-" | tostring' <<<"$row")"

  # This tick's action (or the escalation it became) already taken: a rerun does nothing.
  done_as="$(acted_get ".issues[\"$n\"].done | (.[\"$key|$row_action\"] // .[\"$key|escalate\"] // empty) | .action")"
  if [ -n "$done_as" ]; then
    report "$n" "$row_action" "$done_as" already-done "this tick's action was taken earlier (acted-$STATE_KEY.json)"
    continue
  fi
  # Escalated on this claim already: the issue waits for a person; a new claim starts over.
  if [ "$(acted_get ".issues[\"$n\"].escalated_claim // empty")" = "$claim" ]; then
    report "$n" "$row_action" escalate already-escalated "escalated earlier on this claim; it waits for a person"
    continue
  fi
  # A re-staffed issue flagged again goes straight to the operator: re-staff is once per issue.
  action="$row_action"
  if [ "$action" != escalate ] && [ "$(acted_get ".issues[\"$n\"].restaffed // false")" = true ]; then
    action=escalate
  fi

  diag_file="$DIAG_ALL"
  for d in ${DIAG_FOR[@]+"${DIAG_FOR[@]}"}; do [ "${d%%=*}" = "$n" ] && diag_file="${d#*=}"; done
  if [ -n "$diag_file" ]; then diagnosis="$(cat "$diag_file")"
  else diagnosis="The watchdog judged this worker $verdict: $evidence."; fi
  branch="$( [ -n "$wt" ] && git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  tip="$( [ -n "$wt" ] && git -C "$wt" rev-parse --short HEAD 2>/dev/null || true)"
  deadline="$(date -u -d "@$(( $(date +%s) + WINDOW_MIN * 60 ))" +%H:%MZ 2>/dev/null || date -u -r "$(( $(date +%s) + WINDOW_MIN * 60 ))" +%H:%MZ)"

  case "$action" in
    nudge)
      text="[autocoder progress watchdog] #$n: you look $verdict ($evidence). $(one_line <<<"$diagnosis") Next step: stop repeating that; try a different approach, decompose the issue, or label it blocked and release it. Deadline: one window ($WINDOW_MIN min, by $deadline); with no commit, comment or READY by then the issue is re-staffed."
      if [ "$DRY" = true ]; then report "$n" "$row_action" nudge dry-run "would comment the diagnosis and send ${pane:-<no pane>}: $text"; continue; fi
      if [ -z "$pane" ]; then report "$n" "$row_action" nudge no-pane "no $MUX pane for ${wt:-#$n} in a swarm manifest; nothing sent"; RC=1; continue; fi
      if ! send_pane "$pane" "$text"; then report "$n" "$row_action" nudge send-failed "the prompt to $pane was refused or failed; nothing posted"; RC=1; continue; fi
      issue_comment "$n" --body "🩺 **Progress watchdog: nudge** ($verdict)

$diagnosis

**Evidence:** $evidence
**Spend:** $spend
**Deadline:** one window ($WINDOW_MIN min, by $deadline). With no commit, comment or READY by then, the issue is re-staffed.

🤖 worker-progress-act.sh" >/dev/null 2>&1 || echo "worker-progress-act: #$n: the diagnosis comment could not be posted" >&2
      event progress-nudged "$n" "$wt" verdict="$verdict" pane="$pane"
      acted_put "$n" nudge sent
      report "$n" "$row_action" nudge sent "pane $pane"
      ;;

    refresh)
      [ -n "$wt" ] || { report "$n" "$row_action" refresh no-worktree "no worktree checks out a branch naming #$n"; RC=1; continue; }
      handoff="## Handoff for #$n (context refresh)

The progress watchdog judged this session $verdict: its context could no longer hold the task. This is a
fresh session in the same worktree, on the same branch and claim. Do not start over.

- **Branch:** ${branch:-unknown} at ${tip:-unknown}; $(jq -r '.dirty // "unknown"' <<<"$row") dirty file(s)
- **Last commit:** $(jq -r '.last_commit_at // "none"' <<<"$row"); **last comment:** $(jq -r '.last_comment_at // "none"' <<<"$row")
- **Evidence:** $evidence
- **Spend:** $spend

### Diagnosis
$diagnosis

### Next
Re-read this issue's comments and \`git log\` of the branch, then carry on from the last finished step."
      if [ "$DRY" = true ]; then report "$n" "$row_action" refresh dry-run "would post the handoff and restart $wt${pane:+ (pane $pane)} with '$FIX_CMD $n'"; continue; fi
      gd="$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null || true)"
      [ -n "$gd" ] && printf '%s\n' "$handoff" > "$gd/autocoder-progress-handoff.md"
      issue_comment "$n" --body "♻️ **Progress watchdog: refresh**

$handoff

🤖 worker-progress-act.sh" >/dev/null 2>&1 || echo "worker-progress-act: #$n: the handoff comment could not be posted" >&2
      acted_put "$n" refresh commented
      if out="$(restart_pane "$wt" "$pane" --prompt "$FIX_CMD $n" 2>&1)"; then
        event progress-refreshed "$n" "$wt" verdict="$verdict"
        acted_put "$n" refresh restarted
        report "$n" "$row_action" refresh restarted "$wt, opening with '$FIX_CMD $n'"
      else
        report "$n" "$row_action" refresh restart-failed "handoff posted; the restart failed: $(one_line <<<"$out" | cut -c1-300)"; RC=1
      fi
      ;;

    restaff)
      [ -n "$wt" ] || { report "$n" "$row_action" restaff no-worktree "no worktree checks out a branch naming #$n"; RC=1; continue; }
      if [ "$DRY" = true ]; then report "$n" "$row_action" restaff dry-run "would release #$n, post a handoff, dispatch it to $(basename "$wt") and restart that pane on $DEEP_MODEL"; continue; fi
      issue_release "$n" >/dev/null 2>&1 || echo "worker-progress-act: #$n: the claim could not be released" >&2
      issue_comment "$n" --body "🔁 **Progress watchdog: re-staff** ($verdict)

No progress since the last nudge or refresh. The claim is released and the issue goes to a fresh worker on the deep tier (\`$DEEP_MODEL\`); the previous session is stopped. This is the issue's one re-staff: if the new worker is flagged too, the issue is escalated.

### Diagnosis
$diagnosis

- **Branch:** ${branch:-unknown} at ${tip:-unknown} (kept; the new worker continues from it)
- **Evidence:** $evidence
- **Spend:** $spend

🤖 worker-progress-act.sh" >/dev/null 2>&1 || echo "worker-progress-act: #$n: the handoff comment could not be posted" >&2
      acted_put "$n" restaff released
      problems=""
      out="$("$DISPATCH" "$n" --worktree "$wt" --note "progress re-staff: fresh worker on $DEEP_MODEL" 2>&1)" \
        || problems="dispatch failed: $(one_line <<<"$out" | cut -c1-200)"
      out="$(AUTOCODER_WORKER_MODEL="$DEEP_MODEL" restart_pane "$wt" "$pane" 2>&1)" \
        || problems="${problems:+$problems; }restart failed: $(one_line <<<"$out" | cut -c1-200)"
      event progress-restaffed "$n" "$wt" verdict="$verdict" model="$DEEP_MODEL"
      acted_put "$n" restaff "$( [ -n "$problems" ] && echo partial || echo restaffed)"
      if [ -n "$problems" ]; then report "$n" "$row_action" restaff partial "released and commented; $problems"; RC=1
      else report "$n" "$row_action" restaff restaffed "dispatched to $(basename "$wt"), restarted on $DEEP_MODEL"; fi
      ;;

    escalate)
      why="escalated by the progress watchdog"
      [ "$row_action" != escalate ] && why="flagged again after its one re-staff"
      if [ "$DRY" = true ]; then report "$n" "$row_action" escalate dry-run "would label $LABEL, release working, stop ${wt:-the worker} and notify the operator ($why)"; continue; fi
      body="🚨 **Progress watchdog: escalated** ($verdict, $why)

The worker could not make progress on this issue, so autonomous work stops here and it needs a person (\`/review-blocked\`).

### Diagnosis
$diagnosis

- **Evidence:** $evidence
- **Spend:** $spend
- **Branch:** ${branch:-none} at ${tip:-unknown}

🤖 worker-progress-act.sh"
      if ! issue_escalate "$n" --label "$LABEL" --comment "$body" >/dev/null 2>&1; then
        report "$n" "$row_action" escalate escalate-failed "issue_escalate --label $LABEL failed; nothing changed"; RC=1; continue
      fi
      acted_put "$n" escalate labelled
      problems=""
      if [ -n "$wt" ]; then
        out="$(restart_pane "$wt" "$pane" 2>&1)" || problems="the worker could not be stopped: $(one_line <<<"$out" | cut -c1-200)"
      fi
      msg="autocoder: #$n escalated ($LABEL) by the progress watchdog: $verdict, $why. $spend."
      notify_operator "$msg" >/dev/null 2>&1 || echo "worker-progress-act: no sentinel_notify hook answered; operator, see: $msg" >&2
      event progress-escalated "$n" "$wt" verdict="$verdict" label="$LABEL"
      acted_put "$n" escalate "$( [ -n "$problems" ] && echo partial || echo escalated)"
      if [ -n "$problems" ]; then report "$n" "$row_action" escalate partial "labelled $LABEL; $problems"; RC=1
      else report "$n" "$row_action" escalate escalated "labelled $LABEL, working released${wt:+, $(basename "$wt") restarted}"; fi
      ;;
  esac
done < <(jq -c '.[]' <<<"$ROWS")

exit "$RC"
