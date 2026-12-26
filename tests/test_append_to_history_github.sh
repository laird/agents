#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# append-to-history.sh on the GitHub backend (#724): the history-log issue is created, reused,
# kept to one when two workers race, and never offered as work. gh is a stub that rejects an
# unknown flag as the real one does.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS + 1)); else echo "FAIL: $1: want '$2', got '$3'"; FAIL=$((FAIL + 1)); fi; }
has() { case "$3" in *"$2"*) echo "PASS: $1"; PASS=$((PASS + 1)) ;; *) echo "FAIL: $1: no '$2' in: $3"; FAIL=$((FAIL + 1)) ;; esac; }

mkdir -p "$T/bin" "$T/repo"; git -C "$T/repo" init -q -b main
echo '{"issueSource":"github"}' > "$T/repo/.autocoder.json"
cat > "$T/bin/gh" <<'PY'
#!/usr/bin/env python3
# State: $GH_STORE, a JSON list of issues. $GH_FAIL names a call that fails. With $GH_RACE,
# a create waits until two workers are creating, so both have already found no issue.
import fcntl, json, os, subprocess, sys, time
FLAGS = {"label create": {"--description", "--color"}, "issue create": {"--label", "--title", "--body"},
         "issue list": {"--label", "--state", "--limit", "--json", "--jq"}, "issue comment": {"--body"},
         "issue close": {"--comment"}, "api": {"--method", "-f", "--jq"}}
a = sys.argv[1:]
call = a[0] if a[0] == "api" else " ".join(a[:2])
rest, opts, pos = a[len(call.split()):], {}, []
while rest:
    x = rest.pop(0)
    if x.startswith("-"):
        if x not in FLAGS.get(call, ()):
            sys.exit(f"unknown flag: {x}")
        opts.setdefault(x, []).append(rest.pop(0))
    else:
        pos.append(x)
if os.environ.get("GH_FAIL") == call:
    sys.exit(f"HTTP 403: stub refuses {call}")
store = os.environ["GH_STORE"]
if call == "issue create" and os.environ.get("GH_RACE"):
    open(f"{store}.creating.{os.getpid()}", "w").close()
    end = time.time() + 20
    while sum(n.startswith(os.path.basename(store) + ".creating.") for n in os.listdir(os.path.dirname(store))) < 2:
        if time.time() > end:
            sys.exit("stub: the other worker never came")
        time.sleep(0.02)
lock = open(store + ".lock", "w"); fcntl.flock(lock, fcntl.LOCK_EX)
issues = json.load(open(store))
def jq(v):
    print(subprocess.run(["jq", "-r", opts["--jq"][0]], input=json.dumps(v), text=True, capture_output=True, check=True).stdout, end="")
def match(label, state):
    return [i for i in issues if i["state"] == state.upper() and (not label or label in [l["name"] for l in i["labels"]])]
if call == "issue create":
    n = max([i["number"] for i in issues], default=0) + 1
    issues.append({"number": n, "title": opts["--title"][0], "body": "", "state": "OPEN", "labels": [{"name": l} for l in opts["--label"]], "comments": []})
    print("Creating issue in example/project", file=sys.stderr); print(f"https://github.com/example/project/issues/{n}")
elif call == "issue comment":
    next(i for i in issues if i["number"] == int(pos[0]))["comments"].append(opts["--body"][0])
elif call == "issue close":
    next(i for i in issues if i["number"] == int(pos[0]))["state"] = "CLOSED"
elif call == "issue list":                       # newest first, as gh prints them
    got = match(opts.get("--label", [""])[0], opts["--state"][0])[::-1][:int(opts["--limit"][0])]
    jq(got) if "--jq" in opts else print(json.dumps(got))
elif call == "api":
    if pos != ["repos/{owner}/{repo}/issues"]:
        sys.exit(f"stub: no such endpoint {pos}")
    f = dict(x.split("=", 1) for x in opts["-f"])
    jq(match(f.get("labels", ""), f["state"]))
json.dump(issues, open(store, "w"))
PY
chmod +x "$T/bin/gh"

