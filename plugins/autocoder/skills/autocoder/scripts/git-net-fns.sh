#!/bin/bash
# git-net-fns.sh — bounded git network calls (#220). Source this file; do not execute it.
#
#   git_net <git args...>   runs `git <args>` and gives up after AUTOCODER_GIT_TIMEOUT
#                           seconds (default 60) instead of hanging.
#
# Why: a stalled HTTPS connection to the remote left `git fetch` in merge-launch.sh
# (via resolve_feature_sha) hanging for minutes, so the worker's foreground launch
# never returned and the issue sat under `working`. A bounded call fails fast and
# the caller's existing refusal path runs; the worker can retry.
#
# Two guards: http.lowSpeedLimit/Time aborts an HTTP transfer that sends under 1 KB/s
# for the whole limit (the only guard where coreutils `timeout` is missing), and `timeout` caps the whole call including SSH and
# connect stalls. A timed-out call exits 124 (or 137 if it had to be killed), which
# callers treat like any other failure. git_net_timed_out <rc> says whether that
# was the cause. Interactive prompts are off: a human running this by hand needs
# credentials from a helper or agent, not a typed password. GIT_TERMINAL_PROMPT covers git's
# own prompts; ssh opens /dev/tty itself, for a key passphrase or an unknown host key, and in
# the background process group timeout(1) makes, that stops it until the limit. So the call
# runs in a session of its own, where opening /dev/tty fails at once (#631). Not BatchMode=yes
# in GIT_SSH_COMMAND: that would override core.sshCommand and break a non-OpenSSH client.
git_net_timed_out() { [ "${1:-0}" -eq 124 ] || [ "${1:-0}" -eq 137 ]; }
git_net() {
  local limit="${AUTOCODER_GIT_TIMEOUT:-60}"
  [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=60
  local -a cmd=(git -c http.lowSpeedLimit=1000 -c "http.lowSpeedTime=${limit}")
  if command -v timeout >/dev/null 2>&1; then
    # The session wraps timeout, not git, so the limit still ends ssh along with git.
    cmd=(timeout -k 5 "$limit" "${cmd[@]}")
    if command -v setsid >/dev/null 2>&1; then
      cmd=(setsid "${cmd[@]}")
    elif command -v perl >/dev/null 2>&1; then   # macOS
      cmd=(perl -MPOSIX -e 'POSIX::setsid(); exec { $ARGV[0] } @ARGV; exit 127' "${cmd[@]}")
    fi
    # A subshell with a command after the call, so the call never leads a process group (it
    # would under `set -m`): there setsid(1) forks and reports 0 before git has run.
    (
      # With no terminal, ssh on a desktop asks in an askpass window instead, and waits there
      # until the limit. Where the caller has a terminal, and so never got that window, turn it
      # off; a caller without one, or who set the variable, keeps what they have.
      # true, not `:`, whose failed redirection would end the subshell in posix mode.
      if { true </dev/tty; } 2>/dev/null; then
        export SSH_ASKPASS_REQUIRE="${SSH_ASKPASS_REQUIRE:-never}"
      fi
      GIT_TERMINAL_PROMPT=0 "${cmd[@]}" "$@"
      exit $?
    )
  else
    GIT_TERMINAL_PROMPT=0 "${cmd[@]}" "$@"
  fi
}

# git_net_long <git args...>: git_net with AUTOCODER_GIT_TIMEOUT_LONG (default 300s), for
# transfers that can legitimately take minutes: the detached merge job's fetches of the
# integration branch and its pushes (#234). A stall there used to hang the job for as
# long as the connection did, with the issue stuck under `merging`.
git_net_long() {
  local long="${AUTOCODER_GIT_TIMEOUT_LONG:-300}"
  [[ "$long" =~ ^[1-9][0-9]*$ ]] || long=300   # a bad value must not shrink to git_net's 60s
  AUTOCODER_GIT_TIMEOUT="$long" git_net "$@"
}
