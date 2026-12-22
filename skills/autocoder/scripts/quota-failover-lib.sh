# quota-failover-lib.sh — pure helpers for agent usage-limit failover.
#
# Source this file. It does not parse argv and it does not launch anything.
# quota-failover.sh is the watchdog that calls these.
#
# Detection reads pane text. It is per agent kind, and a GitHub API or GraphQL
# rate-limit line is never an agent quota hit (those strings share words like
# "rate limit exceeded" with Codex). A short provider retry (tokens-per-minute,
# "try again in 1.5s") is not a quota hit either: the CLI already waits those out.
#
# Strings (pane text, not the GitHub API):
#   claude  Claude Code 2.1.x, observed and documented:
#           "You've hit your weekly limit · resets Nov 27, 12am (America/New_York)"
#           "You've hit your 5-hour limit" / "session limit" / "out of usage credits"
#           "Usage limit reached · limit resets …" / "Continuing automatically at …"
#           "Goal paused · usage limit reached" / "/rate-limit-options"
#           dialog: "Stop and wait for limit to reset" /
#           "Wait here, then continue automatically" /
#           "Add funds to continue with usage credits" (detected, never chosen)
#           A model-family limit ("You've hit your Opus limit") is not a hit:
#           Claude can keep going on another model.
#   grok    1.0.92 binary: "API rate limit. Ask a team admin to purchase more credits"
#           "Usage limits are managed by your team."
#           "API error (status 402 Payment Required): Grok Build usage balance exhausted"
#   codex   0.172.0 binary: "rate limit exceeded", "unknown rate limit reached type:"
#           plus the allowance banners ("You've hit your usage limit",
#           "You're out of Codex and work usage", "5-hour work usage limit")
#   gemini  daily allowance: "exhausted your daily quota",
#           "reached your daily … quota limit", "Quota exceeded for quota metric",
#           TerminalQuotaError
#   droid, pi  allowance banners ("usage limit", "out of credits", "quota exhausted")
#           when that pane's agent is droid or pi. Not a TPM retry.

# State file. Tests set QUOTA_STATE_FILE. Otherwise one JSON file per repo under
# ${XDG_STATE_HOME:-~/.local/state}/autocoder/quota-failover/<repo-id>.json
quota_state_path() {
  if [ -n "${QUOTA_STATE_FILE:-}" ]; then
    printf '%s\n' "$QUOTA_STATE_FILE"
    return 0
  fi
  local dir id repo
  dir="${QUOTA_FAILOVER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/quota-failover}"
  repo="${QUOTA_REPO:-$PWD}"
  if declare -F autocoder_repo_id >/dev/null 2>&1; then
    id=$(autocoder_repo_id "$repo" 2>/dev/null || true)
  fi
  [ -n "${id:-}" ] || id=$(basename "$repo")
  printf '%s/%s.json\n' "$dir" "$id"
}

quota_now() {
  if [ -n "${QUOTA_NOW_EPOCH:-}" ]; then
    printf '%s\n' "$QUOTA_NOW_EPOCH"
  else
    date +%s
  fi
}

quota_known_agent() {
  case "$1" in
    claude|gemini|codex|droid|pi|grok) return 0 ;;
    *) return 1 ;;
  esac
}

# Prefix for slash commands. Claude plugin commands are /autocoder:…;
# every other agent lists the bare names.
quota_cmd_prefix() {
  case "$1" in
    claude) printf 'autocoder:' ;;
    *) printf '' ;;
  esac
}

# Resume command for a worker. Issue number when the branch names one, so the
# same claim is what the new agent opens; otherwise the loop.
quota_worker_prompt() {
  local agent="$1" issue="${2:-}" p
  p=$(quota_cmd_prefix "$agent")
  if [ -n "$issue" ]; then
    printf '/%sfix %s' "$p" "$issue"
  else
    printf '/%sfix-loop' "$p"
  fi
}

# Two lines. The manager reads its state, then starts the monitor loop.
quota_manager_prompt_lines() {
  local p
  p=$(quota_cmd_prefix "$1")
  printf '/%smanager-resume --non-interactive\n' "$p"
  printf '/%smonitor-loop\n' "$p"
}

# shellcheck source=branch-policy-fns.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/branch-policy-fns.sh"

