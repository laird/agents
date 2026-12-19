#!/usr/bin/env bash
# quota-status.sh — how much each agent provider has left, from what each one exposes.
#
# The manager reads this every monitor cycle (monitor-workers Step 4e) and the
# command surface serves it as `autocoder-ctl quota`. It answers, per provider in
# the preference order (.autocoder.json agentPreference / AUTOCODER_AGENT_PREFERENCE):
# is it installed, logged in, how full are its usage windows and when do they reset,
# is it recorded out of quota on this host, and how many swarm panes run on it.
#
# Where each number comes from (what was learned, 2026-11-28):
#   claude  Claude Code gives its 5-hour and 7-day usage only to the status line
#           (`rate_limits.five_hour|seven_day.used_percentage`, `resets_at`, Pro/Max
#           logins only). autocoder's statusline.sh saves what it renders to
#           $STATE/quota/claude.json, and that file is read here. A snapshot no
#           session has rendered within the limit below is stale (#643): its
#           windows keep the old number, marked `stale` with `age_seconds`, and it
#           is never `ok`. It still counts as low or exhausted, since usage only
#           rises until the window resets; otherwise the status is `unknown`.
#   codex   Every Codex session log (~/.codex/sessions/YYYY/MM/DD/*.jsonl) records
#           `payload.rate_limits`: `primary` (5 h) and `secondary` (7 d), each with
#           used_percent, window_minutes and resets_at, plus `credits`. The newest
#           reading is used. Usage does not move while nobody runs Codex, but this
#           host cannot see the account's other users, so an old reading is stale by
#           the same limit and rules as claude's (#644). That costs an idle Codex
#           nothing: `best` ranks `unknown` with `ok`.
#   grok    `grok usage --json` needs Grok's background service, which a headless
#           host may not run; its login probe (`grok auth status`) answers
#           "402 Payment Required: … usage balance exhausted" when it is out.
#   gemini, droid, pi  No usage command: installed and logged in only.
# Exhaustion recorded by quota-failover (any repo on this host) wins over all of it.
#
# A window whose resets_at has passed is shown as reset (0%), not the stale number.
#
# Usage:
#   quota-status.sh [--json] [--no-probe] [--repo DIR]
#     --json      one JSON object: {"providers": [...], "best": "<agent>"|null}
#     --no-probe  skip the login probes (fast; logged_in is null)
#     --repo DIR  the project, for its agentPreference (default: current repo)
#
# Environment:
#   AUTOCODER_QUOTA_LOW_PCT        a window this full or fuller is "low" (default 85)
#   AUTOCODER_QUOTA_STALE_MINUTES  a claude or codex figure older than this is stale
#                                  (default 60)
#   AUTOCODER_QUOTA_STATE_DIR      where the claude snapshot lives
#                                  (default ${XDG_STATE_HOME:-~/.local/state}/autocoder/quota)
#   CODEX_HOME                     Codex's home (default ~/.codex)
#   QUOTA_NOW_EPOCH, QUOTA_FAILOVER_STATE_DIR, AUTOCODER_QUOTA_AUTH_<AGENT>  (tests)
#
# Exit: 0; 2 on bad usage.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=repo-id-fns.sh
source "$SCRIPT_DIR/repo-id-fns.sh"
# shellcheck source=quota-failover-lib.sh
source "$SCRIPT_DIR/quota-failover-lib.sh"

JSON=false PROBE=true REPO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --json) JSON=true; shift ;;
    --no-probe) PROBE=false; shift ;;
    --repo) [ $# -ge 2 ] || { echo "quota-status: --repo needs a directory" >&2; exit 2; }; REPO="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "quota-status: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$REPO" ] || REPO=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
QUOTA_REPO="$REPO"

# One line per provider: agent <TAB> installed <TAB> logged_in <TAB> probe note
probe_rows() {
  local agent installed logged note out rc
  while IFS= read -r agent; do
    agent=$(printf '%s' "$agent" | tr -d '[:space:]')
    [ -n "$agent" ] && quota_known_agent "$agent" || continue
    installed=false logged="" note=""
    if command -v "$agent" >/dev/null 2>&1; then
      installed=true
      if [ "$PROBE" = true ]; then
        if quota_agent_usable "$agent" >/dev/null 2>&1; then logged=true; else logged=false; fi
        if [ "$agent" = grok ] && [ "$logged" = false ]; then
          # The probe's own words say why: a spent balance is quota, not a login.
          rc=0; out=$(quota_probe_run 15 grok auth status) || rc=$?
          case "$out" in
            *"402"*|*"balance exhausted"*|*"purchase more credits"*) note="balance exhausted" ;;
          esac
        fi
      fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$agent" "$installed" "$logged" "$note"
  done < <(quota_preference)
}

