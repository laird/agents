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
# It runs unattended: its stdin is empty, and under timeout(1) it has no terminal, so a judge that
# asks a question fails at once instead of waiting for an answer (#632).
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
# Every outcome deletes the candidate ref. CANDIDATE_WHY says what happened. Git network calls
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

_cand_delete_ref() {  # <repo> <remote> <ref> <sha>: never fatal
  git_net_long -C "$1" push -q "$2" ":$3" --force-with-lease="$3:$4" >/dev/null 2>&1 \
    || echo "candidate: could not delete $3 on $2 (delete it by hand)" >&2
}

candidate_publish() {
  local repo="$1" remote="$2" sha="$3" branch="$4" id="$5"
  local prefix="${AUTOCODER_PUBLISH_CANDIDATE_PREFIX%/}" ref out rc verdict errors=0 deadline
  local interval timeout max_errors run_timeout
  local -a runner=()
  run_timeout=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_RUN_TIMEOUT:-}" 600)
  if command -v timeout >/dev/null 2>&1; then
    runner=(timeout -k 5 "$run_timeout")
    # timeout(1) moves the judge to a background process group, where a read of the terminal stops
    # it until the limit. In a session of its own, opening /dev/tty fails instead (#632). The
    # session wraps timeout, not the judge, so the limit still ends the judge's whole group.
    # Not python3: it would hand the judge an ignored SIGPIPE and a changed LC_CTYPE. macOS has
    # perl but no setsid(1). $(...) below never makes the command a group leader, so setsid(1)
    # execs it in place and does not fork.
    if command -v setsid >/dev/null 2>&1; then
      runner=(setsid "${runner[@]}")
    elif command -v perl >/dev/null 2>&1; then
      runner=(perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV; exit 127' "${runner[@]}")
    fi
  fi
  interval=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_INTERVAL:-}" 30)
  timeout=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_TIMEOUT:-}" 3600)
  max_errors=$(_cand_posint "${AUTOCODER_PUBLISH_JUDGE_MAX_ERRORS:-}" 5)
  prefix="${prefix#refs/heads/}"
  ref="refs/heads/${prefix}/${id}"
  CANDIDATE_FAILED="" CANDIDATE_WHY="" CANDIDATE_REF="$ref"

  if ! git -C "$repo" check-ref-format "$ref"; then
    CANDIDATE_WHY="candidate ref '$ref' is not a valid ref name (check AUTOCODER_PUBLISH_CANDIDATE_PREFIX)"
    return 31
  fi
  if ! out=$(git_net_long -C "$repo" push -q "$remote" "$sha:$ref" 2>&1); then
    CANDIDATE_WHY="could not push the candidate $ref: $(printf '%s' "$out" | tr '\n' ' ')"
    return 31
  fi
  echo "candidate: pushed ${sha:0:10} to $ref; judging before $branch moves" >&2

  deadline=$(( $(date +%s) + timeout ))
  while :; do
    out=$(cd "$repo" && AUTOCODER_CANDIDATE_REF="$ref" AUTOCODER_CANDIDATE_SHA="$sha" \
      AUTOCODER_CANDIDATE_BRANCH="$branch" AUTOCODER_CANDIDATE_REMOTE="$remote" \
      ${runner[@]+"${runner[@]}"} bash -c "$AUTOCODER_PUBLISH_JUDGE_CMD" </dev/null 2>&1); rc=$?
    out=$(printf '%s\n' "$out" | tr -d '\r')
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
        _cand_delete_ref "$repo" "$remote" "$ref" "$sha"; return 30
      fi
    else
      errors=0
      case "$verdict" in
        PASS)
          if out=$(git_net_long -C "$repo" push -q "$remote" "$sha:refs/heads/$branch" 2>&1); then
            CANDIDATE_WHY="judge PASS on ${sha:0:10}; $branch fast-forwarded"
            _cand_delete_ref "$repo" "$remote" "$ref" "$sha"; return 0
          fi
          CANDIDATE_WHY="judge PASS on ${sha:0:10}, but $branch did not fast-forward: $(printf '%s' "$out" | tr '\n' ' ')"
          _cand_delete_ref "$repo" "$remote" "$ref" "$sha"; return 10 ;;
        FAIL)
          CANDIDATE_FAILED=$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*::autocoder::judge-failed=(.+)::[[:space:]]*$/\1/p' | tr ' ' '_' | paste -sd' ' -)
          CANDIDATE_WHY="judge FAIL on ${sha:0:10}${CANDIDATE_FAILED:+: $CANDIDATE_FAILED}; $branch untouched"
          _cand_delete_ref "$repo" "$remote" "$ref" "$sha"; return 20 ;;
      esac
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      CANDIDATE_WHY="the judge did not rule on $ref within ${timeout}s (AUTOCODER_PUBLISH_JUDGE_TIMEOUT)"
      _cand_delete_ref "$repo" "$remote" "$ref" "$sha"; return 30
    fi
    sleep "$interval"
  done
}
