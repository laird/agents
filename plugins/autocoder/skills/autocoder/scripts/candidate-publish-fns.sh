#!/usr/bin/env bash
# candidate-publish-fns.sh — opt-in candidate mode for the integration branch's writers (#597).
#
# Off by default. When AUTOCODER_PUBLISH_CANDIDATE_PREFIX and AUTOCODER_PUBLISH_JUDGE_CMD are
# both set, a writer does not push a gated tree straight onto the integration branch. It pushes
# it to refs/heads/<prefix>/<id>, polls the judge until the judge rules on that exact commit, and
# fast-forwards the integration branch to the same commit only on PASS. This is the model a merge
# queue uses: the integration branch moves only to a tree that was judged.
#
# The judge is a shell command, run from the repository with these variables set:
#   AUTOCODER_CANDIDATE_REF     refs/heads/<prefix>/<id>
#   AUTOCODER_CANDIDATE_SHA     the commit under judgement
#   AUTOCODER_CANDIDATE_BRANCH  the integration branch it would land on
#   AUTOCODER_CANDIDATE_REMOTE  the remote
# It prints one verdict line, `::autocoder::judge=PASS::`, `::autocoder::judge=FAIL::` or
# `::autocoder::judge=PENDING::`, alone on its line. Any FAIL line wins (fail closed); otherwise
# the last verdict line counts. On FAIL it may name what failed with one
# `::autocoder::judge-failed=<name>::` line each. A run that exits non-zero or prints
# no verdict is an error; AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS of them in a row, or no verdict
# within AUTOCODER_PUBLISH_JUDGE_TIMEOUT seconds, means the judge could not rule. That is an
# infrastructure refusal, never a pass.
# It runs unattended: its stdin is empty and, where setsid(1) or perl exists, it has no terminal, so
# a judge that asks a question fails at once instead of waiting for an answer (#632).
#
# Configuration (environment):
#   AUTOCODER_PUBLISH_CANDIDATE_PREFIX  e.g. autocoder/candidate (no refs/heads/, no trailing /)
#   AUTOCODER_PUBLISH_JUDGE_CMD         the judge command
#   AUTOCODER_PUBLISH_JUDGE_INTERVAL    seconds between polls (default 30)
#   AUTOCODER_PUBLISH_JUDGE_TIMEOUT     seconds before the judge is declared unable to rule (default 3600)
#   AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS  consecutive judge errors before giving up (default 5)
#   AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT seconds one judge run may take before it counts as an
#                                       error (default 600; needs coreutils timeout)
#
# candidate_publish <repo> <remote> <sha> <branch> <id>
#   rc 0   PASS and the integration branch was fast-forwarded to <sha>
#   rc 10  PASS, but the fast-forward was refused (the branch moved): re-sync and re-gate as
#          for any rejected push
#   rc 20  FAIL: the branch is untouched; CANDIDATE_FAILED holds the judge's failing names
#   rc 30  the judge could not rule (error cap or ceiling): infrastructure, never a pass
#   rc 31  the candidate ref could not be pushed
# INT, TERM or HUP ends the judge's process group and deletes the candidate ref, then reaches the
# caller as if candidate_publish were not there: its trap runs, or it dies of the signal (#635). A
# caller whose trap returns gets rc 30. A signal the caller ignores stays ignored.
# Every outcome deletes the candidate ref (a signal during its push can make the remote create it
# after the delete). CANDIDATE_WHY says what happened. Git network calls
# are bounded like the merge job's own (git_net_long); a judge run is bounded by
# AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT.

if ! declare -F git_net_long >/dev/null 2>&1; then
  # shellcheck source=git-net-fns.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/git-net-fns.sh"
fi

# rc 0 when candidate mode is on.
candidate_mode_on() {
  [ -n "${AUTOCODER_PUBLISH_CANDIDATE_PREFIX:-}" ] && [ -n "${AUTOCODER_PUBLISH_JUDGE_CMD:-}" ]
}

