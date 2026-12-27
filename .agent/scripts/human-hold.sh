#!/usr/bin/env bash
#
# human-hold.sh — whether a person holds an issue, under the consumer's
# task-assignment policy (#614, sub-task of #613).
#
# The claim path used to judge an issue free from its labels alone, so a swarm
# could claim an issue a person was half-way through, or the stale-claim sweep
# could strip a `working` label a person added by hand. This library is the one
# place that reads what counts as a person holding an issue; the claim, pick,
# planner and sweep paths call it (later sub-tasks of #613).
#
# Policy: the `assignment` block of .autocoder.json.
#
#   "assignment": {
#     "humanHolds": ["assignee", "working-label-without-claim-comment",
#                    "open-pr-by-human", "comment:/^(taking|on it)/i"],
#     "humanAssigneeAllowlist": [],
#     "botLogins": ["my-swarm-bot"],
#     "onHumanHold": "skip",
#     "handoffLabel": "swarm",
#     "sweepReleasesHumanClaims": false
#   }
#
# Signals (`humanHolds`, checked in the order listed; the first that matches is
# reported). With the block present and no `humanHolds` key, the first three are
# checked.
#   assignee                              a non-bot assignee (`assignees`, or a
#                                         singular `assignee`). When
#                                         humanAssigneeAllowlist is non-empty, only
#                                         an assignee on that list counts.
#   working-label-without-claim-comment   a `working` label with no current claim
#                                         record (see issue_working_without_claim).
#                                         The holder is not recorded, so it prints "-".
#   open-pr-by-human                      an open PR by a non-bot author in the
#                                         issue JSON's linkedPullRequests,
#                                         closedByPullRequestsReferences or
#                                         pullRequests, or a linkedBranches entry
#                                         with a non-bot author. Absent keys: no match.
#   comment:/<regex>/<flags>              a comment by a non-bot author whose body
#                                         matches (Python re.search; flags i, m, s).
#                                         The latest match is reported.
# Bot logins, never a person: botLogins, AUTOCODER_BOT_LOGIN (the swarm's own
# login; when it is unset, the backend is asked once: `issues-jira.sh whoami`
# on Jira, else `gh api user`), and any login ending in `[bot]`. Logins compare
# case-insensitively. On Jira the worker's own assignment is therefore its
# claim, and any other assignee is a person holding the issue (#619).
# The handoffLabel on the issue overrides every signal: the person gave it to
# the swarm. An unknown signal or a bad regex warns on stderr and is skipped.
#
# Issue JSON: the shape issue_get prints (labels as {name} objects or strings,
# comments with author {login} or a string). Assignees and linked PRs are read
# when present; issue_get returns assignees on GitHub and the file backend (#616)
# and a singular `assignee` on Jira (#619), but no linked PRs, so a caller that
# wants that signal adds the field.
#
# Config file: AUTOCODER_CONFIG when set, else the main worktree's
# .autocoder.json, else ./.autocoder.json.
#
# Functions (source this file). <issue-json> is a JSON string, or "-" for stdin.
#   issue_held_by_human <issue-json>
#       Exit 0 and print "<holder> <signal>" when a person holds the issue under
#       the policy; exit 1 when not, or when no `assignment` block is configured.
#   issue_working_without_claim <issue-json>
#       Exit 0 when the issue carries `working` but its current claim has no
#       record: no `🔒 claim` marker, `[autocoder-claim]` comment or autocoder
#       work-started comment (a first line of "**Automated Fix Started**",
#       "**Enhancement Implementation Started**" or "**Implementation Started**",
#       after one emoji) since the last comment that ended a claim (🔓, 🚫, 🎨,
#       "Releasing…"), the rules of sweep-abandoned-claims.sh. A worker that
#       claims through start-issue-work.sh leaves only the work-started comment
#       (#617). Policy-free: the sweep uses it with no block.
#   human_hold_configured        exit 0 when an `assignment` block is configured
#   human_hold_on_hold           print onHumanHold: skip (default), ask, or
#                                "claim-if-stale <duration>"; an unknown value
#                                warns on stderr and reads as skip
#   human_hold_handoff_label     print handoffLabel (empty when unset)
#   human_hold_sweep_releases    print true or false (default false)
#   human_hold_issue <number> [issue-json]   (HH_SKIP=<signal,...> leaves signals out)
#       The claim and pick paths' check (#615). With no `assignment` block, exit 1
#       at once and read nothing. Otherwise read the issue (issue_get, or the JSON
#       given) and print "human-held #<n>: <holder> (<signal>)" and exit 0 when a
#       person holds it. An issue that cannot be read is not held (exit 1, with a
#       warning): the claim's own read fails then too. Reports only: no policy applied.
#   human_hold_act <number> [issue-json]     (HH_SKIP as above)
#       human_hold_issue with onHumanHold applied (#618); the claim and pick
#       paths call this one. Exit 0 (and print the report line) to leave the
#       issue alone, 1 to go ahead and claim it. `ask` comments once (marker
#       <!-- autocoder-human-hold-ask -->); `claim-if-stale <n>[smhdw]` returns 1
#       when the holder's latest dated touch is older than that, commenting once
#       per idle spell. See the function for the details.
# Exit 2 from any of them: the issue JSON or config could not be read.