# Issue number from a worktree branch, or nothing. The branch-naming policy
# (issue_from_branch, #623) decides, read in that worktree so its own
# .autocoder.json applies: the same rule worktree-issue.sh uses. An invalid
# `branch` block prints the resolver's error and returns 2 with no number.
quota_issue_of_worktree() {
  local branch rc=0
  branch=$(git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 0
  (cd "$1" && issue_from_branch "$branch") || rc=$?
  [ "$rc" -eq 2 ] && return 2
  return 0
}

# quota_py <exhausted|line|reset> <agent> <text>
# exhausted: exit 0 when the text is that agent's quota banner.
# line: the same test, but also print the last line that matches (#686); a banner wrapped across lines
#   matches as a whole and prints an empty line.
# reset: print "epoch<TAB>snippet" for the reset time, or nothing.
quota_py() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import calendar, re, sys
from datetime import datetime, timedelta, timezone
try:
    from zoneinfo import ZoneInfo
except ImportError:
    ZoneInfo = None

cmd, agent, text = sys.argv[1], sys.argv[2], sys.argv[3]

def github_line(line):
    low = line.lower()
    if "api rate limit exceeded" in low:
        return True
    if "secondary rate limit" in low:
        return True
    if "x-ratelimit-" in low:
        return True
    if "rate limit exceeded for user" in low or "rate limit exceeded for installation" in low:
        return True
    if "graphql" in low and "rate limit" in low:
        return True
    if "gh api" in low and "rate limit" in low:
        return True
    stripped = low.strip()
    if stripped.startswith("gh:") and "rate limit" in low:
        return True
    return False

def transient_line(line):
    # A provider retry the CLI already handles. "try again at <date>" is a
    # real reset and must stay; "try again in 1.5s" is not.
    low = line.lower()
    if re.search(r"try again in \d+(?:\.\d+)?\s*s", low):
        return True
    if re.search(r"retry in \d+(?:\.\d+)?\s*s", low):
        return True
    if "tokens per min" in low or "tokens per minute" in low:
        return True
    if re.search(r"\btpm\b", low):
        return True
    if "exceeded retry limit" in low:
        return True
    if "server_is_overloaded" in low or "at capacity" in low:
        return True
    return False

def kept(raw):
    lines = []
    for line in raw.splitlines():
        if github_line(line) or transient_line(line):
            continue
        lines.append(line)
    return "\n".join(lines)

PATTERNS = {
    "claude": [
        r"you'?ve hit your (?:weekly|session|5-hour|daily) limit",
        r"out of usage credits",
        r"usage limit reached",
        r"goal paused\s*[·|:.\-]*\s*usage limit",
        r"/rate-limit-options",
        r"stop and wait for limit to reset",
        r"wait here, then continue automatically",
        r"add funds to continue with usage credits",
        r"continuing automatically at",
        r"claude usage limit reached",
    ],
    "grok": [
        r"ask a team admin to purchase more credits",
        r"usage limits are managed by your team",
        r"grok build usage balance exhausted",
        r"you have run out of credits or need a grok subscription",
    ],
    "codex": [
        r"unknown rate limit reached type:",
        r"you'?ve hit your usage limit",
        r"you'?re out of codex and work usage",
        r"you'?ve reached your 5-hour work usage limit",
        r"you have reached your 5-hour work usage limit",
        r"you'?ve used all codex and work usage",
        r"your workspace is out of credits",
        r"rate limit exceeded",
    ],
    "gemini": [
        r"exhausted your daily quota",
        r"reached your daily(?: \S+)? quota",
        r"quota exceeded for quota metric",
        r"terminalquotaerror",
    ],
    "droid": [
        r"you'?ve reached your usage limit",
        r"you'?ve hit your usage limit",
        r"usage limit reached",
        r"out of (?:usage )?credits",
        r"quota exhausted",
    ],
    "pi": [
        r"you'?ve reached your usage limit",
        r"you'?ve hit your usage limit",
        r"usage limit reached",
        r"out of (?:usage )?credits",
        r"quota exhausted",
    ],
}

def exhausted(kind, raw):
    body = kept(raw)
    for pat in PATTERNS.get(kind, []):
        if re.search(pat, body, re.I):
            return True
    if kind == "grok":
        # grok's messages are wider than a worker's pane, and the pane text is as drawn:
        # wrapped, even inside a word. Its patterns are plain phrases, so compare without
        # white space (or a box border) (#669).
        flat = re.sub(r"[\s│┃]+", "", body).lower()
        return any(pat.replace(" ", "") in flat for pat in PATTERNS[kind])
    return False

def zone_for(name):
    name = (name or "").strip()
    if name and ZoneInfo is not None and "/" in name:
        try:
            return ZoneInfo(name)
        except Exception:
            pass
    return datetime.now().astimezone().tzinfo

def hour24(h, minute, ap):
    h = int(h)
    minute = int(minute or 0)
    if ap.lower() == "am":
        h = 0 if h == 12 else h
    else:
        h = h if h == 12 else h + 12
    return h, minute

MONTHS = {}
for i, name in enumerate(calendar.month_abbr):
    if name:
        MONTHS[name.lower()] = i
for i, name in enumerate(calendar.month_name):
    if name:
        MONTHS[name.lower()] = i

def now_utc():
    raw = __import__("os").environ.get("QUOTA_NOW_EPOCH", "")
    if raw:
        return datetime.fromtimestamp(int(raw), timezone.utc)
    return datetime.now(timezone.utc)

def bump_year(dt, now):
    # A date with no year that is well behind us is next year's ("resets Jan 2"
    # read on Dec 30). One a few days behind is a banner left on screen after
    # its reset: it stays in the past, so the caller can tell it is stale
    # (#590). Limits reset within a week, so half a year separates the two.
    if (now - dt).total_seconds() > 180 * 86400:
        try:
            return dt.replace(year=dt.year + 1)
        except ValueError:
            return dt.replace(year=dt.year + 1, day=28)
    return dt

def parse_reset(raw):
    body = kept(raw)
    now = now_utc()
    # Highest priority: an explicit calendar date.
    m = re.search(
        r"resets?\s+([A-Za-z]+)\s+(\d{1,2}),\s*(\d{1,2})(?::(\d{2}))?\s*(am|pm)\s*(?:\(([^)]+)\))?",
        body, re.I)
    if m and m.group(1).lower() in MONTHS:
        tz = zone_for(m.group(6))
        hh, mm = hour24(m.group(3), m.group(4), m.group(5))
        local_now = now.astimezone(tz)
        dt = datetime(local_now.year, MONTHS[m.group(1).lower()], int(m.group(2)), hh, mm, tzinfo=tz)
        dt = bump_year(dt, now)
        return int(dt.timestamp()), m.group(0).strip()
    m = re.search(
        r"try again at\s+(\d{1,2})\s+([A-Za-z]+)\s+(\d{4}),\s*(\d{1,2})(?::(\d{2}))?\s*(am|pm)?",
        body, re.I)
    if m and m.group(2).lower() in MONTHS:
        if m.group(6):
            hh, mm = hour24(m.group(4), m.group(5), m.group(6))
        else:
            hh, mm = int(m.group(4)), int(m.group(5) or 0)
        tz = datetime.now().astimezone().tzinfo
        dt = datetime(int(m.group(3)), MONTHS[m.group(2).lower()], int(m.group(1)), hh, mm, tzinfo=tz)
        return int(dt.timestamp()), m.group(0).strip()
    m = re.search(
        r"resets?\s+(Mon|Tue|Wed|Thu|Fri|Sat|Sun)[a-z]*\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)",
        body, re.I)
    if m:
        want = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"].index(m.group(1).lower()[:3])
        hh, mm = hour24(m.group(2), m.group(3), m.group(4))
        tz = datetime.now().astimezone().tzinfo
        local = now.astimezone(tz).replace(second=0, microsecond=0)
        for add in range(0, 8):
            cand = (local + timedelta(days=add)).replace(hour=hh, minute=mm)
            if cand.weekday() == want and cand > local:
                return int(cand.timestamp()), m.group(0).strip()
    m = re.search(
        r"(?:resets?|continuing automatically at)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)",
        body, re.I)
    if m:
        tzname = re.search(r"\(([A-Za-z]+/[A-Za-z0-9_+\-]+)\)", body)
        tz = zone_for(tzname.group(1) if tzname else "")
        hh, mm = hour24(m.group(1), m.group(2), m.group(3))
        local = now.astimezone(tz).replace(second=0, microsecond=0)
        cand = local.replace(hour=hh, minute=mm)
        if cand <= local:
            cand = cand + timedelta(days=1)
        return int(cand.timestamp()), m.group(0).strip()
    return None

if cmd == "exhausted":
    sys.exit(0 if exhausted(agent, text) else 1)
if cmd == "line":
    if not exhausted(agent, text):
        sys.exit(1)
    print(next((l.strip() for l in reversed(text.splitlines()) if exhausted(agent, l)), ""))
    sys.exit(0)
if cmd == "reset":
    found = parse_reset(text)
    if found:
        print("%s\t%s" % (found[0], found[1]))
    sys.exit(0)
sys.exit(2)
PY
}

