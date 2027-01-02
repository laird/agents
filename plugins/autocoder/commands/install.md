# Install Autocoder Plugin

Complete installation of autocoder plugin components for autonomous issue resolution and parallel agent coordination.

## Usage

```bash
/install
```

## What Gets Installed

This command installs all autocoder plugin components:

### 0. Dependency Check
- **Checks for**: tmux, cmux, claude, gemini, codex, gh, rg (ripgrep)
- **Action**: Reports what's installed and suggests install commands for anything missing
- **Scope**: Read-only (no changes made)

### 0b. ripgrep (optional)
- **What**: Installs `rg`, which agents use for fast code search when they shell out
- **How**: Homebrew if present, else the official release binary (SHA-256 verified) into `~/.local/bin`; no root
- **Scope**: Asks first; skipped when `rg` is already installed

### 1. Loop Mechanism (for infinite loops)
- **Preferred**: Claude Code `/loop` command (CronCreate) — no installation needed
- **Fallback**: Stop hook in `.claude/settings.json` for older Claude Code versions
- **Purpose**: Enables `/fix-loop` to run continuously
- **Scope**: Current project only

### 2. Parallel Agent Scripts (for multi-agent coordination)
- **Files**: Symlinks in `~/.local/bin/`
  - `start-parallel` → `start-parallel-agents.sh`
  - `add-worker` → `add-worker.sh`
  - `remove-worker` → `remove-worker.sh`
  - `join-parallel` → `join-parallel-agents.sh`
  - `end-parallel` → `end-parallel-agents.sh`
  - `stop-parallel` → `stop-parallel-agents.sh`
  - `remote-swarm-setup` → `remote-swarm-setup.sh` (join a swarm on another machine over Tailscale; see `docs/remote-swarm.md`)
- **Purpose**: Terminal commands to launch, add/start/remove workers, join, end, and stop parallel agent sessions
- **Action**: Creates symlinks, adds `~/.local/bin` to PATH
- **Scope**: Global (available in all terminals)

### 3. Shell Aliases (optional)
- **File**: Shell rc file for the current shell, typically `~/.bashrc` or `~/.zshrc`
- **Installed by**: `scripts/install-shell-aliases.sh` (auto-detects agent CLIs)
- **Claude**: `startclt` (tmux), `startclc` (cmux)
- **Codex**: `startct` (tmux), `startcc` (cmux)
- **Gemini**: `startgt` (tmux), `startgc` (cmux)
- **Droid**: `startdt` (tmux), `startdc` (cmux)
- **Grok**: `startgrt` (tmux), `startgrc` (cmux), `startgrh` (herdr)
- **Purpose**: Shorter multiplexer-specific commands
- **Action**: Appends aliases to shell config (only for installed multiplexers)
- **Scope**: Global (available in all terminals after restart)

### 4. REVIEW.md (optional)
- **What**: A starter `REVIEW.md` at the project root: the review rules the `/fix` pre-landing review hands to every reviewer (failure modes, a nit cap, paths to skip, `file:line` findings, a summary that leads with a count)
- **Installed by**: `scaffold-review-md.sh`
- **Scope**: Current project only; asks first; never overwrites an existing `REVIEW.md`

## Installation Process

The installer will:

1. ✅ **Check** what's already installed
2. 📋 **Explain** what changes will be made
3. ❓ **Ask** for confirmation before each change
4. ✅ **Install** only what you approve
5. 📝 **Report** what was done

## No Surprises

Before making any changes:
- Shows exactly what files will be modified
- Shows exact content that will be added
- Asks for your approval
- Skips anything you decline
- Never modifies files without permission

## Instructions

Run the installer now:

```bash
echo "🔧 Autocoder Plugin Installer"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "This installer will set up:"
echo "  0. Dependency check (tmux/cmux, claude/gemini/codex, gh, rg)"
echo "  1. Loop mechanism (for infinite /fix-loop)"
echo "  2. Parallel agent scripts (terminal commands)"
echo "  3. Shell aliases (optional shortcuts)"
echo "  4. Starter REVIEW.md (optional, this project)"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

### Part 0: Dependency Check

```bash
echo "📍 Part 0: Dependency Check"
echo ""
echo "Checking for required and optional dependencies..."
echo ""

# Check for terminal multiplexers
HAS_TMUX=false
HAS_CMUX=false
if command -v tmux &> /dev/null; then
  TMUX_VERSION=$(tmux -V 2>/dev/null || echo "unknown")
  echo "✅ tmux installed ($TMUX_VERSION)"
  HAS_TMUX=true
