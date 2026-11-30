#!/bin/bash
# merge-queue-fns.sh — one landing at a time per integration branch per host (#189).
#
# WHY:
#   Every fix-loop worker launches its own merge job the moment it finishes. Jobs on one
#   host used to fetch the integration tip, gate, and push all at once, so every overlap but
#   the first to push ended in `! [rejected] (non-fast-forward)`, a "Re-sync origin/<branch>
#   into <feature> (push retry N)" merge commit, often a second gate, and sometimes a
#   conflict escalation between two branches that had each gated green on their own.
#
#   merge-to-integration.sh now takes this queue's lock BEFORE it fetches the integration
#   tip and holds it until the push is verified. Jobs behind it wait, and each one syncs
#   onto the tip only when its turn comes, by which point every earlier landing on this
#   host is already on the remote. Two jobs on one host can no longer race each other's
#   push. A push from another host can still reject; the existing re-sync-and-retry loop
#   handles that case as before.
#
# KEY:
#   The lock is per (origin URL, integration branch), not per checkout, so two clones of
#   one repo for the same user on a host share a queue (the lock lives in the per-user
#   temp root, autocoder_tmp_root, #213), and two branches of one repo do not. Without
#   an origin URL it falls back to the repo id (repo-id-fns.sh).
#
#   <tmp-root>/autocoder-land-<key>.lock    flock(1) target
#   <tmp-root>/autocoder-land-<key>.holder  "issue #N pid P since T" for logs
#
# WHO HOLDS THE LOCK:
#   Not the job. A small holder subshell opens the lock file, flocks it, and then only
#   watches the job's pid; the job never has the descriptor, so nothing it spawns (the gate,
#   git's auto-gc, an ssh ControlPersist master, a credential daemon, a hook that forks) can
#   inherit the lock and keep the queue blocked after the job is gone. Release kills the
#   holder; if the job dies any other way, the holder notices within a second and exits,
#   and the kernel drops the flock with it.
#
# The holder file is a label for logs only, and may be stale after a crash or written by
# someone else; it is read as one sanitised line and never trusted, and written by
# mktemp + mv so a symlink planted at its predictable name is replaced, not followed.
#
# SETTINGS (environment):
#   AUTOCODER_MERGE_QUEUE       1 (default) queue landings for the WHOLE job: the lock is taken
#                               before the first fetch and held until the push is verified, so
#                               jobs on one host gate one after the other.
#                               push: the PUSH WINDOW only. Jobs gate side by side and queue for
#                               the push; the second to push is rejected once, re-syncs onto the
#                               first's landing under the lock and pushes. For a priority job
#                               (a hotfix) that must not wait a whole gate behind an ordinary
#                               one, and for a host whose push is already serialized by a lease.
#                               0 lands immediately, as before (no queue at all).
#   AUTOCODER_MERGE_QUEUE_WAIT  seconds to wait for the lock (default 7200; 0 = forever).
#                               On timeout the job lands unqueued and says so: a stuck
#                               holder must not strand every later merge on the host.

MERGE_QUEUE_HELD=0
MERGE_QUEUE_LOCK=""
MERGE_QUEUE_PID=""
MERGE_QUEUE_DIR=""

# merge_queue_key <dir> <integration-branch>: a short stable id for the lock name.
merge_queue_key() {
  local dir="$1" branch="$2" url
  url=$(git -C "$dir" remote get-url origin 2>/dev/null || echo "")
  url="${url%/}"; url="${url%.git}"
  if [ -z "$url" ]; then
    url="repo:$(autocoder_repo_id "$dir" 2>/dev/null || echo unknown)"
  fi
  printf '%s\n%s\n' "$url" "$branch" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16
}

# _merge_queue_holder_name: who holds the lock, as one sanitised printable line.
_merge_queue_holder_name() {
  local h
  h=$(head -n1 "${MERGE_QUEUE_LOCK%.lock}.holder" 2>/dev/null | tr -cd '[:print:]' | cut -c1-80)
  printf '%s' "${h:-another merge job}"
}

# merge_queue_acquire <dir> <integration-branch> <issue>: waits for this host's landing
# lock on the branch. Always returns 0; when it could not queue it says why and carries on.
# merge_queue_mode: whole (default), push, or off, from AUTOCODER_MERGE_QUEUE; an unknown
# value is the default, said once.
merge_queue_mode() {
  case "${AUTOCODER_MERGE_QUEUE:-1}" in
    0|off|no|false) echo off ;;
    push|push-window) echo push ;;
    1|whole|yes|true|'') echo whole ;;
    *) echo "⚠️  AUTOCODER_MERGE_QUEUE=${AUTOCODER_MERGE_QUEUE}: unknown; 1 (whole job), push (push window) or 0 (off). Using the whole-job queue." >&2; echo whole ;;
  esac
}