# Exit 0 when stdin (or the rest of the pane, passed by the caller via a pipe)
# shows that agent's quota exhaustion.
quota_pane_exhausted() {
  local agent="$1" text
  text=$(cat)
  quota_py exhausted "$agent" "$text" >/dev/null
}

# Print epoch<TAB>snippet for a reset time in stdin, or nothing.
quota_parse_reset() {
  local text
  text=$(cat)
  quota_py reset "" "$text"
}

# quota_banner_stale [agent]: exit 0 when the banner in stdin is a dialog left
# on screen after its limit reset, not a new hit (#590). Either its reset time
# has passed ("resets Dec 11, 3pm"), or, for the forms that always roll forward
# ("resets 3pm", "resets Thu 3pm"), it shows the very reset text recorded for
# this agent and that recorded time passed less than 12h ago. The same text
# cannot be a new limit that soon: a 5-hour window resetting at the same clock
# time is a day away, a weekly one a week. No parsable time: never stale.
quota_banner_stale() {
  local agent="${1:-}" parsed until snippet now rec_until rec_text
  parsed=$(quota_parse_reset || true)
  [ -n "$parsed" ] || return 1
  until=${parsed%%$'\t'*}
  snippet=${parsed#*$'\t'}
  now=$(quota_now)
  [ "$until" -le "$now" ] && return 0
  [ -n "$agent" ] || return 1
  rec_until=$(quota_state_get until "$agent")
  rec_text=$(quota_state_get reset_text "$agent")
  [ -n "$rec_until" ] && [ "$rec_text" = "$snippet" ] || return 1
  [ "$rec_until" -le "$now" ] && [ $(( now - rec_until )) -lt 43200 ]
}

quota_preference() {
  local out
  if [ -n "${AUTOCODER_AGENT_PREFERENCE:-}" ]; then
    printf '%s\n' "$AUTOCODER_AGENT_PREFERENCE" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' || true
    return 0
  fi
  if [ -n "${QUOTA_REPO:-}" ] && [ -f "$QUOTA_REPO/.autocoder.json" ]; then
    out=$(python3 -I - "$QUOTA_REPO/.autocoder.json" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
pref = data.get("agentPreference")
if isinstance(pref, str):
    items = [p.strip() for p in pref.split(",")]
elif isinstance(pref, list):
    items = [str(p).strip() for p in pref]
else:
    items = []
for item in items:
    if item:
        print(item)
PY
)
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  # Claude, Codex, and Grok are the interchangeable set: any one of them can
  # take a pane the others cannot run. The rest follow.
  printf '%s\n' claude codex grok gemini droid pi
}

# Cheap usability check. Exit 0 only when the binary is installed AND a probe
# says it is authenticated. AUTOCODER_QUOTA_AUTH_<AGENT> replaces the probe
# (a bash -c snippet) so tests can fake it. An unknown auth subcommand falls
# back to a credential file or an agent-specific env key; a definite "not
# logged in" does not. For gemini and droid this check is the whole probe.
quota_credential_present() {
  local agent="$1" f
  case "$agent" in
    claude)
      [ -f "$HOME/.claude/.credentials.json" ] && return 0
      [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ] && return 0
      ;;
    codex)
      [ -f "$HOME/.codex/auth.json" ] && return 0
      [ -n "${CODEX_API_KEY:-}${OPENAI_API_KEY:-}" ] && return 0
      ;;
    grok)
      for f in "$HOME/.grok/auth.json" "$HOME/.grok/credentials.json" "$HOME/.config/grok/auth.json"; do
        [ -f "$f" ] && return 0
      done
      [ -n "${XAI_API_KEY:-}${GROK_API_KEY:-}" ] && return 0
      ;;
    gemini)
      [ -f "$HOME/.gemini/oauth_creds.json" ] && return 0
      # The login method picked in /auth, which logout clears; google_accounts.json
      # outlives a logout, so it proves nothing. Older versions named the key selectedAuthType.
      grep -qE '"selected(Auth)?Type"[[:space:]]*:[[:space:]]*"[^"]' "$HOME/.gemini/settings.json" 2>/dev/null && return 0
      [ -n "${GEMINI_API_KEY:-}${GOOGLE_API_KEY:-}${GOOGLE_GENAI_API_KEY:-}" ] && return 0
      ;;
    droid)
      # The login is a file named after where its key is kept. settings.json is only
      # preferences.
      for f in auth.v2.file auth.v2.keyring auth.v2.loginkeychain auth.encrypted auth.json; do
        [ -f "$HOME/.factory/$f" ] && return 0
      done
      [ -n "${FACTORY_API_KEY:-}" ] && return 0
      ;;
    pi)
      [ -f "$HOME/.pi/agent/auth.json" ] && return 0
      [ -f "$HOME/.pi/agent/settings.json" ] && return 0
      ;;
  esac
  return 1
}

