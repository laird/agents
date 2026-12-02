"""marker_lib.py: delimited markers that match only on purpose (#526).

Python twin of marker-fns.sh. A marker is a whole line `@@name@@`, or `@@name:nonce@@`
when each writer needs its own; the reader matches whole lines, so free text that
merely mentions the name never matches. Rule: REVIEW.md, Recurring findings.

    from marker_lib import marker, has_marker
    log.write(marker("DONE", run_id) + "\\n")
    assert has_marker(text, "DONE", run_id)
    assert not has_marker(stdout, "RETRY")   # a negative check that cannot drift
"""

from __future__ import annotations

import re

_PART = re.compile(r"[A-Za-z0-9_.-]+")


def marker(name: str, nonce: str | None = None) -> str:
    """The marker line for NAME (and NONCE), without a newline. ValueError on a bad part."""
    for label, part in (("name", name), ("nonce", nonce)):
        if part is None and label == "nonce":
            continue
        if not isinstance(part, str) or not _PART.fullmatch(part):
            raise ValueError(f"marker: bad {label} {part!r}")
    return f"@@{name}:{nonce}@@" if nonce is not None else f"@@{name}@@"


def has_marker(text: str, name: str, nonce: str | None = None) -> bool:
    """True when TEXT holds the marker as a whole line, exactly as marker_grep reads it."""
    # split("\n"), not splitlines(): grep -x keeps a trailing \r, so a CRLF line misses here too.
    return marker(name, nonce) in text.split("\n")
