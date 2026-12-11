#!/usr/bin/env bash
# candidate-fns.sh -- land a gated tree through a CANDIDATE REF that an external judge approves.
#
# Opt-in and off by default. The integration branch normally receives the tree a host's gate
# tested. A host gate is a selection, so a project can instead ask a second, independent judge
# (its CI's full suite, a protected-branch status check) to rule on the EXACT tree before the
# integration branch ever moves: the gated tree is pushed to a candidate ref, the judge's verdict
# is awaited, and only on PASS is the same commit fast-forwarded onto the integration branch.
# Nothing is rebuilt or re-merged; the commit the judge saw is the commit that lands.
#
# Enabled when BOTH are set:
#   AUTOCODER_PUBLISH_CANDIDATE_PREFIX   candidate ref namespace, e.g. `landing` -> refs/heads/landing/<id>
#   AUTOCODER_PUBLISH_JUDGE_CMD          a shell command run once per poll with, in its environment,
#                                        AUTOCODER_CANDIDATE_SHA, AUTOCODER_CANDIDATE_REF (full ref),
#                                        AUTOCODER_CANDIDATE_BRANCH (the integration branch) and
#                                        AUTOCODER_CANDIDATE_ID. It prints marker lines on stdout:
#                                          ::autocoder::judge=PASS|FAIL|PENDING::   (the last one wins)
#                                          ::autocoder::judge-failed=<name>::       (any number, on FAIL)
#                                        A run that prints no verdict, or exits non-zero with none, counts
#                                        as a judge error (below), never as a pass.
# Tuning (seconds):
#   AUTOCODER_JUDGE_POLL_SECONDS         wait between polls            (default 60)
#   AUTOCODER_JUDGE_TIMEOUT_SECONDS      ceiling on the whole wait     (default 14400; a ceiling for a judge
#                                        that never answers, never an SLA: queue wait is not a failure)
#   AUTOCODER_JUDGE_MAX_ERRORS           consecutive judge errors      (default 20)
#
# candidate_land <remote> <sha> <integration-branch> [<id>]   (run inside the repository)
#   rc 0   the judge said PASS and <sha> was fast-forwarded onto the integration branch
#   rc 1   the judge said PASS but the integration branch no longer fast-forwards to <sha> (it moved):
#          the caller re-syncs and re-gates, exactly as after a rejected plain push
#   rc 12  the judge said FAIL: the integration branch is untouched; CANDIDATE_FAILED lists the names
#   rc 13  the judge could not rule (timeout, repeated errors, candidate push refused): nothing landed;
#          CANDIDATE_WHY says why. A condition of the judge, not a verdict on the tree.
# The candidate ref is deleted on every path. Output lines (stdout):
#   ::autocoder::candidate=<sha>,ref=<ref>,judged=pass|fail|error::
#   ::autocoder::candidate-failed=<names, comma separated>::     (on FAIL only)

candidate_mode_on() { [ -n "${AUTOCODER_PUBLISH_CANDIDATE_PREFIX:-}" ] && [ -n "${AUTOCODER_PUBLISH_JUDGE_CMD:-}" ]; }

CANDIDATE_FAILED="" CANDIDATE_WHY="" CANDIDATE_REF=""

_candidate_num() {  # <value> <default> <name>: a whole number, else the default with a warning on stderr
  case "$1" in ''|*[!0-9]*) echo "candidate: $3='$1' is not a whole number of seconds; using $2" >&2; echo "$2" ;; *) echo "$1" ;; esac
}

_candidate_id() {  # <requested id or empty>: a ref-safe single path component
  local id="${1:-${AUTOCODER_LANDING_BATCH:-pub-$(date +%s)-$$}}"
  printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '-'
}