_HH_PY=$(cat <<'PY'
import json, os, re, sys

def warn(msg):
    print("human-hold: " + msg, file=sys.stderr)

def load_config():
    path = os.environ.get("HH_CONFIG") or ""
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path) as fh:
            data = json.load(fh)
    except Exception as e:
        warn("cannot read %s: %s" % (path, e))
        sys.exit(2)
    block = data.get("assignment") if isinstance(data, dict) else None
    return block if isinstance(block, dict) else None

def load_issue():
    # On stdin, never in the environment: an env string is capped at ~128 KB,
    # and a long comment thread would fail the exec (126) and read as "not held".
    raw = sys.stdin.read()
    try:
        issue = json.loads(raw)
    except Exception:
        warn("issue JSON does not parse")
        sys.exit(2)
    if not isinstance(issue, dict):
        warn("issue JSON is not an object")
        sys.exit(2)
    return issue

def login_of(x):
    if isinstance(x, str):
        return x
    if isinstance(x, dict):
        for k in ("login", "name", "user"):
            v = x.get(k)
            if isinstance(v, str) and v:
                return v
            if isinstance(v, dict):
                return login_of(v)
    return ""

def labels_of(issue):
    out = []
    for l in issue.get("labels") or []:
        n = l if isinstance(l, str) else (l.get("name") if isinstance(l, dict) else None)
        if n:
            out.append(n)
    return out

MARKER = re.compile(r"\s*🔒 claim \S+ \d+")
# A worker's work-started comment: claim-issue.sh, start-issue-work.sh, the enhancement flow.
STARTED = re.compile(r"\s*[^\w\s]{0,2}\s*\*\*(Automated Fix Started|Enhancement Implementation Started|Implementation Started)\*\*\s*(\n|$)")

def claim_recorded(issue):
    current = False
    for c in issue.get("comments") or []:
        body = (c.get("body") if isinstance(c, dict) else c) or ""
        b = body.lstrip()
        if MARKER.match(body) or "[autocoder-claim]" in body or STARTED.match(body):
            current = True
        elif b.startswith(("🔓", "🚫", "🎨")) or b.lower().startswith("releasing"):
            current = False
    return current

def working_without_claim(issue):
    return "working" in labels_of(issue) and not claim_recorded(issue)

def bots(block):
    out = set()
    for b in block.get("botLogins") or []:
        if isinstance(b, str) and b:
            out.add(b.lower())
    me = os.environ.get("HH_SELF", "")
    if me:
        out.add(me.lower())
    return out

def is_bot(login, botset):
    l = (login or "").lower()
    return not l or l in botset or l.endswith("[bot]")

def is_open(state):
    return state is None or str(state).lower() in ("open", "opened", "active", "")

