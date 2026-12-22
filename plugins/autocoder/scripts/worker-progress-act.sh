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
#             label and release), and a deadline of one window. A headless worker (the row's
#             `heartbeat.mode`) is never typed at: its pane holds a loop, not a session. The comment then
#             carries the next step too, and the loop's next session reads it. Event `progress-nudged`.
#   refresh   CONTEXT_SATURATED. Writes a handoff from the row's evidence and the diagnosis (posted on
#             the issue and kept in <worktree git dir>/autocoder-progress-handoff.md), then restarts the
#             session fresh in the same worktree on the same model (restart-worker.sh) with
#             `/autocoder:fix N` as its opening prompt. Same issue, claim and branch. "Same model" is the
#             swarm's worker model (restart-worker.sh resolves it), not one read from the running session.
#             A shell-loop worker takes no opening prompt (restart-worker.sh exits 3 for one): it is
#             restarted without it, as restaff does, and its loop resumes the claimed issue (#696).
#             A headless worker's pane is not restarted (restart-worker.sh would bring it back as an
#             interactive session, #702): only the agent session its loop runs is stopped, and the loop's
#             next session resumes the claim.
#             Event `progress-refreshed`.
#   restaff   No progress the tick after a nudge or refresh. Dispatches the issue to the same worktree
#             through dispatch-issue.sh first (that keeps every other gate off it), then releases the
#             claim, restarts the pane as a fresh worker on the deep tier (managerModel:
#             AUTOCODER_MANAGER_MODEL, MANAGER_MODEL, .autocoder.json, else opus), which stops the original
#             session, and posts a handoff comment (diagnosis, branch and its tip). The restart exports the
#             model into the pane, so that worker stays on the deep tier for later issues until its next
#             restart. Once per issue: this script remembers it, and any later flag of a re-staffed issue
#             (a nudge, refresh or re-staff row: the new claim starts the ladder afresh) escalates instead.
#             A headless worker is not restarted (#702): only its loop's session is stopped, and the loop's
#             next session takes the dispatch, on the loop's own model. Event `progress-restaffed`.
#   escalate  A re-staffed worker flagged again, the hard ceiling, or a P0/P1 at the first flag. Labels
#             the issue (--escalate-label: too-complex, the default, or needs-design) with the diagnosis
#             and the spend through issue_escalate, which releases `working` in the same step; restarts
#             the pane so the stuck session stops (its fresh loop cannot take a blocked issue; for a headless
#             worker only the loop's session is stopped, #702); and raises
#             it to the operator: the blocking label puts it in /review-blocked, and the project's
#             notify hook (sentinel_notify in .autocoder/sentinel-hooks.sh) is called when it has one.
#             Event `progress-escalated`.
#
# AGENT: every restart passes the agent of the swarm manifest that lists the worktree (--session's manifest
#   first), as ctl-resume.sh does, so a worker on another CLI comes back on that CLI (#702). With no such
#   manifest restart-worker.sh picks the agent itself.
#
# IDEMPOTENCE: each step of an action (send, comment, dispatch, release, restart, label, stop, notify) is
#   recorded once it succeeds, under the issue, its claim and the ladder's `acted_at` (acted-<repo>.json in
#   the watchdog's state directory). A rerun over the same rows skips the steps that succeeded and retries
#   the rest; a row whose every step succeeded does nothing. The event is recorded when the action
#   completes. One run at a time (a lock beside the record); a record that is not JSON is refused.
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
# Exit status: 0 every action done (or nothing to do); 1 a step failed (its row is `partial` and names it;
# a rerun retries it) or another run holds the lock; 2 bad usage, unreadable rows or a corrupt record.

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
# shellcheck source=worker-heartbeat-lib.sh
source "$SCRIPT_DIR/worker-heartbeat-lib.sh"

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
WINDOW_MIN="$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[2]); import progress_ladder as pl; print(int(pl.load_config(sys.argv[1])["window_min"]))' "$REPO/.autocoder.json" "$SCRIPT_DIR" 2>/dev/null || echo 90)"

