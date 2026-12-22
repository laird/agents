#!/bin/bash
# tests/run-shell-suite.sh — runs every tests/test_*.sh and prints ONE summary.
#
# WHY THIS EXISTS:
#   plugins/autocoder/scripts/regression-test.sh reads its unit-test command out
#   of CLAUDE.md and then parses the output for a "<N> passed / <N> failed /
#   <N> total" summary. A bare `for t in tests/test_*.sh; do bash "$t"; done`
#   emits one summary per test file, so the parser reads whichever line happens
#   to come last and reports a single test's numbers as the suite's. This
#   wrapper runs the same files and prints exactly one summary at the end.
#
#   Deliberately does NOT stop at the first failure: the regression report is
#   more useful when it names every failing suite, not just the earliest one.
#
# It also runs every tests/test_*.py under pytest, one file at a time, so a pytest
# failure fails the merge gate the way it fails CI (#295). Each file counts as one
# suite. pytest is found as `python3 -m pytest`, else `pytest` on PATH, else
# `uvx --offline pytest` (offline: a gate never downloads); AUTOCODER_PYTEST names
# the command instead ("none" means there is none). Without one, the python files
# are skipped with a warning that names them, and that is a failure when CI is set
# or AUTOCODER_REQUIRE_PYTEST=1.
#
# Arguments, optional: test file names (test_x.sh, test_x.py, or tests/...) to run
# instead of all of them (a gate cache AUTOCODER_GATE_RERUN_CMD, #191, passes them so).
#
# The merge gate's retest list (#298, #530, #698). With no arguments, when
# AUTOCODER_GATE_RETEST_FILES is set and AUTOCODER_GATE_RETEST_DIR names this checkout,
# the runner runs only the listed files: merge-to-integration.sh sets both when it
# re-runs the files that failed (on the same tree, or on the integration branch alone),
# so one flaky file costs one file, not a second full suite. A list for another
# directory, or one naming anything that is not a test file (a suite-wide check such
# as state-isolation), runs the full suite. Both variables are unset before any test
# starts (tests/lib/merge-job-env.sh), so a test that runs the gate command never
# inherits the list.
#
# Exit status: 0 when every test passed, 1 otherwise.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
cd "$ROOT" || exit 1

# Tests build throwaway repos and expect git to find them from the current
# directory. An inherited GIT_DIR or GIT_WORK_TREE (from a git hook or a wrapper)
# overrides that, and issue-config.sh would then read the real repo's
# .autocoder.json and send a test's issue calls to the real tracker (#257).
# Drop every variable git itself clears when it changes repository.
unset $(git rev-parse --local-env-vars 2>/dev/null) GIT_DIR GIT_WORK_TREE

# The retest list (#698): read it before merge-job-env.sh unsets it. Honoured only in
# the directory it names and only when every entry is a test file; otherwise full suite.
if [ "$#" -eq 0 ] && [ -n "${AUTOCODER_GATE_RETEST_FILES:-}" ]; then
    retest_root=$(CDPATH='' cd -- "${AUTOCODER_GATE_RETEST_DIR:-/nonexistent}" >/dev/null 2>&1 && pwd -P)
    if [ -n "$retest_root" ] && [ "$retest_root" = "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd -P)" ]; then
        # A listed file missing from this tree is skipped, not failed: the base-alone run
        # gets the integrated tree's list, and a test the change adds is not on the base.
        retest_list=(); retest_ok=1
        read -r -a retest_names <<<"$AUTOCODER_GATE_RETEST_FILES"
        for a in "${retest_names[@]}"; do
            case "$(basename "$a")" in
                test_*.sh|test_*.py) [ -f "$(dirname "${BASH_SOURCE[0]:-$0}")/$(basename "$a")" ] && retest_list+=("$a") ;;
                *) retest_ok=0; break ;;
            esac
        done
        if [ "$retest_ok" = 1 ] && [ "${#retest_list[@]}" -gt 0 ]; then
            echo "run-shell-suite: AUTOCODER_GATE_RETEST_FILES: running only the ${#retest_list[@]} listed file(s): ${retest_list[*]}"
            set -- "${retest_list[@]}"
        else
            echo "run-shell-suite: the retest list names no test file in this tree, or a non-test entry; running the full suite"
        fi
    fi
