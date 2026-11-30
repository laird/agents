#!/usr/bin/env python3
"""eval-cost.py: what a self-improvement run spent, read so that missing never reads as zero (#441).

WHY THIS EXISTS:
  A harness change that raises the pass rate by tripling the tokens per run is a different
  trade from one that raises it for free. eval-run.py records each worker run's cost next to its
  verdict, and eval-decide.py puts the totals of both sides, and what the proposal itself cost,
  next to its decision. A run whose session never wrote its result, or wrote one without a
  figure, has that figure missing: totals count it under `missing`, never as 0.

MEASURES, per run: cost_usd (the session's total_cost_usd), tokens (input + output + cache read +
  cache write, from the result event's usage), tool_calls, and elapsed_s (wall time). Each is a
  number or null.

TOTALS, over rows: for each measure, {"total": sum of the measured rows or null when none was,
  "measured": n, "missing": m}.

Imported by eval-run.py and eval-decide.py; it has no command line.
"""

from __future__ import annotations

import json
import math
from pathlib import Path

MEASURES = ("cost_usd", "tokens", "tool_calls", "elapsed_s")
TOKEN_KEYS = {"input": "input_tokens", "output": "output_tokens",
              "cache_read": "cache_read_input_tokens", "cache_write": "cache_creation_input_tokens"}


def number(value):
    """value when it is a finite non-negative int or float (never a bool), else None."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        return None
    return value


def last_result(path) -> dict | None:
    """The transcript's last `result` event, or None (no file, no result yet)."""
    result = None
    try:
        with open(path, errors="replace") as fh:
            for line in fh:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if isinstance(d, dict) and d.get("type") == "result":
                    result = d
    except (OSError, TypeError):
        return None
    return result


def session_measures(path) -> dict:
    """{cost_usd, tokens} from a worker transcript. tokens is {input, output, cache_read, cache_write,
    total}; a count the result did not report is null, and total is null unless all four were: a
    partial sum would read as the whole spend."""
    result = last_result(path) if path else None
    if result is None:
        return {"cost_usd": None, "tokens": None}
    usage = result.get("usage") if isinstance(result.get("usage"), dict) else {}
    tokens = {name: number(usage.get(key)) for name, key in TOKEN_KEYS.items()}
    tokens["total"] = None if None in tokens.values() else sum(tokens.values())
    return {"cost_usd": number(result.get("total_cost_usd")),
            "tokens": None if all(v is None for v in tokens.values()) else tokens}


def run_measures(row: dict) -> dict:
    """One result row's measures. Rows written before #441 carry no tokens: those are missing."""
    tokens = row.get("tokens")
    return {"cost_usd": number(row.get("cost_usd")),
            "tokens": number(tokens.get("total")) if isinstance(tokens, dict) else None,
            "tool_calls": number(row.get("tool_calls")),
            "elapsed_s": number(row.get("duration_s"))}


def totals(rows: list[dict]) -> dict:
    out = {}
    for measure in MEASURES:
        values = [run_measures(row)[measure] for row in rows]
        measured = [v for v in values if v is not None]
        total = sum(measured) if measured else None
        if isinstance(total, float):
            total = round(total, 4)
        out[measure] = {"total": total, "measured": len(measured), "missing": len(values) - len(measured)}
    return out


def fmt(t: dict) -> str:
    """cost $0.0300, tokens 1200, tool calls 9, elapsed 31s; a measure some runs lack says how many."""
    labels = {"cost_usd": "cost", "tokens": "tokens", "tool_calls": "tool calls", "elapsed_s": "elapsed"}
    parts = []
    for measure in MEASURES:
        m = t.get(measure) or {"total": None, "measured": 0, "missing": 0}
        if m["total"] is None:
            value = "not measured"
        elif measure == "cost_usd":
            value = f"${m['total']:.4f}"
        elif measure == "elapsed_s":
            value = f"{m['total']:.0f}s"
        else:
            value = f"{m['total']:.0f}"
        if m["missing"] and m["total"] is not None:
            value += f" ({m['missing']} of {m['measured'] + m['missing']} runs not measured)"
        parts.append(f"{labels[measure]} {value}")
    return ", ".join(parts)


def proposal(cost_usd=None, tokens=None, tool_calls=None, elapsed_s=None) -> dict:
    """What making the proposal cost, apart from running it. A figure not given is null, not 0."""
    return {"cost_usd": number(cost_usd), "tokens": number(tokens),
            "tool_calls": number(tool_calls), "elapsed_s": number(elapsed_s)}


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(f"{Path(__file__).name} is a library for eval-run.py and eval-decide.py")
