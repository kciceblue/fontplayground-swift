import struct
import tracemalloc
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pytest
from fontTools.ttLib import TTFont, TTLibError, newTable
from fontTools.ttLib.tables._c_m_a_p import CmapSubtable

from fpengine.face import (
    READER_VERSION,
    _head,
    _parse_cmap_format_4,
    is_apple_kern,
    is_hidden,
    is_suspicious_coverage,
    read_faces,
    script_tags,
    unicode_codepoint_ranges,
    unicode_codepoints,
)
from fpengine.forge import forge
from fpengine.licence import normalise_notice, vendor_id_of
from fpengine.records import face_from_dict, face_from_record, face_record, face_to_dict, ranges
from fpengine.spec import ForgeSpec, MaterialSpec
from tests.fixtures import build_font, cps, fake_face
from tests.meta_fixtures import build_bitmap_only_font, build_many_to_one_font, decorate

AAT_TABLES = {
    "morx": b"\0\2\0\0\0\0\0\0",
    "kerx": b"\0\2\0\0\0\0\0\0",
    "trak": b"\0\1\0\0\0\0\0\0\0\0\0\0",
}


def test_catalog_8_bhed_bitmap_font_is_unsupported_not_unreadable(tmp_path: Path) -> None:
    path = build_bitmap_only_font(tmp_path / "bitmap.ttf", "Fixture Bitmap", cps("a一"))
    with TTFont(path) as font:
        assert "bhed" in font
        assert all(tag not in font for tag in ("head", "glyf", "loca", "CFF ", "hmtx", "hhea"))
    (face,) = read_faces(path)
    assert face.outline == "none"
    assert not face.supported
    assert face.unsupported_reason == "bitmap-only font (no outlines)"
    assert face.upem == 1000
    assert face.font_revision == "1.000"
    assert face.fs_type == 2
    assert face.codepoints == cps("a一")


def test_catalog_2_dot_faces_are_hidden(tmp_path: Path) -> None:
    assert is_hidden(".LastResort", "LastResort")
    assert is_hidden("System Font", ".SFNS-Regular")
    assert is_hidden(".SF Arabic", None)
    assert not is_hidden("Helvetica", "Helvetica")
    path = build_font(
        tmp_path / "s.ttf",
        "Fixture S",
        "Regular",
        cps("a"),
        name_records={6: [(3, 1, 0x409, ".FixtureS-Regular")]},
    )
    face = read_faces(path)[0]
    assert face.hidden and face.supported


def test_engine_10_dot_families_are_hidden(tmp_path: Path) -> None:
    path = build_font(tmp_path / "hidden.ttf", ".Fixture Hidden", "Regular", cps("a"))
    face = read_faces(path)[0]
    assert face.hidden and face.supported


def test_catalog_2_suspicious_coverage_rule(font_dir: Path, tmp_path: Path) -> None:
    assert is_suspicious_coverage(256, 63)
    assert is_suspicious_coverage(1114112, 7)
    for n_codepoints, glyphs in ((256, 64), (255, 1), (35854, 49533), (226, 200)):
        assert not is_suspicious_coverage(n_codepoints, glyphs)
    path = build_many_to_one_font(tmp_path / "lr.ttf", 2000)
    face = read_faces(path)[0]
    assert len(face.codepoints) == 2000 and face.glyph_count == 3
    assert face.suspicious_coverage and face.supported
    assert not read_faces(font_dir / "A.ttf")[0].suspicious_coverage