config_str() { # config_str <key>: a string from .autocoder.json, else nothing
  python3 -I -c 'import json,sys
try: v = json.load(open(sys.argv[1])).get(sys.argv[2], "")
except Exception: v = ""
print(v if isinstance(v, str) else "")' "$REPO/.autocoder.json" "$1" 2>/dev/null || true
}
DEEP_MODEL="${AUTOCODER_MANAGER_MODEL:-${MANAGER_MODEL:-}}"
[ -n "$DEEP_MODEL" ] || DEEP_MODEL="$(config_str managerModel)"
[ -n "$DEEP_MODEL" ] || DEEP_MODEL=opus

# ── the record of actions done ───────────────────────────────────────────────
# {"version": 1, "issues": {"<n>": {"done": {"<claim>|<acted_at>|<action>": {...}},   the whole action
#                                   "steps": {"<claim>|<acted_at>|<action>|<step>": "<at>"},  each step
#                                   "restaffed": bool, "escalated_claim": "<claim>"}}}
# A step is recorded once it succeeded; a rerun of the same row skips those and retries the rest.
# An action is done only when every step of it succeeded.
if [ -f "$ACTED" ] && ! jq -e 'type == "object"' "$ACTED" >/dev/null 2>&1; then
  die "the record $ACTED is not a JSON object; move it aside to start afresh (it holds which issues were re-staffed)"
fi
# One run at a time per repository: two runs over the same rows would both act. A lock older than an
# hour is a run that died, and is taken over.
LOCK="$ACTED.lock"
if [ "$DRY" != true ]; then
  mkdir -p "$STATE_DIR" || die "cannot make $STATE_DIR"
  if ! mkdir "$LOCK" 2>/dev/null; then
    if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
      rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || { echo "worker-progress-act: another run holds $LOCK; nothing done" >&2; exit 1; }
    else
      echo "worker-progress-act: another run holds $LOCK; nothing done" >&2; exit 1
    fi
  fi
  trap 'rmdir "$LOCK" 2>/dev/null' EXIT
