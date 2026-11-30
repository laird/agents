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
# instead of all of them. The merge gate's flaky re-run uses this
# (AUTOCODER_GATE_RERUN_CMD, #191).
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
trap 'rm -f "$SUITE_EVENTS" "$SUITE_ISSUE_EVENTS" "$SUITE_LANDING" "$SUITE_LOG"; rm -rf "$SUITE_HOME" "$SUITE_STATE"' EXIT
# Symlinks, not XDG_CONFIG_HOME and friends: a test that sets its own HOME and
# expects ~/.config under it must not have an exported XDG_CONFIG_HOME send it
# to the real one.
if [ -n "$REAL_HOME" ] && [ -d "$REAL_HOME" ]; then
    mkdir -p "$SUITE_HOME/.local"
    for p in .gitconfig .config .cache .local/share .local/lib .local/bin .pyenv .asdf .nvm .rustup .cargo; do
        [ -e "$REAL_HOME/$p" ] && ln -s "$REAL_HOME/$p" "$SUITE_HOME/$p"
    done
fi
export HOME="$SUITE_HOME" XDG_STATE_HOME="$SUITE_STATE"
# #197's random spot-check sampling makes exact-label assertions flaky (#225). Off by
# default for the suite; tests that exercise spot checks set or unset it themselves.
export AUTOCODER_SPOT_CHECK_RATE="${AUTOCODER_SPOT_CHECK_RATE:-0}"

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
            # No .pytest_cache or __pycache__ left in the checkout.
            if PYTHONDONTWRITEBYTECODE=1 $PYTEST -q -p no:cacheprovider "$t" >"$SUITE_LOG" 2>&1; then
                echo "PASS  $name"
                passed=$((passed + 1))
            else
                echo "FAIL  $name"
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

total=$((passed + failed))

echo ""
if [ "$failed" -gt 0 ]; then
    echo "Failing suites:$failed_names"
fi
# Single machine-parseable summary. Keep this format — regression-test.sh's
# count_before() greps "<N> passed", "<N> failed", "<N> total".
echo "Tests: $failed failed, $passed passed, $total total"

[ "$failed" -eq 0 ]