_cand_posint() {  # <value> <default>: the value when it is a positive integer, else the default
  if [[ "$1" =~ ^[1-9][0-9]*$ ]]; then echo "$1"; else echo "$2"; fi
}

_cand_delete_ref() {  # <repo> <remote> <ref> <sha>
  git_net_long -C "$1" push -q "$2" ":$3" --force-with-lease="$3:$4" >/dev/null 2>&1 \
    || { echo "candidate: could not delete $3 on $2 (delete it by hand)" >&2; return 1; }
}

# The functions below share candidate_publish's locals: _cand_sig (the signal that interrupted it,
# or empty), _cand_pid (the background job being waited for, or empty), _cand_reader (the reader of
# the judge's output, or empty), _cand_tmp and _cand_traps.

_cand_ignored() {  # <signal>: rc 0 when the caller ignores it
  case "$_cand_traps" in *"trap -- '' SIG$1"*) return 0 ;; esac
  return 1
}

# The process group a push runs in, once git_net has started it (see _cand_push); fails otherwise.
_cand_push_group() {
  local g
  g=$(cat "$_cand_tmp/push.pgid" 2>/dev/null) && [[ "$g" =~ ^[1-9][0-9]*$ ]] && echo "$g"
}

_cand_signal_group() {  # <signal>: to the job's process group, or the push's own; rc 1 when neither is there
  local g
  kill -s "$1" -- "-$_cand_pid" 2>/dev/null && return 0
  g=$(_cand_push_group) && kill -s "$1" -- "-$g" 2>/dev/null
}

_cand_term() {  # TERM to the job's process group, or to the job alone when it has no group (yet)
  _cand_signal_group TERM && return 0
  # Only a job not yet reaped: a reaped job's pid may belong to another process by now.
  _cand_running "$_cand_pid" && kill -s TERM "$_cand_pid" 2>/dev/null
  return 0
}

# rc 0 while <pid> is a running job of this shell: not reaped, so the pid is still ours.
_cand_running() {
  [ -n "$1" ] || return 1
  case $'\n'"$(jobs -pr)"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac
  return 1
}

_cand_on_signal() {  # <signal>: the trap; ending the job is what makes the wait return
  local i
  _cand_sig="$1"
  [ -n "$_cand_pid" ] || return 0
  # A job forked a moment ago can drop a TERM that comes before it has reset the traps it got
  # from this shell; the wait would then last until the judge ends by itself (#635). Resend it
  # until the job is in its own process group (which takes the TERM) or has ended, for up to 2 s.
  for ((i = 0; i < 20; i++)); do
    _cand_signal_group TERM && return 0
    _cand_running "$_cand_pid" || return 0
    kill -s TERM "$_cand_pid" 2>/dev/null || return 0
    sleep 0.1
  done
}

# Wait for <pid>; returns its status, or over 128 at once when a signal arrives. Bash runs a trap
# only after a foreground command ends, so what can take long runs in the background under wait.
_cand_wait() {
  local rc=130
  while [ -z "$_cand_sig" ]; do
    rc=0; wait "$1" || rc=$?
    # Over 128 may also mean that another of the caller's traps cut the wait short.
    { [ "$rc" -gt 128 ] && kill -0 "$1" 2>/dev/null; } || break
  done
  return "$rc"
}

_cand_sleep() {
  sleep "$1" & _cand_pid=$!
  [ -z "$_cand_sig" ] || _cand_term   # the signal came before _cand_pid was set
  _cand_wait "$_cand_pid" || true
  [ -n "$_cand_sig" ] || _cand_pid=""
}