# pi has no `auth status`; `pi auth check` needs --provider and/or --model (#453).
# Print the flags for pi's configured default, one argv token per line. Settings
# merge key by key, as pi merges them: the repo's .pi/settings.json (QUOTA_REPO,
# else $PWD) over the agent directory's settings.json. A blank value does not
# override. Both flags are printed when both keys are set. Prints nothing
# (exit 1) when neither key is set.
quota_pi_auth_target() {
  local agent_dir="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
  python3 -I - "$agent_dir/settings.json" "${QUOTA_REPO:-$PWD}/.pi/settings.json" <<'PY'
import json, sys
merged = {}
for path in sys.argv[1:]:
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        continue
    if not isinstance(data, dict):
        continue
    for key in ("defaultProvider", "defaultModel"):
        value = data.get(key)
        if isinstance(value, str) and value.strip():
            merged[key] = value.strip()
out = []
for key, flag in (("defaultProvider", "--provider"), ("defaultModel", "--model")):
    if key in merged:
        out += [flag, merged[key]]
if not out:
    sys.exit(1)
print("\n".join(out))
PY
}

# quota_probe_run <seconds> <cmd...>: run an agent CLI's login probe with no
# terminal at all (#630). Under timeout(1) the CLI sits in a background process
# group, where touching the tty stops it: GNU timeout then reports 124 and
# uutils' hangs with it. An empty stdin is not enough, because grok opens
# /dev/tty itself, so the CLI gets its own session. Prints stdout and stderr
# together; exits with the CLI's status, or 124 after killing it at the limit.
# Being in its own session, the CLI gets no signal meant for the caller: an
# interrupted probe has to kill it. Its output goes through a file, so a child
# it leaves behind cannot hold the caller's $(...) open (#633).
quota_probe_run() {
  python3 -I - "$@" <<'PY'
import os, shutil, signal, subprocess, sys, tempfile

def interrupted(signum, frame):
    sys.exit(128 + signum)

for sig in (signal.SIGTERM, signal.SIGHUP):
    if signal.getsignal(sig) != signal.SIG_IGN:  # nohup's SIGHUP stays ignored
        signal.signal(sig, interrupted)
out = tempfile.TemporaryFile()
try:
    proc = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=out,
                            stderr=subprocess.STDOUT, start_new_session=True)
