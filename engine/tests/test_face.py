from dataclasses import replace

import pytest

from fpengine.face import read_faces
from fpengine.scripts import GROUP_IDS, group_counts, group_counts_in_ranges
from tests.fixtures import build_font, cps, fake_face, run_without_script_lookup

JA = "テスト明朝"
SJIS_AS_MAC_ROMAN = (1, 0, 0, JA.encode("shift_jis"))  # how EPSON's Japanese fonts store it; decodes as mojibake


def test_read_glyf_face(font_dir):
    (f,) = read_faces(font_dir / "A.ttf")
    assert (f.family, f.style, f.outline, f.upem, f.weight_class) == ("Fixture A", "Regular", "glyf", 1000, 400)
    assert f.codepoints == frozenset({44, 49, 97, 98, 99}) and f.glyph_count == 6
    assert f.supported and f.format_tag == "TTF" and f.embedding == "installable"
    assert f.scripts == ["latin"] and f.key == (str(font_dir / "A.ttf"), 0)


def test_read_cff_and_restricted(font_dir):
    (b,) = read_faces(font_dir / "B.otf")
    assert b.outline == "CFF" and b.format_tag == "OTF" and b.weight_class == 700
    assert b.scripts == ["latin", "han", "cjk_symbols"]
    (c,) = read_faces(font_dir / "C.ttf")
    assert c.embedding == "restricted"


def test_read_variable(font_dir):
    (v,) = read_faces(font_dir / "V.ttf")
    assert v.is_variable and v.axes == (("wght", 100.0, 400.0, 900.0),) and v.format_tag == "VAR"
    assert v.has_wght_axis


def test_read_collection(font_dir):
    faces = read_faces(font_dir / "T.ttc")
    assert [(f.family, f.index, f.is_collection) for f in faces] == [("Fixture A", 0, True), ("Fixture C", 1, True)]
    assert faces[0].format_tag == "TTC"


def test_unsupported_reasons():
    assert fake_face({97}, outline="none").unsupported_reason == "bitmap-only font (no outlines)"
    assert fake_face({97}, outline="CFF2").unsupported_reason == "CFF2 outlines are not supported"
    assert fake_face({97}, has_color=True).unsupported_reason == "colour fonts are not supported"
    assert fake_face({97}).unsupported_reason is None


@pytest.mark.parametrize(
    "records, family",
    [
        ([(1, 1, 11, JA)], JA),  # only a Mac Japanese record: decoded as Shift-JIS
        ([SJIS_AS_MAC_ROMAN, (1, 1, 11, JA)], JA),  # ...and preferred to a Mac Roman one
        ([SJIS_AS_MAC_ROMAN, (3, 1, 0x411, JA)], JA),  # a Windows record of any language beats Mac ones
        ([(1, 1, 11, JA), (3, 1, 0x411, JA), (3, 1, 0x409, "Test Mincho")], "Test Mincho"),  # Windows English first
        ([(1, 0, 0, "Old Mac")], "Old Mac"),  # nothing better: Mac Roman is still read
        ([(1, 0, 0, "Old Mac"), (3, 1, 0x411, JA)], "Old Mac"),
        ([SJIS_AS_MAC_ROMAN, (1, 25, 33, "华文宋体")], "华文宋体"),
        ([(1, 0, 0, "Café".encode("mac_roman"))], "Café"),
        ([], "Stem"),  # no family record: the file name
    ],
)
def test_family_comes_from_a_correctly_decoded_record(tmp_path, records, family):
    path = build_font(tmp_path / "Stem.ttf", "Unused", "Regular", cps("ab"), name_records={1: records})
    assert read_faces(path)[0].family == family


def test_style_comes_from_a_correctly_decoded_record(tmp_path):
    records = [(1, 0, 0, "標準".encode("shift_jis")), (3, 1, 0x411, "標準")]
    path = build_font(tmp_path / "S.ttf", "Fixture S", "Unused", cps("ab"), name_records={2: records})
    assert read_faces(path)[0].style == "標準"


def test_local_names_come_from_non_english_windows_records(tmp_path):
    path = build_font(
        tmp_path / "L.ttf",
        "Fixture L",
        "Regular",
        cps("a漢"),
        name_records={
            1: [
                (3, 1, 0x409, "Fixture L"),
                (3, 1, 0x411, "テスト"),
                (3, 1, 0x804, "测试字体"),
                (3, 1, 0x404, "fixture l"),
            ],
            16: [(3, 1, 0x409, "Fixture L"), (3, 1, 0x804, "测试")],
        },
    )
    face = read_faces(path)[0]
    assert face.family == "Fixture L"
    # zh-CN's typographic family beats its name ID 1; Japanese next; the one equal to the family is dropped
    assert face.local_names == ("测试", "テスト")