fi
acted_q() { # acted_q <jq filter> [jq args...]: the filter over the record ({} when none), raw output
  local filter="$1"; shift
  if [ -f "$ACTED" ]; then jq -r "$@" "$filter" "$ACTED"; else jq -rn "$@" "{} | $filter"; fi
}
acted_set() { # acted_set <jq update> [jq args...]: apply an update to the record, atomically
  [ "$DRY" = true ] && return 0
  local update="$1" tmp; shift
  mkdir -p "$STATE_DIR" || return 1
  tmp="$(mktemp "$STATE_DIR/.acted.XXXXXX")" || return 1
  if acted_q ".version = 1 | .issues //= {} | .issues[\$n] //= {\"done\": {}, \"steps\": {}, \"restaffed\": false} | $update" \
       --arg n "$n" --arg key "$key" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$@" > "$tmp"; then
    mv "$tmp" "$ACTED"
  else
    rm -f "$tmp"; return 1
  fi
}
step_done() { [ -n "$(acted_q '.issues[$n].steps[$k] // empty' --arg n "$n" --arg k "$key|$action|$1")" ]; }
step_put() { acted_set '.issues[$n].steps[$key + "|" + $a + "|" + $s] = $at' --arg a "$action" --arg s "$1"; }
action_put() { # action_put <result>: this row's action is complete
  acted_set '.issues[$n].done[$key + "|" + $a] = {"action": $a, "result": $r, "at": $at}
             | if $a == "restaff" then .issues[$n].restaffed = true else . end' --arg a "$action" --arg r "$1"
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

agent_of_worktree() { # agent_of_worktree <wt>: the agent of the swarm manifest that lists <wt> as a worker
  local wt="$1" f files=()
  # --session names the swarm; its manifest is asked first, then every other one of the repository.
  [ -n "$SESSION" ] && files+=("$REPO/.autocoder/swarm/$SESSION.json")
  for f in "$REPO"/.autocoder/swarm/*.json; do files+=("$f"); done
  for f in ${files[@]+"${files[@]}"}; do
    [ -f "$f" ] || continue
    python3 -I - "$f" "$wt" <<'PY' 2>/dev/null && return 0
import json, os, sys
path, wt = sys.argv[1:]
d = json.load(open(path))
agent = d.get("agent")
if agent not in ("claude", "codex", "gemini", "droid", "pi", "grok"):
    sys.exit(1)
for w in d.get("workers", []):
    if os.path.realpath(str(w.get("worktree") or "")) == os.path.realpath(wt):
        print(agent); sys.exit(0)
sys.exit(1)
PY
  done
  return 1
}

restart_pane() { # restart_pane <worktree> <pane> [--prompt TEXT]; extra env comes from the caller
  local wt="$1" pane="$2" agent; shift 2
  local args=(--worktree "$wt" --mux "$MUX")
  [ -n "$pane" ] && [ "$MUX" = tmux ] && args+=(--pane "$pane")
  [ -n "$SESSION" ] && args+=(--session "$SESSION")
  # The swarm's own agent, as ctl-resume.sh passes it: without it restart-worker.sh picks one itself
  # (quota_launch_agent), and a worker on another CLI could come back on a different agent (#702).
  agent="$(agent_of_worktree "$wt" || true)"
  [ -n "$agent" ] && args+=(--agent "$agent")
  "$RESTART" "${args[@]}" "$@"
}

stop_session() { # stop_session <worktree> <issue>: end the agent session a headless loop runs for the issue (#702)
  # The loop itself is left running: restart-worker.sh would replace it with an interactive session. The
  # loop sees a failed pass and starts its next session from its gate, which resumes the claim (refresh),
  # takes the dispatch (re-staff) or cannot take the blocked issue (escalate).
  if [ -n "${AUTOCODER_PROGRESS_STOP:-}" ]; then $AUTOCODER_PROGRESS_STOP "$1" "$2"; return; fi
  local hb loop pids p stopped="" alive=""
  hb="$(heartbeat_read "$1")" || { echo "no live heartbeat for $1: no session to stop"; return 0; }
  [ "$(jq -r .mode <<<"$hb")" = headless ] || { echo "the heartbeat for $1 is not headless; not stopping it"; return 1; }
  # An issue left unnamed counts as this one, as the watchdog reads it (worker-progress-watchdog.sh).
  case "$(jq -r '.issue // empty' <<<"$hb")" in ""|"$2") ;; *) echo "the loop in $1 is on another issue, not #$2: no session to stop"; return 0 ;; esac
  loop="$(jq -r .pid <<<"$hb")"
  # The loop's descendants that are agent CLIs (claim-owner.sh's _co_is_agent); never the loop itself.
  pids="$(ps -e -o pid=,ppid= 2>/dev/null | awk -v root="$loop" '
    { parent[$1] = $2; order[NR] = $1 }
    END { for (i = 1; i <= NR; i++) { p = order[i]; q = parent[p]; hops = 0
            while (q != "" && q > 1 && hops++ < 64) { if (q == root) { print p; break } q = parent[q] } } }')"
  for p in $pids; do
    _co_is_agent "$p" || continue
    kill -TERM "$p" 2>/dev/null && stopped="$stopped $p"
  done
  # An agent that ignores SIGTERM for 5 s gets SIGKILL; one still alive after that is a failed step.
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    alive=""; for p in $stopped; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    [ -n "$alive" ] || break; sleep 0.5
  done
  if [ -n "${alive:-}" ]; then
    for p in $alive; do kill -KILL "$p" 2>/dev/null || true; done
    sleep 0.5
    for p in $alive; do kill -0 "$p" 2>/dev/null && { echo "agent process $p of the headless loop $loop would not stop"; return 1; }; done
  fi
  echo "stopped the session of the headless loop $loop:${stopped:- none was running}"
}

restart_with_fix() { # restart_with_fix <worktree> <pane> <issue>: a fresh session opening with /fix N
  local out rc=0
  out="$(restart_pane "$1" "$2" --prompt "$FIX_CMD $3" 2>&1)" || rc=$?
  # Exit 3: a shell-loop worker, which refuses an opening prompt. Its loop resumes the claim (#696).
  if [ "$rc" -eq 3 ]; then restart_pane "$1" "$2"; return; fi
  [ -z "$out" ] || printf '%s\n' "$out"
  return "$rc"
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
  headless="$(jq -r '(.heartbeat | objects | .mode) == "headless"' <<<"$row")"   # empty with no heartbeat
  claim="$(jq -r '.claimed_at // "-" | tostring' <<<"$row")"
  key="$claim|$(jq -r '.acted_at // .tick // "-" | tostring' <<<"$row")"

  # This tick's action (or the escalation it became) already complete: a rerun does nothing.
  done_as="$(acted_q '.issues[$n].done | (.[$k + "|" + $r] // .[$k + "|escalate"] // empty) | .action' --arg n "$n" --arg k "$key" --arg r "$row_action")"
  if [ -n "$done_as" ]; then
    report "$n" "$row_action" "$done_as" already-done "this tick's action was taken earlier (acted-$STATE_KEY.json)"
    continue
  fi
  action="$row_action"
  # Escalated on this claim already (by another tick): the issue waits for a person; a new claim starts over.
  if [ -z "$(acted_q '.issues[$n].steps[$k + "|escalate|label"] // empty' --arg n "$n" --arg k "$key")" ] \
     && [ "$(acted_q '.issues[$n].escalated_claim // empty' --arg n "$n")" = "$claim" ]; then
    report "$n" "$row_action" escalate already-escalated "escalated earlier on this claim; it waits for a person"
    continue
  fi
  # A re-staffed issue flagged again goes straight to the operator: re-staff is once per issue. A
  # re-staff of this very row that is only part done is finished instead.
  if [ "$action" != escalate ] && [ "$(acted_q '.issues[$n].restaffed // false' --arg n "$n")" = true ] \
     && ! { [ "$action" = restaff ] && step_done dispatch; }; then
    action=escalate
  fi

  diag_file="$DIAG_ALL"
  for d in ${DIAG_FOR[@]+"${DIAG_FOR[@]}"}; do [ "${d%%=*}" = "$n" ] && diag_file="${d#*=}"; done
  if [ -n "$diag_file" ]; then diagnosis="$(cat "$diag_file")"
  else diagnosis="The watchdog judged this worker $verdict: $evidence."; fi
  branch="$( [ -n "$wt" ] && git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  tip="$( [ -n "$wt" ] && git -C "$wt" rev-parse --short HEAD 2>/dev/null || true)"
  deadline="$(date -u -d "@$(( $(date +%s) + WINDOW_MIN * 60 ))" +%H:%MZ 2>/dev/null || date -u -r "$(( $(date +%s) + WINDOW_MIN * 60 ))" +%H:%MZ)"
  problems=""
  fail_step() { problems="${problems:+$problems; }$1"; }
  # run_step <name> <command...>: once per row; a failure is noted and retried by the next run
  run_step() {
    local name="$1" out; shift
    step_done "$name" && return 0
    if out="$("$@" 2>&1)"; then step_put "$name"; return 0; fi
    fail_step "$name failed: $(one_line <<<"$out" | cut -c1-200)"
    return 1
  }
  finish() { # finish <done-result> <detail>: the action complete, or partial with the failed steps
    if [ -z "$problems" ]; then
      action_put "$1"; report "$n" "$row_action" "$action" "$1" "$2"
    else
      report "$n" "$row_action" "$action" partial "$problems (a rerun retries the failed steps)"; RC=1
    fi
  }

  case "$action" in
    nudge)
      next_step="stop repeating that; try a different approach, decompose the issue, or label it blocked and release it."
      text="[autocoder progress watchdog] #$n: you look $verdict ($evidence). $(one_line <<<"$diagnosis") Next step: $next_step Deadline: one window ($WINDOW_MIN min, by $deadline); with no commit, comment or READY by then the issue is re-staffed."
      how=""; nudged_pane="$pane"
      if [ "$headless" = true ]; then
        nudged_pane=headless
        how="
**Next step:** $next_step This worker is headless, so nothing was typed at its pane; its next session reads this comment."
        if [ "$DRY" = true ]; then report "$n" "$row_action" nudge dry-run "would comment the diagnosis only (headless worker, nothing is typed at a pane)"; continue; fi
      fi
      if [ "$DRY" = true ]; then report "$n" "$row_action" nudge dry-run "would comment the diagnosis and send ${pane:-<no pane>}: $text"; continue; fi
      if [ "$headless" != true ]; then
        if [ -z "$pane" ] && ! step_done send; then report "$n" "$row_action" nudge no-pane "no $MUX pane for ${wt:-#$n} in a swarm manifest; nothing sent"; RC=1; continue; fi
        run_step send send_pane "$pane" "$text" || { report "$n" "$row_action" nudge send-failed "$problems; nothing posted"; RC=1; continue; }
      fi
      run_step comment issue_comment "$n" --body "🩺 **Progress watchdog: nudge** ($verdict)

$diagnosis

**Evidence:** $evidence
**Spend:** $spend
**Deadline:** one window ($WINDOW_MIN min, by $deadline). With no commit, comment or READY by then, the issue is re-staffed.$how

🤖 worker-progress-act.sh"
      [ -n "$problems" ] || event progress-nudged "$n" "$wt" verdict="$verdict" pane="$nudged_pane"
      if [ "$headless" = true ]; then finish commented "headless worker, nothing typed at a pane"; else finish sent "pane $pane"; fi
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
      if [ "$DRY" = true ]; then
        if [ "$headless" = true ]; then report "$n" "$row_action" refresh dry-run "would post the handoff and stop the headless loop's session in $wt (the loop starts a fresh one; its pane is not restarted)"
        else report "$n" "$row_action" refresh dry-run "would post the handoff and restart $wt${pane:+ (pane $pane)} with '$FIX_CMD $n'"; fi
        continue
      fi
      gd="$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null || true)"
      [ -n "$gd" ] && printf '%s\n' "$handoff" > "$gd/autocoder-progress-handoff.md"
      # The handoff is on the issue before the session it is for starts.
      if run_step comment issue_comment "$n" --body "♻️ **Progress watchdog: refresh**

$handoff

🤖 worker-progress-act.sh"; then
        # A headless worker's pane holds a hand-started loop; restart-worker.sh would replace it with an
        # interactive session (#702). Only its session is stopped: the loop's next one resumes the claim.
        if [ "$headless" = true ]; then run_step restart stop_session "$wt" "$n" || true
        else run_step restart restart_with_fix "$wt" "$pane" "$n" || true; fi
      fi
      if [ "$headless" = true ]; then
        [ -n "$problems" ] || event progress-refreshed "$n" "$wt" verdict="$verdict" pane=headless
        finish restarted "$wt, the headless loop's session stopped; its next session resumes the claim"
      else
        [ -n "$problems" ] || event progress-refreshed "$n" "$wt" verdict="$verdict"
        finish restarted "$wt, a fresh session on the same claim"
      fi
      ;;

    restaff)
      [ -n "$wt" ] || { report "$n" "$row_action" restaff no-worktree "no worktree checks out a branch naming #$n"; RC=1; continue; }
      if [ "$DRY" = true ]; then
        if [ "$headless" = true ]; then report "$n" "$row_action" restaff dry-run "would dispatch #$n to $(basename "$wt"), release the claim, stop the headless loop's session and post a handoff (its pane is not restarted)"
        else report "$n" "$row_action" restaff dry-run "would dispatch #$n to $(basename "$wt"), release the claim, restart that pane on $DEEP_MODEL and post a handoff"; fi
        continue
      fi
      # A headless worker's pane holds a hand-started loop: restart-worker.sh would replace it with an
      # interactive session (#702). Only its session is stopped; the loop's next one takes the dispatch,
      # on the loop's own model.
      staffed="a fresh worker on the deep tier (\`$DEEP_MODEL\`) in the same worktree; the previous session is stopped"
      [ "$headless" = true ] && staffed="this worktree's headless loop, whose next session takes it (on the loop's own model: a headless worker's pane is not restarted); the previous session is stopped"
      # Dispatch first: the dispatch file keeps every other worker's gate off the issue before the claim
      # is released (dispatch-issue.sh accepts a `working` issue whose branch the target is on). The
      # re-staff counts from here, so a part-done re-staff is still the issue's one.
      if run_step dispatch "$DISPATCH" "$n" --worktree "$wt" --note "progress re-staff: fresh worker on $DEEP_MODEL"; then
        acted_set '.issues[$n].restaffed = true' || true
        run_step release issue_release "$n" || true
        if [ "$headless" = true ]; then run_step restart stop_session "$wt" "$n" || true
        else AUTOCODER_WORKER_MODEL="$DEEP_MODEL" run_step restart restart_pane "$wt" "$pane" || true; fi
        run_step comment issue_comment "$n" --body "🔁 **Progress watchdog: re-staff** ($verdict)

No progress since the last nudge or refresh. The claim is released and the issue is dispatched to $staffed. This is the issue's one re-staff: if the new worker is flagged too, the issue is escalated.

### Diagnosis
$diagnosis

- **Branch:** ${branch:-unknown} at ${tip:-unknown} (kept; the new worker continues from it)
- **Evidence:** $evidence
- **Spend:** $spend

🤖 worker-progress-act.sh" || true
      fi
      [ -n "$problems" ] || event progress-restaffed "$n" "$wt" verdict="$verdict" model="$DEEP_MODEL"
      if [ "$headless" = true ]; then finish restaffed "dispatched to $(basename "$wt"), claim released, the headless loop's session stopped"
      else finish restaffed "dispatched to $(basename "$wt"), claim released, restarted on $DEEP_MODEL"; fi
      ;;

    escalate)
      why="escalated by the progress watchdog"
      [ "$row_action" != escalate ] && why="flagged again after its one re-staff"
      if [ "$DRY" = true ]; then report "$n" "$row_action" escalate dry-run "would label $LABEL, release working, $( [ "$headless" = true ] && echo "stop the headless loop's session in ${wt:-its worktree}" || echo "stop ${wt:-the worker}") and notify the operator ($why)"; continue; fi
      body="🚨 **Progress watchdog: escalated** ($verdict, $why)

The worker could not make progress on this issue, so autonomous work stops here and it needs a person (\`/review-blocked\`).

### Diagnosis
$diagnosis

- **Evidence:** $evidence
- **Spend:** $spend
- **Branch:** ${branch:-none} at ${tip:-unknown}

🤖 worker-progress-act.sh"
      # The label and the release of `working` are one step (issue_escalate); nothing else runs without it.
      if ! run_step label issue_escalate "$n" --label "$LABEL" --comment "$body"; then
        report "$n" "$row_action" escalate escalate-failed "$problems; nothing changed"; RC=1; continue
      fi
      acted_set '.issues[$n].escalated_claim = $c' --arg c "$claim" || true
      # A headless worker is not restarted (#702): only its session stops, and the loop's next one cannot
      # take a blocked issue.
      if [ -n "$wt" ] && [ "$headless" = true ]; then run_step stop stop_session "$wt" "$n" || true
      elif [ -n "$wt" ]; then run_step stop restart_pane "$wt" "$pane" || true; fi
      msg="autocoder: #$n escalated ($LABEL) by the progress watchdog: $verdict, $why. $spend."
      if ! step_done notify; then
        if notify_operator "$msg" >/dev/null 2>&1; then step_put notify
        else echo "worker-progress-act: no sentinel_notify hook answered; operator, see: $msg" >&2; step_put notify; fi
      fi
      [ -n "$problems" ] || event progress-escalated "$n" "$wt" verdict="$verdict" label="$LABEL"
      if [ "$headless" = true ]; then finish escalated "labelled $LABEL, working released, the headless loop's session stopped"
      else finish escalated "labelled $LABEL, working released${wt:+, $(basename "$wt") restarted}"; fi
      ;;
  esac
done < <(jq -c '.[]' <<<"$ROWS")

exit "$RC"