else
  echo "❌ tmux not installed"
  echo "   Install: brew install tmux"
  echo "   (Required for headless parallel agents on Linux/macOS)"
fi

if command -v cmux &> /dev/null; then
  echo "✅ cmux installed"
  HAS_CMUX=true
else
  echo "⚠️  cmux not installed (optional, macOS only)"
  echo "   Install: brew tap manaflow-ai/cmux && brew install --cask cmux"
  echo "   (Native macOS GUI for parallel agents)"
fi

if [ "$HAS_TMUX" = false ] && [ "$HAS_CMUX" = false ]; then
  echo ""
  echo "⚠️  No terminal multiplexer found!"
  echo "   You need at least one of tmux or cmux to run parallel agents."
  echo "   Single-agent mode (/fix, /fix-loop) works without a multiplexer."
fi

echo ""

# Check for agent frameworks
HAS_CLAUDE=false
HAS_GEMINI=false
HAS_CODEX=false
HAS_GROK=false
if command -v claude &> /dev/null; then
  echo "✅ Claude Code installed"
  HAS_CLAUDE=true
else
  echo "❌ Claude Code not installed"
  echo "   Install: npm install -g @anthropic-ai/claude-code"
fi

if command -v gemini &> /dev/null; then
  echo "✅ Gemini CLI installed"
  HAS_GEMINI=true
else
  echo "⚠️  Gemini CLI not installed (optional)"
  echo "   Install: npm install -g @anthropic-ai/gemini-cli"
fi

if command -v codex &> /dev/null; then
  echo "✅ Codex CLI installed"
  HAS_CODEX=true
else
  echo "⚠️  Codex CLI not installed (optional)"
  echo "   Install the Codex CLI to enable Codex worker swarms"
fi

if command -v grok &> /dev/null; then
  echo "✅ Grok CLI installed"
  HAS_GROK=true
else
  echo "⚠️  Grok CLI not installed (optional)"
  echo "   Install the Grok CLI (Grok Build) to enable Grok worker swarms"
fi

echo ""

# Check for GitHub CLI
if command -v gh &> /dev/null; then
  echo "✅ GitHub CLI (gh) installed"
else
  echo "❌ GitHub CLI (gh) not installed"
  echo "   Install: brew install gh"
  echo "   (Required for all autocoder commands)"
fi

# Check for ripgrep (optional: agents search code with it)
if command -v rg &> /dev/null; then
  echo "✅ ripgrep (rg) installed"
  HAS_RG=true
else
  echo "⚠️  ripgrep (rg) not installed (optional; Part 0b offers to install it)"
  HAS_RG=false
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

### Part 0b: ripgrep (optional)

Skip this part when `HAS_RG=true`. Otherwise, use AskUserQuestion:

```
Question: "Install ripgrep (rg)? Agents use it for fast code search, especially on large codebases."
Header: "ripgrep"
Options:
  - "Yes, install rg" - "Homebrew if present, else the verified release binary into ~/.local/bin (no root)"
  - "No, skip this step" - "Agents fall back to grep; you can install later with /install"
```

If approved:

```bash
if [ "$USER_APPROVED_RG" = "yes" ]; then
  RG_INSTALLER=""
  if [ -f "plugins/autocoder/scripts/install-ripgrep.sh" ]; then
    RG_INSTALLER="plugins/autocoder/scripts/install-ripgrep.sh"
  else
    RG_INSTALLER=$(find "$HOME/.claude/plugins/cache" -name "install-ripgrep.sh" -path "*/autocoder/*" 2>/dev/null | sort -V | tail -1)
  fi
  if [ -n "$RG_INSTALLER" ]; then
    bash "$RG_INSTALLER" && HAS_RG=true
  else
    echo "❌ Could not locate install-ripgrep.sh; install manually: https://github.com/BurntSushi/ripgrep#installation"
  fi
fi
echo ""
```

### Part 1: Loop Mechanism

**Check whether Claude Code supports the `/loop` command** by looking for the `CronCreate` tool in the available deferred tools list.

**If `scheduler_create` is available and CronCreate is not (Grok):** do not install a Stop hook. `/fix-loop` and `/monitor-loop` call `scheduler_create` (`durable: true`). A Stop hook is not the loop on Grok: it continues one turn at most 8 times. Skip the stop-hook section.