fi

# The merge job's own context (#327): a retest file list, ledger repo and train ids,
# a stage-timings file. Tests that run a merge or the gate cache must not inherit them.
# shellcheck source=lib/merge-job-env.sh
source "$ROOT/tests/lib/merge-job-env.sh"

# The developer's herdr session (#461): a test must never launch, register or close
# panes in the real herdr. Each test's prelude does this too; this covers pytest files.
# shellcheck source=lib/no-real-herdr.sh
source "$ROOT/tests/lib/no-real-herdr.sh"

# Tests drive merge jobs, which append merge-attempt events (#184). Keep those out
# of the real ~/.local/state/autocoder/merge-events.jsonl.
SUITE_EVENTS=$(mktemp "${TMPDIR:-/tmp}/suite-merge-events.XXXXXX")
export AUTOCODER_MERGE_EVENTS="$SUITE_EVENTS"
# Likewise the issue lifecycle events (#190), which the issue verbs append.
SUITE_ISSUE_EVENTS=$(mktemp "${TMPDIR:-/tmp}/suite-issue-events.XXXXXX")
export AUTOCODER_ISSUE_EVENTS="$SUITE_ISSUE_EVENTS"
# And the landing timings, which every merge job appends to.
SUITE_LANDING=$(mktemp "${TMPDIR:-/tmp}/suite-landing-timings.XXXXXX")
export AUTOCODER_LANDING_TIMINGS="$SUITE_LANDING"
# Each test's output, shown on failure. mktemp, and removed by the trap, so an
# interrupted run does not leave it behind (#259).
SUITE_LOG=$(mktemp "${TMPDIR:-/tmp}/shell-suite.XXXXXX")

# The rest of the per-user state dir (#282). Tests used to reach the real
# ~/.local/state/autocoder whenever one forgot a script-specific override, and its
# event logs, gate cache and merge state are what /retro and UIs read. Run the
# suite under a scratch HOME with a private XDG_STATE_HOME, so neither the XDG
# default nor a hard-coded ~/.local/state can reach the real one, and fail the
# run if anything lands in the scratch HOME's state dir: that is a test (or a
# script) ignoring XDG_STATE_HOME. A scratch HOME rather than a before/after
# comparison of the real dir, because live workers on this host keep appending
# to the real logs while the suite runs (a merge gate always has neighbours).
# The user's git config, ~/.config, ~/.cache, ~/.local/{share,lib,bin} and any
# HOME-rooted toolchain (pyenv, asdf, nvm, rustup, cargo) are linked in, so git
# identity, gh and shimmed interpreters still resolve. Not linked: ~/.claude
# (tests that read the installed plugin cache fall back to their built-in data)
# and macOS ~/Library (launchd tests must not reach the real LaunchAgents).
REAL_HOME="${HOME:-}"
SUITE_HOME=$(mktemp -d "${TMPDIR:-/tmp}/suite-home.XXXXXX")
SUITE_STATE=$(mktemp -d "${TMPDIR:-/tmp}/suite-state.XXXXXX")
SUITE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/suite-autocoder-tmp.XXXXXX")
SUITE_SNAPS=$(mktemp -d "${TMPDIR:-/tmp}/suite-merge-root-snaps.XXXXXX")
REAL_ROOT_CANARIES=()
trap 'rm -f "$SUITE_EVENTS" "$SUITE_ISSUE_EVENTS" "$SUITE_LANDING" "$SUITE_LOG" "${REAL_ROOT_CANARIES[@]}"; rm -rf "$SUITE_HOME" "$SUITE_STATE" "$SUITE_TMP" "$SUITE_SNAPS"' EXIT
# Symlinks, not XDG_CONFIG_HOME and friends: a test that sets its own HOME and
# expects ~/.config under it must not have an exported XDG_CONFIG_HOME send it
# to the real one.
if [ -n "$REAL_HOME" ] && [ -d "$REAL_HOME" ]; then
    mkdir -p "$SUITE_HOME/.local"
    for p in .gitconfig .config .cache .local/share .local/lib .local/bin .pyenv .asdf .nvm .rustup .cargo; do
        [ -e "$REAL_HOME/$p" ] && ln -s "$REAL_HOME/$p" "$SUITE_HOME/$p"
    done
