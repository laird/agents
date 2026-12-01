#!/bin/bash
# security-tick.sh — run the security scan, the dependency-currency check and the
# finding filer at most once per interval per repository (#488, a sub-task of #482).
#
# USAGE:
#   security-tick.sh [--repo DIR] [--detach]
#
#   --repo DIR   the checkout to scan (default: the current directory's repo root)
#   --detach     return at once and do the work in a detached background process.
#                fix-loop-gate.sh calls it this way on every tick, so a slow
#                scanner never stalls the gate.
#
# One run is:
#   security-scan.sh --repo DIR  ┐
#   dependency-currency.sh --dir DIR ┘ → finding lines → security-file-findings.sh
#
# CADENCE: at most once per `security.intervalHours` (`.autocoder.json` at the repo
# root, default 24). `security.enabled: false` turns it off. The stamp and lock are
# per repository, not per worktree (repo-id-fns.sh), under
# ${XDG_STATE_HOME:-~/.local/state}/autocoder:
#   security-tick-<repo-id>.stamp   epoch seconds of the last run's start
#   security-tick-<repo-id>.lock    flock held for the whole run
#   security-tick-<repo-id>.log     what each run did (appended)
# The stamp is written when a run starts, under the lock, after re-reading it, so
# two workers ticking together run it once, and a run that crashes or times out
# does not retry every tick until the next interval.
#
# FAILURES: every failure (a sub-script's non-zero exit or timeout, an unreadable
# config, a missing script) is logged and swallowed. This script always exits 0.
#
# ENVIRONMENT:
#   AUTOCODER_SECURITY_TICK=0          do nothing (the test prelude sets it)
#   AUTOCODER_SECURITY_TICK_TIMEOUT    cap in seconds on each of the three steps
#                                      (default 900)
#   AUTOCODER_SECURITY_TICK_NO_FLOCK=1  use the mkdir lock even where flock exists (tests)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO=""; DETACH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ $# -ge 2 ] || { echo "autocoder-security: tick: --repo needs a directory" >&2; exit 0; }
            REPO="$2"; shift 2 ;;
    --detach) DETACH=1; shift ;;
    -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "autocoder-security: tick: unknown argument: $1" >&2; exit 0 ;;
  esac
done

[ "${AUTOCODER_SECURITY_TICK:-1}" = 0 ] && exit 0

if [ -z "$REPO" ]; then
  REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || REPO="$PWD"
fi
REPO="$(cd "$REPO" 2>/dev/null && pwd)" || { echo "autocoder-security: tick: no such directory: $REPO" >&2; exit 0; }

# enabled<TAB>interval-seconds from .autocoder.json; a bad file means the defaults.
read_config() {
  python3 - "$REPO/.autocoder.json" <<'PY' 2>/dev/null || printf '1\t86400\n'
import json, sys
enabled, hours = True, 24.0
try:
    with open(sys.argv[1]) as f:
        sec = json.load(f).get("security") or {}
    if isinstance(sec, dict):
        if sec.get("enabled") is False:
            enabled = False
        h = sec.get("intervalHours")
        if isinstance(h, (int, float)) and not isinstance(h, bool) and h > 0:
            hours = float(h)
except FileNotFoundError:
    pass
except Exception as e:
    print(f"autocoder-security: tick: unreadable .autocoder.json ({e}); using the defaults", file=sys.stderr)
print(f"{1 if enabled else 0}\t{int(hours * 3600)}")
PY
}
IFS=$'\t' read -r ENABLED INTERVAL_S <<< "$(read_config)"
[ "$ENABLED" = 1 ] || exit 0

# shellcheck source=repo-id-fns.sh
source "${SCRIPT_DIR}/repo-id-fns.sh" 2>/dev/null || { echo "autocoder-security: tick: repo-id-fns.sh is missing" >&2; exit 0; }
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/autocoder"
mkdir -p "$STATE_DIR" 2>/dev/null || { echo "autocoder-security: tick: cannot create $STATE_DIR" >&2; exit 0; }
BASE="$STATE_DIR/security-tick-$(autocoder_repo_id "$REPO")"
STAMP="$BASE.stamp"; LOCK="$BASE.lock"; LOG="$BASE.log"