**If CronCreate IS available (modern Claude Code):**

```bash
echo "📍 Part 1: Loop Mechanism"
echo ""
echo "✅ Claude Code /loop command detected (CronCreate available)"
echo "   /fix-loop will use the native /loop command — no stop hook needed."
echo ""
INSTALL_STOP_HOOK=false
```

If a legacy stop hook exists, offer to clean it up:

```bash
if [ -f ".claude/settings.json" ] && grep -q "stop-hook" .claude/settings.json 2>/dev/null; then
  echo "⚠️  Legacy stop hook found in .claude/settings.json"
  echo "   This is no longer needed since /loop replaces it."
  echo ""
fi
```

Use AskUserQuestion:

```
Question: "Remove legacy stop hook from .claude/settings.json? (No longer needed with /loop command)"
Header: "Cleanup"
Options:
  - "Yes, remove it" - "Clean up the legacy stop hook since /loop replaces it"
  - "No, leave it" - "Keep the stop hook (harmless but unnecessary)"
```

If approved:

```bash
if [ "$USER_APPROVED_CLEANUP" = "yes" ]; then
  python3 << 'PYTHON_SCRIPT'
import json
with open(".claude/settings.json", 'r') as f:
    settings = json.load(f)
if "hooks" in settings and "Stop" in settings["hooks"]:
    settings["hooks"]["Stop"] = [h for h in settings["hooks"]["Stop"] if "stop-hook" not in str(h)]
    if not settings["hooks"]["Stop"]:
        del settings["hooks"]["Stop"]
    if not settings["hooks"]:
        del settings["hooks"]
with open(".claude/settings.json", 'w') as f:
    json.dump(settings, f, indent=2)
print("✅ Legacy stop hook removed")
PYTHON_SCRIPT
else
  echo "⏭️  Kept legacy stop hook"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

Skip the cleanup question entirely if no legacy stop hook was found.

---

**If CronCreate is NOT available (older Claude Code) → Install stop hook as fallback:**

```bash
echo "📍 Part 1: Stop Hook Installation (fallback)"
echo ""
echo "⚠️  Claude Code /loop command not available in this version."
echo "   Installing stop hook for /fix-loop to run continuously."
echo ""
echo "Purpose: Intercepts session exits and feeds /fix back as input."
echo "Location: .claude/settings.json (current project only)"
echo ""

# Auto-detect plugin installation context
# Priority 1: project-local dev install (this repo's own plugins/ directory)
# Priority 2: marketplace cache (~/.claude/plugins/cache/**/autocoder/**)
# Priority 3: legacy fixed paths
STOP_HOOK_PATH=""
if [ -f "plugins/autocoder/hooks/stop-hook.sh" ]; then
  STOP_HOOK_PATH="plugins/autocoder/hooks/stop-hook.sh"
  CONTEXT="project (plugins/)"
elif [ -f ".claude-plugin/plugins/autocoder/hooks/stop-hook.sh" ]; then
  STOP_HOOK_PATH=".claude-plugin/plugins/autocoder/hooks/stop-hook.sh"
  CONTEXT="project (.claude-plugin/)"
else
  # Search plugin cache - finds any marketplace/version, picks latest by version sort
  CACHE_HOOK=$(find "$HOME/.claude/plugins/cache" -name "stop-hook.sh" -path "*/autocoder/*" ! -name "*wrapper*" 2>/dev/null | sort -V | tail -1)
  if [ -z "$CACHE_HOOK" ]; then
    # Grok: ~/.grok/installed-plugins/<name>-<hash>/hooks/stop-hook.sh
    CACHE_HOOK=$(find "$HOME/.grok/installed-plugins" -name "stop-hook.sh" -path "*/autocoder-*/*" ! -path "*/skills/*" ! -name "*wrapper*" 2>/dev/null | sort | tail -1)
  fi
  if [ -n "$CACHE_HOOK" ]; then
    STOP_HOOK_PATH="$CACHE_HOOK"
    case "$CACHE_HOOK" in
      *"/.grok/installed-plugins/"*) CONTEXT="Grok install" ;;
      *) CONTEXT="marketplace cache" ;;
    esac
  else
    echo "❌ Error: Could not locate stop-hook.sh"
    echo "   Searched:"
    echo "   - plugins/autocoder/hooks/stop-hook.sh (project)"
    echo "   - .claude-plugin/plugins/autocoder/hooks/stop-hook.sh (project)"
    echo "   - ~/.claude/plugins/cache/**/autocoder/**/hooks/stop-hook.sh (marketplace)"
    echo "   - ~/.grok/installed-plugins/autocoder-*/hooks/stop-hook.sh (Grok)"
    exit 1
  fi