def test_local_names_fall_back_to_mac_japanese_records_and_are_empty_for_plain_fonts(tmp_path, font_dir):
    path = build_font(
        tmp_path / "M.ttf",
        "Fixture M",
        "Regular",
        cps("a"),
        name_records={1: [(3, 1, 0x409, "Fixture M"), (1, 1, 11, JA)]},
    )
    assert read_faces(path)[0].local_names == (JA,)
    assert read_faces(font_dir / "A.ttf")[0].local_names == ()


def test_group_counts_are_read_with_the_face(font_dir):
    (b,) = read_faces(font_dir / "B.otf")  # cps("ab漢，")
    assert b.group_counts == (("latin", 2), ("han", 1), ("cjk_symbols", 1))
    assert b.counts["han"] == 1 and b.counts["hangul"] == 0 and set(b.counts) == set(GROUP_IDS)


def test_counts_fall_back_to_the_codepoints():
    face = fake_face(cps("ab漢"))
    assert face.group_counts == ()
    assert face.counts["latin"] == 2 and face.counts["han"] == 1 and face.scripts == ["latin", "han"]


def test_read_faces_reuses_stat_result_and_calls_realpath_once_per_ttc(font_dir, monkeypatch):
    import os
    from pathlib import Path

    ttc = font_dir / "T.ttc"
    st = os.stat(ttc)
    realpath_calls: list[str] = []
    real_realpath = os.path.realpath

    def fail_stat(self, *args, **kwargs):
        raise AssertionError("Path.stat() should not be called when stat_result is provided")

    def count_realpath(path):
        realpath_calls.append(os.fspath(path))
        return real_realpath(path)

    monkeypatch.setattr(Path, "stat", fail_stat)
    monkeypatch.setattr(os.path, "realpath", count_realpath)

    faces = read_faces(ttc, stat_result=st)
    assert len(faces) == 2
    assert all(f.size == st.st_size and f.mtime == st.st_mtime for f in faces)
    assert len(realpath_calls) <= 1


def test_read_faces_and_group_counts_avoid_per_codepoint_script_lookup(font_dir):
    run_without_script_lookup(
        """
        import sys
        from dataclasses import replace

        from fpengine.face import _group_counts, read_faces

        (b,) = read_faces(sys.argv[1])
        assert b.group_counts == (("latin", 2), ("han", 1), ("cjk_symbols", 1))
        assert b.shapes_groups == ()
        assert _group_counts(b.codepoints) == b.group_counts
        manual = replace(b, group_counts=())  # FontFace.counts falls back to grouping the code points itself
        assert manual.counts["latin"] == 2 and manual.counts["han"] == 1 and manual.counts["cjk_symbols"] == 1
        """,
        str(font_dir / "B.otf"),
    )


def test_empty_or_all_unshaped_face_has_empty_group_counts_and_shapes_groups(tmp_path):
    arabic_only = set(range(0x0627, 0x0630))
    path = build_font(tmp_path / "ArabicUnshaped.ttf", "Arabic Unshaped", "Regular", arabic_only)
    (face,) = read_faces(path)
    assert face.codepoints <= face.unshaped
    assert face.group_counts == ()
    assert face.shapes_groups == ()
    assert face.counts["arabic"] == 0


def test_range_based_group_counts_match_set_based_counts(font_dir, tmp_path):
    # The scan counts groups by intersecting cmap intervals with the group table, minus unshaped code points; it must
    # agree with counting the expanded set. Mixed: Arabic is unshaped (no GSUB), Hebrew and the rest are not.
    mixed_cps = cps("abc1,Ω→漢，") | set(range(0x0627, 0x0630)) | set(range(0x05D0, 0x05EB)) | {0x1F600}
    mixed = build_font(tmp_path / "Mixed.ttf", "Mixed", "Regular", mixed_cps)
    faces = [
        face for name in ("A.ttf", "B.otf", "C.ttf", "V.ttf", "K.ttf", "T.ttc") for face in read_faces(font_dir / name)
    ]
    (mixed_face,) = read_faces(mixed)
    assert mixed_face.unshaped and not mixed_face.unshaped >= mixed_face.codepoints
    for face in [*faces, mixed_face]:
        expected = group_counts(face.codepoints - face.unshaped)
        assert group_counts_in_ranges(face.codepoint_ranges, face.unshaped) == expected
        assert face.group_counts == expected
        fallback = replace(face, group_counts=())  # FontFace.counts counts the ranges itself
        assert tuple((g, n) for g, n in fallback.counts.items() if n) == expected
    assert dict(mixed_face.group_counts)["hebrew"] == 0x05EB - 0x05D0
    assert "arabic" not in dict(mixed_face.group_counts)
