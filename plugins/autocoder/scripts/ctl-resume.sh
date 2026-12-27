#!/usr/bin/env bash
#
# ctl-resume.sh — autocoder-ctl's `resume` verb: start a stopped swarm again from
# its manifest (#457).
#
# Sourced by autocoder-ctl.sh, never run on its own. It reports through ctl_ok /
# ctl_fail / ctl_usage; stdout belongs to the dispatcher.
#
#   resume [--repo R] [--session S] [--prompt-wait S]
#
# `stop-swarm` closes the panes and marks the manifest `stopped`, keeping its
# topology: agent, multiplexer and the worker slots with their worktrees. `resume`
# reads that manifest and, holding a per-swarm lock so two resumes never race:
#
#   1. checks it: agent, multiplexer and every worker's number and worktree;
#   2. marks it `resuming` (the idle sentinel holds a `stopped` swarm, #457);
#   3. under tmux, opens the session if it is gone, so the sentinel adds a
#      manager window to it instead of bootstrapping a fresh, worker-less manifest;
#   4. starts each worker slot that has no live agent, in its own worktree, through
#      restart-worker.sh (under tmux, in a pane of the swarm's own session). The branch, uncommitted edits and claims stay. What it
#      sends follows the reboot-recovery rules (manager-resume Step 4b,
#      worktree-issue.sh): a `claimed` issue goes back to its worktree as a
#      dispatch the loop's first tick resumes; an `open` or `unknown` one gets
#      `/fix N` for that issue only (a shell-loop agent, which takes no typed
#      prompt, gets a dispatch), so an unanswered tracker never leads to a fresh
#      claim; a `closed` or issue-less worktree gets the plain loop. A slot
#      whose worktree is gone, or that worktree-issue.sh does not list, is left
#      stopped and reported as failed. A `paused` slot stays paused;
#   5. starts the manager through `idle-sentinel.sh --once` (a wake file), which
#      starts none while one is alive;
#   6. reports the pending trust or consent prompts on what it started. It never
#      answers one.
#
# Everything already running is left alone and reported as such, so a second
# resume, or a retry after a partial failure, starts only what is still missing.
# The manifest ends `running` when nothing failed, else `partial`.
#
# Test hooks: AUTOCODER_CTL_RESTART_CMD (restart-worker.sh),
# AUTOCODER_CTL_RESUME_SENTINEL_CMD (idle-sentinel.sh),
# AUTOCODER_CTL_RESUME_ISSUES_CMD (worktree-issue.sh),
# AUTOCODER_CTL_RESUME_DISPATCH_CMD (dispatch-issue.sh).

_ctlr_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The swarm verbs' helpers: _ctls_root, _ctls_pick, _ctls_prompts.
# shellcheck source=ctl-swarm.sh
source "${_ctlr_DIR}/ctl-swarm.sh"

# Agent process names a worker pane runs.
AUTOCODER_CTL_AGENT_NAMES="${AUTOCODER_CTL_AGENT_NAMES:-claude codex gemini droid pi grok}"

_ctlr_pid_cwd() {
  if [ -d /proc/self ]; then readlink "/proc/$1/cwd" 2>/dev/null
  else lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1; fi
}