# Run the judge once: its output goes to $_cand_tmp/out, its status is the return code. Output that
# could not be read in full is an error: a FAIL line may be in the part that is missing.
_cand_judge() {
  local rc=0 read_rc=0
  # A pipe, not a plain file: the output ends when the last writer exits, not when the judge's shell
  # does, so a late FAIL line is never missed.
  rm -f "$_cand_tmp/pipe"
  : > "$_cand_tmp/out" && mkfifo "$_cand_tmp/pipe" || return 1
  # The pipe is opened first: were the reader to fail before that, the judge would wait for it forever.
  cat < "$_cand_tmp/pipe" > "$_cand_tmp/out" & _cand_reader=$!
  (
    # Bash starts a background command with INT and QUIT ignored; the judge must not inherit that.
    for s in INT QUIT; do _cand_ignored "$s" || trap - "$s"; done
    cd "$repo" || exit 1
    export AUTOCODER_CANDIDATE_REF="$ref" AUTOCODER_CANDIDATE_SHA="$sha" \
      AUTOCODER_CANDIDATE_BRANCH="$branch" AUTOCODER_CANDIDATE_REMOTE="$remote"
    exec ${runner[@]+"${runner[@]}"} bash -c "$AUTOCODER_PUBLISH_JUDGE_CMD"
  ) </dev/null >"$_cand_tmp/pipe" 2>&1 & _cand_pid=$!
  [ -z "$_cand_sig" ] || _cand_term   # the signal came before _cand_pid was set
  _cand_wait "$_cand_pid" || rc=$?
  _cand_wait "$_cand_reader" || read_rc=$?
  [ -z "$_cand_sig" ] || return 130   # _cand_interrupted ends what is left
  _cand_pid="" _cand_reader=""
  [ "$read_rc" -eq 0 ] || { echo "candidate: the judge's output could not be read in full" >&2; return 1; }
  return "$rc"
}

# Push <refspec>; its output goes to $_cand_tmp/push. A signal ends the push and returns over 128.
_cand_push() {
  local rc=0
  [ -z "$_cand_sig" ] || return 130   # never start a push after a request to stop
  rm -f "$_cand_tmp/push.pgid"
  (
    # git_net runs the push in a process group of its own, a new session under setsid or perl, led
    # by a subshell of this one. Whichever of these it starts first records its pid, which is that
    # group's id: a signal to _cand_pid alone would leave the push running, to land its ref after the
    # publisher has gone (#713). With no timeout(1), git runs here, in _cand_pid itself.
    if command -v timeout >/dev/null 2>&1; then
      # The pid of the process that is about to exec; bash 3.2 (macOS) has no BASHPID.
      _cand_lead() {
        local me="${BASHPID:-}"
        [ -n "$me" ] || me=$(exec sh -c 'echo "$PPID"')
        echo "$me" > "$_cand_tmp/push.pgid"
      }
      for c in setsid perl timeout; do eval "$c() { _cand_lead; exec $c \"\$@\"; }"; done
    else
      git() { exec git "$@"; }
    fi
    git_net_long -C "$repo" push -q "$remote" "$1"
  ) </dev/null >"$_cand_tmp/push" 2>&1 & _cand_pid=$!
  [ -z "$_cand_sig" ] || _cand_term   # the signal came before _cand_pid was set
  _cand_wait "$_cand_pid" || rc=$?
  [ -n "$_cand_sig" ] || { _cand_pid=""; rm -f "$_cand_tmp/push.pgid"; }
  return "$rc"
}

_cand_done() {  # <rc>: delete the candidate ref, then return <rc>; a signal does not stop the delete
  _cand_pid=""
  _cand_delete_ref "$repo" "$remote" "$ref" "$sha" &
  _cand_wait $! || true
  return "$1"
}

