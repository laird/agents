#!/bin/bash
# Install parallel-agent shell aliases for all platforms.
# Adds source lines to ~/.zshrc or ~/.bashrc for each selected platform.
#
# Usage:
#   bash /path/to/agents/scripts/install-shell-aliases.sh [--all] [--claude] [--codex] [--gemini] [--droid] [--grok]
#
# With no flags, installs aliases for all detected agent CLIs.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SHELL_NAME="$(basename "${SHELL:-}")"
case "$SHELL_NAME" in
  zsh)  SHELL_RC="$HOME/.zshrc" ;;
  bash) SHELL_RC="$HOME/.bashrc" ;;
  *)    SHELL_RC="$HOME/.profile" ;;
esac

# Parse flags
INSTALL_CLAUDE=false
INSTALL_CODEX=false
INSTALL_GEMINI=false
INSTALL_DROID=false
INSTALL_GROK=false
EXPLICIT=false

for arg in "$@"; do
  case "$arg" in
    --all)    INSTALL_CLAUDE=true; INSTALL_CODEX=true; INSTALL_GEMINI=true; INSTALL_DROID=true; INSTALL_GROK=true; EXPLICIT=true ;;
    --claude) INSTALL_CLAUDE=true; EXPLICIT=true ;;
    --codex)  INSTALL_CODEX=true;  EXPLICIT=true ;;
    --gemini) INSTALL_GEMINI=true; EXPLICIT=true ;;
    --droid)  INSTALL_DROID=true;  EXPLICIT=true ;;
    --grok)   INSTALL_GROK=true;   EXPLICIT=true ;;
    *) echo "Unknown flag: $arg" >&2; exit 1 ;;
  esac
done

# Auto-detect if no flags given
if [ "$EXPLICIT" = false ]; then
  command -v claude  &>/dev/null && INSTALL_CLAUDE=true
  command -v codex   &>/dev/null && INSTALL_CODEX=true
  command -v gemini  &>/dev/null && INSTALL_GEMINI=true
  command -v droid   &>/dev/null && INSTALL_DROID=true
  command -v grok    &>/dev/null && INSTALL_GROK=true
fi

# Alias files live beside this installer in a checkout's scripts/ tree. An
# installed plugin copy of this script sits in plugins/autocoder/scripts (or
# the plugin cache), which only ships the Claude aliases today; fall back to
# the checkout's scripts/ directory when that layout is present.
resolve_alias_file() {
  local name="$1"
  if [ -f "$SCRIPT_DIR/$name" ]; then
    printf '%s' "$SCRIPT_DIR/$name"
    return 0
  fi
  local repo
  repo="$(cd "$SCRIPT_DIR/../../.." 2>/dev/null && pwd || true)"
  if [ -n "$repo" ] && [ -f "$repo/scripts/$name" ]; then
    printf '%s' "$repo/scripts/$name"
    return 0
  fi
  echo "❌ Alias file not found: $name" >&2
  return 1
}

add_source_line() {
  local alias_file="$1"
  local label="$2"
  local source_line="source $alias_file"
  if grep -Fqx "$source_line" "$SHELL_RC" 2>/dev/null; then
    echo "✅ $label aliases already in $SHELL_RC"
  else
    printf '\n%s\n' "$source_line" >> "$SHELL_RC"
    echo "✅ Added $label aliases to $SHELL_RC"
  fi
}

echo "🔧 Installing parallel-agent shell aliases"
echo "   Shell config: $SHELL_RC"
echo ""

installed=0

if [ "$INSTALL_CLAUDE" = true ]; then
  add_source_line "$(resolve_alias_file claude-shell-aliases.sh)" "Claude (startclt/startclc)"
  installed=$((installed + 1))
fi

if [ "$INSTALL_CODEX" = true ]; then
  add_source_line "$(resolve_alias_file codex-shell-aliases.sh)" "Codex (startct/startcc)"
  installed=$((installed + 1))
fi

if [ "$INSTALL_GEMINI" = true ]; then
  add_source_line "$(resolve_alias_file gemini-shell-aliases.sh)" "Gemini (startgt/startgc)"
  installed=$((installed + 1))
fi

if [ "$INSTALL_DROID" = true ]; then
  add_source_line "$(resolve_alias_file droid-shell-aliases.sh)" "Droid (startdt/startdc)"
  installed=$((installed + 1))
fi

if [ "$INSTALL_GROK" = true ]; then
  add_source_line "$(resolve_alias_file grok-shell-aliases.sh)" "Grok (startgrt/startgrc/startgrh)"
  installed=$((installed + 1))
fi

if [ "$installed" -eq 0 ]; then
  echo "⚠️  No agent CLIs detected and no flags specified."
  echo "   Install claude, codex, gemini, droid, or grok — or use --all to install all aliases."
  exit 1
fi

echo ""
echo "✅ Done. Reload your shell:"
echo "   source $SHELL_RC"
echo ""
echo "Available aliases:"
echo "   startclt / startclc  — Claude Code (tmux / cmux)"
echo "   startct  / startcc   — Codex      (tmux / cmux)"
echo "   startgt  / startgc   — Gemini     (tmux / cmux)"
echo "   startdt  / startdc   — Droid      (tmux / cmux)"
echo "   startgrt / startgrc / startgrh — Grok (tmux / cmux / herdr)"