except OSError as err:
    print(err)
    sys.exit(127)
try:
    rc = proc.wait(timeout=float(sys.argv[1]))
except BaseException as err:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except OSError:
        pass
    proc.wait()
    if not isinstance(err, subprocess.TimeoutExpired):
        sys.exit(err.code if isinstance(err, SystemExit) else 130)
    rc = 124
out.seek(0)
shutil.copyfileobj(out, sys.stdout.buffer)
sys.exit(rc if rc >= 0 else 128 - rc)
PY
}

quota_default_auth_probe() {
  local agent="$1" out rc=0
  local -a cmd target
  case "$agent" in
    codex) cmd=(codex login status) ;;
    pi)
      # No configured provider means pi has nothing to run on: not usable.
      local line
      target=()
      while IFS= read -r line; do target+=("$line"); done < <(quota_pi_auth_target)
      [ "${#target[@]}" -ge 2 ] || return 1
      cmd=(pi auth check "${target[@]}")
      ;;
    # grok has no `auth` command: it takes the words as a prompt and runs an agent turn
    # (#669). `grok models` answers in under a second and exits 0 either way: "You are
    # logged in with grok.com.", "You are using XAI_API_KEY." or "You are not authenticated."
    grok) cmd=(grok models) ;;
    # gemini and droid have no `auth` command either: gemini's default command is
    # `[query..]`, droid's `[prompt...]` (#671).
    gemini|droid) quota_credential_present "$agent"; return $? ;;
    *) cmd=("$agent" auth status) ;;
  esac
  out=$(quota_probe_run 15 "${cmd[@]}") || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$out" | grep -qiE 'not logged in|not authenticated|logged out|login required|"loggedIn"[[:space:]]*:[[:space:]]*false' \
      && return 1
    return 0
  fi
  # A CLI that lacks the probe's subcommand ("Unknown auth command", "unknown
  # subcommand", ...) degrades to the credential check, never to "never usable".
  if printf '%s' "$out" | grep -qiE 'unknown ([a-z-]+ )?(sub)?command|unrecognized|unexpected argument|invalid choice|no such (sub)?command'; then
    quota_credential_present "$agent"
    return $?
  fi
  return 1
}

