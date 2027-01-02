# Grok CLI parallel-agent aliases
#
# Source this from ~/.zshrc or ~/.bashrc:
#   source /path/to/repo/scripts/grok-shell-aliases.sh

alias startgrt='start-parallel --mux tmux --agent grok'
alias startgrc='start-parallel --mux cmux --agent grok'
alias startgrh='start-parallel --mux herdr --agent grok'
alias joingrt='join-parallel --mux tmux grok-$(basename "$PWD")'
alias joingrc='join-parallel --mux cmux'
alias joingrh='join-parallel --mux herdr'
