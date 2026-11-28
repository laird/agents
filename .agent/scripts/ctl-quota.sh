#!/usr/bin/env bash
#
# ctl-quota.sh — autocoder-ctl's quota verb.
#
# Sourced by autocoder-ctl.sh, never run on its own. Reports through ctl_ok /
# ctl_fail / ctl_usage; stdout belongs to the dispatcher.
#
#   quota [--json] [--no-probe] [--repo <dir>]
#       How much each agent provider has left: per provider in the preference order,
#       installed / logged in, its usage windows (used %, reset time), exhaustion
#       quota-failover recorded on this host, panes running on it, a status
#       (ok | low | exhausted | logged-out | unknown | not-installed), and `best`, the
#       provider new work should start on. From quota-status.sh, which says where each
#       number comes from. Read-only; output is always JSON.

_ctlq_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ctl_verb_quota() {
  local args=(--json) repo=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)     shift ;;
      --no-probe) args+=(--no-probe); shift ;;
      --repo)     [ $# -ge 2 ] || { ctl_usage "quota: --repo needs a directory"; return; }
                  repo="$2"; shift 2 ;;
      *)          ctl_usage "quota: unknown argument '$1'"; return ;;
    esac
  done
  [ -n "$repo" ] || repo="${AUTOCODER_CTL_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
  [ -d "$repo" ] || { ctl_usage "quota: no such directory '$repo'"; return; }
  local out
  if ! out=$(bash "${_ctlq_DIR}/quota-status.sh" "${args[@]}" --repo "$repo"); then
    ctl_fail "$repo" "quota-status.sh failed"
    return
  fi
  ctl_ok "$repo" "$out" --json
}
