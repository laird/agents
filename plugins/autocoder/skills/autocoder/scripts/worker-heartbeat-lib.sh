#!/bin/bash
# worker-heartbeat-lib.sh — one small JSON file per worktree saying what its worker is doing (#685, part of #651).
#
# Source this file; do not execute it (worker-heartbeat.sh is the command).
#
# File: ${XDG_STATE_HOME:-~/.local/state}/autocoder/workers/<repo-id>/<worker>.json, mode 0600 in 0700
# directories. <repo-id> is autocoder_repo_id; <worker> is the worktree's sanitized basename, "-", and the
# first 8 hex of the sha1 of its real path. A write goes to a temp file beside it and is renamed into place,
# so a reader sees the old file or the new one, never part of one.
#
# Fields (schema 1):
#   schema            1
#   pid               the owner: claim_owner_pid (claim-owner.sh), so the loop's pid under a worker loop and
#                     the agent CLI's pid in an interactive session
#   pid_start_time    its start, epoch seconds, or null when unreadable
#   agent             claude, codex, grok, gemini, droid, pi or unknown
#   mode              headless (a worker loop owns it: AUTOCODER_OWNER_PID) or interactive
#   state             claiming, working, testing, idle, auth_error, quota_exhausted or compact_requested
#   issue             number or null
#   turn_started_at   epoch seconds or null
#   updated_at        epoch seconds of this write
#   last_exit_code    number or null
#   last_error_class  auth_error, quota_exhausted, other or null
#   last_error_text   the matched error line, at most 300 characters, or null
#   worktree          absolute path
#   mux, pane         the pane named by HERDR_PANE_ID, TMUX_PANE or CMUX_WORKSPACE_ID (in that order), or null
#   socket            for a tmux pane, its server's socket path (from $TMUX, before the first comma), else null.
#                     Pane ids are per server: two servers on one host can both have a %3 (#704).
#
# TRUST: only a `headless` heartbeat is authoritative. An interactive session outlives its turn, so a turn that
# died on an expired credential leaves `working` under a live pid. Readers keep scraping those panes.
#
# Functions:
#   heartbeat_path [worktree]              print the file's path (default: the current worktree)
#   heartbeat_write <state> [key=value..]  write the current worktree's heartbeat. Keys: agent, issue,
#                                          turn_started_at, last_exit_code, last_error_class, last_error_text;
#                                          an empty value sets null. A key not named keeps its value while the
#                                          owner is the same process and is null otherwise. ALWAYS returns 0:
#                                          a failed write costs one warning per shell, never the caller's work.
#                                          Two writers at once: the last one wins.
#   heartbeat_read <worktree>              print it; 0 live, 1 absent or unparsable, 2 stale (prints nothing)
#   heartbeat_for_pane <mux> <pane>        the same, by pane; the newest live one when several name it. For
#                                          tmux, a heartbeat that records a socket must name the caller's
#                                          server: AUTOCODER_TMUX_SOCKET (a -L name, or a path), else $TMUX.
#                                          With neither known, or a heartbeat without one, the pane id decides.
#   heartbeat_list                         every live heartbeat on the host, one compact JSON object per line
#
# Stale: the pid is dead (or a zombie), or it started more than 2 s away from pid_start_time (a reused pid;
# the slack is `ps etime`'s one-second rounding on each side).

_HEARTBEAT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=claim-owner.sh
source "$_HEARTBEAT_LIB_DIR/claim-owner.sh"
# shellcheck source=repo-id-fns.sh
source "$_HEARTBEAT_LIB_DIR/repo-id-fns.sh"

HEARTBEAT_STATES="claiming working testing idle auth_error quota_exhausted compact_requested"

_heartbeat_warn() {
  [ -z "${_HEARTBEAT_WARNED:-}" ] || return 0
  _HEARTBEAT_WARNED=1
  echo "worker-heartbeat: $1 (continuing without a heartbeat)" >&2
}

# The XDG state base; a relative XDG_STATE_HOME is ignored, as the XDG spec requires.
_heartbeat_base() {
  local state="${XDG_STATE_HOME:-}"
  case "$state" in /*) ;; *) state="${HOME:+$HOME/.local/state}" ;; esac
  [ -n "$state" ] || return 1
  printf '%s\n' "$state"
}

# The worktree's top directory as a real path, or the directory itself outside git.
_heartbeat_worktree() {
  local top
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || top="$1"
  (cd "$top" 2>/dev/null && pwd -P)
}

# _heartbeat_rel <real worktree path> — "<repo-id>/<worker>.json"
_heartbeat_rel() {
  local name hash
  name=$(printf '%s' "${1##*/}" | LC_ALL=C tr -c 'A-Za-z0-9_-' '_' | cut -c1-100)
  hash=$(printf '%s' "$1" | _autocoder_sha1 | cut -c1-8)
  printf '%s/%s-%s.json\n' "$(autocoder_repo_id "$1")" "$name" "$hash"
}