def test_engine_2_script_tags_and_aat_flags(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "decorated.ttf",
        fea="languagesystem arab dflt; feature init { sub uni0061 by uni0062; } init;",
        tables=AAT_TABLES,
        kern_v1_format=1,
    )
    face = read_faces(path)[0]
    assert face.ot_gsub == ("arab",) and face.ot_gpos == ()
    assert face.aat_morx and face.aat_kerx and face.aat_trak and face.aat_kern_v1
    assert not read_faces(font_dir / "K.ttf")[0].aat_kern_v1
    path = decorate(font_dir / "A.ttf", out=tmp_path / "kern0.ttf", kern_v1_format=0)
    assert read_faces(path)[0].aat_kern_v1
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "gpos.ttf",
        fea="languagesystem lao dflt; feature kern { pos uni0061 uni0062 -10; } kern;",
    )
    face = read_faces(path)[0]
    assert face.ot_gsub == () and face.ot_gpos == ("lao ",)


def test_native_6_aat_only_face_flags(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(font_dir / "A.ttf", out=tmp_path / "aat.ttf", tables=AAT_TABLES, kern_v1_format=1)
    face = read_faces(path)[0]
    assert face.ot_gsub == face.ot_gpos == ()
    assert face.aat_morx and face.aat_kerx and face.aat_trak and face.aat_kern_v1
    assert face.shapes_groups == () and face.unshaped == frozenset()
    path = decorate(font_dir / "A.ttf", out=tmp_path / "mort.ttf", tables={"mort": b"\0" * 8})
    assert read_faces(path)[0].aat_morx


@pytest.mark.parametrize("tag", ["GSUB", "GPOS"])
def test_malformed_layout_table_does_not_fail_the_face(font_dir: Path, tmp_path: Path, tag: str) -> None:
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "malformed.ttf",
        tables={tag: b"\x00\x01\x00\x00\xff\xff\x00\x00\x00\x00"},
    )
    face = read_faces(path)[0]
    assert face.ot_gsub == face.ot_gpos == ()
    assert face.supported


def test_script_tags_are_sorted_unique_and_preserve_spaces() -> None:
    font = TTFont()
    assert script_tags(font, "GSUB") == ()
    font["GSUB"] = SimpleNamespace(table=SimpleNamespace(ScriptList=None))
    assert script_tags(font, "GSUB") == ()
    records = [SimpleNamespace(ScriptTag=tag) for tag in ("nko ", "arab", "lao ", "arab")]
    font["GSUB"].table.ScriptList = SimpleNamespace(ScriptRecord=records)
    assert script_tags(font, "GSUB") == ("arab", "lao ", "nko ")


@pytest.mark.parametrize("format", [0, 1, 2, 3])
def test_apple_kern_header_is_read_without_decompiling(font_dir: Path, tmp_path: Path, format: int) -> None:
    path = decorate(font_dir / "A.ttf", out=tmp_path / "kern.ttf", kern_v1_format=format)
    with TTFont(path, lazy=True) as font:
        assert is_apple_kern(font)
        assert not font.isLoaded("kern")
        assert font["kern"].version == 1.0
        assert font["kern"].kernTables[0].format == format
    font = TTFont()
    assert not is_apple_kern(font)
    font["kern"] = newTable("kern")
    font["kern"].version = 1.0
    assert is_apple_kern(font)
    font["kern"].version = "broken"
    assert not is_apple_kern(font)