fi

echo "🔍 Detected: Plugin installed in $CONTEXT context"
echo "   Path: $STOP_HOOK_PATH"
echo ""

# Grok already runs hooks/hooks.json from the installed plugin. Copying the
# same Stop hook into .claude/settings.json would run it twice.
if [[ "$STOP_HOOK_PATH" == *"/.grok/installed-plugins/"* ]]; then
  echo "✅ Stop hook is bundled in the Grok plugin (hooks/hooks.json)."
  echo "   Not copying it into .claude/settings.json."
  INSTALL_STOP_HOOK=false
# Check if already installed
elif [ -f ".claude/settings.json" ] && grep -qF "$STOP_HOOK_PATH" .claude/settings.json 2>/dev/null; then
  echo "✅ Stop hook already installed in this project"
  INSTALL_STOP_HOOK=false
else
  echo "📝 Stop hook not found. Will add this to .claude/settings.json:"
  echo ""
  cat << PREVIEW
{
  "hooks": {
    "Stop": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "bash $STOP_HOOK_PATH"
          }
        ]
      }
    ]
  }
}
PREVIEW
  echo ""
  INSTALL_STOP_HOOK=true
fi

echo ""
```

Use AskUserQuestion to ask about stop hook:

```
Question: "Install stop hook in this project? (needed for /fix-loop on older Claude Code)"
Header: "Stop Hook"
Options:
  - "Yes, install stop hook" - "Required for /fix-loop to run continuously"
  - "No, skip this step" - "You can install later with /install"
```

If approved:

```bash
if [ "$USER_APPROVED_STOP_HOOK" = "yes" ]; then
  mkdir -p .claude

  if [ -f ".claude/settings.json" ]; then
    # Merge with existing settings
    python3 << PYTHON_SCRIPT
import json
import os
with open(".claude/settings.json", 'r') as f:
    settings = json.load(f)
stop_hook = {"matcher": "", "hooks": [{"type": "command", "command": "bash $STOP_HOOK_PATH"}]}
if "hooks" not in settings:
    settings["hooks"] = {}
if "Stop" not in settings["hooks"]:
    settings["hooks"]["Stop"] = []
CURRENT_CMD = "bash $STOP_HOOK_PATH"
# Remove stale/legacy stop hooks (e.g. stop-hook-wrapper.sh) that aren't the current hook
settings["hooks"]["Stop"] = [h for h in settings["hooks"]["Stop"] if "stop-hook" not in str(h) or CURRENT_CMD in str(h)]
if not any(CURRENT_CMD in str(h) for h in settings["hooks"]["Stop"]):
    settings["hooks"]["Stop"].append(stop_hook)
with open(".claude/settings.json", 'w') as f:
    json.dump(settings, f, indent=2)
print("✅ Stop hook installed")
PYTHON_SCRIPT
  else
    # Create new settings file
    cat > .claude/settings.json << EOF
{
  "hooks": {
    "Stop": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "bash $STOP_HOOK_PATH"
          }
        ]
      }
    ]
  }
}
EOF
    echo "✅ Stop hook installed"
  fi
else
  echo "⏭️  Skipped stop hook installation"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

### Part 2: Parallel Agent Scripts