_candidate_land() {
  local remote="$1" sha="$2" branch="$3" id ref poll timeout max_err waited=0 errors=0 out verdict names rc
  CANDIDATE_FAILED="" CANDIDATE_WHY=""
  sha=$(git rev-parse --verify "$sha^{commit}" 2>/dev/null) || { CANDIDATE_WHY="$2 is not a commit"; return 13; }
  id=$(_candidate_id "${4:-}")
  ref="refs/heads/${AUTOCODER_PUBLISH_CANDIDATE_PREFIX%/}/${id}"; CANDIDATE_REF="$ref"
  poll=$(_candidate_num "${AUTOCODER_JUDGE_POLL_SECONDS:-60}" 60 AUTOCODER_JUDGE_POLL_SECONDS)
  timeout=$(_candidate_num "${AUTOCODER_JUDGE_TIMEOUT_SECONDS:-14400}" 14400 AUTOCODER_JUDGE_TIMEOUT_SECONDS)
  max_err=$(_candidate_num "${AUTOCODER_JUDGE_MAX_ERRORS:-20}" 20 AUTOCODER_JUDGE_MAX_ERRORS)
  if ! git push -q -f "$remote" "$sha:$ref" 2>/dev/null; then
    CANDIDATE_WHY="could not push ${sha:0:10} to the candidate ref ${ref} on ${remote}"
    return 13
  fi
  echo "candidate: ${sha:0:10} pushed to ${ref}; waiting for the judge (poll ${poll}s, ceiling ${timeout}s)"
  while :; do
    out=$(AUTOCODER_CANDIDATE_SHA="$sha" AUTOCODER_CANDIDATE_REF="$ref" AUTOCODER_CANDIDATE_BRANCH="$branch" AUTOCODER_CANDIDATE_ID="$id" \
          bash -c "$AUTOCODER_PUBLISH_JUDGE_CMD" 2>&1) && rc=0 || rc=$?
    verdict=$(printf '%s\n' "$out" | sed -n 's/^::autocoder::judge=\(PASS\|FAIL\|PENDING\)::[[:space:]]*$/\1/p' | tail -1)
    case "$verdict" in
      PASS)
        # The same commit the judge saw, as a plain fast-forward: if the branch moved this is not one.
        if git push -q "$remote" "$sha:refs/heads/$branch" 2>/dev/null; then
          echo "::autocoder::candidate=${sha},ref=${ref},judged=pass::"
          git push -q "$remote" ":$ref" 2>/dev/null || true
          return 0
        fi
        echo "::autocoder::candidate=${sha},ref=${ref},judged=pass::"
        echo "candidate: judged green but ${branch} no longer fast-forwards to ${sha:0:10}; the caller re-syncs"
        git push -q "$remote" ":$ref" 2>/dev/null || true
        return 1 ;;
      FAIL)
        names=$(printf '%s\n' "$out" | sed -n 's/^::autocoder::judge-failed=\(.*\)::[[:space:]]*$/\1/p' | paste -sd, -)
        CANDIDATE_FAILED="$names"
        echo "::autocoder::candidate=${sha},ref=${ref},judged=fail::"
        echo "::autocoder::candidate-failed=${names}::"
        git push -q "$remote" ":$ref" 2>/dev/null || true
        return 12 ;;
      PENDING) errors=0 ;;
      *)
        errors=$((errors + 1))
        echo "candidate: the judge gave no verdict (exit ${rc}, ${errors}/${max_err}): $(printf '%s' "$out" | tail -1 | cut -c1-200)" >&2
        if [ "$errors" -ge "$max_err" ]; then
          CANDIDATE_WHY="the judge gave no verdict ${errors} times in a row (last exit ${rc})"
          echo "::autocoder::candidate=${sha},ref=${ref},judged=error::"
          git push -q "$remote" ":$ref" 2>/dev/null || true
          return 13
        fi ;;
    esac
    if [ "$waited" -ge "$timeout" ]; then
      CANDIDATE_WHY="no verdict for ${sha:0:10} within ${timeout}s"
      echo "::autocoder::candidate=${sha},ref=${ref},judged=error::"
      git push -q "$remote" ":$ref" 2>/dev/null || true
      return 13
    fi
    sleep "$poll"; waited=$((waited + poll))
  done
}

candidate_land() {
  local rc=0
  _candidate_land "$@" || rc=$?
  [ "$rc" -ne 13 ] || echo "::autocoder::candidate-why=${CANDIDATE_WHY}::"
  return "$rc"
}