def test_malformed_kern_does_not_fail_the_face(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(font_dir / "A.ttf", out=tmp_path / "kern.ttf", tables={"kern": b"\0"})
    face = read_faces(path)[0]
    assert not face.aat_kern_v1 and face.supported


def test_postscript_full_name_and_os2_fields(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "names.ttf",
        name_records={
            6: [(3, 1, 0x409, "FixtureA-Regular"), (1, 0, 0, "FixtureA-Regular")],
            4: [(3, 1, 0x409, "Fixture A Regular")],
        },
    )
    face = read_faces(path)[0]
    assert face.postscript_name == "FixtureA-Regular" and face.full_name == "Fixture A Regular"
    face = read_faces(font_dir / "A.ttf")[0]
    assert face.postscript_name is None and face.full_name == "Fixture A Regular"
    path = decorate(font_dir / "A.ttf", out=tmp_path / "no-os2.ttf", drop=("OS/2",))
    face = read_faces(path)[0]
    assert not face.has_os2 and face.fs_type is None and face.embedding == "installable"
    assert face.vendor_id is None
    face = read_faces(font_dir / "C.ttf")[0]
    assert face.fs_type == 2 and face.embedding == "restricted"


def test_vendor_id_and_licence_notice(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "licence.ttf",
        vendor="APPL",
        name_records={13: [(3, 1, 0x409, "x" * 200 + "\r\n" + "y" * 198)]},
    )
    face = read_faces(path)[0]
    assert face.vendor_id == "APPL" and face.licence_class == "apple-sla"
    assert len(face.licence_notice) == 300 and face.licence_notice.endswith("…")
    assert "\r" not in face.licence_notice and "\n" not in face.licence_notice
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "copyright.ttf",
        vendor="MS  ",
        name_records={0: [(3, 1, 0x409, "Copyright 2024 Example Foundry")]},
    )
    face = read_faces(path)[0]
    assert face.licence_notice == "Copyright 2024 Example Foundry" and face.vendor_id == "MS"
    face = read_faces(font_dir / "A.ttf")[0]
    assert face.licence_notice is None and face.vendor_id == "????"
    assert normalise_notice(None) is None and normalise_notice(" \t\r\n") is None
    assert normalise_notice("  One\r\n two\tthree  ") == "One two three"
    assert normalise_notice("x" * 300) == "x" * 300
    assert vendor_id_of(SimpleNamespace(achVendID=" \x00 ")) is None


def test_is_forged_field_reads_the_notice(font_dir: Path, tmp_path: Path) -> None:
    path = decorate(
        font_dir / "A.ttf",
        out=tmp_path / "forged.ttf",
        name_records={0: [(3, 1, 0x409, "Forged with Font Playground from: Fixture A Regular")]},
    )
    assert read_faces(path)[0].is_forged
    assert not read_faces(font_dir / "A.ttf")[0].is_forged


def test_symbol_only_cmap_is_unsupported(font_dir: Path, tmp_path: Path) -> None:
    path = tmp_path / "symbol.ttf"
    with TTFont(font_dir / "A.ttf") as font:
        subtable = CmapSubtable.newSubtable(4)
        subtable.platformID, subtable.platEncID, subtable.language = 3, 0, 0
        subtable.cmap = {0xF061: "uni0061", 0xF062: "uni0062", 0xF063: "uni0063"}
        font["cmap"].tables = [subtable]
        font.save(path)
    face = read_faces(path)[0]
    assert face.codepoints == frozenset() and not face.supported
    assert face.unsupported_reason == "no Unicode characters (symbol or empty character map)"


def test_unsupported_reason_priority() -> None:
    face = fake_face([], outline="none", has_color=True)
    assert face.unsupported_reason == "bitmap-only font (no outlines)"
    assert replace(face, outline="CFF2").unsupported_reason == "CFF2 outlines are not supported"
    assert replace(face, outline="glyf").unsupported_reason == "colour fonts are not supported"


def test_reader_version_is_an_int() -> None:
    assert type(READER_VERSION) is int and READER_VERSION >= 4


def test_header_and_fixture_metadata_overrides(font_dir: Path, tmp_path: Path) -> None:
    with pytest.raises(KeyError):
        _head(TTFont())
    path = decorate(font_dir / "A.ttf", out=tmp_path / "overrides.ttf", font_revision=2.125, fs_type=8)
    face = read_faces(path)[0]
    assert face.font_revision == "2.125" and face.fs_type == 8 and face.embedding == "editable"
    assert read_faces(font_dir / "A.ttf")[0].font_revision == "1.000"


def _pack_cmap(subtables: list[tuple[int, int, bytes]]) -> bytes:
    header = struct.pack(">HH", 0, len(subtables))
    offset = 4 + 8 * len(subtables)
    directory = bytearray()
    bodies = bytearray()
    for platform_id, plat_enc_id, body in subtables:
        directory += struct.pack(">HHL", platform_id, plat_enc_id, offset)
        bodies += body
        offset += len(body)
    return bytes(header + directory + bodies)


