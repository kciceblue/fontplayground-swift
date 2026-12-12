import random

import pytest
from fontTools import unicodedata

from fpengine.scripts import (
    _CJK_SYMBOL_RANGES,
    _COMMON,
    _SCRIPT_TO_GROUP,
    GROUP_IDS,
    GROUPS,
    LABELS,
    group_counts,
    group_counts_in_ranges,
    group_of,
    groups_covered,
)
from tests.fixtures import run_without_script_lookup


@pytest.mark.parametrize(
    "char,group",
    [
        ("a", "latin"),
        ("1", "latin"),
        (",", "latin"),
        ("\u00e9", "latin"),
        ("\u03a9", "greek"),
        ("\u0434", "cyrillic"),
        ("\u0628", "arabic"),
        ("\u05d0", "hebrew"),
        ("\u0928", "indic"),
        ("\u0e01", "southeast_asian"),
        ("\ud55c", "hangul"),
        ("\u3042", "kana"),
        ("\u6f22", "han"),
        ("\uff0c", "cjk_symbols"),
        ("\u3001", "cjk_symbols"),
        ("\u2192", "symbols"),
        ("\u263a", "symbols"),
        ("\u20ac", "symbols"),
        ("\U0001f600", "emoji"),
        ("\u1200", "other"),
    ],
)
def test_group_of(char, group):
    assert group_of(ord(char)) == group


def test_groups_are_ordered_and_labelled():
    assert GROUP_IDS[0] == "latin" and GROUP_IDS[-1] == "other"
    assert len(GROUPS) == 15 and all(g.id in LABELS for g in GROUPS)


def test_groups_covered_in_group_order():
    assert groups_covered({0x6F22, ord("a"), 0xFF0C}) == ["latin", "han", "cjk_symbols"]
    assert groups_covered(set()) == []


def test_group_counts_deduplicates_orders_and_handles_empty():
    assert group_counts(()) == ()
    assert group_counts(set()) == ()
    assert group_counts([0x6F22, ord("a"), ord("a"), 0xFF0C, ord("b")]) == (
        ("latin", 2),
        ("han", 1),
        ("cjk_symbols", 1),
    )


@pytest.mark.parametrize("bad_cp", [-1, -100, 0x110000, 0x200000])
def test_group_of_and_group_counts_reject_out_of_range(bad_cp):
    with pytest.raises(ValueError):
        group_of(bad_cp)
    with pytest.raises(ValueError):
        group_counts([ord("a"), bad_cp])


def test_range_table_matches_original_rules_across_all_unicode():
    def reference_group_of(cp: int) -> str:
        for lo, hi in _CJK_SYMBOL_RANGES:
            if lo <= cp <= hi:
                return "cjk_symbols"
        if 0x1F000 <= cp <= 0x1FAFF:
            return "emoji"
        sc = unicodedata.script(chr(cp))
        if sc in _COMMON:
            if cp <= 0x024F:
                return "latin"
            return "symbols" if cp < 0x1F000 else "other"
        return _SCRIPT_TO_GROUP.get(sc, "other")

    mismatches = [
        (cp, group_of(cp), expected) for cp in range(0x110000) if group_of(cp) != (expected := reference_group_of(cp))
    ]
    assert mismatches == []


def test_script_grouping_avoids_per_codepoint_unicodedata_script():
    run_without_script_lookup(
        """
        from fpengine.scripts import GROUP_IDS, group_counts, group_of, groups_covered
        from fpengine.shaping import shapes_groups

        boundaries = [
            0x0000, 0x024F, 0x0250, 0x2FFF, 0x3000, 0x303F, 0x3040, 0x31FF, 0x3200, 0x33FF, 0x3400, 0xFE2F,
            0xFE30, 0xFE4F, 0xFE50, 0xFEFF, 0xFF00, 0xFFEF, 0xFFF0, 0x1EFFF, 0x1F000, 0x1FAFF, 0x1FB00, 0x10FFFF,
        ]
        assert all(group_of(cp) in GROUP_IDS for cp in boundaries)
        counts = group_counts(boundaries)
        assert sum(n for _, n in counts) == len(boundaries)
        assert groups_covered(boundaries) == [g for g, _ in counts]
        assert sum(n for _, n in group_counts(range(0x110000))) == 0x110000
        arabic, hebrew = set(range(0x0627, 0x064B)), set(range(0x05D0, 0x05EB))
        assert shapes_groups(arabic | hebrew | {97}, hebrew) == ("arabic",)
        """
    )


def test_group_counts_in_ranges_matches_group_counts_of_the_expanded_set():
    # Ranges straddling the latin/symbols, CJK symbol, emoji and plane-end cuts of the group table.
    cp_ranges = ((0x0000, 0x0250), (0x2FF0, 0x3400), (0xFE20, 0xFF10), (0x1EFF0, 0x1FB10), (0x10FFF0, 0x10FFFF))
    expanded = {cp for lo, hi in cp_ranges for cp in range(lo, hi + 1)}
    excluded = {0x41, 0x3000, 0x3001, 0x1F600, 0x10FFFF, 0x0300, -1, 0x110000}  # last three lie outside the ranges
    assert group_counts_in_ranges(cp_ranges) == group_counts(expanded)
    assert group_counts_in_ranges(cp_ranges, excluded) == group_counts(expanded - excluded)
    assert group_counts_in_ranges(cp_ranges, expanded) == ()
    assert group_counts_in_ranges(((0, 0x10FFFF),)) == group_counts(range(0x110000))
    assert group_counts_in_ranges(()) == group_counts_in_ranges((), {0x41}) == ()

    rng = random.Random(23)
    for _ in range(200):
        cuts = sorted(rng.sample(range(0x110000), 2 * rng.randint(1, 12)))
        cp_ranges = tuple((lo, min(hi, lo + rng.randint(0, 0x3000))) for lo, hi in zip(cuts[::2], cuts[1::2]))
        expanded = {cp for lo, hi in cp_ranges for cp in range(lo, hi + 1)}
        excluded = set(rng.sample(sorted(expanded), min(len(expanded), rng.randint(0, 40))))
        excluded |= {rng.randrange(0x110000) for _ in range(5)}
        assert group_counts_in_ranges(cp_ranges, excluded) == group_counts(expanded - excluded)


@pytest.mark.parametrize("cp_ranges", [((-1, 5),), ((0x41, 0x42), (0x10FFFF, 0x110000))])
def test_group_counts_in_ranges_rejects_out_of_range(cp_ranges):
    with pytest.raises(ValueError):
        group_counts_in_ranges(cp_ranges)