# True when a worker runs with its working directory in <dir>. A worker is an agent
# CLI, found by its command name or the first two words of its command line as
# claim-owner.sh's _co_is_agent does (`node /…/bin/gemini`, a versioned claude
# binary), or a shell-loop driver (`bash …/codex-fix-loop.sh`), which is alive
# between agent runs when no agent process exists.
_ctlr_agent_in() {  # <dir>
  local dir="$1" pid comm args w n hit cwd names=" $AUTOCODER_CTL_AGENT_NAMES "
  while read -r pid comm args; do
    [ -n "$pid" ] || continue
    hit=false
    case "$names" in *" ${comm##*/} "*) hit=true ;; esac
    if ! $hit; then
      n=0
      for w in $args; do
        w="${w##*/}"
        # A loop driver only when a shell runs it: an editor on the file is not one.
        case "$w" in *-fix-loop.sh) case "${comm##*/}" in bash|sh|zsh|dash) hit=true; break ;; esac ;; esac
        if [ "$n" -lt 2 ]; then case "$names" in *" $w "*) hit=true; break ;; esac; fi
        n=$((n + 1)); [ "$n" -ge 3 ] && break
      done
    fi
    $hit || continue
    cwd=$(_ctlr_pid_cwd "$pid") || continue
    case "$cwd" in "$dir"|"$dir"/*) return 0 ;; esac
  done < <(ps -eo pid=,comm=,args= 2>/dev/null)
  return 1
}

# True when the swarm's manager runs: the manifest's pid with its start time, or
# a process carrying the session's manager marker (as the sentinel checks).
_ctlr_manager_alive() {
  local pid start cur
  pid=$(jq -r '.manager.pid // empty' "$_S_MANIFEST" 2>/dev/null)
  start=$(jq -r '.manager.pid_start_time // empty' "$_S_MANIFEST" 2>/dev/null)
  if [[ "$pid" =~ ^[0-9]+$ ]] && cur=$(process_start_time "$pid") \
     && { [ -z "$start" ] || [ "$cur" = "$start" ]; }; then
    return 0
  fi
  manager_pid_by_marker "$_S_SESSION" >/dev/null 2>&1
}

# Problems that make the manifest unusable for a resume, one per line.
_ctlr_invalid() {
  jq -r --arg root "$_S_ROOT" '
    [ (if (.agent // "") | IN("claude","codex","gemini","droid","pi","grok") then empty
       else "agent is \(.agent // "missing" | tojson)" end),
      (if (.mux // "") | IN("tmux","cmux","herdr") then empty
       else "mux is \(.mux // "missing" | tojson)" end),
      (if (.workers | type) == "array" then empty else "workers is not a list" end),
      ((.workers // []) | if type == "array" then .[] else empty end
        | if type != "object" then "a worker entry is not an object"
          elif (.number | type) != "number" or .number < 1 or .number != (.number | floor)
            then "worker \(.number | tojson) has no valid number"
          elif (.worktree | type) != "string" or (.worktree | startswith("/") | not)
            then "worker \(.number) has no absolute worktree path"
          else empty end),
      ([(.workers // []) | if type == "array" then .[] else empty end | objects | .number]
        | group_by(.) | map(select(length > 1) | "worker \(.[0]) is listed twice") | .[])
    ] | .[]' "$_S_MANIFEST" 2>/dev/null || echo "the manifest is not valid JSON"
}

# Record a started worker's pane and state, under the manifest lock.
_ctlr_set_worker_unlocked() {  # <manifest> <number> <field> <pane>
  python3 -I - "$1" "$2" "$3" "$4" "$(now_utc_iso)" <<'PY'
import json, os, sys, tempfile
path, number, field, pane, ts = sys.argv[1:]
with open(path, encoding="utf-8") as f:
    data = json.load(f)
for w in data.get("workers", []):
    if isinstance(w, dict) and w.get("number") == int(number):
        if field and pane:
            w[field] = pane
        w["state"] = "started"
        w["stateUpdatedAt"] = ts
fd, tmp = tempfile.mkstemp(prefix=".manifest.", suffix=".json", dir=os.path.dirname(path))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
}

# Run a helper with no terminal; its output goes to stderr. Sets _R_RC and _R_LAST.
_ctlr_run() {  # <dir> <cmd> [args...]
  local dir="$1" log; shift
  log=$(mktemp "${TMPDIR:-/tmp}/autocoder-ctl-resume.XXXXXX") || { _R_RC=1; _R_LAST="cannot create a temp file"; return; }
  (cd "$dir" && source "${_ctlr_DIR}/mux-send-lib.sh" \
     && export AUTOCODER_CONSENT_PATTERN="$AUTOCODER_CONSENT_PATTERN|$AUTOCODER_CTL_TRUST_PATTERN|$AUTOCODER_CTL_CONSENT_PATTERN" \
     && "$@") </dev/null >"$log" 2>&1 3>&- 8>&-; _R_RC=$?
  cat "$log" >&2
  _R_LAST=$(grep -v '^[[:space:]]*$' "$log" | tail -n 1 | sed 's/\x1b\[[0-9;]*m//g')
  rm -f "$log"
}

# fd 8 is the resume lock and fd 3 the result (autocoder-ctl.sh): no child keeps
# either, least of all a tmux server or an agent it starts.
_ctlr_tmux() { run_with_timeout "$AUTOCODER_MUX_TIMEOUT_SECONDS" tmux "$@" 3>&- 8>&-; }

# One worker slot. Appends a JSON object to _R_WORKERS.
_ctlr_worker() {  # <number> <worktree> <state> <commandMode>
  local n="$1" wt="$2" wstate="$3" mode="$4" row issue istate cmd prompt="" dispatched=false status reason="" pane=""
  _ctlr_add() {  # <status> [reason]
    _R_WORKERS+=("$(jq -cn --argjson n "$n" --arg wt "$wt" --arg status "$1" --arg reason "${2:-}" \
      --arg issue "${issue:-}" --arg istate "${istate:-}" --arg pane "$pane" --argjson dispatched "$dispatched" \
      '{number: $n, worktree: $wt, status: $status,
        issue: ($issue | tonumber? // null), issue_state: (if $istate == "" then null else $istate end),
        dispatched: $dispatched, pane: (if $pane == "" then null else $pane end),
        reason: (if $reason == "" then null else $reason end)}')")
  }
  if [ ! -d "$wt" ]; then _ctlr_add failed "the worktree $wt is gone; not recreating it"; return; fi
  wt=$(cd "$wt" && pwd -P)
  if [ "$wstate" = paused ]; then _ctlr_add skipped "paused in the manifest"; return; fi
  if _ctlr_agent_in "$wt"; then _ctlr_add already_running; return; fi

  row=$(awk -F'\t' -v w="$wt" '$1 == w' <<<"$_R_ISSUES" | head -n 1)
  if [ -z "$row" ]; then
    _ctlr_add failed "worktree-issue.sh does not list $wt, so its claim cannot be checked; not starting it"; return
  fi
  IFS=$'\t' read -r _ _ issue istate cmd <<<"$row"
  [ "$issue" = "-" ] && issue=""
  case "$istate" in
    claimed)
      # The loop's first tick resumes the dispatch, then keeps looping.
      _ctlr_run "$_S_ROOT" "${AUTOCODER_CTL_RESUME_DISPATCH_CMD:-${_ctlr_DIR}/dispatch-issue.sh}" "$issue" --worktree "$wt"
      [ "$_R_RC" -eq 0 ] || { _ctlr_add failed "dispatch-issue.sh $issue failed: $_R_LAST"; return; }
      dispatched=true ;;
    open|unknown)
      # The worker resumes that issue, never a fresh pick. An interactive agent is
      # sent /fix N. A shell-loop agent takes no typed prompt (restart-worker.sh
      # refuses --prompt for it), so the issue goes to its loop as a dispatch, which
      # fails while the tracker cannot answer: the slot is then reported failed and a
      # retry tries again.
      if [ "$mode" = agent-input ]; then
        prompt="$cmd"
      else
        _ctlr_run "$_S_ROOT" "${AUTOCODER_CTL_RESUME_DISPATCH_CMD:-${_ctlr_DIR}/dispatch-issue.sh}" "$issue" --worktree "$wt"
        [ "$_R_RC" -eq 0 ] || { _ctlr_add failed "a shell-loop $_S_AGENT worker cannot be sent /fix $issue, and dispatch-issue.sh $issue failed: $_R_LAST"; return; }
        dispatched=true
      fi ;;
    closed|none) ;;
    *) _ctlr_add failed "worktree-issue.sh reported state '$istate'"; return ;;
  esac

  # --session: the manifest is this swarm's, whose name need not be <agent>-<project> (#475).
  local args=(--worktree "$wt" --mux "$_S_MUX" --agent "$_S_AGENT" --session "$_S_SESSION")
  if [ "$_S_MUX" = tmux ]; then
    # A pane of the swarm's own session in the worktree, else a new window there.
    # Never another session's pane: after a stop, that is likely a person's own
    # shell or editor in the worktree, and restart-worker.sh kills what a pane runs.
    # The actual tmux session is always named by swarm_session_safe, never by
    # _S_SESSION as the manifest recorded it: a manifest from before #754's fix
    # may still carry a raw # there, which --session above must keep (it is the
    # lookup key restart-worker.sh and remove-worker.sh use), but tmux itself
    # only ever answers to the safe form.
    local tp tmux_sess
    tmux_sess=$(swarm_session_safe "$_S_SESSION")
    tp=$(_ctlr_tmux list-panes -s -t "=$tmux_sess" -F '#{pane_current_path}|#{pane_id}' 2>/dev/null \
      | awk -F'|' -v w="$wt" '$1 == w {print $2; exit}')
    [ -n "$tp" ] || tp=$(_ctlr_tmux new-window -d -P -F '#{pane_id}' -t "=$tmux_sess:" -n "wt$n" -c "$(tmux_dir_arg "$wt")" 2>/dev/null)
    [ -n "$tp" ] || { _ctlr_add failed "could not open a tmux window for worker $n"; return; }
    args+=(--pane "$tp")
  fi
  [ -n "$prompt" ] && args+=(--prompt "$prompt")
  _ctlr_run "$wt" "${AUTOCODER_CTL_RESTART_CMD:-${_ctlr_DIR}/restart-worker.sh}" "${args[@]}"
  if [ "$_R_RC" -ne 0 ]; then _ctlr_add failed "restart-worker.sh exited $_R_RC: $_R_LAST"; return; fi

  local field=""
  case "$_R_LAST" in
    *"tmux pane "*)       pane=${_R_LAST#*tmux pane };       field=tmuxTarget ;;
    *"cmux workspace "*)  pane=${_R_LAST#*cmux workspace };  field=cmuxWorkspace ;;
    *"herdr pane "*)      pane=${_R_LAST#*herdr pane };      field=herdrPane ;;
  esac
  pane=${pane%% *}
  _manifest_with_lock "$_S_MANIFEST" _ctlr_set_worker_unlocked "$_S_MANIFEST" "$n" "$field" "$pane" \
    || echo "ctl resume: could not record worker $n's pane in the manifest" >&2
  _ctlr_add started
}

ctl_verb_resume() {
  local repo="" session="" wait="$AUTOCODER_CTL_PROMPT_WAIT"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo|--session|--prompt-wait)
        [ $# -ge 2 ] || { ctl_usage "resume: $1 needs a value"; return; }
        case "$1" in --repo) repo="$2" ;; --session) session="$2" ;; --prompt-wait) wait="$2" ;; esac
        shift 2 ;;
      *) ctl_usage "usage: resume [--repo <path>] [--session <name>] [--prompt-wait S]"; return ;;
    esac
  done
  [ -z "$session" ] || _ctls_is_session "$session" || { ctl_usage "resume: '$session' is not a session name"; return; }
  _ctls_nonneg "$wait" || { ctl_usage "resume: --prompt-wait must be a whole number of seconds"; return; }

  _ctls_libs
  _ctls_root "$repo" || return
  _ctls_pick "$session" || return

  # _S_SESSION is the manifest's own key; a manifest from before #754's fix may
  # still carry a raw # there. tmux itself only ever answers to the safe form
  # (swarm_session_safe is idempotent on an already-safe name).
  local tmux_sess
  tmux_sess=$(swarm_session_safe "$_S_SESSION")

  local problems
  problems=$(_ctlr_invalid)
  if [ -n "$problems" ]; then
    ctl_fail "$_S_ROOT" "$(jq -cn --arg session "$_S_SESSION" --arg manifest "$_S_MANIFEST" --arg p "$problems" \
      '{session: $session, manifest: $manifest, resumed: false,
        reason: "the manifest cannot be resumed from", problems: ($p | split("\n"))}')" --json
    return
  fi

  # One resume per swarm at a time: a second one fails at once rather than racing
  # the first and starting a duplicate.
  local lock="${_S_MANIFEST%.json}.resume.lock"
  exec 8>"$lock" || { ctl_fail "$_S_ROOT" "cannot open the resume lock $lock"; return; }
  if ! flock -n 8; then
    exec 8>&-
    ctl_fail "$_S_ROOT" "$(jq -cn --arg session "$_S_SESSION" \
      '{session: $session, resumed: false, reason: "another resume of this swarm is in progress; retry when it finishes"}')" --json
    return
  fi

  local was
  was=$(jq -r '.state // ""' "$_S_MANIFEST")
  manifest_set_state "$_S_MANIFEST" resuming \
    || { exec 8>&-; ctl_fail "$_S_ROOT" "could not mark the manifest resuming"; return; }

  local made_session=false
  if [ "$_S_MUX" = tmux ] && ! _ctlr_tmux has-session -t "=$tmux_sess" 2>/dev/null; then
    # A placeholder window, closed once real windows exist.
    if _ctlr_tmux new-session -d -s "$tmux_sess" -n resume -c "$(tmux_dir_arg "$_S_ROOT")" >/dev/null 2>&1; then
      made_session=true
    fi
  fi

  _R_ISSUES=$(AUTOCODER_AGENT="$_S_AGENT" "${AUTOCODER_CTL_RESUME_ISSUES_CMD:-${_ctlr_DIR}/worktree-issue.sh}" \
    --project "$_S_ROOT" </dev/null 2>/dev/null 3>&- 8>&-) || _R_ISSUES=""
  # Rows name worktrees as git lists them; compare real paths.
  _R_ISSUES=$(while IFS=$'\t' read -r p rest; do
      [ -n "$p" ] || continue
      printf '%s\t%s\n' "$(cd "$p" 2>/dev/null && pwd -P || printf '%s' "$p")" "$rest"
    done <<<"$_R_ISSUES")

  _R_WORKERS=()
  # A worker's command mode is in its entry; an entry without one gets its agent's
  # usual mode (claude, gemini and grok take typed prompts).
  local n wt wstate mode
  while IFS=$'\t' read -r n wt wstate mode; do
    [ -n "$n" ] && _ctlr_worker "$n" "$wt" "$wstate" "$mode"
  done < <(jq -r '(.agent) as $a | .workers | sort_by(.number)[]
      | [.number, .worktree, (.state // ""),
         (.commandMode // (if ($a | IN("claude","gemini","grok")) then "agent-input" else "shell" end))] | @tsv' "$_S_MANIFEST")

  local manager reason_m=""
  if _ctlr_manager_alive; then
    manager=already_running
  else
    mkdir -p "$_S_ROOT/.autocoder" && : > "$_S_ROOT/.autocoder/wake"
    _ctlr_run "$_S_ROOT" env AUTOCODER_SESSION="$_S_SESSION" AUTOCODER_AGENT="$_S_AGENT" AUTOCODER_MUX="$_S_MUX" AUTOCODER_REBOOT_RECOVER=1 \
      "${AUTOCODER_CTL_RESUME_SENTINEL_CMD:-${_ctlr_DIR}/idle-sentinel.sh}" --once --project "$_S_ROOT"
    if _ctlr_manager_alive; then
      manager=started
    else
      manager=failed
      reason_m="no manager is running after idle-sentinel.sh --once (exit $_R_RC): $_R_LAST"
    fi
  fi

  if $made_session && [ "$(_ctlr_tmux list-windows -t "=$tmux_sess" 2>/dev/null | grep -c .)" -gt 1 ]; then
    _ctlr_tmux kill-window -t "=$tmux_sess:resume" >/dev/null 2>&1 || true
  fi

  local workers failed
  workers=$(printf '%s\n' "${_R_WORKERS[@]+"${_R_WORKERS[@]}"}" | jq -cs 'map(select(. != null))')
  failed=$(jq -n --argjson w "$workers" --arg m "$manager" '[$w[] | select(.status == "failed")] | length + (if $m == "failed" then 1 else 0 end)')
  manifest_set_state "$_S_MANIFEST" "$([ "$failed" -eq 0 ] && echo running || echo partial)" \
    || echo "ctl resume: could not set the manifest's final state" >&2
  exec 8>&-

  # Prompts on what this resume started; never answered.
  local prompts
  prompts=$( {
      [ "$manager" = started ] && jq -r --arg mux "$_S_MUX" '.manager // {}
        | ({tmux: .tmuxTarget, cmux: .cmuxWorkspace, herdr: .herdrPane}[$mux] // empty) | "manager\u001f\u001f" + .' \
        "$_S_MANIFEST" 2>/dev/null
      jq -r '.[] | select(.status == "started" and .pane != null) | "worker\u001f\(.number)\u001f\(.pane)"' <<<"$workers"
    } | _ctls_prompts "$_S_MUX" "$wait")

  local detail
  detail=$(jq -cn --arg session "$_S_SESSION" --arg manifest "$_S_MANIFEST" --arg agent "$_S_AGENT" --arg mux "$_S_MUX" \
    --arg was "$was" --arg state "$(jq -r '.state // ""' "$_S_MANIFEST" 2>/dev/null)" \
    --arg manager "$manager" --arg reason_m "$reason_m" --argjson workers "$workers" --argjson prompts "$prompts" \
    '{session: $session, manifest: $manifest, agent: $agent, mux: $mux,
      previous_state: (if $was == "" then null else $was end), state: $state,
      manager: {status: $manager, reason: (if $reason_m == "" then null else $reason_m end)},
      workers: $workers,
      started: [$workers[] | select(.status == "started") | .number],
      already_running: [$workers[] | select(.status == "already_running") | .number],
      skipped: [$workers[] | select(.status == "skipped") | .number],
      failed: [$workers[] | select(.status == "failed") | .number],
      resumed: ($manager != "failed" and ([$workers[] | select(.status == "failed")] | length == 0)),
      retry_safe: true,
      prompts: $prompts, prompts_pending: ($prompts | length > 0)}')
  if [ "$failed" -ne 0 ]; then ctl_fail "$_S_ROOT" "$detail" --json; return; fi
  ctl_ok "$_S_ROOT" "$detail" --json
}