ROWS=$(probe_rows)
EXHAUSTED=$(quota_exhausted_on_host)

python3 - "$JSON" "$(quota_now)" "${AUTOCODER_QUOTA_LOW_PCT:-85}" \
  "${AUTOCODER_QUOTA_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/quota}" \
  "${CODEX_HOME:-$HOME/.codex}" \
  "${QUOTA_FAILOVER_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/autocoder/quota-failover}" \
  "$ROWS" "$EXHAUSTED" "${AUTOCODER_QUOTA_STALE_MINUTES:-60}" <<'PY'
import calendar, glob, json, math, os, re, sys, time
as_json, now, low_pct, qdir, codex_home, fdir, rows, exhausted, stale_min = sys.argv[1:10]
as_json = as_json == "true"; now = int(now); low_pct = float(low_pct)
stale_after = float(stale_min) * 60

def obj(x):
    """x if it is a JSON object, else an empty one: these files can hold anything."""
    return x if isinstance(x, dict) else {}

def number(x):
    """x as a finite float, or None."""
    try:
        n = float(x)
    except (TypeError, ValueError, OverflowError):
        return None
    return n if math.isfinite(n) else None

def age_of(stamp):
    """Seconds since an ISO UTC stamp; None when it is missing, unreadable or in the future."""
    try:
        stamp = re.sub(r"\.\d+Z$", "Z", stamp)   # Codex stamps carry milliseconds
        age = now - calendar.timegm(time.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return None
    return max(age, 0) if age > -300 else None   # a few minutes ahead is clock skew

def span(secs):
    h, m = divmod(int(secs) // 60, 60)
    d, h = divmod(h, 24)
    return f"{d}d{h}h" if d else f"{h}h{m:02d}m" if h else f"{m}m"

def window(name, used, minutes, resets_at, observed, seen):
    used, minutes, resets_at = number(used), number(minutes), number(resets_at)
    if used is None:
        return None
    age = age_of(seen)
    w = {"window": name, "used_percent": round(used, 1), "resets_at": None, "observed_at": observed,
         "last_seen_at": seen, "age_seconds": age, "stale": age is None or age > stale_after}
    if resets_at is not None and resets_at < 1e11:   # past that it is no time in seconds
        w["resets_at"] = int(resets_at)
    if minutes:
        w["window_minutes"] = int(minutes)
    if w["resets_at"] and w["resets_at"] <= now:
        w["used_percent"] = 0.0   # the window rolled over since it was seen
        w["reset_since_observed"] = True
    return w

def claude_windows():
    path = os.path.join(qdir, "claude.json")
    try:
        d = obj(json.load(open(path, encoding="utf-8")))
    except Exception:
        return []
    rl, changed = obj(d.get("rate_limits")), d.get("observed_at")
    # A snapshot from before last_seen_at existed has only the time it changed.
    seen = d.get("last_seen_at") or changed
    out = []
    for key, name, mins in (("five_hour", "5h", 300), ("seven_day", "7d", 10080)):
        r = obj(rl.get(key))
        w = window(name, r.get("used_percentage"), mins, r.get("resets_at"), changed, seen)
        if w: out.append(w)
    return out

def codex_reading(path):
    """The last usable reading in one session log: (timestamp, windows, credits), or None."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = [line for line in fh if '"rate_limits"' in line]
    except OSError:
        return None
    # Backwards to the first with a window: as a limit runs out, Codex follows the
    # real reading with "premium" ones whose windows are null.
    for line in reversed(lines):
        try:
            ev = obj(json.loads(line))
        except (ValueError, RecursionError):
            continue
        rl, seen, out = obj(obj(ev.get("payload")).get("rate_limits")), ev.get("timestamp"), []
        for key in ("primary", "secondary"):
            r = obj(rl.get(key))
            mins = number(r.get("window_minutes"))
            label = {300: "5h", 10080: "7d"}.get(mins) or (f"{mins:.0f}m" if mins else key)
            w = window(label, r.get("used_percent"), mins, r.get("resets_at"), seen, seen)
            if w: out.append(w)
        if out:
            return seen, out, obj(rl.get("credits")) or None
    return None

def codex_windows():
    logs = sorted(((os.path.getmtime(p), p) for p in
                   glob.glob(os.path.join(codex_home, "sessions", "*", "*", "*", "*.jsonl"))), reverse=True)
    best, best_age = None, None
    for mtime, path in logs[:20]:
        # The last log touched need not hold the newest reading, but a log last
        # written before the best reading cannot hold a newer one.
        if best_age is not None and now - mtime > best_age:
            break
        got = codex_reading(path)
        if not got:
            continue
        age = age_of(got[0])
        if best is None or (age is not None and (best_age is None or age < best_age)):
            best, best_age = got, age
    return (best[1], best[2]) if best else ([], None)

ex = {}
for line in exhausted.splitlines():
    parts = line.split()
    if len(parts) == 2:
        ex[parts[0]] = int(parts[1])

in_use = {}
for path in glob.glob(os.path.join(fdir, "*.json")):
    try:
        cur = obj(obj(json.load(open(path, encoding="utf-8"))).get("current"))
    except Exception:
        continue
    for agent in filter(lambda a: isinstance(a, str), cur.values()):
        in_use[agent] = in_use.get(agent, 0) + 1

providers = []
for line in rows.splitlines():
    agent, installed, logged, note = (line.split("\t") + ["", "", "", ""])[:4]
    p = {"agent": agent, "installed": installed == "true",
         "logged_in": None if logged == "" else logged == "true",
         "windows": [], "credits": None, "exhausted_until": ex.get(agent),
         "panes_recorded": in_use.get(agent, 0), "note": note or None}
    if agent == "claude":
        p["windows"] = claude_windows()
        if not p["windows"]:
            p["note"] = p["note"] or "no usage seen yet (the status line saves it; Pro/Max logins only)"
    elif agent == "codex":
        p["windows"], p["credits"] = codex_windows()
        if not p["windows"]:
            p["note"] = p["note"] or "no Codex session has reported its limits yet"
    elif agent != "grok" and p["installed"]:
        p["note"] = p["note"] or "reports no usage: installed and logged in only"
    if p["windows"]:   # one provider's windows come from one reading, so share its age
        w = p["windows"][0]
        seen = "at an unknown time" if w["age_seconds"] is None else f"{span(w['age_seconds'])} ago"
        p["note"] = f"STALE: usage last seen {seen}" if w["stale"] else f"usage seen {seen}"
    # Status: the first that applies.
    full = [w for w in p["windows"] if w["used_percent"] is not None and w["used_percent"] >= 100]
    lowish = [w for w in p["windows"] if w["used_percent"] is not None and w["used_percent"] >= low_pct]
    if not p["installed"]:
        st = "not-installed"
    elif p["exhausted_until"] and p["exhausted_until"] > now:
        st = "exhausted"
    elif p["note"] == "balance exhausted" or full:
        st = "exhausted"
    elif p["logged_in"] is False:
        st = "logged-out"
    elif lowish:
        st = "low"
    elif p["windows"] and not any(w["stale"] for w in p["windows"]):
        st = "ok"
    else:
        st = "unknown"
    p["status"] = st
    if st == "exhausted" and not p["exhausted_until"] and full:
        p["exhausted_until"] = max((w["resets_at"] or 0) for w in full) or None
    providers.append(p)

# The provider new work should go to: first in preference order that can run
# and isn't nearly full (ok, or unknown: logged in, no numbers), else the first
# that is low, else none.
best = next((p["agent"] for p in providers if p["status"] in ("ok", "unknown")), None) \
    or next((p["agent"] for p in providers if p["status"] == "low"), None)
doc = {"providers": providers, "best": best, "low_percent": low_pct, "checked_at": now}

if as_json:
    print(json.dumps(doc))
    sys.exit(0)

def when(ts):
    if not ts:
        return ""
    left = ts - now
    return span(left) if left > 0 else "now"

print(f"{'AGENT':<8} {'STATUS':<14} {'USAGE':<34} {'PANES':>5}  NOTE")
for p in providers:
    usage = "  ".join(f"{w['window']} {w['used_percent']:.0f}% (resets {when(w['resets_at'])})" if w["resets_at"]
                      else f"{w['window']} {w['used_percent']:.0f}%" for w in p["windows"])
    note = p["note"] or ""
    if p["status"] == "exhausted" and p["exhausted_until"]:
        note = (f"out until {time.strftime('%a %H:%M', time.localtime(p['exhausted_until']))}" + (f"; {note}" if note else ""))
    if p["credits"] and p["credits"].get("balance") not in (None, "0", 0):
        note = (note + "; " if note else "") + f"credits {p['credits'].get('balance')}"
    print(f"{p['agent']:<8} {p['status']:<14} {usage:<34} {p['panes_recorded']:>5}  {note}")
print(f"\nNew work should start on: {best or 'nothing — no provider has capacity'}")
PY