quota_agent_usable() {
  local agent="$1" var snippet
  quota_known_agent "$agent" || return 1
  command -v "$agent" >/dev/null 2>&1 || return 1
  var=$(printf 'AUTOCODER_QUOTA_AUTH_%s' "$agent" | tr '[:lower:]' '[:upper:]')
  snippet=$(eval "printf '%s' \"\${$var:-}\"")
  if [ -n "$snippet" ]; then
    bash -c "$snippet"
    return $?
  fi
  quota_default_auth_probe "$agent"
}

quota_state_get() {
  local op="$1" key="$2" f
  f=$(quota_state_path)
  [ -f "$f" ] || return 0
  python3 -I - "$f" "$op" "$key" <<'PY'
import json, sys
path, op, key = sys.argv[1:]
try:
    data = json.load(open(path, encoding="utf-8"))
except Exception:
    sys.exit(0)
if op == "until":
    row = (data.get("exhausted") or {}).get(key) or {}
    val = row.get("until")
    if val is not None:
        print(val)
elif op == "reset_text":
    row = (data.get("exhausted") or {}).get(key) or {}
    print(row.get("reset_text") or "")
elif op == "current":
    print((data.get("current") or {}).get(key) or "")
elif op == "switched":
    val = (data.get("switched") or {}).get(key)
    if val is not None:
        print(val)
elif op == "mark":
    print((data.get("marks") or {}).get(key) or "")
elif op == "switch_times":
    for ts in (data.get("switch_log") or {}).get(key) or []:
        print(ts)
PY
}

quota_state_set() {
  local op="$1" key="$2" a="${3:-}" b="${4:-}" f
  f=$(quota_state_path)
  mkdir -p "$(dirname "$f")"
  [ -f "$f" ] || printf '%s\n' '{}' > "$f"
  (
    flock -x 9
    python3 -I - "$f" "$op" "$key" "$a" "$b" <<'PY'
import json, os, sys, tempfile
path, op, key, a, b = sys.argv[1:]
try:
    data = json.load(open(path, encoding="utf-8"))
except Exception:
    data = {}
data.setdefault("exhausted", {})
data.setdefault("current", {})
data.setdefault("switched", {})
if op == "exhausted":
    data["exhausted"][key] = {
        "until": int(a),
        "reset_text": b,
        "seen": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
elif op == "current":
    data["current"][key] = a
elif op == "switched":
    data["switched"][key] = int(a)
elif op == "mark":
    data.setdefault("marks", {})[key] = a
elif op == "switch_log":
    # Append a switch time, keeping only the last hour's (the breaker's window).
    log = data.setdefault("switch_log", {})
    now = int(a)
    log[key] = [t for t in (log.get(key) or []) if now - int(t) < 3600] + [now]
fd, tmp = tempfile.mkstemp(prefix=".quota.", dir=os.path.dirname(path) or ".")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
  ) 9>>"$f.lock"
}

# 0 when a recorded exhaustion is still in the future, or this tick already
# saw the agent exhausted (QUOTA_SEEN_EXHAUSTED).
quota_agent_blocked() {
  local agent="$1" until now
  case " ${QUOTA_SEEN_EXHAUSTED:-} " in
    *" $agent "*) return 0 ;;
  esac
  until=$(quota_state_get until "$agent")
  [ -n "$until" ] || return 1
  now=$(quota_now)
  [ "$until" -gt "$now" ]
}