def _pack_format_4(
    segments: list[tuple[int, int, int, int]],
    glyph_index_array: list[int] = (),
) -> bytes:
    # segments: (start_code, end_code, id_delta, id_range_offset) including the 0xFFFF sentinel.
    seg_count = len(segments)
    seg_count_x2 = seg_count * 2
    end_codes = [s[1] for s in segments]
    start_codes = [s[0] for s in segments]
    id_deltas = [s[2] & 0xFFFF for s in segments]
    id_range_offsets = [s[3] for s in segments]
    body = struct.pack(
        f">{seg_count}HH{seg_count}H{seg_count}H{seg_count}H{len(glyph_index_array)}H",
        *end_codes,
        0,  # reservedPad
        *start_codes,
        *id_deltas,
        *id_range_offsets,
        *glyph_index_array,
    )
    length = 14 + len(body)
    header = struct.pack(">7H", 4, length, 0, seg_count_x2, 0, 0, 0)
    return header + body


def _pack_format_12(groups: list[tuple[int, int, int]]) -> bytes:
    body = b"".join(struct.pack(">3L", start, end, gid) for start, end, gid in groups)
    length = 16 + len(body)
    return struct.pack(">HHLLL", 12, 0, length, 0, len(groups)) + body


def _assert_matches_best_cmap(path: Path, *, expect_unloaded: bool = True) -> frozenset[int]:
    with TTFont(path, lazy=True) as raw_font, TTFont(path, lazy=True) as best_font:
        got_ranges = unicode_codepoint_ranges(raw_font)
        if expect_unloaded:
            assert not raw_font.isLoaded("cmap")
            assert not raw_font.isLoaded("post")
            assert not raw_font.isLoaded("CFF ")
        expected_map = best_font.getBestCmap() or {}
        expected_ranges = tuple((lo, hi) for lo, hi in ranges(expected_map))
        assert got_ranges == expected_ranges
        got = unicode_codepoints(raw_font)
        assert got == frozenset(expected_map)
        return got


def test_unicode_codepoints_lazy_does_not_decompile_cff_post_or_cmap(tmp_path: Path) -> None:
    otf_path = build_font(tmp_path / "lazy.otf", "Lazy OTF", "Regular", cps("abc一二"), cff=True)
    ttf_path = build_font(tmp_path / "lazy.ttf", "Lazy TTF", "Regular", cps("abc一二"), cff=False)
    for path in (otf_path, ttf_path):
        got = _assert_matches_best_cmap(path, expect_unloaded=True)
        assert got == cps("abc一二")


def test_unicode_codepoints_format_4_delta_and_range_offset(tmp_path: Path) -> None:
    base = build_font(tmp_path / "base.ttf", "Fmt4", "Regular", [0x41, 0x42, 0x43, 0x44, 0x45])
    # Segment 0 (rangeOffset=0): 0x41..0x43 with delta=(-0x42)&0xFFFF -> 0x41->0xFFFF, 0x42->0 (skipped), 0x43->1.
    # Segment 1 (rangeOffset!=0): 0x44..0x46 -> glyphIndexArray[0..2] = [2, 0, 3] with delta=0 -> 0x44, 0x46.
    # Segment 2 (rangeOffset!=0): 0x47..0x48 -> glyphIndexArray[3..4] = [4, 2] with delta=(-2)&0xFFFF -> 0x47 only.
    # Segment 3: 0xFFFF sentinel.
    # For segment i starting at glyphIndexArray[start_idx], idRangeOffset = 2 * (start_idx + seg_count - i).
    seg_count = 4
    subtable = _pack_format_4(
        [
            (0x41, 0x43, (-0x42) & 0xFFFF, 0),
            (0x44, 0x46, 0, 2 * (0 + seg_count - 1)),
            (0x47, 0x48, (-2) & 0xFFFF, 2 * (3 + seg_count - 2)),
            (0xFFFF, 0xFFFF, 1, 0),
        ],
        glyph_index_array=[2, 0, 3, 4, 2],
    )
    path = decorate(base, out=tmp_path / "fmt4.ttf", tables={"cmap": _pack_cmap([(3, 1, subtable)])})
    got = _assert_matches_best_cmap(path, expect_unloaded=True)
    assert got == frozenset({0x41, 0x43, 0x44, 0x46, 0x47})