export GH_STORE
new_store() { GH_STORE="$T/$1.json"; printf '%s' "${2:-[]}" > "$GH_STORE"; }
log() { (cd "$T/repo" && PATH="$T/bin:$PATH" ISSUE_SOURCE=github bash "$SCRIPTS/append-to-history.sh" --backend auto "$1" what why impact 2>&1); }
q() { jq -r "$1" "$GH_STORE"; }
LOG='"title":"Autocoder History Log","body":"","labels":[{"name":"history-log"}],"comments":[]'

# No issue yet: the first entry creates it, the second reuses it.
new_store none
OUT=$(log "first entry"); eq "first entry: exit 0" 0 $?
has "first entry: says which issue was created" "Created history-log issue #1" "$OUT"
OUT=$(log "second entry"); eq "second entry: exit 0" 0 $?
eq "one issue holds both entries" "1 2 true" "$(q '"\(length) \(.[0].comments|length) \((.[0].comments[0]|test("first entry")) and (.[0].comments[1]|test("second entry")))"')"

# Two are open already: the oldest is used, and a pull request with the label is not an issue.
new_store two "[{\"number\":3,\"state\":\"OPEN\",\"pull_request\":{},$LOG},{\"number\":5,\"state\":\"OPEN\",$LOG},{\"number\":8,\"state\":\"OPEN\",$LOG}]"
OUT=$(log entry); eq "two open logs: exit 0" 0 $?
eq "the entry goes to the oldest issue, and none is created" "3:0 5:1 8:0" "$(q '[.[]|"\(.number):\(.comments|length)"]|join(" ")')"

# Failures say what gh said, and a failed lookup or create leaves nothing behind.
for call in "issue create" "api"; do
  new_store fail; OUT=$(GH_FAIL="$call" log entry); eq "failed '$call': exit 1" 1 $?
  has "failed '$call': the message includes gh's own" "HTTP 403: stub refuses $call" "$OUT"
  eq "failed '$call': no issue is created" 0 "$(q length)"
done
new_store failpost; OUT=$(GH_FAIL="issue comment" log entry); eq "failed comment: exit 1" 1 $?
has "failed comment: the message includes gh's own" "HTTP 403: stub refuses issue comment" "$OUT"

# Two workers find no issue and both create one: one stays open and holds both entries.
new_store race
GH_RACE=1 log "worker a" > "$T/a.out" & GH_RACE=1 log "worker b" > "$T/b.out" & wait
eq "race: both created, one is left open with both entries" "2 1:OPEN:2 2:CLOSED:0" \
  "$(q '"\(length) \([.[]|"\(.number):\(.state):\(.comments|length)"]|join(" "))"')"

# The open log is not work: not even with a priority label is it listed or claimable.
new_store work "[{\"number\":1,\"state\":\"OPEN\",$LOG},{\"number\":2,\"state\":\"OPEN\",\"title\":\"x\",\"body\":\"\",\"labels\":[{\"name\":\"history-log\"},{\"name\":\"P3\"}],\"comments\":[]}]"
gh_backend() { (cd "$T/repo" && PATH="$T/bin:$PATH" bash "$SCRIPTS/issues-gh.sh" "$@" 2>&1); }
eq "list --state open leaves the log out" "[]" "$(gh_backend list --state open | jq -c .)"
gh_backend any-claimable >/dev/null; eq "any-claimable: nothing to claim" 1 $?
OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" ISSUE_SOURCE=github AUTOCODER_RESUME_OWN_CLAIM=0 AUTOCODER_WORK_JSON="$T/plan.json" bash "$SCRIPTS/fix-loop-gate.sh" 2>&1); RC=$?
eq "the gate is idle" "1 no plan" "$RC $([ -e "$T/plan.json" ] && cat "$T/plan.json" || echo "no plan")${OUT:+ $OUT}"

# /retro reads the issue the entries go to, in both copies of the command.
new_store retro "[{\"number\":5,\"state\":\"OPEN\",$LOG},{\"number\":8,\"state\":\"OPEN\",$LOG}]"
for doc in plugins/autocoder/commands/retro.md .agent/workflows/retro.md; do
  sed -n '/^HISTORY_ISSUE=\$(gh/,/2>\/dev\/null)/p' "$ROOT/$doc" > "$T/retro.sh"; echo 'echo "$HISTORY_ISSUE"' >> "$T/retro.sh"
  eq "$doc reads the oldest log" 5 "$(PATH="$T/bin:$PATH" bash "$T/retro.sh")"
done

echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
