#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# grok-bot-swarm.sh is the JSON surface a Grok Bot uses. It must not need a
# live herdr or a live Grok Bot: status and blocked run against a temp repo.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/grok-bot-swarm.sh"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

[ -x "$SCRIPT" ] || chmod +x "$SCRIPT"

HELP=$("$SCRIPT" help)
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] is True and "status" in d["detail"]["verbs"]' "$HELP" \
  && ok "help prints JSON with the status verb" || bad "help JSON: $HELP"

"$SCRIPT" not-a-verb >/tmp/grok-bot-unknown.json 2>/dev/null && bad "unknown verb should fail" \
  || ok "unknown verb exits non-zero"
python3 -I -c 'import json; d=json.load(open("/tmp/grok-bot-unknown.json")); assert d["ok"] is False' \
  && ok "unknown verb still prints JSON" || bad "unknown verb JSON missing"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP" /tmp/grok-bot-unknown.json' EXIT
REPO="$TMP/repo"
mkdir -p "$REPO/.issues/open" "$REPO/.issues/blocked" "$REPO/.autocoder"
git -C "$REPO" init -q
git -C "$REPO" config user.email "test@example.com"
git -C "$REPO" config user.name "Test"
printf '{"issueSource":"file","issueDir":".issues"}\n' > "$REPO/.autocoder.json"
echo "# scratch" > "$REPO/README.md"
git -C "$REPO" add README.md .autocoder.json
git -C "$REPO" commit -qm init

STATUS=$("$SCRIPT" status --repo "$REPO")
python3 -I -c '
import json,sys
d=json.loads(sys.argv[1])
assert d["action"]=="status"
assert "herdr" in d["detail"]
assert "managerHeartbeat" in d["detail"]
assert d["detail"]["supervisor"]=="grok-bot"
' "$STATUS" && ok "status wraps ctl JSON with herdr and heartbeat" || bad "status JSON: $STATUS"

# A fresh heartbeat is reported fresh
python3 -I - "$REPO" <<'PY'
from datetime import datetime, timezone
from pathlib import Path
import sys
repo = Path(sys.argv[1])
stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
(repo / ".autocoder" / "manager-heartbeat").write_text(f"{stamp} owner=1:1 pane=w1:p1 idle\n")
PY
STATUS=$("$SCRIPT" status --repo "$REPO")
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["detail"]["managerHeartbeat"]["present"] is True; assert d["detail"]["managerHeartbeat"]["fresh"] is True' "$STATUS" \
  && ok "status sees a fresh manager heartbeat" || bad "heartbeat: $STATUS"

BLOCKED=$("$SCRIPT" blocked --repo "$REPO")
python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] is True and d["action"]=="blocked" and "issues" in d["detail"]' "$BLOCKED" \
  && ok "blocked returns the fetch-blocked JSON" || bad "blocked JSON: $BLOCKED"

"$SCRIPT" start >/dev/null 2>&1 && bad "start without a repo should fail" \
  || ok "start without a repo fails"

[ -f "$ROOT/docs/GROK-BOT.md" ] && grep -q "grok-bot-swarm.sh" "$ROOT/docs/GROK-BOT.md" \
  && ok "GROK-BOT.md documents the control script" || bad "docs/GROK-BOT.md missing the script"

echo "$PASS passed / $FAIL failed"
[ "$FAIL" -eq 0 ]