```bash
echo "📍 Part 2: Parallel Agent Scripts"
echo ""
echo "Purpose: Terminal commands for multi-agent coordination using"
echo "         tmux and git worktrees."
echo ""
echo "Location: ~/.local/bin/ (global, all projects)"
echo ""

INSTALL_DIR="$HOME/.local/bin"

# Auto-detect plugin script directory (same priority order as stop hook)
if [ -d "plugins/autocoder/scripts" ]; then
  SCRIPT_DIR="$(pwd)/plugins/autocoder/scripts"
elif [ -d ".claude-plugin/plugins/autocoder/scripts" ]; then
  SCRIPT_DIR="$(pwd)/.claude-plugin/plugins/autocoder/scripts"
else
  # Search plugin cache - same logic as stop hook detection above
  # Same rules as the SCRIPT_DIR resolver (#142, #201): a complete <ver>/scripts tree
  # only (not skills/autocoder/scripts, not an empty dir), ranked by <ver> alone.
  CACHE_SCRIPTS=$(find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-)
  if [ -z "$CACHE_SCRIPTS" ]; then
    # Grok installs to ~/.grok/installed-plugins/<name>-<hash>/scripts.
    CACHE_SCRIPTS=$(find "$HOME/.grok/installed-plugins" -type d -name "scripts" -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
      | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
      | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-)
  fi
  if [ -n "$CACHE_SCRIPTS" ]; then
    SCRIPT_DIR="$CACHE_SCRIPTS"
  else
    echo "❌ Error: Could not locate autocoder scripts directory"
    echo "   Searched:"
    echo "   - plugins/autocoder/scripts (project)"
    echo "   - .claude-plugin/plugins/autocoder/scripts (project)"
    echo "   - ~/.claude/plugins/cache/**/autocoder/**/scripts (marketplace)"
    echo "   - ~/.grok/installed-plugins/autocoder-*/scripts (Grok)"
    exit 1
  fi
fi

echo "🔍 Scripts directory: $SCRIPT_DIR"
echo ""

# Check if already installed
if [ -f "$INSTALL_DIR/start-parallel" ] && [ -f "$INSTALL_DIR/add-worker" ] && [ -f "$INSTALL_DIR/remove-worker" ] && [ -f "$INSTALL_DIR/join-parallel" ] && [ -f "$INSTALL_DIR/end-parallel" ]; then
  echo "✅ Parallel agent scripts already installed"
  INSTALL_SCRIPTS=false
else
  echo "📝 Will create these symlinks in $INSTALL_DIR:"
  echo ""
  echo "  start-parallel -> $SCRIPT_DIR/start-parallel-agents.sh"
  echo "  add-worker     -> $SCRIPT_DIR/add-worker.sh"
  echo "  remove-worker  -> $SCRIPT_DIR/remove-worker.sh"
  echo "  join-parallel  -> $SCRIPT_DIR/join-parallel-agents.sh"
  echo "  end-parallel   -> $SCRIPT_DIR/end-parallel-agents.sh"
  echo "  stop-parallel  -> $SCRIPT_DIR/stop-parallel-agents.sh"
  echo "  remote-swarm-setup -> $SCRIPT_DIR/remote-swarm-setup.sh"
  echo ""
  echo "Terminal usage after install:"
  echo "  cd ~/src/myproject"
  echo "  start-parallel 3    # Launch 3 parallel agents"
  echo "  start-parallel 5 --agent codex --issue-source github --paused"
  echo "  add-worker          # Start one idle worker or add/start one worker"
  echo "  add-worker 2        # Start or add/start two workers"
  echo "  remove-worker 2     # Stop worker 2"
  echo "  join-parallel       # Rejoin session"
  echo "  end-parallel        # End session and clean up worktrees"
  echo "  stop-parallel       # Stop sessions (no cleanup)"
  echo ""
  INSTALL_SCRIPTS=true
fi

# Check PATH
PATH_OK=false
if [[ ":$PATH:" == *":$HOME/.local/bin:"* ]]; then
  echo "✅ ~/.local/bin is already in your PATH"
  PATH_OK=true
else
  # Detect shell
  if [ -n "$BASH_VERSION" ]; then
    SHELL_RC="$HOME/.bashrc"
    SHELL_NAME="bash"
  elif [ -n "$ZSH_VERSION" ]; then
    SHELL_RC="$HOME/.zshrc"
    SHELL_NAME="zsh"
  else
    SHELL_RC="$HOME/.profile"
    SHELL_NAME="shell"
  fi

  echo "⚠️  ~/.local/bin is NOT in your PATH"
  echo ""
  echo "📝 Will add this line to $SHELL_RC:"
  echo ""
  echo '  export PATH="$HOME/.local/bin:$PATH"'
  echo ""
  echo "After install, restart your $SHELL_NAME or run:"
  echo "  source $SHELL_RC"
  echo ""
fi

echo ""
```

Use AskUserQuestion:

```
Question: "Install parallel agent scripts?"
Header: "Scripts"
Options:
  - "Yes, install scripts" - "Global terminal commands: start-parallel, add-worker, remove-worker, join-parallel, end-parallel"
  - "No, skip this step" - "You can install later with /install"
```

If approved:

