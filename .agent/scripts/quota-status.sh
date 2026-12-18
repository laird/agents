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
#           logins only). autocoder's statusline.sh saves each render to
#           $STATE/quota/claude.json, and that file is read here.
#   codex   Every Codex session log (~/.codex/sessions/YYYY/MM/DD/*.jsonl) records
#           `payload.rate_limits`: `primary` (5 h) and `secondary` (7 d), each with
#           used_percent, window_minutes and resets_at, plus `credits`. The newest
#           log that has one is read.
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
          rc=0; out=$(timeout 15 grok auth status </dev/null 2>&1) || rc=$?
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
  "$ROWS" "$EXHAUSTED" <<'PY'
import glob, json, os, sys, time
as_json, now, low_pct, qdir, codex_home, fdir, rows, exhausted = sys.argv[1:9]
as_json = as_json == "true"; now = int(now); low_pct = float(low_pct)

def window(name, used, minutes, resets_at, observed):
    w = {"window": name, "used_percent": None, "resets_at": None, "observed_at": observed}
    try:
        w["used_percent"] = round(float(used), 1)
    except (TypeError, ValueError):
        return None
    try:
        w["resets_at"] = int(resets_at)
    except (TypeError, ValueError):
        pass
    if minutes:
        w["window_minutes"] = int(minutes)
    if w["resets_at"] and w["resets_at"] <= now:
        w["used_percent"] = 0.0   # the window rolled over since it was seen
        w["reset_since_observed"] = True
    return w

def claude_windows():
    path = os.path.join(qdir, "claude.json")
    try:
        d = json.load(open(path, encoding="utf-8"))
    except Exception:
        return [], None
    rl, seen = d.get("rate_limits") or {}, d.get("observed_at")
    out = []
    for key, name, mins in (("five_hour", "5h", 300), ("seven_day", "7d", 10080)):
        r = rl.get(key) or {}
        w = window(name, r.get("used_percentage"), mins, r.get("resets_at"), seen)
        if w: out.append(w)
    return out, None

def codex_windows():
    logs = sorted(glob.glob(os.path.join(codex_home, "sessions", "*", "*", "*", "*.jsonl")),
                  key=lambda p: os.path.getmtime(p), reverse=True)
    for path in logs[:20]:
        last = None
        try:
            with open(path, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if '"rate_limits"' in line:
                        last = line
        except OSError:
            continue
        if not last:
            continue
        try:
            ev = json.loads(last)
        except ValueError:
            continue
        rl = (ev.get("payload") or {}).get("rate_limits") or {}
        seen = ev.get("timestamp")
        out = []
        for key, name in (("primary", None), ("secondary", None)):
            r = rl.get(key) or {}
            mins = r.get("window_minutes")
            label = name or ({300: "5h", 10080: "7d"}.get(mins) or (f"{mins}m" if mins else key))
            w = window(label, r.get("used_percent"), mins, r.get("resets_at"), seen)
            if w: out.append(w)
        credits = rl.get("credits") or None
        return out, credits
    return [], None

ex = {}
for line in exhausted.splitlines():
    parts = line.split()
    if len(parts) == 2:
        ex[parts[0]] = int(parts[1])

in_use = {}
for path in glob.glob(os.path.join(fdir, "*.json")):
    try:
        cur = (json.load(open(path, encoding="utf-8")).get("current") or {})
    except Exception:
        continue
    for _, agent in cur.items():
        in_use[agent] = in_use.get(agent, 0) + 1

providers = []
for line in rows.splitlines():
    agent, installed, logged, note = (line.split("\t") + ["", "", "", ""])[:4]
    p = {"agent": agent, "installed": installed == "true",
         "logged_in": None if logged == "" else logged == "true",
         "windows": [], "credits": None, "exhausted_until": ex.get(agent),
         "panes_recorded": in_use.get(agent, 0), "note": note or None}
    if agent == "claude":
        p["windows"], _ = claude_windows()
        if not p["windows"]:
            p["note"] = p["note"] or "no usage seen yet (the status line saves it; Pro/Max logins only)"
    elif agent == "codex":
        p["windows"], p["credits"] = codex_windows()
        if not p["windows"]:
            p["note"] = p["note"] or "no Codex session has reported its limits yet"
    elif agent != "grok" and p["installed"]:
        p["note"] = p["note"] or "reports no usage: installed and logged in only"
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
    elif p["windows"]:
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
    if left <= 0:
        return "now"
    h, m = divmod(left // 60, 60)
    d, h = divmod(h, 24)
    return (f"{d}d{h}h" if d else f"{h}h{m:02d}m")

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