def check(signal, issue, block, botset):
    if signal == "assignee":
        allow = {a.lower() for a in (block.get("humanAssigneeAllowlist") or []) if isinstance(a, str)}
        people = list(issue.get("assignees") or [])
        if issue.get("assignee"):
            people.append(issue["assignee"])   # file/Jira frontmatter keep one
        for a in people:
            who = login_of(a)
            if is_bot(who, botset):
                continue
            if allow and who.lower() not in allow:
                continue
            return who
        return None
    if signal == "working-label-without-claim-comment":
        return "-" if working_without_claim(issue) else None
    if signal == "open-pr-by-human":
        for key in ("linkedPullRequests", "closedByPullRequestsReferences", "pullRequests"):
            for pr in issue.get(key) or []:
                if not isinstance(pr, dict) or not is_open(pr.get("state")):
                    continue
                who = login_of(pr.get("author") or pr.get("user") or "")
                if not is_bot(who, botset):
                    return who
        for br in issue.get("linkedBranches") or []:
            if not isinstance(br, dict):
                continue
            who = login_of(br.get("author") or br.get("creator") or "")
            if not is_bot(who, botset):
                return who
        return None
    if signal.startswith("comment:"):
        spec = signal[len("comment:"):]
        m = re.fullmatch(r"/(.*)/([a-zA-Z]*)", spec, re.S)
        if not m:
            warn("signal %r: want comment:/regex/flags" % signal)
            return None
        flags = 0
        for f in m.group(2):
            fl = {"i": re.I, "m": re.M, "s": re.S}.get(f.lower())
            if fl is None:
                warn("signal %r: unknown flag %r" % (signal, f))
                return None
            flags |= fl
        try:
            rx = re.compile(m.group(1), flags)
        except re.error as e:
            warn("signal %r: bad regex: %s" % (signal, e))
            return None
        found = None
        for c in issue.get("comments") or []:
            if not isinstance(c, dict):
                continue
            who = login_of(c.get("author") or c.get("user") or "")
            if is_bot(who, botset):
                continue
            if rx.search(c.get("body") or ""):
                found = who
        return found
    warn("unknown signal %r ignored" % signal)
    return None

DEFAULT_HOLDS = ["assignee", "working-label-without-claim-comment", "open-pr-by-human"]

ASK_MARKER = "<!-- autocoder-human-hold-ask -->"
STALE_MARKER = re.compile(r"<!-- autocoder-human-hold-stale last=(\d+) -->")

def texts(issue):
    """The body and every comment body: the file backend keeps comments in the body."""
    out = [issue.get("body") or ""]
    for c in issue.get("comments") or []:
        out.append((c.get("body") if isinstance(c, dict) else c) or "")
    return out

def epoch(ts):
    if not isinstance(ts, str) or not ts:
        return None
    from datetime import datetime, timezone
    # As parse_ts() in train_lib.py: before Python 3.11 fromisoformat refuses an offset without a colon
    # (Jira: +0000) and a fraction that is not 3 or 6 digits (#740).
    text = re.sub(r"(:\d\d)[.,]\d+", r"\1", ts.strip().replace("Z", "+00:00"))
    text = re.sub(r"(:\d\d[+-]\d\d)(\d\d)$", r"\1:\2", text)
    try:
        d = datetime.fromisoformat(text)
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=timezone.utc)
    return int(d.timestamp())

def last_touch(issue, holder, botset):
    """Epoch of the holder's latest touch: a comment, an event they made or an
    assignment to them, or a PR or branch of theirs. With no holder recorded
    ("-"), any person's touch counts."""
    h = (holder or "").lower()
    if h == "-":
        h = ""
    def mine(login):
        l = (login or "").lower()
        return (l == h) if h else not is_bot(l, botset)
    best = None
    def see(ts):
        nonlocal best
        e = epoch(ts)
        if e is not None and (best is None or e > best):
            best = e
    for c in issue.get("comments") or []:
        if isinstance(c, dict) and mine(login_of(c.get("author") or c.get("user") or "")):
            see(c.get("createdAt") or c.get("created_at"))
    for key in ("events", "timelineItems"):
        for ev in issue.get(key) or []:
            if not isinstance(ev, dict):
                continue
            ts = ev.get("createdAt") or ev.get("created_at")
            if mine(login_of(ev.get("actor") or "")):
                see(ts)
            elif str(ev.get("event", "")).lower() == "assigned" and h \
                    and login_of(ev.get("assignee") or "").lower() == h:
                see(ts)
    for key in ("linkedPullRequests", "closedByPullRequestsReferences", "pullRequests", "linkedBranches"):
        for pr in issue.get(key) or []:
            if isinstance(pr, dict) and mine(login_of(pr.get("author") or pr.get("user") or pr.get("creator") or "")):
                for k in ("pushedAt", "updatedAt", "committedDate", "createdAt"):
                    see(pr.get(k))
    return best