```bash
if [ "$USER_APPROVED_SCRIPTS" = "yes" ]; then
  # Create install directory
  mkdir -p "$INSTALL_DIR"

  # Install the six terminal commands. HOW depends on where the scripts live:
  #
  # - Repo checkout: symlink. The path is stable and tracks git pulls.
  # - Plugin cache: generate a wrapper that resolves the CURRENT plugin
  #   version at RUN time. NEVER symlink into the cache: every plugin update
  #   installs into a NEW versioned directory (.../autocoder/<ver>/scripts),
  #   so a symlink pins whatever version was current at install time and
  #   silently runs stale code after every update (a start-parallel pinned
  #   to 4.21.0 kept picking tmux because herdr support shipped in 4.22.0).
  install_cli() {
    local name="$1" script="$2"
    case "$SCRIPT_DIR" in
      "$HOME/.claude/plugins/cache/"*)
        cat > "$INSTALL_DIR/$name" <<WRAPPER
#!/bin/bash
# Generated by /autocoder:install — do not edit; rerun /autocoder:install.
# Resolves the CURRENT autocoder plugin version at run time so plugin
# updates take effect without reinstalling these commands.
DIR=\$(python3 -c '
import json, os
try:
    data = json.load(open(os.path.expanduser("~/.claude/plugins/installed_plugins.json")))
    for key, entries in data.get("plugins", {}).items():
        if key.split("@")[0] == "autocoder" and entries:
            print(os.path.join(entries[0]["installPath"], "scripts")); break
except Exception:
    pass' 2>/dev/null)
if [ -z "\$DIR" ] || [ ! -f "\$DIR/$script" ]; then
  DIR=\$(find "\$HOME/.claude/plugins/cache" -maxdepth 5 -type d -path "*/autocoder/*/scripts" 2>/dev/null | sort -V | tail -1)
fi
if [ -z "\$DIR" ] || [ ! -f "\$DIR/$script" ]; then
  echo "❌ Could not locate the installed autocoder plugin scripts" >&2
  exit 1
fi
exec bash "\$DIR/$script" "\$@"
WRAPPER
        chmod +x "$INSTALL_DIR/$name"
        ;;
      "$HOME/.grok/installed-plugins/"*)
        cat > "$INSTALL_DIR/$name" <<WRAPPER
#!/bin/bash
# Generated by /autocoder:install — do not edit; rerun /autocoder:install.
# Resolves the Grok-installed autocoder plugin at run time.
DIR=\$(find "\$HOME/.grok/installed-plugins" -type d -name scripts -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
  | while read -r d; do if [ -f "\$d/$script" ]; then echo "\$d"; fi; done | sort | tail -1)
if [ -z "\$DIR" ] || [ ! -f "\$DIR/$script" ]; then
  echo "❌ Could not locate the installed autocoder plugin scripts" >&2
  exit 1
fi
exec bash "\$DIR/$script" "\$@"
WRAPPER
        chmod +x "$INSTALL_DIR/$name"
        ;;
      *)
        ln -sf "$SCRIPT_DIR/$script" "$INSTALL_DIR/$name"
        ;;
    esac
  }

  install_cli start-parallel start-parallel-agents.sh
  install_cli add-worker add-worker.sh
  install_cli remove-worker remove-worker.sh
  install_cli join-parallel join-parallel-agents.sh
  install_cli end-parallel end-parallel-agents.sh
  install_cli stop-parallel stop-parallel-agents.sh
  install_cli remote-swarm-setup remote-swarm-setup.sh

  echo "✅ Commands installed:"
  echo "   $INSTALL_DIR/start-parallel"
  echo "   $INSTALL_DIR/add-worker"
  echo "   $INSTALL_DIR/remove-worker"
  echo "   $INSTALL_DIR/join-parallel"
  echo "   $INSTALL_DIR/end-parallel"
  echo "   $INSTALL_DIR/stop-parallel"

  # Add to PATH if needed
  if [ "$PATH_OK" = false ]; then
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$SHELL_RC"
    echo "✅ PATH updated in $SHELL_RC"
    echo "   ⚡ Restart your shell or run: source $SHELL_RC"
  fi
else
  echo "⏭️  Skipped script installation"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

### Part 3: Shell Aliases (Optional)

```bash
echo "📍 Part 3: Shell Aliases (Optional)"
echo ""
echo "Purpose: Shorter commands for convenience, with multiplexer-specific variants."
echo ""
echo "Location: $SHELL_RC"
echo ""
echo "📝 Will add these aliases:"
echo ""
echo "  # Generic (auto-detect multiplexer)"
echo "  alias start='start-parallel'"
echo "  alias join='join-parallel'"
echo "  alias end='end-parallel'"
echo ""
```

Show the full alias table:

```bash
echo "  Agent      tmux      cmux"
echo "  ─────────  ────────  ────────"
echo "  Claude     startclt  startclc"
echo "  Codex      startct   startcc"
echo "  Gemini     startgt   startgc"
echo "  Droid      startdt   startdc"
echo "  Grok       startgrt  startgrc"
echo ""
echo "install-shell-aliases.sh auto-detects which agent CLIs are installed."
echo "Use --all to install aliases for all agents regardless."
echo ""
echo "Usage after install:"
echo "  startclt 3  # 1 manager + 3 Claude workers in tmux"
echo "  startct 3   # 1 manager + 3 Codex workers in tmux"
echo "  startgt 3   # 1 manager + 3 Gemini workers in tmux"
echo "  startdt 3   # 1 manager + 3 Droid workers in tmux"
echo "  startgrt 3  # 1 manager + 3 Grok workers in tmux"
echo "  startgrh 3  # 1 manager + 3 Grok workers in herdr"
```

Use AskUserQuestion:

```
Question: "Install shell aliases?"
Header: "Aliases"
Options:
  - "Yes, auto-detect" - "Install aliases for agent CLIs that are currently installed"
  - "Yes, install all" - "Install aliases for all agents (claude, codex, gemini, droid, grok)"
  - "No" - "Skip alias installation"