def test_unicode_codepoints_format_12_edge_cases(tmp_path: Path) -> None:
    base = build_font(tmp_path / "base.ttf", "Fmt12", "Regular", [0x41, 0x42, 0x43, 0x44])
    subtable = _pack_format_12(
        [
            (0x41, 0x43, 0),  # startGlyphID == 0 skips 0x41, keeps 0x42 and 0x43
            (0x42, 0x44, 1),  # unsorted (start < lastEnd=0x43): skipped
            (0x50, 0x4F, 1),  # inverted (start > end): skipped
            (0x1F600, 0x1F602, 1),  # supplementary plane
            (0x10FFFE, 0x110005, 1),  # clamped to 0x10FFFF
        ]
    )
    path = decorate(base, out=tmp_path / "fmt12.ttf", tables={"cmap": _pack_cmap([(3, 10, subtable)])})
    got = _assert_matches_best_cmap(path, expect_unloaded=True)
    assert got == frozenset({0x42, 0x43, 0x1F600, 0x1F601, 0x1F602, 0x10FFFE, 0x10FFFF})


def test_unicode_codepoints_preference_order_and_symbol_only(tmp_path: Path) -> None:
    base = build_font(tmp_path / "base.ttf", "Pref", "Regular", [0x41, 0x42, 0x43])
    sub_a = _pack_format_4([(0x41, 0x41, (1 - 0x41) & 0xFFFF, 0), (0xFFFF, 0xFFFF, 1, 0)])
    sub_b = _pack_format_4([(0x42, 0x42, (2 - 0x42) & 0xFFFF, 0), (0xFFFF, 0xFFFF, 1, 0)])
    sub_c = _pack_format_12([(0x1F600, 0x1F600, 1)])

    # (3, 10) beats (0, 4) beats (3, 1) beats (0, 3); first duplicate (3, 1) wins.
    path_pref = decorate(
        base,
        out=tmp_path / "pref.ttf",
        tables={"cmap": _pack_cmap([(0, 3, sub_a), (3, 1, sub_b), (3, 10, sub_c)])},
    )
    assert _assert_matches_best_cmap(path_pref, expect_unloaded=True) == frozenset({0x1F600})

    path_dup = decorate(
        base,
        out=tmp_path / "dup.ttf",
        tables={"cmap": _pack_cmap([(3, 1, sub_a), (3, 1, sub_b)])},
    )
    assert _assert_matches_best_cmap(path_dup, expect_unloaded=True) == frozenset({0x41})

    # Symbol-only (3, 0) returns empty frozenset without loading cmap.
    path_sym = decorate(
        base,
        out=tmp_path / "sym.ttf",
        tables={"cmap": _pack_cmap([(3, 0, sub_a)])},
    )
    assert _assert_matches_best_cmap(path_sym, expect_unloaded=True) == frozenset()


@pytest.mark.parametrize("fmt", [0, 6, 13])
def test_unicode_codepoints_falls_back_for_non_4_12_formats(tmp_path: Path, fmt: int) -> None:
    path = tmp_path / f"fmt{fmt}.ttf"
    base = build_font(tmp_path / f"base{fmt}.ttf", "Fallback", "Regular", [0x41, 0x42])
    with TTFont(base) as font:
        subtable = CmapSubtable.newSubtable(fmt)
        subtable.platformID, subtable.platEncID, subtable.language = (0, 6, 0) if fmt == 13 else (3, 1, 0)
        subtable.cmap = {0x41: "uni0041", 0x42: "uni0042"}
        font["cmap"].tables = [subtable]
        font.save(path)
    got = _assert_matches_best_cmap(path, expect_unloaded=False)
    assert got == frozenset({0x41, 0x42})