def main(mode):
    if mode == "working":
        sys.exit(0 if working_without_claim(load_issue()) else 1)
    block = load_config()
    if mode == "configured":
        sys.exit(0 if block is not None else 1)
    if mode == "on-hold":
        v = str((block or {}).get("onHumanHold") or "skip").strip()
        if v in ("skip", "ask") or re.fullmatch(r"claim-if-stale [1-9]\d*[smhdw]", v):
            print(v)
        else:
            warn("onHumanHold %r is not skip, ask or claim-if-stale <n>[smhdw] (n > 0); reading as skip" % v)
            print("skip")
        return
    if mode == "handoff":
        v = (block or {}).get("handoffLabel")
        print(v if isinstance(v, str) else "")
        return
    if mode == "sweep":
        print("true" if (block or {}).get("sweepReleasesHumanClaims") is True else "false")
        return
    if mode == "asked":
        sys.exit(0 if any(ASK_MARKER in t for t in texts(load_issue())) else 1)
    if mode == "stale-noted":
        want = os.environ.get("HH_LAST", "")
        for t in texts(load_issue()):
            for m in STALE_MARKER.finditer(t):
                if m.group(1) == want:
                    sys.exit(0)
        sys.exit(1)
    if mode == "last-touch":
        e = last_touch(load_issue(), os.environ.get("HH_HOLDER", ""), bots(block or {}))
        if e is None:
            sys.exit(1)
        print(e)
        return
    # mode == "held"
    issue = load_issue()
    if block is None:
        sys.exit(1)
    handoff = block.get("handoffLabel")
    if isinstance(handoff, str) and handoff and handoff in labels_of(issue):
        sys.exit(1)
    holds = block.get("humanHolds")
    if holds is None:
        holds = DEFAULT_HOLDS
    if not isinstance(holds, list):
        warn("humanHolds is not a list; no signal checked")
        sys.exit(1)
    botset = bots(block)
    # Signals a caller has ruled out (HH_SKIP, comma-separated; #615).
    skip = {x.strip() for x in os.environ.get("HH_SKIP", "").split(",") if x.strip()}
    for signal in holds:
        if not isinstance(signal, str) or signal in skip:
            continue
        who = check(signal, issue, block, botset)
        if who:
            print("%s %s" % (who, signal))
            sys.exit(0)
    sys.exit(1)

main(sys.argv[1])
PY
)

_hh_config_path() {
  if [ -n "${AUTOCODER_CONFIG:-}" ]; then printf '%s\n' "$AUTOCODER_CONFIG"; return; fi
  local main
  main=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  if [ -n "$main" ] && [ -f "$main/.autocoder.json" ]; then printf '%s\n' "$main/.autocoder.json"
  else printf '%s\n' "$PWD/.autocoder.json"; fi
}

# The swarm's own login into _HH_SELF: AUTOCODER_BOT_LOGIN when set (even
# empty), else the backend's own user (Jira: `issues-jira.sh whoami`, #619;
# otherwise `gh api user`), asked once per shell. Not run in a subshell, so
# the cache survives between calls.
_hh_self_login() {
  if [ -n "${AUTOCODER_BOT_LOGIN+x}" ]; then _HH_SELF="$AUTOCODER_BOT_LOGIN"; return; fi
  # Only a non-empty answer is cached: a failed lookup is asked again next call.
  if [ -z "${_HH_SELF_CACHED:-}" ]; then
    case "${_ifns_BACKEND_BIN:-}" in
      *issues-jira.sh) _HH_SELF_CACHED=$("$_ifns_BACKEND_BIN" whoami 2>/dev/null || true) ;;
      *) _HH_SELF_CACHED=$(command -v gh >/dev/null 2>&1 && gh api user --jq .login 2>/dev/null || true) ;;
    esac
  fi
  _HH_SELF="$_HH_SELF_CACHED"
}

