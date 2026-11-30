#!/usr/bin/env python3
"""claim_tiers.py: the tier order both claim pickers share (#484, sub-task of #482).

Candidates are ranked (tier, priority, ...) before anything else. With no
`tiers` key in `.autocoder.json` the tiers are:

  tier 1  `hotfix` label, or P0        (operational)
  tier 2  `security` or `dependencies` (security and currency)
  tier 3  everything else, enhancements included

So a `security` P3 goes before a plain P1 bug, and a tier-2 enhancement before
any tier-3 bug. Inside a tier, an issue the tier names by an ordinary label goes
before one it names only by a priority label, so a `hotfix` P2 beats a P0 that
is not a hotfix; after that P0-P3 order applies.

`.autocoder.json` may override the label sets:

  {"tiers": [["hotfix", "P0"], ["security", "dependencies"]]}

Each inner list is one tier, best first; an issue goes in the first tier any of
its labels names, and anything unnamed falls in the tier after the last. `[]`
turns tiering off (plain P0-P3 order). An invalid value keeps the defaults and
says so on stderr.

Used two ways:
  * imported by fix-loop-gate.sh's classifier (`load_tiers`, `tier_key`);
  * `claim_tiers.py sort --config FILE` by claim-issue.sh: reads a JSON array of
    candidates, each with `labels` (names) and `priority` (0-4), and prints it
    sorted by `sort_key` (tier, tier sub-rank, bugs before enhancements,
    priority), stable otherwise: the order fix-loop-gate.sh tries them in.
"""
import json
import sys

DEFAULT_TIERS = [["hotfix", "P0"], ["security", "dependencies"]]
PRIORITY_LABELS = ("P0", "P1", "P2", "P3")


def load_tiers(config_path):
    """The tier label sets from config_path's `tiers`, or the defaults."""
    try:
        with open(config_path) as f:
            cfg = json.load(f)
    except (OSError, ValueError):
        return [list(t) for t in DEFAULT_TIERS]
    if not isinstance(cfg, dict) or "tiers" not in cfg:
        return [list(t) for t in DEFAULT_TIERS]
    tiers = cfg["tiers"]
    if isinstance(tiers, list) and all(
            isinstance(t, list) and all(isinstance(x, str) for x in t) for t in tiers):
        return [list(t) for t in tiers]
    print("claim_tiers: ignoring invalid .autocoder.json `tiers` "
          "(want a list of label lists); using the defaults", file=sys.stderr)
    return [list(t) for t in DEFAULT_TIERS]


def tier_key(labels, tiers):
    """(tier index, sub-rank) for an issue's label names. Lower goes first.

    The sub-rank is 0 when the tier names the issue by an ordinary label and 1
    when only by a priority label (P0-P3), so a `hotfix` P2 beats a bare P0.
    """
    ls = set(labels)
    for i, tier in enumerate(tiers):
        hit = ls.intersection(tier)
        if hit:
            return (i, 0 if hit - set(PRIORITY_LABELS) else 1)
    return (len(tiers), 0)


def sort_key(labels, priority_index, tiers):
    """The full pick key both pickers use: tier, bugs before enhancements, priority."""
    return tier_key(labels, tiers) + (int("enhancement" in set(labels)), priority_index)


def _sort_cli(argv):
    config = None
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == "--config" and args:
            config = args.pop(0)
        else:
            print(f"claim_tiers.py sort: unknown argument {a!r}", file=sys.stderr)
            return 2
    tiers = load_tiers(config) if config else [list(t) for t in DEFAULT_TIERS]
    cands = json.load(sys.stdin)
    cands.sort(key=lambda c: sort_key(c.get("labels") or [], c.get("priority", 4), tiers))
    json.dump(cands, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "sort":
        sys.exit(_sort_cli(sys.argv[2:]))
    print("usage: claim_tiers.py sort [--config .autocoder.json] < candidates.json", file=sys.stderr)
    sys.exit(2)