```

If approved:

```bash
if [ "$USER_APPROVED_ALIASES" = "auto" ]; then
  bash "$SCRIPT_DIR/install-shell-aliases.sh"
elif [ "$USER_APPROVED_ALIASES" = "all" ]; then
  bash "$SCRIPT_DIR/install-shell-aliases.sh" --all
else
  echo "⏭️  Skipped alias installation"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
```

### Part 4: REVIEW.md (Optional)

`CLAUDE.md` is loaded into every agent turn, so review rules don't belong
there. They go in `REVIEW.md`, which the pre-landing review in `/fix` gives
to each reviewer (#169). Skip this part when the project already has a
`REVIEW.md` at its root (set `USER_APPROVED_REVIEW_MD=exists`).

Otherwise use AskUserQuestion:

```
Question: "Add a starter REVIEW.md to this project? The /fix pre-landing review gives it to every reviewer."
Header: "REVIEW.md"
Options:
  - "Yes" - "Write a starter REVIEW.md at the project root to edit later"
  - "No" - "Skip; reviewers use the built-in rules only"
```

If approved (`SCRIPT_DIR` as resolved in Part 2):

```bash
if [ "$USER_APPROVED_REVIEW_MD" = "yes" ]; then
  bash "$SCRIPT_DIR/scaffold-review-md.sh" .
else
  echo "⏭️  Skipped REVIEW.md"
fi
```

### Summary

```bash
echo "✅ Installation Complete!"
echo ""
echo "📊 What was installed:"
echo ""

if [ "$INSTALL_STOP_HOOK" = false ] && grep -q "CronCreate" <<< "${AVAILABLE_TOOLS:-}"; then
  echo "  ✅ /loop command available (no stop hook needed)"
  echo "     → /fix-loop uses native CronCreate mechanism"
elif [ "$INSTALL_STOP_HOOK" = true ] && [ "$USER_APPROVED_STOP_HOOK" = "yes" ]; then
  echo "  ✅ Stop hook in .claude/settings.json (fallback)"
  echo "     → Enables /fix-loop to run continuously"
else
  echo "  ⏭️  Loop mechanism (skipped)"
fi

if [ "$INSTALL_SCRIPTS" = true ] && [ "$USER_APPROVED_SCRIPTS" = "yes" ]; then
  echo "  ✅ Parallel agent scripts in ~/.local/bin/"
  echo "     → start-parallel: Launch multi-agent system"
  echo "     → add-worker: Start idle workers or add/start workers"
  echo "     → remove-worker: Stop selected workers"
  echo "     → join-parallel: Rejoin existing session"
  echo "     → end-parallel: End session and clean up worktrees"
  echo "     → stop-parallel: Stop sessions (no cleanup)"
else
  echo "  ⏭️  Parallel agent scripts (skipped)"
fi

if [ "$HAS_RG" = true ]; then
  echo "  ✅ ripgrep (rg) available for agent code search"
