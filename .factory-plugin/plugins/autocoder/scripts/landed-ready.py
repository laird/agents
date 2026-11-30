#!/usr/bin/env python3
"""landed-ready.py: is this open issue's READY already on the integration branch? (#456)

A manager-run hotfix lane lands a worker's branch with `merge-to-integration.sh` and no
`--own-issue`, and the red-master issue stays open on purpose until CI is green at the fix
tip. Between the push and the close it carries `ready-for-review` + `hotfix` + a priority and
no lock label, so the next free worker claims work that has already landed. The pickers
(fix-loop-gate.sh, claim-issue.sh) ask this script before claiming such an issue.

Usage: issue_get <n> | landed-ready.py [--repo DIR] [--integration BRANCH] [--remote NAME]

The issue JSON (number, labels, comments) comes on stdin. The newest READY comment decides
(train_lib.is_ready: a comment that says READY first). It is a landed READY when:
  - the first branch it names that belongs to the issue and exists on the remote has its
    tip (the sha the READY names, else the branch's current tip) on the integration branch
    (train_lib.landing_proof: ancestor, patch-equivalent or content), or
  - none of the branches it names exists on the remote any more and the issue carries a
    ready label (`train.readyLabels`) or a lane label (`train.laneLabels`, default `hotfix`):
    the lane deleted the landed branch.

Exit 0 and print the reason on stdout: a landed READY, do not claim.
Exit 1: not a landed READY (no READY, a READY naming no branch, or a branch not yet landed).
Exit 2: the check could not run (bad input, no git, a bad train config). Callers fail open.
"""
import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import train_lib as tl  # noqa: E402


def remote_heads(repo, remote, branches):
    """The subset of <branches> that exist on <remote> right now (one ls-remote), or None on failure."""
    if not branches:
        return set()
    r = subprocess.run(["git", "-C", str(repo), "ls-remote", "--heads", remote, *branches],
                       capture_output=True, text=True)
    if r.returncode != 0:
        return None
    return {ln.split("refs/heads/", 1)[1] for ln in r.stdout.splitlines() if "refs/heads/" in ln}


def fetch(repo, remote, branch):
    return subprocess.run(["git", "-C", str(repo), "fetch", "-q", remote,
                           f"+refs/heads/{branch}:refs/remotes/{remote}/{branch}"],
                          capture_output=True, text=True).returncode == 0


def landed_reason(cfg, issue):
    comments = tl.ready_comments(issue)   # the file backend keeps comments in the body
    labels = {(l.get("name") if isinstance(l, dict) else str(l)) for l in issue.get("labels") or []}
    ready = [c for c in reversed(comments) if tl.is_ready(cfg, c.get("body") or "")]
    if not ready:
        return None
    body = ready[0].get("body") or ""
    number = issue.get("number")
    cands = [b for b in tl.branch_candidates(body, {cfg.integration})
             if not b.startswith("-") and tl.branch_owned(cfg, body, b, number)]   # never an option to git
    if not cands:
        return None
    live = remote_heads(cfg.repo, cfg.remote, cands)
    if live is None:
        raise RuntimeError(f"cannot list branches on {cfg.remote}")
    for b in cands:
        if b not in live:
            continue
        if not fetch(cfg.repo, cfg.remote, b) or not fetch(cfg.repo, cfg.remote, cfg.integration):
            raise RuntimeError(f"cannot fetch `{b}` or `{cfg.integration}` from {cfg.remote}")
        named = tl.named_tip(body, b)
        tip = cfg.remote_ref(b)
        if named and tl.git(cfg.repo, "cat-file", "-e", f"{named}^{{commit}}").returncode == 0:
            tip = named
        proof = tl.landing_proof(cfg, tip)
        if not proof:
            return None
        short = tl.git(cfg.repo, "rev-parse", "--short=10", tip).stdout.strip()
        return f"landed READY, awaiting green CI: `{b}` @ {short} is on {cfg.ref} ({proof})"
    lane = labels & (set(cfg.ready_labels) | set(cfg.lane_labels))
    if lane:
        return (f"landed READY, awaiting green CI: the READY's branch `{cands[0]}` is gone from {cfg.remote} "
                f"and the issue carries {', '.join(sorted(lane))}")
    return None


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--repo", default=".")
    ap.add_argument("--integration", default="")
    ap.add_argument("--remote", default="")
    args = ap.parse_args(argv)
    try:
        issue = json.load(sys.stdin)
        cfg = tl.load_config(args.repo)
        if args.integration:
            cfg.integration = args.integration
        if args.remote:
            cfg.remote = args.remote
        reason = landed_reason(cfg, issue)
    except (SystemExit, ValueError, OSError, RuntimeError) as e:
        print(f"landed-ready: check did not run: {e}", file=sys.stderr)
        return 2
    if reason:
        print(reason)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