merge_queue_acquire() {
  local dir="$1" branch="$2" issue="$3" root key wait owner announced=0 tmp rc polls=0
  MERGE_QUEUE_HELD=0
  if [ "$(merge_queue_mode)" = off ]; then
    echo "ℹ️  Landing queue off (AUTOCODER_MERGE_QUEUE=0); landing without waiting for other jobs on this host."
    return 0
  fi
  if ! command -v flock >/dev/null 2>&1; then
    echo "⚠️  flock not found; landing without the host queue (a sibling push may still race this one)."
    return 0
  fi
  declare -F autocoder_tmp_root >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/repo-id-fns.sh"
  if ! root=$(autocoder_tmp_root); then
    echo "⚠️  No private temp directory; landing without the host queue."
    return 0
  fi
  key=$(merge_queue_key "$dir" "$branch")
  MERGE_QUEUE_LOCK="${root}/autocoder-land-${key}.lock"
  wait="${AUTOCODER_MERGE_QUEUE_WAIT:-7200}"
  [[ "$wait" =~ ^[0-9]+$ ]] || wait=7200
  # Private 0700 dir for the holder's handshake files.
  if ! MERGE_QUEUE_DIR=$(mktemp -d "${root}/autocoder-land-${key}.XXXXXX" 2>/dev/null); then
    echo "⚠️  Could not create a queue scratch dir under ${root}; landing without the host queue."
    MERGE_QUEUE_DIR=""; return 0
  fi
  owner="${BASHPID:-$$}"

  (
    exec 8>>"$MERGE_QUEUE_LOCK" || exit 3
    if ! flock -n 8; then
      : > "$MERGE_QUEUE_DIR/waiting"
      # Wait in a background flock on the same fd (the lock belongs to the open file
      # description, so it stays ours after flock exits) and watch it, so a stopped or
      # killed owner never leaves an orphaned `flock -w` waiter holding a place in the
      # queue (#226). A TERM to this holder (merge_queue_release) stops the waiter too.
      fpid=""
      trap '[ -n "$fpid" ] && kill "$fpid" 2>/dev/null; exit 1' TERM   # before the launch: no window
      if [ "$wait" -eq 0 ]; then flock 8 & else flock -w "$wait" 8 & fi
      fpid=$!
      while kill -0 "$fpid" 2>/dev/null; do
        kill -0 "$owner" 2>/dev/null || { kill "$fpid" 2>/dev/null; exit 1; }
        sleep 0.5 8>&-
      done
      wait "$fpid" || exit 1
      trap - TERM
    fi
    # Name ourselves before anything else, so a waiter that arrives now can say whom it waits on.
    if tmp=$(mktemp "${MERGE_QUEUE_LOCK%.lock}.holder.XXXXXX" 2>/dev/null); then
      { printf 'issue #%s (pid %s, since %s)\n' "$issue" "$owner" "$(date +%H:%M:%S)" > "$tmp" \
        && mv -f "$tmp" "${MERGE_QUEUE_LOCK%.lock}.holder"; } 2>/dev/null || rm -f "$tmp"
    fi
    : > "$MERGE_QUEUE_DIR/held"
    while kill -0 "$owner" 2>/dev/null; do sleep 1 8>&-; done
    # The owner died without releasing (SIGKILL): tidy what it would have removed.
    rm -f "${MERGE_QUEUE_LOCK%.lock}.holder"; rm -rf "$MERGE_QUEUE_DIR"
  ) </dev/null >/dev/null 2>&1 &
  MERGE_QUEUE_PID=$!

  while kill -0 "$MERGE_QUEUE_PID" 2>/dev/null && [ ! -e "$MERGE_QUEUE_DIR/held" ]; do
    # Announce once we know we wait; give the holder a moment to name itself first.
    if [ "$announced" -eq 0 ] && [ -e "$MERGE_QUEUE_DIR/waiting" ] \
       && { [ -s "${MERGE_QUEUE_LOCK%.lock}.holder" ] || [ "$polls" -ge 10 ]; }; then
      echo "⏳ Queued: $(_merge_queue_holder_name) is landing on '${branch}' from this host; waiting for it to push ($(date +%H:%M:%S))"
      announced=1
    fi
    polls=$((polls + 1))
    sleep 0.2
  done

  if [ ! -e "$MERGE_QUEUE_DIR/held" ]; then
    wait "$MERGE_QUEUE_PID" 2>/dev/null; rc=$?
    if [ "$rc" -eq 3 ]; then
      echo "⚠️  Could not open ${MERGE_QUEUE_LOCK}; landing without the host queue."
    else
      echo "⚠️  Still queued after ${wait}s behind $(_merge_queue_holder_name); landing without the host queue (the push retry loop still guards the race)."
    fi
    rm -rf "$MERGE_QUEUE_DIR"; MERGE_QUEUE_DIR=""; MERGE_QUEUE_PID=""
    return 0
  fi
  [ "$announced" -eq 1 ] && echo "▶️  Our turn to land on '${branch}' ($(date +%H:%M:%S))"
  MERGE_QUEUE_HELD=1
  return 0
}