else
  echo "  ⏭️  ripgrep (skipped; agents fall back to grep)"
fi

if [ "$USER_APPROVED_REVIEW_MD" = "yes" ]; then
  echo "  ✅ Starter REVIEW.md at the project root (edit it to fit the repo)"
elif [ "$USER_APPROVED_REVIEW_MD" = "exists" ]; then
  echo "  ✅ REVIEW.md already present (left unchanged)"
else
  echo "  ⏭️  REVIEW.md (skipped)"
fi

# The install step sets USER_APPROVED_ALIASES to "auto" or "all" (#512). Name only
# aliases the *-shell-aliases.sh files define (tests/test_install_alias_names.sh).
if [ "$USER_APPROVED_ALIASES" = "auto" ] || [ "$USER_APPROVED_ALIASES" = "all" ]; then
  echo "  ✅ Shell aliases in $SHELL_RC"
  if [ "$HAS_TMUX" = true ]; then
    echo "     → Claude tmux: startclt, joinclt"
  fi
  if [ "$HAS_CMUX" = true ]; then
    echo "     → Claude cmux: startclc, joinclc"
  fi
  if [ "$HAS_CODEX" = true ] && [ "$HAS_TMUX" = true ]; then
    echo "     → Codex tmux: startct, joinct"
  fi
  if [ "$HAS_CODEX" = true ] && [ "$HAS_CMUX" = true ]; then
    echo "     → Codex cmux: startcc, joincc"
  fi
  if [ "$HAS_GROK" = true ] && [ "$HAS_TMUX" = true ]; then
    echo "     → Grok tmux: startgrt, joingrt"
  fi
  if [ "$HAS_GROK" = true ] && [ "$HAS_CMUX" = true ]; then
    echo "     → Grok cmux: startgrc, joingrc"
  fi
else
  echo "  ⏭️  Shell aliases (skipped)"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "🚀 Quick Start:"
echo ""
echo "1. Test in this project:"
echo "   /fix-loop"
echo ""
if [ "$USER_APPROVED_SCRIPTS" = "yes" ]; then
  echo "2. From terminal (after restarting shell):"
  echo "   cd ~/src/myproject"
  echo "   start-parallel 3 --mux tmux --agent claude"
  echo "   start-parallel 5 --mux tmux --agent codex --issue-source github --paused"
  echo "   add-worker --agent codex"
  echo "   add-worker 2 --agent codex"
  echo "   remove-worker 2 --agent codex"
  echo "   join-parallel       # Rejoin session"
  echo "   end-parallel        # End session + cleanup"
  echo ""
fi
echo "💡 Tip: Run /install again anytime to install skipped components"
echo ""
```

## What Gets Modified

### Files Created/Modified

1. **`.claude/settings.json`** (project-local)
   - Only if stop hook approved
   - Merged with existing settings if file exists
   - Creates new file if doesn't exist

2. **`~/.local/bin/start-parallel`**, **`~/.local/bin/add-worker`**, **`~/.local/bin/remove-worker`** (symlinks, global)
   - Only if scripts approved
   - Points to plugin script, stays updated with plugin

3. **`~/.local/bin/join-parallel`** (symlink, global)
   - Only if scripts approved
   - Points to plugin script, stays updated with plugin

4. **`REVIEW.md`** (project root)
   - Only if approved, and only when the file does not already exist

5. **`~/.bashrc` or `~/.zshrc`** (global)
   - Only if PATH needed or aliases approved
   - Appends lines, never modifies existing content
   - Safe to run multiple times (checks before adding)

### What's Safe

- ✅ No files deleted
- ✅ No existing content modified
- ✅ Only appends to config files
- ✅ Checks for conflicts before adding
- ✅ Symlinks (not copies) stay updated
- ✅ Safe to run multiple times
- ✅ Clear explanation before each change
- ✅ User approval required for each step

## Uninstallation

To remove installed components:

```bash
# Remove stop hook
rm .claude/settings.json

# Remove scripts
rm ~/.local/bin/start-parallel
rm ~/.local/bin/add-worker
rm ~/.local/bin/remove-worker
rm ~/.local/bin/join-parallel

# Remove PATH (edit manually)
# Remove aliases (edit manually)
nano ~/.bashrc  # or ~/.zshrc
```

## Re-running

Safe to run `/install` multiple times:
- Detects what's already installed
- Skips or offers to reinstall
- No duplicate entries in config files