_hh_run() {   # _hh_run <mode> [issue-json]
  local cfg
  cfg="$(_hh_config_path)"
  _HH_SELF=""
  # Only a configured policy needs the swarm's login, so a repo without one never calls gh.
  if { [ "$1" = held ] || [ "$1" = last-touch ]; } && [ -f "$cfg" ] && grep -q '"assignment"' "$cfg" 2>/dev/null; then _hh_self_login; fi
  if [ "$#" -lt 2 ]; then
    HH_CONFIG="$cfg" HH_SELF="$_HH_SELF" HH_SKIP="${HH_SKIP:-}" python3 -I -c "$_HH_PY" "$1" </dev/null
  elif [ "$2" = "-" ]; then
    HH_CONFIG="$cfg" HH_SELF="$_HH_SELF" HH_SKIP="${HH_SKIP:-}" python3 -I -c "$_HH_PY" "$1"
  else
    printf '%s' "$2" | HH_CONFIG="$cfg" HH_SELF="$_HH_SELF" HH_SKIP="${HH_SKIP:-}" python3 -I -c "$_HH_PY" "$1"
  fi
}

issue_held_by_human()         { _hh_run held "${1:--}"; }
issue_working_without_claim() { _hh_run working "${1:--}"; }
human_hold_configured()       { _hh_run configured; }
human_hold_on_hold()          { _hh_run on-hold; }
human_hold_handoff_label()    { _hh_run handoff; }
human_hold_sweep_releases()   { _hh_run sweep; }

# "a person" for a hold whose holder is not recorded (a hand-added `working` label).
_hh_report() {   # _hh_report <n> "<holder> <signal>"
  local who="${2%% *}" sig="${2#* }"
  [ "$who" = "-" ] && who="a person"
  printf 'human-held #%s: %s (%s)\n' "$1" "$who" "$sig"
}

human_hold_issue() {
  local n="$1" json="${2:-}" hold
  human_hold_configured || return 1
  if [ -z "$json" ]; then
    json=$(issue_get "$n" 2>/dev/null) || json=""
  fi
  if [ -z "$json" ]; then
    echo "human-hold: cannot read #${n}; not treating it as held" >&2
    return 1
  fi
  hold=$(printf '%s' "$json" | issue_held_by_human -) || return 1
  _hh_report "$n" "$hold"
}

# ── onHumanHold: what the claim and pick paths do about a held issue (#618) ──

# _hh_seconds <n>[smhdw] → seconds
_hh_seconds() {
  local v="$1" n unit
  [[ "$v" =~ ^[1-9][0-9]*[smhdw]$ ]] || return 1   # never feed anything else to $(( ))
  n="${v%[smhdw]}"; unit="${v#"$n"}"
  case "$unit" in
    s) echo "$n" ;; m) echo $((n * 60)) ;; h) echo $((n * 3600)) ;;
    d) echo $((n * 86400)) ;; w) echo $((n * 604800)) ;; *) return 1 ;;
  esac
}

# _hh_with_events <n> <issue-json> → the JSON, plus the issue's events on GitHub
# (assignment and label events carry no date in `gh issue view`). Best effort.
_hh_with_events() {
  local n="$1" json="$2" ev
  case "${_ifns_BACKEND_BIN:-}" in
    *issues-gh.sh)
      ev=$(gh api --paginate "repos/{owner}/{repo}/issues/${n}/events" \
             --jq '.[] | {event, actor: {login: (.actor.login // "")}, assignee: {login: (.assignee.login // "")}, createdAt: .created_at}' 2>/dev/null \
           | jq -s '.' 2>/dev/null) || ev=""
      if [ -n "$ev" ]; then
        printf '%s' "$json" | jq --argjson ev "$ev" '.events = ((.events // []) + $ev)' 2>/dev/null && return 0
      fi ;;
  esac
  printf '%s' "$json"
}