# merge_queue_train_hold <dir> <feature-branch> <issue>: should this solo job leave its landing
# to the next merge train (#460, #387 option 3)? Returns 0 when it should, with the reason in
# MERGE_QUEUE_TRAIN_NOTE: a train is live, a daemon runs to launch the next one, and the next plan
# would take the item (merge-train.py next-train), so landing alone
# now would publish between the train's gate and its push and cost the train a re-sync and a
# re-gate. Returns 1 otherwise (no live train, a lane-labelled item, a red's fix, a documents-only
# diff, an item the train cannot see), and whenever the question cannot be answered: a train
# that cannot be asked never strands a landing. A train's own gate (AUTOCODER_LANDING_BATCH set)
# is the train, and AUTOCODER_TRAIN_JOIN=0 turns the check off.
MERGE_QUEUE_TRAIN_NOTE=""
merge_queue_train_hold() {
  local dir="$1" feature="$2" issue="$3" here out rc err
  MERGE_QUEUE_TRAIN_NOTE=""
  [ -n "${AUTOCODER_LANDING_BATCH:-}" ] && return 1
  case "${AUTOCODER_TRAIN_JOIN:-1}" in 0|off|no|false) return 1 ;; esac
  [ -n "$issue" ] && [ -n "$feature" ] || return 1
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$here/merge-train.py" ] && command -v python3 >/dev/null 2>&1 || return 1
  # The question runs under the host's landing lock, so it is bounded (AUTOCODER_TRAIN_JOIN_TIMEOUT, default
  # 180 s: the tracker's own retry pauses fit inside it). Its stderr is kept apart, so a warning never
  # spoils the verdict line or reaches the issue comment.
  declare -F autocoder_tmp_root >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/repo-id-fns.sh"
  err=$(mktemp "$(autocoder_tmp_root 2>/dev/null || echo "${TMPDIR:-/tmp}")/merge-train-join.err.XXXXXX" 2>/dev/null || echo /dev/null)
  if command -v timeout >/dev/null 2>&1; then
    out=$(timeout "${AUTOCODER_TRAIN_JOIN_TIMEOUT:-180}" python3 "$here/merge-train.py" --repo "$dir" --no-fetch next-train --issue "$issue" --branch "$feature" 2>"$err"); rc=$?
  else
    out=$(python3 "$here/merge-train.py" --repo "$dir" --no-fetch next-train --issue "$issue" --branch "$feature" 2>"$err"); rc=$?
  fi
  out=$(printf '%s\n' "$out" | grep -m1 -E $'^(join|land)\t')
  case "$rc:${out%%$'\t'*}" in
    0:join) MERGE_QUEUE_TRAIN_NOTE="${out#*$'\t'}"; [ "$err" != /dev/null ] && rm -f "$err"; return 0 ;;
    1:land) [ "$err" != /dev/null ] && rm -f "$err"; return 1 ;;
  esac
  echo "⚠️  Could not ask the merge train whether #${issue} should join its next train (exit ${rc}: $(tr '\n' ' ' <"$err" 2>/dev/null | tail -c 300)); landing as configured."
  [ "$err" != /dev/null ] && rm -f "$err"
  return 1
}

# merge_queue_release: lets the next job on this host land. Safe to call more than once,
# and from an EXIT trap.
merge_queue_release() {
  # Held: drop our name. Still waiting (a job stopped mid-queue, #226): stop the holder,
  # whose TERM trap also stops its flock waiter, so nothing keeps our place in the queue.
  if [ "${MERGE_QUEUE_HELD:-0}" = "1" ]; then
    rm -f "${MERGE_QUEUE_LOCK%.lock}.holder" 2>/dev/null || true
  fi
  MERGE_QUEUE_HELD=0
  if [ -n "${MERGE_QUEUE_PID:-}" ]; then
    kill "$MERGE_QUEUE_PID" 2>/dev/null || true
    wait "$MERGE_QUEUE_PID" 2>/dev/null || true
  fi
  if [ -n "${MERGE_QUEUE_DIR:-}" ]; then rm -rf "$MERGE_QUEUE_DIR"; fi
  MERGE_QUEUE_PID=""; MERGE_QUEUE_DIR=""
  return 0
}