# After a signal: delete the candidate ref while the job winds down, then kill what is left of it.
# Bounded to about 3 s, because whoever sent the signal may follow it with SIGKILL after 5 (the
# sentinel) or 10 (the train), and the caller's own cleanup still has to run. A delete that needs
# longer carries on in the background.
_cand_interrupted() {  # returns 30
  local n=0 deleter left p g
  CANDIDATE_WHY="interrupted by SIG$_cand_sig: ${1:-$ref was not ruled on; $branch untouched}"
  AUTOCODER_GIT_TIMEOUT_LONG=30 _cand_delete_ref "$repo" "$remote" "$ref" "$sha" </dev/null >/dev/null 2>&1 & deleter=$!
  while :; do
    left=""
    if [ -n "$_cand_pid" ] && _cand_signal_group 0; then
      left=1; [ "$n" -lt 3 ] || _cand_signal_group KILL
    fi
    # A push that took the signal before it had its group got only the TERM to _cand_pid, which
    # does not reach it. Its group is the push alone, so a TERM again is harmless, and a push that
    # ignores TERM is killed at the bound like the rest (#713).
    if g=$(_cand_push_group) && kill -s 0 -- "-$g" 2>/dev/null; then
      left=1
      if [ "$n" -ge 3 ]; then kill -s KILL -- "-$g" 2>/dev/null; else kill -s TERM -- "-$g" 2>/dev/null; fi
    fi
    # A job that is still starting has no group yet, and may have dropped the first TERM: bash loses
    # a signal that reaches a subshell before its traps are reset. Signal it again. Only while it
    # runs: a pid that was reaped may belong to another program by now.
    for p in "$_cand_pid" "$_cand_reader"; do
      _cand_running "$p" || continue
      if [ "$n" -ge 3 ]; then kill -s KILL "$p" 2>/dev/null
      elif [ "$p" = "$_cand_reader" ] || [ -z "$left" ]; then kill -s TERM "$p" 2>/dev/null; fi
      left=1
    done
    [ "$n" -lt 3 ] || break
    [ -n "$left" ] || kill -0 "$deleter" 2>/dev/null || break
    sleep 1; n=$((n + 1))
  done
  return 30
}

candidate_publish() {
  local _cand_sig="" _cand_pid="" _cand_reader="" _cand_tmp _cand_traps s rc=0 monitor=""
  CANDIDATE_FAILED="" CANDIDATE_WHY="" CANDIDATE_REF=""
  _cand_tmp=$(mktemp -d) || { CANDIDATE_WHY="could not make a temporary directory"; return 31; }
  # Through a file, not $(trap -p): a subshell may not show its parent's traps. The last line proves
  # that all of it was written; without it, restoring would drop the caller's traps.
  { trap -p INT QUIT TERM HUP; echo "# end"; } > "$_cand_tmp/traps" 2>/dev/null || true
  _cand_traps=$(<"$_cand_tmp/traps")
  case "$_cand_traps" in
    *"# end") ;;
    *) rm -rf "$_cand_tmp"; CANDIDATE_WHY="could not write to the temporary directory"; return 31 ;;
  esac
  # With job control on, setsid(1) would fork and the judge's exit status would be lost.
  case $- in *m*) monitor=1; set +m ;; esac
  for s in INT TERM HUP; do _cand_ignored "$s" || trap "_cand_on_signal $s" "$s"; done
  _cand_publish "$@" || rc=$?
  rm -rf "$_cand_tmp"
  for s in INT TERM HUP; do _cand_ignored "$s" || trap - "$s"; done
  eval "$_cand_traps"
  [ -z "$monitor" ] || set -m
  [ -z "$_cand_sig" ] || kill -s "$_cand_sig" "${BASHPID:-$$}"
  return "$rc"
}

