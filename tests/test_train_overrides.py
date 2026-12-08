"""The overrides file (train_lib.Overrides): one row per intent. `first` and `retry` take every id on the row,
`hold` takes one id and a reason; an inline comment ends a row's ids."""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "plugins" / "autocoder" / "scripts"))
import train_lib as T  # noqa: E402


def read(tmp_path, text):
    p = tmp_path / "overrides"
    p.write_text(text)
    return T.Overrides.read(p)


def test_a_first_row_with_one_id(tmp_path):
    assert read(tmp_path, "first 7\n").first == ["7"]


def test_a_first_row_with_several_ids_registers_every_one_in_order(tmp_path):
    ov = read(tmp_path, "first 7 9 8\nfirst 9 3\n")
    assert ov.first == ["7", "9", "8", "3"]                      # a repeat keeps its first place
    assert ov.first_rank("8") == 3 and ov.first_rank("3") == 4


def test_a_trailing_comment_ends_the_ids_and_a_hash_id_is_an_id(tmp_path):
    ov = read(tmp_path, "first 7 #9 # urgent, ship before 12\nfirst 4 #note\n# first 99\n")
    assert ov.first == ["7", "9", "4"]


def test_a_retry_row_takes_every_id_the_same_way(tmp_path):
    assert read(tmp_path, "retry 5\n").retry == {"5"}
    assert read(tmp_path, "retry 5 6 7 # after the fix\n").retry == {"5", "6", "7"}


def test_a_hold_row_is_one_id_and_a_reason_and_a_comment_does_not_join_the_reason(tmp_path):
    ov = read(tmp_path, "hold 5 waiting on #8192 and a deploy # temporary\nhold 6\nhold 7 # no reason\n")
    assert ov.hold == {"5": "waiting on #8192 and a deploy", "6": "", "7": ""}


def test_a_hold_row_of_only_ids_holds_every_one_with_no_reason(tmp_path):
    assert read(tmp_path, "hold 5 6 7\n").hold == {"5": "", "6": "", "7": ""}