# First preference that is installed, authenticated, and not exhausted.
quota_best_usable() {
  local agent
  while IFS= read -r agent; do
    agent=$(printf '%s' "$agent" | tr -d '[:space:]')
    [ -n "$agent" ] || continue
    quota_known_agent "$agent" || continue
    quota_agent_blocked "$agent" && continue
    quota_agent_usable "$agent" || continue
    printf '%s\n' "$agent"
    return 0
  done < <(quota_preference)
  return 1
}

# 0 when best is a higher preference whose recorded exhaustion has ended.
# No record means the swarm was started on `current` on purpose: do not move it.
quota_should_failback() {
  local current="$1" best="$2" until now
  [ -n "$best" ] && [ "$best" != "$current" ] || return 1
  until=$(quota_state_get until "$best")
  [ -n "$until" ] || return 1
  now=$(quota_now)
  [ "$until" -le "$now" ]
}

# Record exhaustion. Prints the until epoch. Parsed reset when the pane shows
# one; otherwise now + AUTOCODER_QUOTA_UNKNOWN_COOLDOWN_S (default 6h).
quota_record_exhaustion() {
  local agent="$1" text="$2" parsed until reset_text now cooldown
  now=$(quota_now)
  parsed=$(printf '%s' "$text" | quota_parse_reset || true)
  if [ -n "$parsed" ]; then
    until=${parsed%%$'\t'*}
    reset_text=${parsed#*$'\t'}
  else
    cooldown="${AUTOCODER_QUOTA_UNKNOWN_COOLDOWN_S:-21600}"
    until=$(( now + cooldown ))
    reset_text=""
  fi
  if [ "$until" -le "$now" ]; then
    until=$(( now + 60 ))
  fi
  quota_state_set exhausted "$agent" "$until" "$reset_text"
  printf '%s\n' "$until"
}

quota_in_cooldown() {
  local key="$1" ts now window
  ts=$(quota_state_get switched "$key")
  [ -n "$ts" ] || return 1
  now=$(quota_now)
  window="${QUOTA_SWITCH_COOLDOWN:-120}"
  [ $(( now - ts )) -lt "$window" ]
}

# Circuit breaker (#590): exit 0 when `key` has already switched
# QUOTA_SWITCH_MAX_PER_HOUR times (default 3) in the last hour. A real limit
# moves a worktree once or twice; more is a loop the watchdog cannot see.
quota_breaker_tripped() {
  local key="$1" now max n=0 ts
  now=$(quota_now)
  max="${QUOTA_SWITCH_MAX_PER_HOUR:-3}"
  while IFS= read -r ts; do
    [ -n "$ts" ] && [ $(( now - ts )) -lt 3600 ] && n=$((n + 1))
  done < <(quota_state_get switch_times "$key")
  [ "$n" -ge "$max" ]
}

# herdr status values that mean the pane is sitting between turns. `blocked`
# is not idle: that is a dialog (often a tool-permission prompt) and failback
# must not kill it. Unknown (tmux, when herdr has no row) is not idle either.
# Failover on quota text does not consult this.
quota_status_idle() {
  case "$1" in
    idle|done) return 0 ;;
    *) return 1 ;;
  esac
}

# ── Launching on an agent that can run ───────────────────────────────────────
# Usage limits belong to the account, not the repo, but each repo's state file
# records only what its own panes showed. Print "<agent> <until>" for every
# agent whose recorded exhaustion has not ended, in ANY repo's state file under
# the state directory, so a launch in one repo avoids an agent another repo's
# panes already saw run out.
quota_exhausted_on_host() {
  local dir
  dir="${QUOTA_FAILOVER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/quota-failover}"
  [ -d "$dir" ] || return 0
  python3 -I - "$dir" "$(quota_now)" <<'PY'
import glob, json, os, sys
d, now = sys.argv[1], int(sys.argv[2])
best = {}
for path in glob.glob(os.path.join(d, "*.json")):
    try:
        data = json.load(open(path, encoding="utf-8"))
    except Exception:
        continue
    for agent, row in (data.get("exhausted") or {}).items():
        try:
            until = int((row or {}).get("until"))
        except (TypeError, ValueError):
            continue
        if until > now and until > best.get(agent, 0):
            best[agent] = until
for agent, until in sorted(best.items()):
    print(agent, until)
PY
}