_cand_publish() {  # candidate_publish without its signal handling
  local repo="$1" remote="$2" sha="$3" branch="$4" id="$5"
  local prefix="${AUTOCODER_PUBLISH_CANDIDATE_PREFIX%/}" ref out rc verdict errors=0 deadline
  local interval timeout max_errors run_timeout
  local -a runner=()
  run_timeout=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT:-}" 600)
  if command -v timeout >/dev/null 2>&1; then runner=(timeout -k 5 "$run_timeout"); fi
  # timeout(1) moves the judge to a background process group, where a read of the terminal stops
  # it until the limit. In a session of its own, opening /dev/tty fails instead (#632), and the
  # judge's process group is the pid we started, which a signal can end (#635). The session wraps
  # timeout, not the judge, so the limit still ends the judge's whole group.
  # Not python3: it would hand the judge an ignored SIGPIPE and a changed LC_CTYPE. macOS has
  # perl but no setsid(1). Without job control a background command is never a group leader, so
  # setsid(1) execs it in place and does not fork.
  if command -v setsid >/dev/null 2>&1; then
    runner=(setsid ${runner[@]+"${runner[@]}"})
  elif command -v perl >/dev/null 2>&1; then
    runner=(perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV; exit 127' ${runner[@]+"${runner[@]}"})
  fi
  interval=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_INTERVAL:-}" 30)
  timeout=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_TIMEOUT:-}" 3600)
  max_errors=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS:-}" 5)
  prefix="${prefix#refs/heads/}"
  ref="refs/heads/${prefix}/${id}"
  CANDIDATE_REF="$ref"

  if ! git -C "$repo" check-ref-format "$ref"; then
    CANDIDATE_WHY="candidate ref '$ref' is not a valid ref name (check AUTOCODER_PUBLISH_CANDIDATE_PREFIX)"
    return 31
  fi
  if ! _cand_push "$sha:$ref"; then
    [ -z "$_cand_sig" ] || { _cand_interrupted; return; }
    CANDIDATE_WHY="could not push the candidate $ref: $(tr '\n' ' ' < "$_cand_tmp/push")"
    return 31
  fi
  echo "candidate: pushed ${sha:0:10} to $ref; judging before $branch moves" >&2

  deadline=$(( $(date +%s) + timeout ))
  while :; do
    [ -z "$_cand_sig" ] || { _cand_interrupted; return; }
    rc=0; _cand_judge || rc=$?
    [ -z "$_cand_sig" ] || { _cand_interrupted; return; }
    out=$(tr -d '\r' < "$_cand_tmp/out") || rc=1
    verdict=$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*::autocoder::judge=(PASS|FAIL|PENDING)::[[:space:]]*$/\1/p')
    # Not `printf | grep -q`: grep stops at the first match, and under the caller's pipefail the
    # SIGPIPE that gives printf would make a FAIL look like no match (#642).
    case $'\n'"$verdict"$'\n' in
      *$'\nFAIL\n'*) verdict=FAIL ;;
      *) verdict=${verdict##*$'\n'} ;;
    esac
    if [ "$rc" -ne 0 ] || [ -z "$verdict" ]; then
      errors=$((errors + 1))
      echo "candidate: judge error $errors/$max_errors (exit $rc, verdict ${verdict:-none}): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')" >&2
      if [ "$errors" -ge "$max_errors" ]; then
        CANDIDATE_WHY="the judge could not rule on $ref: $errors consecutive errors (last exit $rc)"
        _cand_done 30; return
      fi
    else
      errors=0
      case "$verdict" in
        PASS)
          if _cand_push "$sha:refs/heads/$branch"; then
            CANDIDATE_WHY="judge PASS on ${sha:0:10}; $branch fast-forwarded"
            _cand_done 0; return
          fi
          [ -z "$_cand_sig" ] || { _cand_interrupted "judge PASS on ${sha:0:10}; $branch may have moved to it"; return; }
          CANDIDATE_WHY="judge PASS on ${sha:0:10}, but $branch did not fast-forward: $(tr '\n' ' ' < "$_cand_tmp/push")"
          _cand_done 10; return ;;
        FAIL)
          CANDIDATE_FAILED=$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*::autocoder::judge-failed=(.+)::[[:space:]]*$/\1/p' | tr ' ' '_' | paste -sd' ' -)
          CANDIDATE_WHY="judge FAIL on ${sha:0:10}${CANDIDATE_FAILED:+: $CANDIDATE_FAILED}; $branch untouched"
          _cand_done 20; return ;;
      esac
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      CANDIDATE_WHY="the judge did not rule on $ref within ${timeout}s (AUTOCODER_PUBLISH_JUDGE_TIMEOUT)"
      _cand_done 30; return
    fi
    _cand_sleep "$interval"
  done
}