fi

# The merge state root (#520). A live worker or merge job exports AUTOCODER_TMP, the
# root its .pid/.exit/.log/.run.sh live in, and the merge gate runs this suite inside
# such a job. A test that ran a real merge job, gate or sentinel with the inherited
# value acted on the live job's state, and an exit trap that removed "its" tree or
# ended "its" processes destroyed the live job. Every test_*.sh replaces AUTOCODER_TMP
# in its prelude, and tests/conftest.py does it for every pytest test; the suite also
# exports a private one, so nothing it runs inherits the live root.
#
# "The real one" is the root the scripts would have used: the inherited AUTOCODER_TMP,
# or with none the default autocoder_tmp_root (repo-id-fns.sh) resolves, worked out
# from the real HOME / XDG_STATE_HOME before they are replaced below, plus its /tmp
# fallback. Each is checked afterwards:
#   * a canary file planted in it must still be there: nothing removed or swept it;
#   * an inherited AUTOCODER_TMP that is not the shared default, and in which no merge
#     job was running (no .pid naming a live process) before or after the run, must
#     hold exactly what it held before. The shared default root, and any root with a
#     live job, get the canary check only: every worker on the host launches its merge
#     jobs there, so its contents change while the suite runs whether or not a test
#     leaked (the reason the per-user state check above uses a scratch HOME, #282).
case "${XDG_STATE_HOME:-}" in
    /*) DEFAULT_MERGE_ROOT="$XDG_STATE_HOME/autocoder/merge" ;;
    *)  DEFAULT_MERGE_ROOT="${REAL_HOME:+$REAL_HOME/.local/state/autocoder/merge}" ;;
esac
FALLBACK_MERGE_ROOT="${AUTOCODER_TMP_BASE:-/tmp}/autocoder-$(id -u)"
REAL_MERGE_ROOTS=()
REAL_ROOT_STRICT=()
if [ -n "${AUTOCODER_TMP:-}" ]; then
    REAL_MERGE_ROOTS+=("$AUTOCODER_TMP")
    case "${AUTOCODER_TMP%/}" in
        "${DEFAULT_MERGE_ROOT%/}"|"${FALLBACK_MERGE_ROOT%/}") REAL_ROOT_STRICT+=(0) ;;
        *) REAL_ROOT_STRICT+=(1) ;;
    esac
else
    [ -n "$DEFAULT_MERGE_ROOT" ] && { REAL_MERGE_ROOTS+=("$DEFAULT_MERGE_ROOT"); REAL_ROOT_STRICT+=(0); }
    REAL_MERGE_ROOTS+=("$FALLBACK_MERGE_ROOT"); REAL_ROOT_STRICT+=(0)
fi
# A listing of the root: every path, with a checksum for regular files. Empty when absent.
merge_root_snapshot() {
    [ -d "$1" ] || return 0
    (cd "$1" 2>/dev/null && find . -mindepth 1 ! -name '.run-shell-suite-canary.*' 2>/dev/null | LC_ALL=C sort |
        while IFS= read -r p; do
            if [ -f "$p" ] && [ ! -L "$p" ]; then printf '%s %s\n' "$p" "$(cksum <"$p" 2>/dev/null)"
            else printf '%s\n' "$p"; fi
        done)
}
# True when a merge job is running in the root: a .pid file naming a live process.
merge_root_live() {
    local f pid
    for f in "$1"/*.pid; do
        [ -f "$f" ] || continue
        pid=$(head -c 32 "$f" 2>/dev/null | tr -dc '0-9')
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 0
    done
    return 1
}
REAL_ROOT_COMPARE=()   # 1: compare its contents afterwards; 0: canary check only
for i in "${!REAL_MERGE_ROOTS[@]}"; do
    r=${REAL_MERGE_ROOTS[$i]}
    REAL_ROOT_COMPARE[$i]=0
    if [ "${REAL_ROOT_STRICT[$i]}" = 1 ] && ! merge_root_live "$r"; then
        REAL_ROOT_COMPARE[$i]=1
        merge_root_snapshot "$r" >"$SUITE_SNAPS/$i.before"
    fi
    c=""
    if [ -d "$r" ] && [ -w "$r" ] && [ ! -L "$r" ]; then
        c=$(mktemp "$r/.run-shell-suite-canary.XXXXXX" 2>/dev/null) && printf '%s\n' "$$" >"$c" || c=""
    fi
    REAL_ROOT_CANARIES[$i]=$c
done
export AUTOCODER_TMP="$SUITE_TMP"

export HOME="$SUITE_HOME" XDG_STATE_HOME="$SUITE_STATE"
# #197's random spot-check sampling makes exact-label assertions flaky (#225). Off by
# default for the suite; tests that exercise spot checks set or unset it themselves.
export AUTOCODER_SPOT_CHECK_RATE="${AUTOCODER_SPOT_CHECK_RATE:-0}"
# A fixed git identity (#599): the suite runs under a scratch HOME, so no global
# identity is visible, and a host with none would fail every test that commits.
# A value the caller already exported wins.
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-Test}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-test@example.com}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-Test}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-test@example.com}"

passed=0
failed=0
failed_names=""

if [ "$#" -gt 0 ]; then
    tests=()
    pytests=()
    for a in "$@"; do
        t="tests/$(basename "$a")"
        case "$(basename "$a")" in
            test_*.sh|test_*.py)
                if [ ! -f "$t" ]; then
                    echo "FAIL  $(basename "$a") (no such test)"; failed=$((failed + 1)); failed_names="$failed_names $(basename "$a")"
                elif [ "${t%.py}" != "$t" ]; then pytests+=("$t")
                else tests+=("$t"); fi ;;
            *) echo "run-shell-suite: not a test file: $a" >&2; exit 2 ;;
        esac
    done
else
    tests=(tests/test_*.sh)
    pytests=()
    for t in tests/test_*.py; do [ -f "$t" ] && pytests+=("$t"); done
fi

for t in "${tests[@]}"; do
    [ -f "$t" ] || continue
    name="$(basename "$t")"
    if bash "$t" >"$SUITE_LOG" 2>&1; then
        echo "PASS  $name"
        passed=$((passed + 1))
    else
        echo "FAIL  $name"
        sed 's/^/      | /' "$SUITE_LOG" | tail -20
        failed=$((failed + 1))
        failed_names="$failed_names $name"
    fi
done

# The python tests (#295). CI runs `python3 -m pytest tests/`; the gate runs the same
# files, one pytest per file so a failure names its file in "Failing suites:" and the
# flaky re-run can pass it back in.
pytest_cmd() {
    if [ -n "${AUTOCODER_PYTEST+x}" ]; then
        [ "$AUTOCODER_PYTEST" = none ] || [ -z "$AUTOCODER_PYTEST" ] || echo "$AUTOCODER_PYTEST"
    elif python3 -m pytest --version >/dev/null 2>&1; then echo "python3 -m pytest"
    elif command -v pytest >/dev/null 2>&1; then echo "pytest"
    elif command -v uvx >/dev/null 2>&1 && uvx --offline pytest --version >/dev/null 2>&1; then echo "uvx --offline pytest"
    fi
}
if [ "${#pytests[@]}" -gt 0 ]; then
    PYTEST=$(pytest_cmd)
    if [ -n "$PYTEST" ]; then
        for t in "${pytests[@]}"; do
            name="$(basename "$t")"
            # No .pytest_cache or __pycache__ left in the checkout. A private --basetemp
            # under SUITE_TMP (#699): pytest prunes old dirs in the shared
            # /tmp/pytest-of-$USER, so with other suites running on the host one session
            # could delete another's live base temp dir and every later tmp_path errored.
            if PYTHONDONTWRITEBYTECODE=1 $PYTEST -q --basetemp "$SUITE_TMP/pytest-${name%.py}" \
                -p no:cacheprovider "$t" >"$SUITE_LOG" 2>&1; then
                echo "PASS  $name"
                passed=$((passed + 1))
            else
                echo "FAIL  $name"
                # The first error lines name the cause; the tail's summary truncates them (#699).
                grep -m 3 -E '^E ' "$SUITE_LOG" | sed 's/^/      | first error: /'
                sed 's/^/      | /' "$SUITE_LOG" | tail -20
                failed=$((failed + 1))
                failed_names="$failed_names $name"
            fi
        done
    else
        skipped=$(for t in "${pytests[@]}"; do basename "$t"; done | paste -sd' ' -)
        echo "WARN  pytest not found (python3 -m pytest, pytest, uvx --offline pytest): skipped ${#pytests[@]} python test files: $skipped"
        if [ -n "${CI:-}" ] || [ "${AUTOCODER_REQUIRE_PYTEST:-0}" = 1 ]; then
            echo "FAIL  pytest-missing (CI or AUTOCODER_REQUIRE_PYTEST=1: the python tests must run)"
            failed=$((failed + 1))
            failed_names="$failed_names pytest-missing"
        fi
    fi
fi

# Anything under the scratch HOME's state dir was written by code that ignored
# XDG_STATE_HOME: against a real HOME it would have gone into the user's real
# state. Count it as a failure so the summary and exit status both say so.
leaked=$(find "$SUITE_HOME/.local/state" -type f 2>/dev/null | sed "s|^$SUITE_HOME|~|" | sort)
if [ -n "$leaked" ]; then
    echo "FAIL  per-user state isolation: written under \$HOME/.local/state despite a private XDG_STATE_HOME:"
    sed 's/^/      | /' <<<"$leaked" | head -20
    failed=$((failed + 1))
    failed_names="$failed_names state-isolation"
fi

# The real merge state root (#520): see REAL_MERGE_ROOTS above.
for i in "${!REAL_MERGE_ROOTS[@]}"; do
    r=${REAL_MERGE_ROOTS[$i]}
    c=${REAL_ROOT_CANARIES[$i]}
    problem=""
    if [ -n "$c" ] && [ "$(cat "$c" 2>/dev/null)" != "$$" ]; then
        problem="the suite's canary file in it was removed or changed: something removed or swept the live merge state"
    elif [ "${REAL_ROOT_COMPARE[$i]}" = 1 ] && ! merge_root_live "$r"; then
        merge_root_snapshot "$r" >"$SUITE_SNAPS/$i.after"
        if ! cmp -s "$SUITE_SNAPS/$i.before" "$SUITE_SNAPS/$i.after"; then
            problem="its contents changed during the run (- before, + after):"
            changes=$(diff "$SUITE_SNAPS/$i.before" "$SUITE_SNAPS/$i.after" | grep '^[<>]' | sed 's/^</-/; s/^>/+/' | head -20)
        fi
    fi
    if [ -n "$problem" ]; then
        echo "FAIL  merge state isolation: $r $problem"
        [ -n "${changes:-}" ] && sed 's/^/      | /' <<<"$changes"
        failed=$((failed + 1))
        failed_names="$failed_names merge-state-isolation"
        changes=""
    fi
done

total=$((passed + failed))

echo ""
if [ "$failed" -gt 0 ]; then
    echo "Failing suites:$failed_names"
fi
# Single machine-parseable summary. Keep this format — regression-test.sh's
# count_before() greps "<N> passed", "<N> failed", "<N> total".
echo "Tests: $failed failed, $passed passed, $total total"

[ "$failed" -eq 0 ]