heartbeat_path() {
  local base wt
  base=$(_heartbeat_base) || return 1
  wt=$(_heartbeat_worktree "${1:-$PWD}") || return 1
  printf '%s/autocoder/workers/%s\n' "$base" "$(_heartbeat_rel "$wt")"
}

heartbeat_write() {
  local state="${1:-}" base wt pid mode=interactive mux="" pane="" socket="" err
  [ $# -eq 0 ] || shift
  base=$(_heartbeat_base) || { _heartbeat_warn "neither XDG_STATE_HOME nor HOME is set"; return 0; }
  wt=$(_heartbeat_worktree "$PWD") || { _heartbeat_warn "cannot read the current directory"; return 0; }
  pid=$(claim_owner_pid "$$") || pid="$$"
  [ "$pid" != "${AUTOCODER_OWNER_PID:-}" ] || mode=headless
  if [ -n "${HERDR_PANE_ID:-}" ]; then mux=herdr; pane="$HERDR_PANE_ID"
  elif [ -n "${TMUX_PANE:-}" ]; then mux=tmux; pane="$TMUX_PANE"; socket="${TMUX:+${TMUX%%,*}}"
  elif [ -n "${CMUX_WORKSPACE_ID:-}" ]; then mux=cmux; pane="$CMUX_WORKSPACE_ID"
  fi
  err=$(_heartbeat_py write "$base" "$(_heartbeat_rel "$wt")" "$HEARTBEAT_STATES" "$state" \
        "$pid" "$mode" "$wt" "$mux" "$pane" "$socket" "$CLAIM_OWNER_AGENTS" "$@" 2>&1) \
    || _heartbeat_warn "${err##*$'\n'}"
  return 0
}

heartbeat_read() {
  local base wt
  base=$(_heartbeat_base) || return 1
  wt=$(_heartbeat_worktree "${1:-$PWD}") || return 1
  _heartbeat_py read "$base" "$(_heartbeat_rel "$wt")"
}

# _heartbeat_tmux_socket — the socket path of the tmux server the caller means: AUTOCODER_TMUX_SOCKET (a
# `tmux -L` name, as worker-idle.sh uses it, or a path), else $TMUX's, else nothing.
_heartbeat_tmux_socket() {
  case "${AUTOCODER_TMUX_SOCKET:-}" in
    "") [ -z "${TMUX:-}" ] || printf '%s\n' "${TMUX%%,*}" ;;
    */*) printf '%s\n' "$AUTOCODER_TMUX_SOCKET" ;;
    *) printf '%s/tmux-%s/%s\n' "${TMUX_TMPDIR:-/tmp}" "$(id -u)" "$AUTOCODER_TMUX_SOCKET" ;;
  esac
}

heartbeat_for_pane() {
  local base socket=""
  base=$(_heartbeat_base) || return 1
  [ "${1:-}" != tmux ] || socket=$(_heartbeat_tmux_socket)
  _heartbeat_py pane "$base" "${1:-}" "${2:-}" "$socket"
}

heartbeat_list() {
  local base
  base=$(_heartbeat_base) || return 0
  _heartbeat_py list "$base"
}

# _heartbeat_remove — delete the current worktree's heartbeat (worker-heartbeat.sh testing, when there was
# none before it).
_heartbeat_remove() {
  local path
  path=$(heartbeat_path) && rm -f "$path"
}

_heartbeat_py() {
  python3 -I - "$@" <<'PY'
import glob, json, os, re, stat, subprocess, sys, tempfile, time

SLACK = 2
ERROR_CLASSES = ("auth_error", "quota_exhausted", "other")
CARRIED = ("agent", "issue", "turn_started_at", "last_exit_code", "last_error_class", "last_error_text")


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(3)


def processes(pids):
    """{pid: start epoch or None} for the live, non-zombie pids. etime is the one start field GNU and BSD share."""
    if not pids:
        return {}
    try:
        out = subprocess.run(["ps", "-o", "pid=,stat=,etime=", "-p", ",".join(map(str, sorted(pids)))],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True).stdout
    except OSError as e:
        die("cannot run ps: %s" % e)
    now, live = int(time.time()), {}
    for line in out.splitlines():
        f = line.split()
        if len(f) < 2 or f[1].startswith("Z"):
            continue
        m = re.match(r"^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)$", f[2]) if len(f) > 2 else None
        d, h, mi, s = (int(x or 0) for x in m.groups()) if m else (0, 0, 0, 0)
        live[int(f[0])] = now - (d * 86400 + h * 3600 + mi * 60 + s) if m else None
    return live


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def load(path):
    """The heartbeat, or None when it is absent, unparsable or not one."""
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, encoding="utf-8") as f:
            hb = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(hb, dict) or hb.get("schema") != 1 or not is_int(hb.get("pid")) or hb["pid"] <= 1:
        return None
    if not isinstance(hb.get("state"), str) or not (hb.get("pid_start_time") is None or is_int(hb["pid_start_time"])):
        return None
    return hb


def same_process(hb, pid, live):
    if hb["pid"] != pid or pid not in live:
        return False
    a, b = hb.get("pid_start_time"), live[pid]
    return a is None or b is None or abs(a - b) <= SLACK


def same_socket(recorded, wanted):
    """A tmux pane id names a pane on one server only. Unknown on either side: the pane id decides."""
    if not recorded or not wanted or not isinstance(recorded, str):
        return True
    return os.path.realpath(recorded) == os.path.realpath(wanted)


def show(hb):
    print(json.dumps(hb, separators=(",", ":"), sort_keys=True))


def private_dir(base, rel_dir):
    """Create and check <base>/autocoder/workers/<repo-id>; the last two are ours alone."""
    path = base
    for part in ("autocoder", "workers", rel_dir):
        path = os.path.join(path, part)
        try:
            os.makedirs(path, exist_ok=True)
        except OSError as e:
            die("cannot create %s: %s" % (path, e.strerror))
        st = os.lstat(path)
        if not stat.S_ISDIR(st.st_mode):
            die("%s is a symlink or not a directory" % path)
        if part != "autocoder":
            if st.st_uid != os.getuid():
                die("%s is not owned by uid %d" % (path, os.getuid()))
            if stat.S_IMODE(st.st_mode) != 0o700:
                os.chmod(path, 0o700)
    return path


def write(base, rel, states, state, pid, mode, worktree, mux, pane, socket, agents, *pairs):
    os.umask(0o077)
    if state not in states.split():
        die("unknown state '%s'" % state)
    given = {}
    for pair in pairs:
        key, eq, value = pair.partition("=")
        if not eq or key not in CARRIED:
            die("unknown field '%s'" % pair[:60])
        if value == "":
            given[key] = None
        elif key in ("issue", "turn_started_at", "last_exit_code"):
            if not re.fullmatch(r"[0-9]+", value):
                die("%s must be a number" % key)
            given[key] = int(value)
        elif key == "last_error_class":
            if value not in ERROR_CLASSES:
                die("unknown error class '%s'" % value)
            given[key] = value
        elif key == "last_error_text":
            text = value.encode("utf-8", "replace").decode("utf-8")
            given[key] = " ".join(re.sub(r"[\x00-\x1f\x7f]", " ", text).split())[:300] or None
        else:
            given[key] = value if value in agents.split() else "unknown"
    pid = int(pid)
    path = os.path.join(private_dir(base, os.path.dirname(rel)), os.path.basename(rel))
    live = processes({pid})
    old = load(path)
    if old is not None and not same_process(old, pid, live):
        old = None
    old = old or {}
    hb = {"schema": 1, "pid": pid, "mode": mode, "state": state, "updated_at": int(time.time()),
          "worktree": worktree, "mux": mux or None, "pane": pane or None, "socket": socket or None}
    # Keep the first reading for the same process: re-reading etime would let it drift by a second per write.
    start = old.get("pid_start_time")
    hb["pid_start_time"] = live.get(pid) if start is None else start
    for key in CARRIED:
        hb[key] = given[key] if key in given else old.get(key)
    if not hb["agent"]:
        hb["agent"] = agent_of(pid, agents.split())
    fd, tmp = tempfile.mkstemp(prefix=".heartbeat-", dir=os.path.dirname(path))   # 0600
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(hb, f, separators=(",", ":"), sort_keys=True)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def agent_of(pid, agents):
    """The agent CLI the owner is, by claim-owner.sh's rule: its command name or first two argv words."""
    for field, count in (("comm=", None), ("args=", 2)):
        out = subprocess.run(["ps", "-o", field, "-p", str(pid)], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, universal_newlines=True).stdout.strip()
        for word in (out.split()[:count] if count else [out]):
            if os.path.basename(word) in agents:
                return os.path.basename(word)
    return "unknown"


def every(base):
    out = []
    for path in sorted(glob.glob(os.path.join(glob.escape(base), "autocoder", "workers", "*", "*.json"))):
        hb = load(path)
        if hb is not None:
            out.append(hb)
    live = processes({hb["pid"] for hb in out})
    return [(hb, same_process(hb, hb["pid"], live)) for hb in out]


def main(cmd, base, *args):
    if cmd == "write":
        write(base, *args)
    elif cmd == "list":
        for hb, alive in every(base):
            if alive:
                show(hb)
    else:
        if cmd == "read":
            hb = load(os.path.join(base, "autocoder", "workers", args[0]))
            found = [] if hb is None else [(hb, same_process(hb, hb["pid"], processes({hb["pid"]})))]
        else:
            found = [(hb, alive) for hb, alive in every(base) if args[1] and [hb.get("mux"), hb.get("pane")] == list(args[:2])
                     and same_socket(hb.get("socket"), args[2])]
        if not found:
            sys.exit(1)
        alive = [hb for hb, ok in found if ok]
        if not alive:
            sys.exit(2)
        show(max(alive, key=lambda hb: hb.get("updated_at") or 0))


try:
    main(*sys.argv[1:])
except OSError as e:
    die("%s: %s" % (e.filename or "I/O error", e.strerror))
PY
}