# due: the last run started at least INTERVAL_S ago, or never.
due() {
  local last now
  last="$(cat "$STAMP" 2>/dev/null)"; last="${last//[^0-9]/}"
  [ -n "$last" ] || return 0
  now="$(date +%s)"
  [ $(( now - 10#$last )) -ge "$INTERVAL_S" ]
}

due || exit 0

if [ "$DETACH" = 1 ]; then
  # Detach from the gate entirely: own session where setsid exists, no inherited
  # stdio, so the gate's tick never waits on it.
  if command -v setsid >/dev/null 2>&1; then
    setsid bash "$0" --repo "$REPO" </dev/null >/dev/null 2>&1 &
  else
    nohup bash "$0" --repo "$REPO" </dev/null >/dev/null 2>&1 &
  fi
  exit 0
fi

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null; echo "autocoder-security: tick: $*" >&2; }

# One run per repository at a time: a worker that finds the lock held leaves it.
exec 9>>"$LOCK" || { echo "autocoder-security: tick: cannot open $LOCK" >&2; exit 0; }
if [ "${AUTOCODER_SECURITY_TICK_NO_FLOCK:-0}" != 1 ] && command -v flock >/dev/null 2>&1; then
  flock -n 9 || exit 0
else
  # No flock (macOS without util-linux): an atomic mkdir stands in for the lock, with
  # the holder's pid inside. A holder killed by a signal that skips the EXIT trap
  # leaves the directory behind; its dead pid marks it stale, so the next tick takes it.
  if ! mkdir "$LOCK.d" 2>/dev/null; then
    holder="$(cat "$LOCK.d/pid" 2>/dev/null)"; holder="${holder//[^0-9]/}"
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then exit 0; fi
    # No pid yet may be a holder between its mkdir and its pid write: leave a young one.
    if [ -z "$holder" ] && [ -n "$(find "$LOCK.d" -maxdepth 0 -mmin -1 2>/dev/null)" ]; then exit 0; fi
    rm -rf "$LOCK.d" 2>/dev/null
    mkdir "$LOCK.d" 2>/dev/null || exit 0
  fi
  echo $$ > "$LOCK.d/pid"
  trap 'rm -rf "$LOCK.d" 2>/dev/null' EXIT
fi
due || exit 0   # another worker ran it while this one waited to start
date +%s > "$STAMP"

STEP_TIMEOUT="${AUTOCODER_SECURITY_TICK_TIMEOUT:-900}"; STEP_TIMEOUT="${STEP_TIMEOUT//[^0-9]/}"; STEP_TIMEOUT="${STEP_TIMEOUT:-900}"
TIMEOUT_BIN="$(command -v timeout || command -v gtimeout || true)"
[ -n "$TIMEOUT_BIN" ] || log "no timeout command; the steps run uncapped"

# step <name> <script> <args...>: run one sub-script from the repo root under the
# step timeout; its stdout goes to the caller, its stderr to the log.
step() {
  local name="$1" script="${SCRIPT_DIR}/$2" rc=0; shift 2
  if [ ! -f "$script" ]; then log "$name: $(basename "$script") is missing; skipped"; return 0; fi
  if [ -n "$TIMEOUT_BIN" ]; then
    (cd "$REPO" && "$TIMEOUT_BIN" -k 10 "$STEP_TIMEOUT" bash "$script" "$@" 2>>"$LOG") || rc=$?
  else
    (cd "$REPO" && bash "$script" "$@" 2>>"$LOG") || rc=$?
  fi
  case "$rc" in
    0) ;;
    124|137) log "$name: timed out after ${STEP_TIMEOUT}s; continuing" ;;
    *) log "$name: exited $rc; continuing" ;;
  esac
  return 0
}

FINDINGS="$(mktemp "${TMPDIR:-/tmp}/autocoder-security-findings.XXXXXX")" || { log "cannot create a temporary file"; exit 0; }
trap 'rm -f "$FINDINGS"; [ -f "$LOCK.d/pid" ] && [ "$(cat "$LOCK.d/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK.d"; true' EXIT

log "run started for $REPO (interval ${INTERVAL_S}s)"
step scan security-scan.sh --repo "$REPO" >> "$FINDINGS"
step currency dependency-currency.sh --dir "$REPO" >> "$FINDINGS"
NFIND="$(grep -c . "$FINDINGS" 2>/dev/null)"; log "${NFIND:-0} finding line(s)"
step file security-file-findings.sh "$FINDINGS" >> "$LOG"
log "run finished"
exit 0