# human_hold_act <number> [issue-json]   (HH_SKIP as for human_hold_issue)
#   The claim and pick paths' check, with the onHumanHold policy applied.
#   Exit 0 and print "human-held #<n>: <holder> (<signal>)" when the caller must
#   leave the issue alone; exit 1 when it may claim it (not held, no policy, or
#   held but stale under claim-if-stale).
#     skip                     leave it.
#     ask                      leave it; the first time, comment asking the holder
#                              to add handoffLabel or unassign. The comment carries
#                              <!-- autocoder-human-hold-ask -->, so later ticks
#                              find it and do not ask again.
#     claim-if-stale <dur>     claim it when the holder's latest touch (comment,
#                              assignment or event, PR or branch) is older than
#                              <dur>, with one comment saying so per idle spell;
#                              otherwise leave it. No dated touch: leave it.
human_hold_act() {
  local n="$1" json="${2:-}" hold line policy who
  human_hold_configured 2>/dev/null || return 1
  if [ -z "$json" ]; then
    json=$(issue_get "$n" 2>/dev/null) || json=""
  fi
  if [ -z "$json" ]; then
    echo "human-hold: cannot read #${n}; not treating it as held" >&2
    return 1
  fi
  hold=$(printf '%s' "$json" | issue_held_by_human -) || return 1
  line=$(_hh_report "$n" "$hold")
  who="${hold%% *}"
  policy=$(human_hold_on_hold)
  case "$policy" in
    ask)
      if ! printf '%s' "$json" | _hh_run asked -; then
        local handoff mention="" body
        handoff=$(human_hold_handoff_label 2>/dev/null)
        [ "$who" = "-" ] || mention="@${who} "
        body="<!-- autocoder-human-hold-ask -->
🙋 ${mention}This issue looks held by a person (${hold#* }), so the autocoder swarm is leaving it alone.
To hand it to the swarm, $( [ -n "$handoff" ] && printf 'add the `%s` label or ' "$handoff" )unassign yourself$( [ "$who" = "-" ] && printf ' and remove the `working` label' ).
This is asked once."
        issue_comment "$n" --body "$body" >/dev/null 2>&1 \
          || echo "human-hold: could not post the hand-off question on #${n}" >&2
      fi
      printf '%s\n' "$line" ;;
    claim-if-stale\ *)
      local limit last now age
      limit=$(_hh_seconds "${policy#claim-if-stale }") || { printf '%s\n' "$line"; return 0; }
      last=$(_hh_with_events "$n" "$json" | HH_HOLDER="$who" _hh_run last-touch -) || last=""
      if [ -z "$last" ]; then
        printf '%s (no dated touch; not stale)\n' "$line"
        return 0
      fi
      now=$(date +%s); age=$((now - last))
      if [ "$age" -lt "$limit" ]; then
        printf '%s\n' "$line"
        return 0
      fi
      echo "human-hold: ${line#human-held }: holder idle $((age / 86400))d, past ${policy#claim-if-stale }; claiming it" >&2
      if ! printf '%s' "$json" | HH_LAST="$last" _hh_run stale-noted -; then
        issue_comment "$n" --body "<!-- autocoder-human-hold-stale last=${last} -->
⏰ This issue was held by $( [ "$who" = "-" ] && echo "a person" || echo "@${who}" ) (${hold#* }), with no touch since $(date -u -d "@${last}" +%Y-%m-%dT%H:%MZ 2>/dev/null || echo "epoch ${last}"), longer than the \`onHumanHold: ${policy}\` limit. The autocoder swarm will claim it." >/dev/null 2>&1 \
          || echo "human-hold: could not post the take-over comment on #${n}" >&2
      fi
      return 1 ;;
    *)
      printf '%s\n' "$line" ;;
  esac
  return 0
}
