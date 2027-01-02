#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# Grok CLI aliases are a peer of the Claude/Codex/Gemini/Droid alias files.
set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

ALIASES="$ROOT/scripts/grok-shell-aliases.sh"
PLUGIN_ALIASES="$ROOT/plugins/autocoder/scripts/grok-shell-aliases.sh"

[ -f "$ALIASES" ] && ok "scripts/grok-shell-aliases.sh exists" || bad "scripts/grok-shell-aliases.sh missing"
cmp -s "$ALIASES" "$PLUGIN_ALIASES" && ok "plugin copy of grok aliases matches scripts/" \
  || bad "plugin grok aliases drifted from scripts/"

grep -q "start-parallel --mux tmux --agent grok" "$ALIASES" && ok "startgrt launches a grok tmux swarm" \
  || bad "startgrt missing"
grep -q "start-parallel --mux herdr --agent grok" "$ALIASES" && ok "startgrh launches a grok herdr swarm" \
  || bad "startgrh missing"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
SHELL=/bin/bash
# Pretend grok is installed so auto-detect picks it up, and hide the others.
mkdir -p "$TMP/bin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/grok"
chmod +x "$TMP/bin/grok"
PATH="$TMP/bin:/usr/bin:/bin"

OUT=$(bash "$ROOT/scripts/install-shell-aliases.sh" --grok 2>&1) && RC=0 || RC=$?
[ "$RC" -eq 0 ] && ok "install-shell-aliases.sh --grok exits 0" || bad "--grok failed: $OUT"
grep -q "grok-shell-aliases.sh" "$HOME/.bashrc" && ok "--grok writes a source line" \
  || bad "--grok did not source grok aliases: $(cat "$HOME/.bashrc" 2>/dev/null)"

# --all must mention grok now
grep -q -- '--grok' "$ROOT/scripts/install-shell-aliases.sh" && ok "installer documents --grok" \
  || bad "installer usage missing --grok"
grep -q 'INSTALL_GROK=true' "$ROOT/scripts/install-shell-aliases.sh" && ok "--all installs grok aliases" \
  || bad "--all does not enable grok"

# Help and install name the grok CLI
grep -q 'HAS_GROK' "$ROOT/plugins/autocoder/commands/autocoder-help.md" \
  && ok "autocoder-help detects the grok CLI" || bad "autocoder-help does not detect grok"
grep -q 'HAS_GROK' "$ROOT/.agent/workflows/autocoder-help.md" \
  && ok "Antigravity help detects the grok CLI" || bad "Antigravity help does not detect grok"
grep -q 'startgrt' "$ROOT/plugins/autocoder/commands/install.md" \
  && ok "install.md lists Grok aliases" || bad "install.md does not list Grok aliases"
grep -q 'docs/GROK.md' "$ROOT/README.md" && grep -q '### Grok' "$ROOT/README.md" \
  && ok "README has a Grok install section" || bad "README is missing a Grok install section"
[ -f "$ROOT/docs/swarm-quickstart-grok.md" ] && ok "swarm quickstart for Grok exists" \
  || bad "docs/swarm-quickstart-grok.md missing"

echo "$PASS passed / $FAIL failed"
[ "$FAIL" -eq 0 ]