def test_unicode_codepoints_falls_back_for_dmap_in_memory_and_malformed(tmp_path: Path) -> None:
    # Presence of a DMAP table must bypass the raw cmap fast path and fall back to getBestCmap().
    base = build_font(tmp_path / "base_dmap.ttf", "Dmap", "Regular", [0x41, 0x42])
    dmap_path = decorate(base, out=tmp_path / "dmap.ttf", tables={"DMAP": b"\x00\x00\x00\x00"})
    with TTFont(dmap_path, lazy=True) as dmap_font:
        assert unicode_codepoints(dmap_font) == frozenset({0x41, 0x42})
        assert dmap_font.isLoaded("cmap")

    # In-memory TTFont without font.reader falls back to getBestCmap().
    mem_font = TTFont()
    assert mem_font.reader is None
    with pytest.raises(KeyError):
        unicode_codepoints(mem_font)
    cmap = newTable("cmap")
    cmap.tableVersion = 0
    subtable = CmapSubtable.newSubtable(4)
    subtable.platformID, subtable.platEncID, subtable.language = 3, 1, 0
    subtable.cmap = {0x61: "a", 0x62: "b"}
    cmap.tables = [subtable]
    mem_font["cmap"] = cmap
    assert unicode_codepoints(mem_font) == frozenset({0x61, 0x62})

    # Loaded/mutated cmap on a disk-backed TTFont must use the loaded table, not stale reader bytes.
    with TTFont(base, lazy=True) as mutated_font:
        mutated_font["cmap"].getcmap(3, 1).cmap[0x43] = "uni0041"
        assert mutated_font.isLoaded("cmap")
        assert unicode_codepoints(mutated_font) == frozenset({0x41, 0x42, 0x43})

    # Malformed raw cmap falls back to getBestCmap() and surfaces TTLibError.
    bad_path = decorate(base, out=tmp_path / "bad_cmap.ttf", tables={"cmap": b"\x00\x00\x00\x01\x00\x03"})
    with TTFont(bad_path, lazy=True) as bad_font, pytest.raises(TTLibError):
        unicode_codepoints(bad_font)
    with TTFont(bad_path, lazy=True) as bad_font, pytest.raises(TTLibError):
        unicode_codepoint_ranges(bad_font)


def test_unicode_codepoint_ranges_merges_adjacent_overlapping_and_unsorted_segments(tmp_path: Path) -> None:
    base = build_font(tmp_path / "base.ttf", "Merge", "Regular", [0x41, 0x42, 0x43, 0x44, 0x45])
    # Adjacent and out-of-order format 4 segments should produce canonical sorted, merged ranges.
    fmt4 = _pack_format_4(
        [
            (0x43, 0x45, (1 - 0x43) & 0xFFFF, 0),
            (0x41, 0x42, (1 - 0x41) & 0xFFFF, 0),
            (0x45, 0x47, (1 - 0x45) & 0xFFFF, 0),
            (0xFFFF, 0xFFFF, 1, 0),
        ]
    )
    fmt4_path = decorate(base, out=tmp_path / "fmt4_merge.ttf", tables={"cmap": _pack_cmap([(3, 1, fmt4)])})
    with TTFont(fmt4_path, lazy=True) as font:
        assert unicode_codepoint_ranges(font) == ((0x41, 0x47),)
        assert not font.isLoaded("cmap")

    # Adjacent and endpoint-overlapping format 12 groups should merge cleanly.
    fmt12 = _pack_format_12([(0x41, 0x43, 1), (0x43, 0x45, 1), (0x46, 0x47, 1)])
    fmt12_path = decorate(base, out=tmp_path / "fmt12_merge.ttf", tables={"cmap": _pack_cmap([(3, 10, fmt12)])})
    with TTFont(fmt12_path, lazy=True) as font:
        assert unicode_codepoint_ranges(font) == ((0x41, 0x47),)
        assert not font.isLoaded("cmap")


