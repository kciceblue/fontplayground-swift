"""Script groups used for the forge's language rules."""

from __future__ import annotations

from bisect import bisect_left, bisect_right
from collections.abc import Iterable, Sequence
from dataclasses import dataclass

from fontTools.unicodedata import Scripts


@dataclass(frozen=True)
class ScriptGroup:
    id: str
    label: str


GROUPS: list[ScriptGroup] = [
    ScriptGroup("latin", "Latin"),
    ScriptGroup("greek", "Greek"),
    ScriptGroup("cyrillic", "Cyrillic"),
    ScriptGroup("armenian_georgian", "Armenian & Georgian"),
    ScriptGroup("hebrew", "Hebrew"),
    ScriptGroup("arabic", "Arabic"),
    ScriptGroup("indic", "Indic"),
    ScriptGroup("southeast_asian", "Thai, Lao, Khmer, Myanmar"),
    ScriptGroup("hangul", "Hangul"),
    ScriptGroup("kana", "Kana"),
    ScriptGroup("han", "Han"),
    ScriptGroup("cjk_symbols", "CJK symbols & fullwidth"),
    ScriptGroup("symbols", "Punctuation & symbols"),
    ScriptGroup("emoji", "Emoji & pictographs"),
    ScriptGroup("other", "Everything else"),
]
GROUP_IDS = [g.id for g in GROUPS]
LABELS = {g.id: g.label for g in GROUPS}

_CJK_SYMBOL_RANGES = ((0x3000, 0x303F), (0x3200, 0x33FF), (0xFE30, 0xFE4F), (0xFF00, 0xFFEF))
_COMMON = {"Zyyy", "Zinh"}
_SCRIPT_TO_GROUP = {
    "Latn": "latin",
    "Grek": "greek",
    "Cyrl": "cyrillic",
    "Armn": "armenian_georgian",
    "Geor": "armenian_georgian",
    "Hebr": "hebrew",
    "Arab": "arabic",
    "Deva": "indic",
    "Beng": "indic",
    "Guru": "indic",
    "Gujr": "indic",
    "Orya": "indic",
    "Taml": "indic",
    "Telu": "indic",
    "Knda": "indic",
    "Mlym": "indic",
    "Sinh": "indic",
    "Thai": "southeast_asian",
    "Laoo": "southeast_asian",
    "Khmr": "southeast_asian",
    "Mymr": "southeast_asian",
    "Hang": "hangul",
    "Hira": "kana",
    "Kana": "kana",
    "Hani": "han",
    "Bopo": "han",
}


_UNICODE_LIMIT = 0x110000
_EMOJI_START = 0x1F000
_EMOJI_END = 0x1FAFF
_COMMON_LATIN_END = 0x024F


def _group_for_script(cp: int, sc: str) -> str:
    """Apply the ordered group_of rules to a code point with known Unicode script."""
    for lo, hi in _CJK_SYMBOL_RANGES:
        if lo <= cp <= hi:
            return "cjk_symbols"
    if _EMOJI_START <= cp <= _EMOJI_END:
        return "emoji"
    if sc in _COMMON:
        if cp <= _COMMON_LATIN_END:
            return "latin"
        return "symbols" if cp < _EMOJI_START else "other"
    return _SCRIPT_TO_GROUP.get(sc, "other")


def _build_group_ranges() -> tuple[tuple[int, int, str], ...]:
    """Precompute merged half-open (start, end, group_id) ranges covering [0, 0x110000)."""
    cuts = sorted(
        {
            _COMMON_LATIN_END + 1,
            _EMOJI_START,
            _EMOJI_END + 1,
            *(lo for lo, _ in _CJK_SYMBOL_RANGES),
            *(hi + 1 for _, hi in _CJK_SYMBOL_RANGES),
        }
    )
    merged: list[tuple[int, int, str]] = []
    for start, end, sc in zip(Scripts.RANGES, (*Scripts.RANGES[1:], _UNICODE_LIMIT), Scripts.VALUES):
        pts = [start, *(c for c in cuts if start < c < end), end]
        for a, b in zip(pts, pts[1:]):
            group = _group_for_script(a, sc)
            if merged and merged[-1][2] == group:
                merged[-1] = (merged[-1][0], b, group)
            else:
                merged.append((a, b, group))
    return tuple(merged)


_GROUP_RANGES: tuple[tuple[int, int, str], ...] = _build_group_ranges()
_GROUP_RANGE_STARTS: tuple[int, ...] = tuple(start for start, _, _ in _GROUP_RANGES)


def group_of(cp: int) -> str:
    """Return the group id for a code point. Rules are ordered; first match wins."""
    if not 0 <= cp < _UNICODE_LIMIT:
        raise ValueError(f"code point out of range: {cp}")
    return _GROUP_RANGES[bisect_right(_GROUP_RANGE_STARTS, cp) - 1][2]


def group_counts(codepoints: Iterable[int]) -> tuple[tuple[str, int], ...]:
    """Count unique code points per script group via bisect, returning non-empty (group, count) in GROUPS order."""
    unique = codepoints if isinstance(codepoints, (set, frozenset)) else set(codepoints)
    if not unique:
        return ()
    ordered = sorted(unique)
    if ordered[0] < 0 or ordered[-1] >= _UNICODE_LIMIT:
        bad = ordered[0] if ordered[0] < 0 else ordered[-1]
        raise ValueError(f"code point out of range: {bad}")
    counts = dict.fromkeys(GROUP_IDS, 0)
    lo = 0
    n = len(ordered)
    for _start, end, group in _GROUP_RANGES:
        if ordered[lo] < end:
            hi = bisect_left(ordered, end, lo)
            counts[group] += hi - lo
            lo = hi
            if lo == n:
                break
    return tuple((g, c) for g, c in counts.items() if c)


def group_counts_in_ranges(
    codepoint_ranges: Sequence[tuple[int, int]], excluded: Iterable[int] = ()
) -> tuple[tuple[str, int], ...]:
    """group_counts(expanded ranges - excluded) for sorted, disjoint inclusive (lo, hi) ranges.

    Intersects the ranges with the group table instead of expanding them, so a scan that only has a face's cmap
    intervals never builds its code point set. Only the excluded code points (unshaped: usually none, at most a few
    scripts) are counted one by one, and those that fall outside the ranges are ignored, as a set difference would.
    """
    if not codepoint_ranges:
        return ()
    first, last = codepoint_ranges[0][0], codepoint_ranges[-1][1]
    if first < 0 or last >= _UNICODE_LIMIT:
        raise ValueError(f"code point out of range: {first if first < 0 else last}")
    counts = dict.fromkeys(GROUP_IDS, 0)
    for lo, hi in codepoint_ranges:
        g = bisect_right(_GROUP_RANGE_STARTS, lo) - 1
        end = hi + 1
        while lo < end:
            _start, group_end, group = _GROUP_RANGES[g]
            stop = end if end < group_end else group_end
            counts[group] += stop - lo
            lo = stop
            g += 1
    if excluded:
        starts = [lo for lo, _ in codepoint_ranges]
        inside = [cp for cp in excluded if (i := bisect_right(starts, cp) - 1) >= 0 and cp <= codepoint_ranges[i][1]]
        for group, n in group_counts(inside):
            counts[group] -= n
    return tuple((g, c) for g, c in counts.items() if c)


def groups_covered(codepoints: Iterable[int]) -> list[str]:
    """Group ids (in GROUPS order) that have at least one code point in the set."""
    return [g for g, _ in group_counts(codepoints)]