# The agent a launcher (start-parallel, add-worker, restart-worker) should
# start: the requested one when it can run, otherwise the first agent in the
# preference order that is installed, authenticated and not out of quota on
# this host (quota_best_usable). Prints the agent on stdout and, when it is not
# the one requested, says why on stderr. Returns 1 only when no agent at all is
# installed.
#
#   $1  requested agent, or "" to choose
#   $2  the project repo (for .autocoder.json agentPreference)
#
# AUTOCODER_STRICT_AGENT=1 keeps an explicit request even when it cannot run.
quota_launch_agent() {
  local requested="$1" repo="${2:-$PWD}" agent until why best line seen=""
  QUOTA_REPO="$repo"
  while read -r agent until; do
    [ -n "$agent" ] && seen="$seen $agent"
  done < <(quota_exhausted_on_host)
  QUOTA_SEEN_EXHAUSTED="${QUOTA_SEEN_EXHAUSTED:-}$seen"

  # An agent this file does not know is kept as asked: there is no way to
  # judge it, and the launcher reports what it cannot launch itself.
  if [ -n "$requested" ] && { [ "${AUTOCODER_STRICT_AGENT:-0}" = 1 ] || ! quota_known_agent "$requested"; }; then
    printf '%s\n' "$requested"
    return 0
  fi
  if [ -n "$requested" ] && ! quota_agent_blocked "$requested" && quota_agent_usable "$requested" >/dev/null 2>&1; then
    printf '%s\n' "$requested"
    return 0
  fi
  best=$(quota_best_usable 2>/dev/null || true)
  if [ -n "$requested" ]; then
    if quota_agent_blocked "$requested"; then
      until=$(quota_exhausted_on_host | awk -v a="$requested" '$1 == a { print $2 }')
      why="is out of quota${until:+ until $(date -d "@$until" '+%a %H:%M' 2>/dev/null || date -r "$until" '+%a %H:%M' 2>/dev/null || echo "$until")}"
    elif ! command -v "$requested" >/dev/null 2>&1; then
      why="is not installed"
    elif ! command -v python3 >/dev/null 2>&1; then
      why="cannot be checked (python3 is not installed, and the login check needs it)"
    else
      why="cannot run (not logged in, or no credit left)"
    fi
    if [ -n "$best" ]; then
      echo "⚠️  $requested $why; starting on $best instead (AUTOCODER_STRICT_AGENT=1 keeps $requested)." >&2
      printf '%s\n' "$best"
    else
      echo "⚠️  $requested $why, and no other configured agent can run either; starting on $requested anyway." >&2
      printf '%s\n' "$requested"
    fi
    return 0
  fi
  if [ -n "$best" ]; then
    printf '%s\n' "$best"
    return 0
  fi
  # Nothing passes the checks: fall back to the first installed agent, as before.
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    if [ -n "$line" ] && command -v "$line" >/dev/null 2>&1; then
      why="No configured agent passed the quota and login checks"
      command -v python3 >/dev/null 2>&1 || why="$why (python3 is not installed, and the login check needs it)"
      echo "⚠️  $why; starting on $line, the first one installed." >&2
      printf '%s\n' "$line"
      return 0
    fi
  done < <(quota_preference)
  return 1
}

# The agent a (re)started MANAGER runs on, for the idle sentinel's wake: the
# swarm's agent ($2), kept only if it can run (quota_launch_agent), and
# otherwise the first agent in the preference order that can. The agent quota
# failover last moved the manager to (state `current manager`) is asked for only
# when the swarm names no agent (#578): that record outlives the limit that
# caused it, so starting from it put every later wake back on the stand-in
# while the swarm's own agent had quota again. Prints the agent; says why on
# stderr when it changed.
#   $1  the project repo   $2  the swarm's agent (manifest "agent")
quota_manager_agent() {
  local repo="$1" swarm_agent="$2" want="$2"
  [ -n "$want" ] || want=$(QUOTA_REPO="$repo" quota_state_get current manager 2>/dev/null || true)
  quota_launch_agent "$want" "$repo"
}