def test_format_4_overlapping_sparse_segments_keep_parser_memory_bounded() -> None:
    # A malformed table can repeat one sparse segment many times; its runs must not be stored once per copy.
    width, copies = 4096, 64
    seg_count = copies + 1
    segments = [(0, width - 1, 0, 2 * (seg_count - i)) for i in range(copies)]  # all read glyph_index_array[cp]
    segments.append((0xFFFF, 0xFFFF, 1, 0))
    glyphs = [1 - cp % 2 for cp in range(width)]  # every other code point maps to .notdef
    subtable = memoryview(_pack_format_4(segments, glyphs))
    tracemalloc.start()
    try:
        got = _parse_cmap_format_4(subtable)
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    assert got == tuple((cp, cp) for cp in range(0, width, 2))
    assert peak < 2_000_000  # storing every copy's runs takes over 20 MB


def test_hand_built_faces_keep_canonical_coverage() -> None:
    face = replace(fake_face(cps("a")), codepoint_ranges=((65, 66), (66, 67), (70, 69), [60, 60]))
    assert face.codepoint_ranges == ((60, 60), (65, 67))
    assert face.codepoints == frozenset({60, 65, 66, 67})
    assert face.counts["latin"] == 4
    assert face_record(face)["coverage"] == [[60, 60], [65, 67]]
    assert face_from_dict(face_to_dict(face)) == face
    assert face == replace(face, codepoint_ranges=((60, 60), (65, 66), (67, 67)))


def test_read_faces_and_face_record_keep_codepoints_lazy(tmp_path: Path) -> None:
    normal_path = build_font(tmp_path / "normal.ttf", "Lazy", "Regular", cps("abc一二"))
    arabic_only_path = build_font(tmp_path / "arabic.ttf", "ArabicOnly", "Regular", [0x0627, 0x0628, 0x064E])
    sub_a = _pack_format_4([(0x41, 0x41, (1 - 0x41) & 0xFFFF, 0), (0xFFFF, 0xFFFF, 1, 0)])
    symbol_path = decorate(normal_path, out=tmp_path / "symbol.ttf", tables={"cmap": _pack_cmap([(3, 0, sub_a)])})

    for path in (normal_path, arabic_only_path, symbol_path):
        (face,) = read_faces(path)
        assert "codepoints" not in face.__dict__
        record = face_record(face)
        as_dict = face_to_dict(face)
        assert "codepoints" not in face.__dict__

        from_rec = face_from_record(record)
        from_dict = face_from_dict(as_dict)
        assert "codepoints" not in from_rec.__dict__
        assert "codepoints" not in from_dict.__dict__
        assert from_rec == face and hash(from_rec) == hash(face)
        assert from_dict == face and hash(from_dict) == hash(face)

        # Accessing .codepoints materializes the exact frozenset; replace() does not carry stale cache.
        expected_cps = frozenset(cp for lo, hi in face.codepoint_ranges for cp in range(lo, hi + 1))
        assert face.codepoints == expected_cps
        assert "codepoints" in face.__dict__
        renamed = replace(face, family="Renamed")
        assert "codepoints" not in renamed.__dict__
        assert renamed.codepoints == expected_cps

    # Downstream forge caller continues to work seamlessly via face.codepoints.
    (normal_face,) = read_faces(normal_path)
    out_font = tmp_path / "forged.ttf"
    report = forge(ForgeSpec(materials=[MaterialSpec(normal_face)], family_name="Forged"), out_font)
    assert report.total_codepoints == len(cps("abc一二"))
    with TTFont(out_font) as forged:
        assert frozenset(forged.getBestCmap() or {}) == cps("abc一二")
