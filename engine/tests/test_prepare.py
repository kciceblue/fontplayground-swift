import array
import struct

import pytest
from fontTools.cffLib import FDArrayIndex, FDSelect, FontDict, PrivateDict, SubrsIndex
from fontTools.cffLib import transforms as cff_transforms
from fontTools.feaLib.builder import addOpenTypeFeaturesFromString
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.psCharStrings import T2CharString
from fontTools.subset import Subsetter
from fontTools.ttLib import TTFont, newTable
from fontTools.ttLib.tables.DefaultTable import DefaultTable
from fontTools.ttLib.tables.ttProgram import Program
from fontTools.varLib.instancer import instantiateVariableFont

from fpengine import prepare as prepare_module
from fpengine.face import read_faces
from fpengine.merge import final_subset
from fpengine.prepare import (
    KEEP_TABLES,
    PREPARE_TABLES,
    VARIATION_TABLES,
    cff_to_glyf,
    drop_unused_tables,
    kept_features,
    normalize_cmap,
    prepare,
    scale_font,
    strip_tables,
    subset_font,
    subset_options,
)
from fpengine.spec import ForgeError, MaterialSpec
from tests.fixtures import build_font, cps


def _prep(font_dir, name, codepoints, tmp_path, **kw):
    (face,) = read_faces(font_dir / name)
    kw.setdefault("weight", None)
    kw.setdefault("scale", 1.0)
    kw.setdefault("target_upem", 1000)
    pf = prepare(MaterialSpec(face), codepoints, workdir=tmp_path, index=0, **kw)
    return pf, TTFont(pf.path)


def test_subset_keeps_only_assigned(font_dir, tmp_path):
    pf, f = _prep(font_dir, "A.ttf", cps("ab"), tmp_path)
    assert set(f.getBestCmap()) == cps("ab") and pf.warnings == []
    assert set(f.keys()) - {"GlyphOrder"} <= KEEP_TABLES


def test_cff_becomes_glyf(font_dir, tmp_path):
    _, f = _prep(font_dir, "B.otf", cps("a漢"), tmp_path)
    assert "glyf" in f and "CFF " not in f and f.sfntVersion == "\x00\x01\x00\x00"
    g = f["glyf"]["uni0061"]
    g.recalcBounds(f["glyf"])
    assert (g.xMin, g.xMax) == (50, 150)


def test_scale_and_upem_normalisation(font_dir, tmp_path):
    _, f = _prep(font_dir, "C.ttf", cps("a"), tmp_path)  # 2048 -> 1000
    assert f["head"].unitsPerEm == 1000 and f["hmtx"]["uni0061"][0] == 200
    _, h = _prep(font_dir, "A.ttf", cps("a"), tmp_path, scale=0.5)
    assert h["head"].unitsPerEm == 1000 and h["hmtx"]["uni0061"][0] == 100


def test_variable_instanced_at_weight(font_dir, tmp_path):
    _, f = _prep(font_dir, "V.ttf", cps("a"), tmp_path, weight=900)
    assert "fvar" not in f and f["hmtx"]["uni0061"][0] == 300
    _, d = _prep(font_dir, "V.ttf", cps("a"), tmp_path, weight=None)
    assert d["hmtx"]["uni0061"][0] == 200


def test_empty_assignment_gives_notdef_only(font_dir, tmp_path):
    _, f = _prep(font_dir, "A.ttf", set(), tmp_path)
    assert f.getGlyphOrder() == [".notdef"]


def test_empty_assignment_on_variable_gives_notdef_only(font_dir, tmp_path):
    _, f = _prep(font_dir, "V.ttf", set(), tmp_path, weight=700)
    assert f.getGlyphOrder() == [".notdef"]
    assert "fvar" not in f
    assert set(f.keys()) - {"GlyphOrder"} <= KEEP_TABLES


def test_variable_subsets_before_instancing(tmp_path, monkeypatch):
    path = build_font(tmp_path / "var_many.ttf", "VarMany", "Regular", cps("abcdefghij"), variable=True)
    (face,) = read_faces(path)
    order: list[str] = []
    seen_glyphs: list[list[str]] = []
    in_place: list[bool] = []
    real_subset = prepare_module.subset_font
    real_instance = prepare_module.instance_variable

    def tracked_subset(font: TTFont, codepoints) -> None:
        order.append("subset_font")
        return real_subset(font, codepoints)

    def tracked_instance(font: TTFont, weight: int | None) -> TTFont:
        order.append("instance_variable")
        seen_glyphs.append(list(font.getGlyphOrder()))
        result = real_instance(font, weight)
        in_place.append(result is font)
        return result

    monkeypatch.setattr(prepare_module, "subset_font", tracked_subset)
    monkeypatch.setattr(prepare_module, "instance_variable", tracked_instance)
    pf = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=900, scale=1.0, workdir=tmp_path, index=0)
    assert order == ["subset_font", "instance_variable"]
    assert seen_glyphs == [[".notdef", "uni0061"]]
    assert in_place == [True]
    with TTFont(pf.path) as out:
        assert "fvar" not in out
        assert out["hmtx"]["uni0061"][0] == 300
        assert set(out.keys()) - {"GlyphOrder"} <= KEEP_TABLES


def test_variable_output_matches_instance_before_subset(tmp_path):
    path = build_font(tmp_path / "var_equiv.ttf", "VarEquiv", "Regular", cps("abcdefghij"), variable=True)
    with TTFont(path) as font:
        FontBuilder(font=font).setupStat([{"tag": "wght", "name": "Weight"}])
        font.save(path)
    (face,) = read_faces(path)
    assigned = cps("acg")

    pf = prepare(MaterialSpec(face), assigned, target_upem=1000, weight=750, scale=1.0, workdir=tmp_path, index=0)
    with TTFont(pf.path) as actual:
        assert set(actual.keys()) - {"GlyphOrder"} <= KEEP_TABLES
        assert "STAT" not in actual and "fvar" not in actual

        # Reference using the old order: instance full font first, then subset.
        with TTFont(path) as ref:
            ref = instantiateVariableFont(ref, {"wght": 750}, inplace=False)
            drop_unused_tables(ref)
            subset_font(ref, assigned)
            ref_path = tmp_path / "ref.ttf"
            ref.save(ref_path)
        with TTFont(ref_path) as expected:
            assert actual.getBestCmap() == expected.getBestCmap()
            assert actual.getGlyphOrder() == expected.getGlyphOrder()
            for gname in actual.getGlyphOrder():
                assert actual["hmtx"][gname] == expected["hmtx"][gname]
                assert actual["glyf"][gname].getCoordinates(actual["glyf"]) == expected["glyf"][gname].getCoordinates(
                    expected["glyf"]
                )


def test_drop_unused_tables_keep_variation_preserves_variation_tables(tmp_path):
    path = build_font(tmp_path / "var_bitmaps.ttf", "VarBitmaps", "Regular", cps("ab"), variable=True)
    with TTFont(path) as font:
        for tag, data in {
            "bloc": struct.pack(">LL", 0x00020000, 1) + b"\0\0",
            "bdat": struct.pack(">L", 0x00020000),
            "morx": b"\0\2\0\0\0\0\0\0",
        }.items():
            table = DefaultTable(tag)
            table.data = data
            font[tag] = table
        font.save(path)

    assert not (VARIATION_TABLES & PREPARE_TABLES)
    (face,) = read_faces(path)
    pf = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=700, scale=1.0, workdir=tmp_path, index=0)
    assert pf.dropped_tables == ["bdat", "bloc", "morx"]
    assert [issue.code for issue in pf.issues] == ["bitmaps_dropped"]
    with TTFont(pf.path) as out:
        assert "fvar" not in out
        assert set(out.keys()) - {"GlyphOrder"} <= KEEP_TABLES


@pytest.mark.parametrize("fail_stage", ["subset_font", "instance_variable"])
def test_variable_broken_gpos_retry_in_either_stage(tmp_path, monkeypatch, fail_stage):
    path = build_font(tmp_path / "var_gpos.ttf", "VarGPOS", "Regular", cps("xyzH"), variable=True)
    with TTFont(path) as font:
        del font["OS/2"]
        addOpenTypeFeaturesFromString(font, "feature kern { pos uni0078 uni0079 -50; } kern;")
        for tag, data in {
            "bloc": struct.pack(">LL", 0x00020000, 1) + b"\0\0",
            "bdat": struct.pack(">L", 0x00020000),
        }.items():
            table = DefaultTable(tag)
            table.data = data
            font[tag] = table
        font.save(path)
    (face,) = read_faces(path)

    refuse_calls = 0
    real_refuse = prepare_module.refuse_lost_mark_positioning

    def tracked_refuse(f, cps_arg, material_index=None) -> None:
        nonlocal refuse_calls
        refuse_calls += 1
        return real_refuse(f, cps_arg, material_index=material_index)

    monkeypatch.setattr(prepare_module, "refuse_lost_mark_positioning", tracked_refuse)

    stage_calls = 0
    if fail_stage == "subset_font":
        real_fn = prepare_module.subset_font

        def failing_subset(font: TTFont, codepoints) -> None:
            nonlocal stage_calls
            stage_calls += 1
            assert "OS/2" in font
            assert "bdat" not in font and "bloc" not in font
            if stage_calls == 1:
                assert "GPOS" in font
                raise ValueError("broken variable GPOS in subset")
            assert "GPOS" not in font
            return real_fn(font, codepoints)

        monkeypatch.setattr(prepare_module, "subset_font", failing_subset)
    else:
        real_fn = prepare_module.instance_variable

        def failing_instance(font: TTFont, weight: int | None) -> TTFont:
            nonlocal stage_calls
            stage_calls += 1
            assert "OS/2" in font
            assert "bdat" not in font and "bloc" not in font
            if stage_calls == 1:
                assert "GPOS" in font
                raise ValueError("broken variable GPOS in instance")
            assert "GPOS" not in font
            return real_fn(font, weight)

        monkeypatch.setattr(prepare_module, "instance_variable", failing_instance)

    pf = prepare(MaterialSpec(face), cps("xy"), target_upem=1000, weight=900, scale=1.0, workdir=tmp_path, index=0)
    assert stage_calls == 2
    assert refuse_calls == 1
    assert [issue.code for issue in pf.issues] == ["os2_synthesized", "bitmaps_dropped"]
    assert any(warning.startswith("GPOS dropped:") for warning in pf.warnings)
    with TTFont(pf.path) as out:
        assert "fvar" not in out and "GPOS" not in out
        assert out["OS/2"].sxHeight == 700 and out["OS/2"].sCapHeight == 700
        assert set(out.getBestCmap()) == cps("xy")


def test_variable_broken_gpos_in_subset_refuses_lost_marks(tmp_path, monkeypatch):
    hebrew = set(range(0x05D0, 0x05EB)) | {0x05B8}
    path = build_font(tmp_path / "hebrew_var.ttf", "Hebrew Var", "Regular", hebrew | {97}, variable=True)
    with TTFont(path) as font:
        addOpenTypeFeaturesFromString(
            font,
            "languagesystem DFLT dflt; languagesystem hebr dflt; feature kern { pos uni05D0 uni05D1 -50; } kern;",
        )
        font.save(path)
    (face,) = read_faces(path)

    def failing_subset(font: TTFont, codepoints) -> None:
        raise ValueError("broken variable GPOS in subset")

    monkeypatch.setattr(prepare_module, "subset_font", failing_subset)
    with pytest.raises(ForgeError) as caught:
        prepare(MaterialSpec(face), hebrew | {97}, target_upem=1000, weight=700, scale=1.0, workdir=tmp_path, index=0)
    assert caught.value.stage == "prepare"
    assert "Hebrew marks need this font's positioning rules" in caught.value.message


def test_variable_mvar_vertical_metrics_preserved_during_instancing(tmp_path):
    from fontTools.ttLib import newTable
    from fontTools.ttLib.tables import otTables
    from fontTools.varLib.builder import buildVarData, buildVarRegionList, buildVarStore

    path = build_font(tmp_path / "var_mvar_vhea.ttf", "VarMvarVhea", "Regular", cps("ab"), variable=True)
    with TTFont(path) as font:
        fb = FontBuilder(font=font)
        fb.setupVerticalHeader(ascent=500, descent=-500)
        fb.setupVerticalMetrics({name: (1000, 100) for name in font.getGlyphOrder()})
        region_list = buildVarRegionList([{"wght": (0.0, 1.0, 1.0)}], ["wght"])
        var_data = buildVarData([0], [[40]], optimize=False)
        var_store = buildVarStore(region_list, [var_data])
        mvar_table = newTable("MVAR")
        mvar = otTables.MVAR()
        mvar.Version = 0x00010000
        mvar.Reserved = 0
        mvar.ValueRecordSize = 8
        mvar.VarStore = var_store
        rec = otTables.MetricsValueRecord()
        rec.ValueTag = "vasc"
        rec.VarIdx = 0
        mvar.ValueRecord = [rec]
        mvar.ValueRecordCount = 1
        mvar_table.table = mvar
        font["MVAR"] = mvar_table
        font.save(path)

    (face,) = read_faces(path)
    pf = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=900, scale=1.0, workdir=tmp_path, index=0)
    with TTFont(pf.path) as out:
        assert "fvar" not in out and "MVAR" not in out and "vhea" not in out and "vmtx" not in out
        assert set(out.getBestCmap()) == cps("a")
        assert set(out.keys()) - {"GlyphOrder"} <= KEEP_TABLES


def test_variable_feature_variations_preserves_diverging_feature_and_prunes_inactive_glyphs(tmp_path):
    from fontTools.varLib.featureVars import addFeatureVariations

    # Build a variable font with two unmapped alternate glyphs:
    # - uni0062: shared by locl and ss01 at default weight (400)
    # - uni0063: substituted by ss01 ONLY at normalized wght >= 0.5 (>= 650) via FeatureVariations
    path = build_font(tmp_path / "var_fv.ttf", "VarFV", "Regular", cps("abc"), variable=True)
    with TTFont(path) as font:
        # Remove uni0062 and uni0063 from cmap so they act as unmapped GSUB alternates.
        for subtable in font["cmap"].tables:
            subtable.cmap.pop(ord("b"), None)
            subtable.cmap.pop(ord("c"), None)
        addOpenTypeFeaturesFromString(
            font,
            """
            languagesystem DFLT dflt;
            lookup shared_locl { sub uni0061 by uni0062; } shared_locl;
            feature locl { lookup shared_locl; } locl;
            feature ss01 { lookup shared_locl; } ss01;
            """,
        )
        addFeatureVariations(font, [([{"wght": (0.5, 1.0)}], {"uni0061": "uni0063"})], featureTag="ss01")
        # Replace ss01's lookup list at weight >= 0.5 with only the new lookup so it no longer shares locl's lookup.
        sub_rec = font["GSUB"].table.FeatureVariations.FeatureVariationRecord[0].FeatureTableSubstitution
        sub_rec.SubstitutionRecord[0].Feature.LookupListIndex = [
            sub_rec.SubstitutionRecord[0].Feature.LookupListIndex[-1]
        ]
        font.save(path)

    (face,) = read_faces(path)
    bold_dir = tmp_path / "bold"
    reg_dir = tmp_path / "reg"
    bold_dir.mkdir()
    reg_dir.mkdir()

    # At weight=800, ss01 diverges from locl to an independent lookup pointing at uni0063:
    # ss01 and uni0063 must survive, while locl and uni0062 must be dropped.
    pf_bold = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=800, scale=1.0, workdir=bold_dir, index=0)
    with TTFont(pf_bold.path) as bold_out:
        tags = {rec.FeatureTag for rec in bold_out["GSUB"].table.FeatureList.FeatureRecord}
        assert "ss01" in tags and "locl" not in tags
        assert "uni0063" in bold_out.getGlyphOrder()
        assert "uni0062" not in bold_out.getGlyphOrder()

    # At weight=400, FeatureVariations for [0.5..1.0] are inactive and ss01 aliases locl:
    # both uni0062 and the inactive-axis glyph uni0063 must be pruned.
    pf_reg = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=400, scale=1.0, workdir=reg_dir, index=0)
    with TTFont(pf_reg.path) as reg_out:
        assert "uni0063" not in reg_out.getGlyphOrder()
        assert "uni0062" not in reg_out.getGlyphOrder()
        assert reg_out.getGlyphOrder() == [".notdef", "uni0061"]


def test_cff_to_glyf_skips_eager_table_compiles(font_dir, monkeypatch):
    from fontTools.ttLib.tables._g_l_y_f import table__g_l_y_f
    from fontTools.ttLib.tables._m_a_x_p import table__m_a_x_p
    from fontTools.ttLib.tables._p_o_s_t import table__p_o_s_t

    def fail_compile(table_name: str):
        def _fail(self, ttFont):
            raise AssertionError(f"{table_name}.compile must not run inside cff_to_glyf")

        return _fail

    monkeypatch.setattr(table__g_l_y_f, "compile", fail_compile("glyf"))
    monkeypatch.setattr(table__m_a_x_p, "compile", fail_compile("maxp"))
    monkeypatch.setattr(table__p_o_s_t, "compile", fail_compile("post"))

    with TTFont(font_dir / "B.otf") as font:
        cff_to_glyf(font)
        assert "glyf" in font and "CFF " not in font
        assert font.sfntVersion == "\x00\x01\x00\x00"
        assert font["post"].formatType == 2.0


def test_cff_to_glyf_updates_non_empty_lsb_and_preserves_empty_glyph_lsb(tmp_path):
    from fontTools.pens.t2CharStringPen import T2CharStringPen

    fb = FontBuilder(1000, isTTF=False)
    fb.setupGlyphOrder([".notdef", "space", "A"])
    fb.setupCharacterMap({0x20: "space", 0x41: "A"})

    charstrings = {}
    empty_pen = T2CharStringPen(500, None)
    charstrings[".notdef"] = empty_pen.getCharString()

    space_pen = T2CharStringPen(250, None)
    charstrings["space"] = space_pen.getCharString()

    a_pen = T2CharStringPen(600, None)
    a_pen.moveTo((75, 0))
    a_pen.lineTo((75, 700))
    a_pen.lineTo((525, 700))
    a_pen.lineTo((525, 0))
    a_pen.closePath()
    charstrings["A"] = a_pen.getCharString()

    fb.setupCFF("TestCFF", {}, charstrings, {})
    fb.setupHorizontalMetrics({".notdef": (500, 0), "space": (250, 42), "A": (600, 10)})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "TestCFF", "styleName": "Regular"})
    fb.setupOS2()
    fb.setupPost()

    otf_path = tmp_path / "empty_and_non_empty.otf"
    fb.save(otf_path)

    with TTFont(otf_path) as font:
        cff_to_glyf(font)
        assert font["glyf"]["A"].numberOfContours > 0
        assert font["glyf"]["A"].xMin == 75
        assert font["hmtx"]["A"] == (600, 75)

        assert font["glyf"]["space"].numberOfContours == 0
        assert not hasattr(font["glyf"]["space"], "xMin")
        assert font["hmtx"]["space"] == (250, 42)


def test_cff_to_glyf_sets_true_maxp_limits_for_saves_without_recalc(font_dir, tmp_path):
    """maxp and head's bbox must describe the converted outlines even if a caller saves with recalcBBoxes=False."""
    no_recalc_path = tmp_path / "no_recalc.ttf"
    recalc_path = tmp_path / "recalc.ttf"
    with TTFont(font_dir / "B.otf") as font:
        expected_glyphs = len(font.getGlyphOrder())
        cff_to_glyf(font)
        maxp = font["maxp"]
        assert maxp.tableVersion == 0x00010000
        assert maxp.numGlyphs == expected_glyphs
        assert maxp.maxPoints > 0 and maxp.maxContours > 0
        font.recalcBBoxes = False
        font.save(no_recalc_path)
        font.recalcBBoxes = True
        font.save(recalc_path)
    with TTFont(no_recalc_path) as saved_no_recalc, TTFont(recalc_path) as saved_recalc:
        assert saved_no_recalc["maxp"].numGlyphs == expected_glyphs
        assert saved_no_recalc.getTableData("maxp") == saved_recalc.getTableData("maxp")
        bbox = ("xMin", "yMin", "xMax", "yMax", "flags")
        assert [getattr(saved_no_recalc["head"], k) for k in bbox] == [getattr(saved_recalc["head"], k) for k in bbox]


@pytest.mark.parametrize(
    ("extra_count", "include_standard", "expected_format"),
    [
        (65278, False, 2.0),
        (65279, False, 3),
        (65278, True, 2.0),
    ],
)
def test_cff_to_glyf_post_format_overflow_threshold(extra_count, include_standard, expected_format):
    from fontTools.ttLib import newTable

    class _EmptyGlyph:
        def draw(self, pen):
            pass

    class _MinimalCFFFont(dict):
        def __init__(self, order: list[str]):
            super().__init__()
            self._order = order
            self.sfntVersion = "OTTO"
            head = newTable("head")
            head.unitsPerEm = 1000
            head.flags = 0
            self["head"] = head
            self["CFF "] = object()
            self["hmtx"] = dict.fromkeys(order, (500, 0))
            self["post"] = newTable("post")
            empty = _EmptyGlyph()
            self._glyph_set = dict.fromkeys(order, empty)

        def getGlyphSet(self):
            return self._glyph_set

        def getGlyphOrder(self):
            return self._order

    order = [f"g{i}" for i in range(extra_count)]
    if include_standard:
        order = [".notdef", "space", "A", *order]
    font = _MinimalCFFFont(order)
    cff_to_glyf(font)
    assert font["post"].formatType == expected_format
    assert font["maxp"].numGlyphs == len(order)
    # The threshold must match where fontTools' own format 2.0 compile overflows.
    font["post"].formatType = 2.0
    if expected_format == 3:
        with pytest.raises(OverflowError):
            font["post"].encode_format_2_0(font)
    else:
        font["post"].encode_format_2_0(font)


def _build_subroutinized_cff(path, codepoints) -> None:
    build_font(path, "SubrCFF", "Regular", codepoints, cff=True)
    with TTFont(path) as font:
        top = font["CFF "].cff.topDictIndex[0]
        priv = top.Private
        subrs = SubrsIndex()
        subrs.append(
            T2CharString(program=[50, 0, "rmoveto", 100, "hlineto", 700, "vlineto", -100, "hlineto", "return"])
        )
        # Unused subroutine that remove_unused_subroutines() would prune.
        subrs.append(T2CharString(program=[10, 0, "rmoveto", 20, "hlineto", 20, "vlineto", -20, "hlineto", "return"]))
        priv.Subrs = subrs
        for gname in font.getGlyphOrder():
            top.CharStrings[gname] = T2CharString(
                program=[200, 0, 700, "hstem", -107, "callsubr", "endchar"],
                private=priv,
                globalSubrs=top.GlobalSubrs,
            )
        font.save(path)


def _build_endchar_cff(path) -> None:
    """Glyphs whose operators continue after endchar, which a Type 2 interpreter must ignore."""
    build_font(path, "EndcharCFF", "Regular", cps("abc"), cff=True)
    with TTFont(path) as font:
        top = font["CFF "].cff.topDictIndex[0]
        priv = top.Private
        subrs = SubrsIndex()
        # The subroutine ends the glyph, so the caller's square after the call must not be drawn.
        subrs.append(
            T2CharString(program=[50, 0, "rmoveto", 100, "hlineto", 700, "vlineto", -100, "hlineto", "endchar"])
        )
        priv.Subrs = subrs
        square = [300, 0, "rmoveto", 50, "hlineto", 50, "vlineto", -50, "hlineto"]
        for gname in font.getGlyphOrder():
            if gname == "uni0061":
                program = [200, -107, "callsubr", *square, "endchar"]
            else:
                program = [200, 50, 0, "rmoveto", 100, "hlineto", 700, "vlineto", -100, "hlineto", "endchar", *square]
            top.CharStrings[gname] = T2CharString(program=program, private=priv, globalSubrs=top.GlobalSubrs)
        font.save(path)


def _build_cid_fdselect_cff(path) -> None:
    build_font(path, "CidCFF", "Regular", cps("abc"), cff=True)
    with TTFont(path) as font:
        cff = font["CFF "].cff
        top = cff.topDictIndex[0]
        order = font.getGlyphOrder()
        top.ROS = ("Adobe", "Identity", 0)
        top.CIDCount = 64  # the charset stores uni0061..uni0063 as CIDs 61..63
        fd_array = FDArrayIndex()
        for idx, (width_x, height) in enumerate(((200, 600), (220, 650), (240, 700))):
            fd = FontDict(strings=cff.strings)
            fd.FontName = f"CidCFF-FD{idx}"
            fd.Private = PrivateDict(strings=cff.strings)
            fd.Private.defaultWidthX = width_x
            fd.Private.nominalWidthX = width_x
            subrs = SubrsIndex()
            subrs.append(
                T2CharString(program=[50, 0, "rmoveto", 100, "hlineto", height, "vlineto", -100, "hlineto", "return"])
            )
            fd.Private.Subrs = subrs
            fd_array.append(fd)
        top.FDArray = fd_array
        if hasattr(top, "Private"):
            del top.Private
        # Map .notdef->FD0, 'a'->FD0, 'b'->FD1 (dropped by subset), 'c'->FD2.
        fd_select = FDSelect(format=3)
        fd_select.gidArray = [0, 0, 1, 2]
        top.FDSelect = fd_select
        top.CharStrings.charStringsAreIndexed = True
        top.CharStrings.fdSelect = fd_select
        top.CharStrings.fdArray = fd_array
        for gid, gname in enumerate(order):
            fd = fd_array[fd_select.gidArray[gid]]
            top.CharStrings[gname] = T2CharString(
                program=[200, -107, "callsubr", "endchar"],
                private=fd.Private,
                globalSubrs=top.GlobalSubrs,
            )
        font.save(path)


def test_cff_prepare_skips_discarded_cff_passes(tmp_path, monkeypatch):
    path = tmp_path / "subr.otf"
    _build_subroutinized_cff(path, cps("abc"))
    (face,) = read_faces(path)

    for name in ("remove_hints", "remove_unused_subroutines"):

        def _fail(*_args, _name=name, **_kwargs):
            raise AssertionError(f"fontTools.cffLib.transforms.{_name} should not be called during prepare()")

        monkeypatch.setattr(cff_transforms, name, _fail)
    # Desubroutinizing stays: it is what stops each glyph at its first endchar (see the subr_endchar parity case).
    desubroutinized = []
    real_desubroutinize = cff_transforms.desubroutinize

    def _desubroutinize(cff):
        desubroutinized.append(cff)
        real_desubroutinize(cff)

    monkeypatch.setattr(cff_transforms, "desubroutinize", _desubroutinize)

    pf = prepare(MaterialSpec(face), cps("ac"), target_upem=1000, weight=None, scale=1.0, workdir=tmp_path, index=0)
    with TTFont(pf.path) as out:
        assert "glyf" in out and "CFF " not in out
        assert set(out.getBestCmap()) == cps("ac")
    assert len(desubroutinized) == 1

    # Verify temporary prune_post_subset override is cleaned up on normal return and on error.
    with TTFont(path) as font:
        subset_font(font, cps("a"))
        assert "prune_post_subset" not in font["CFF "].__dict__

    with TTFont(path) as font:

        def _boom(self, _font):
            raise RuntimeError("subset failure")

        monkeypatch.setattr(Subsetter, "subset", _boom)
        with pytest.raises(RuntimeError, match="subset failure"):
            subset_font(font, cps("a"))
        assert "prune_post_subset" not in font["CFF "].__dict__


@pytest.mark.parametrize("kind", ["standard", "subroutinized", "cid_fdselect", "subr_endchar"])
def test_cff_prepare_matches_baseline_subset_output(tmp_path, kind):
    src = tmp_path / f"{kind}.otf"
    if kind == "standard":
        build_font(src, "StdCFF", "Regular", cps("abc"), cff=True)
    elif kind == "subroutinized":
        _build_subroutinized_cff(src, cps("abc"))
    elif kind == "cid_fdselect":
        _build_cid_fdselect_cff(src)
    else:
        _build_endchar_cff(src)

    (face,) = read_faces(src)
    assigned = cps("ac")

    pf = prepare(MaterialSpec(face), assigned, target_upem=1000, weight=None, scale=1.0, workdir=tmp_path, index=0)

    # Baseline pipeline: hinting=False, desubroutinize=True, full CFF prune_post_subset, then cff_to_glyf.
    ref_path = tmp_path / f"{kind}_ref.ttf"
    with TTFont(src) as ref:
        drop_unused_tables(ref)
        options = subset_options()
        options.hinting = False
        options.desubroutinize = True
        options.layout_features = kept_features(ref)
        subsetter = Subsetter(options)
        subsetter.populate(unicodes=sorted(assigned))
        subsetter.subset(ref)
        normalize_cmap(ref)
        cff_to_glyf(ref)
        strip_tables(ref)
        ref.save(ref_path)

    with TTFont(pf.path) as actual, TTFont(ref_path) as expected:
        assert actual.getGlyphOrder() == expected.getGlyphOrder()
        assert actual.getBestCmap() == expected.getBestCmap()
        assert actual["hmtx"].metrics == expected["hmtx"].metrics
        assert actual.getTableData("glyf") == expected.getTableData("glyf")
        assert actual.getTableData("maxp") == expected.getTableData("maxp")
        assert actual.getTableData("post") == expected.getTableData("post")
        if kind == "subr_endchar":
            # Type 2 ignores everything after endchar, so each glyph keeps only its first rectangle.
            assert {actual["glyf"][g].numberOfContours for g in actual.getGlyphOrder()} == {1}


def test_cff_prepare_still_prunes_gpos_device_tables(tmp_path):
    src = build_font(tmp_path / "dev.otf", "DevCFF", "Regular", cps("ab"), cff=True)
    with TTFont(src) as font:
        addOpenTypeFeaturesFromString(
            font,
            "languagesystem DFLT dflt;\n"
            "feature kern { pos uni0061 <0 0 -10 0 <device NULL> <device NULL> "
            "<device 12 -1, 13 -2> <device NULL>> uni0062 <0 0 0 0>; } kern;\n",
        )
        font.save(src)
    (face,) = read_faces(src)
    pf = prepare(MaterialSpec(face), cps("ab"), target_upem=1000, weight=None, scale=1.0, workdir=tmp_path, index=0)
    with TTFont(pf.path) as out:
        pair = out["GPOS"].table.LookupList.Lookup[0].SubTable[0].PairSet[0].PairValueRecord[0]
        assert pair.Value1.XAdvance == -10
        assert getattr(pair.Value1, "XAdvDevice", None) is None


def test_truetype_hint_stripping_in_prepare_and_final_subset(tmp_path):
    src = build_font(tmp_path / "hinted.ttf", "HintedTTF", "Regular", cps("ab"))
    with TTFont(src) as font:
        for tag in ("fpgm", "prep"):
            table = font[tag] = newTable(tag)
            table.program = Program()
            table.program.fromBytecode(b"\xb0\x00")
        font["cvt "] = newTable("cvt ")
        font["cvt "].values = array.array("h", [16])
        font["glyf"]["uni0061"].program = Program()
        font["glyf"]["uni0061"].program.fromBytecode(b"\xb0\x00\x21")
        font.save(src)

    # 1. prepare() strips hinting tables and glyf instructions.
    (face,) = read_faces(src)
    pf = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=None, scale=1.0, workdir=tmp_path, index=0)
    with TTFont(pf.path) as out:
        assert not (set(out.keys()) & {"fpgm", "prep", "cvt "})
        for gname in out.getGlyphOrder():
            program = getattr(out["glyf"][gname], "program", None)
            assert program is None or program.getBytecode() == b""

    # 2. final_subset() strips hinting tables and glyf instructions.
    with TTFont(src) as font:
        final_subset(font, cps("a"))
        assert not (set(font.keys()) & {"fpgm", "prep", "cvt "})
        for gname in font.getGlyphOrder():
            program = getattr(font["glyf"][gname], "program", None)
            assert program is None or program.getBytecode() == b""


def _build_rich_ttf(path, *, upem: int = 2048, os2_version: int = 4, with_gpos_gdef: bool = True) -> None:
    """Build a TrueType font exercising all KEEP_TABLES scaled by scale_font."""
    from fontTools.pens.ttGlyphPen import TTGlyphPen
    from fontTools.ttLib import newTable
    from fontTools.ttLib.tables._g_l_y_f import Glyph
    from fontTools.ttLib.tables._k_e_r_n import KernTable_format_0

    order = [".notdef", "space", "uni0061", "uni0062", "uni0301", "uni00E1", "uniFB01"]
    fb = FontBuilder(upem, isTTF=True)
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap(
        {
            0x20: "space",
            0x61: "uni0061",
            0x62: "uni0062",
            0x0301: "uni0301",
            0xE1: "uni00E1",
            0xFB01: "uniFB01",
        }
    )

    glyphs = {}
    for name in (".notdef", "uni0061", "uni0062", "uni0301", "uniFB01"):
        pen = TTGlyphPen(None)
        pen.moveTo((50, 0))
        pen.lineTo((250, 0))
        pen.lineTo((250, 700))
        pen.lineTo((50, 700))
        pen.closePath()
        glyphs[name] = pen.glyph()
    glyphs["space"] = Glyph()  # empty glyph

    comp_pen = TTGlyphPen(glyphs)
    comp_pen.addComponent("uni0061", (1, 0, 0, 1, 12, -34))
    comp_pen.addComponent("uni0301", (1, 0, 0, 1, 45, 180))
    glyphs["uni00E1"] = comp_pen.glyph()

    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics(
        {
            ".notdef": (500, 50),
            "space": (300, 0),
            "uni0061": (600, 50),
            "uni0062": (620, 40),
            "uni0301": (0, -20),
            "uni00E1": (600, 62),
            "uniFB01": (900, 50),
        }
    )
    fb.setupHorizontalHeader(ascent=1600, descent=-400, lineGap=120, caretOffset=15)
    fb.setupNameTable({"familyName": "RichTTF", "styleName": "Regular"})
    os2_kwargs = dict(
        version=os2_version,
        sTypoAscender=1600,
        sTypoDescender=-400,
        sTypoLineGap=120,
        usWinAscent=1650,
        usWinDescent=420,
        ySubscriptXSize=1300,
        ySubscriptYSize=1200,
        ySubscriptXOffset=0,
        ySubscriptYOffset=150,
        ySuperscriptXSize=1300,
        ySuperscriptYSize=1200,
        ySuperscriptXOffset=0,
        ySuperscriptYOffset=700,
        yStrikeoutSize=100,
        yStrikeoutPosition=500,
    )
    if os2_version >= 2:
        os2_kwargs["sxHeight"] = 900
        os2_kwargs["sCapHeight"] = 1400
    fb.setupOS2(**os2_kwargs)
    fb.setupPost(underlinePosition=-150, underlineThickness=80)

    kern = newTable("kern")
    kern.version = 0
    sub = KernTable_format_0(apple=False)
    sub.version, sub.coverage, sub.format = 0, 1, 0
    sub.kernTable = {("uni0061", "uni0062"): -75, ("uni0062", "uni0061"): 35}
    kern.kernTables = [sub]
    fb.font["kern"] = kern

    if with_gpos_gdef:
        addOpenTypeFeaturesFromString(
            fb.font,
            """
            languagesystem DFLT dflt;
            table GDEF {
                GlyphClassDef [uni0061 uni0062], [uniFB01], [uni0301], ;
                LigatureCaretByPos uniFB01 450;
            } GDEF;
            feature kern {
                pos uni0061 uni0062 -60;
                pos uni0062 <10 20 30 40>;
            } kern;
            markClass uni0301 <anchor 150 700> @TOP_MARKS;
            feature mark {
                pos base uni0061 <anchor 160 720> mark @TOP_MARKS;
            } mark;
            """,
        )

    fb.save(str(path))


@pytest.mark.parametrize(
    ("src_upem", "target_upem", "scale", "os2_version"),
    [
        (2048, 1000, 1.0, 4),  # downscale
        (1000, 2048, 1.0, 4),  # upscale
        (1000, 1000, 0.75, 4),  # fractional downscale
        (1000, 1000, 1.35, 1),  # fractional upscale + OS/2 v1 (no sxHeight/sCapHeight)
    ],
)
def test_scale_font_matches_scale_upem(tmp_path, src_upem, target_upem, scale, os2_version):
    from fontTools.ttLib.scaleUpem import scale_upem

    font_path = tmp_path / f"rich_{src_upem}_{target_upem}_{scale}_{os2_version}.ttf"
    _build_rich_ttf(font_path, upem=src_upem, os2_version=os2_version, with_gpos_gdef=True)

    # Open freshly from disk so glyf records start lazy/unexpanded.
    with TTFont(font_path) as actual, TTFont(font_path) as expected:
        assert set(actual.keys()) - {"GlyphOrder"} <= KEEP_TABLES
        assert hasattr(actual["glyf"].glyphs["uni0061"], "data")

        scaled = scale_font(actual, target_upem, scale)
        assert scaled is True

        scale_upem(expected, round(target_upem * scale))
        expected["head"].unitsPerEm = target_upem

        for tag, attrs in (
            ("head", ("unitsPerEm", "xMin", "yMin", "xMax", "yMax")),
            (
                "hhea",
                (
                    "ascent",
                    "descent",
                    "lineGap",
                    "advanceWidthMax",
                    "minLeftSideBearing",
                    "minRightSideBearing",
                    "xMaxExtent",
                    "caretOffset",
                ),
            ),
            ("post", ("underlinePosition", "underlineThickness")),
            (
                "OS/2",
                (
                    "xAvgCharWidth",
                    "ySubscriptXSize",
                    "ySubscriptYSize",
                    "ySubscriptXOffset",
                    "ySubscriptYOffset",
                    "ySuperscriptXSize",
                    "ySuperscriptYSize",
                    "ySuperscriptXOffset",
                    "ySuperscriptYOffset",
                    "yStrikeoutSize",
                    "yStrikeoutPosition",
                    "sTypoAscender",
                    "sTypoDescender",
                    "sTypoLineGap",
                    "usWinAscent",
                    "usWinDescent",
                    "sxHeight",
                    "sCapHeight",
                ),
            ),
        ):
            for attr in attrs:
                assert getattr(actual[tag], attr, None) == getattr(expected[tag], attr, None), f"{tag}.{attr}"

        assert actual["hmtx"].metrics == expected["hmtx"].metrics
        assert actual["kern"].kernTables[0].kernTable == expected["kern"].kernTables[0].kernTable

        for name in actual.getGlyphOrder():
            ag, eg = actual["glyf"][name], expected["glyf"][name]
            for attr in ("xMin", "xMax", "yMin", "yMax"):
                assert getattr(ag, attr, None) == getattr(eg, attr, None), f"glyf[{name}].{attr}"
            if eg.isComposite():
                assert [(c.x, c.y) for c in ag.components] == [(c.x, c.y) for c in eg.components]
            elif hasattr(eg, "coordinates"):
                assert ag.coordinates == eg.coordinates

        # Compare GPOS (ValueRecords + Anchors) and GDEF (CaretValues) via compiled bytes.
        assert actual["GPOS"].compile(actual) == expected["GPOS"].compile(expected)
        assert actual["GDEF"].compile(actual) == expected["GDEF"].compile(expected)

        # Whole-file check: catches anything scale_upem scales that the lists above (copied from the
        # implementation) would miss, e.g. after a fontTools upgrade.
        actual.recalcTimestamp = expected.recalcTimestamp = False
        actual.save(tmp_path / "actual.ttf")
        expected.save(tmp_path / "expected.ttf")
    assert (tmp_path / "actual.ttf").read_bytes() == (tmp_path / "expected.ttf").read_bytes()


def test_scale_font_point_matched_composite_component(tmp_path):
    from fontTools.pens.ttGlyphPen import TTGlyphPen
    from fontTools.ttLib.tables._g_l_y_f import GlyphComponent

    font_path = tmp_path / "pt_match.ttf"
    _build_rich_ttf(font_path, upem=2048, with_gpos_gdef=False)
    with TTFont(font_path) as font:
        glyf = font["glyf"]
        # A valid point-matched composite: an XY-positioned base, then a mark whose point 0
        # is attached to point 2 (top right) of the base as already placed in the composite.
        pen = TTGlyphPen(glyf)
        pen.addComponent("uni0061", (1, 0, 0, 1, 12, -34))
        glyph = pen.glyph()
        mark = GlyphComponent()
        mark.glyphName = "uni0301"
        mark.firstPt, mark.secondPt = 2, 0
        mark.flags = 0
        glyph.components.append(mark)
        glyf["uni00E1"] = glyph
        font.save(font_path)

    with TTFont(font_path) as font:
        assert scale_font(font, 1000, 1.0) is True
        mark = font["glyf"]["uni00E1"].components[1]
        assert not hasattr(mark, "x") and not hasattr(mark, "y")  # compile would ignore them; check before save
        font.save(tmp_path / "pt_match_scaled.ttf")

    with TTFont(tmp_path / "pt_match_scaled.ttf") as font:
        glyf = font["glyf"]
        base, mark = glyf["uni00E1"].components
        assert (base.x, base.y) == (6, -17)  # otRound(12 * 1000 / 2048), otRound(-34 * 1000 / 2048)
        assert (mark.firstPt, mark.secondPt) == (2, 0)
        assert not hasattr(mark, "x") and not hasattr(mark, "y")
        coords, _, _ = glyf["uni00E1"].getCoordinates(glyf)
        # Base uni0061 scales to (24, 0)-(122, 342); its offset moves it by (6, -17).
        assert list(coords)[:4] == [(30, -17), (128, -17), (128, 325), (30, 325)]
        assert coords[4] == coords[2]  # the mark still hangs off the base's top-right point


def test_scale_font_fallback_for_non_keep_tables(tmp_path):
    from fontTools.ttLib.scaleUpem import scale_upem

    font_path = tmp_path / "with_vhea.ttf"
    _build_rich_ttf(font_path, upem=2048, with_gpos_gdef=False)
    with TTFont(font_path) as font:
        fb = FontBuilder(font=font)
        fb.setupVerticalHeader(ascent=500, descent=-500)
        fb.setupVerticalMetrics({name: (1000, 100) for name in font.getGlyphOrder()})
        font.save(font_path)

    with TTFont(font_path) as actual, TTFont(font_path) as expected:
        assert not (set(actual.keys()) - {"GlyphOrder"} <= KEEP_TABLES)
        assert scale_font(actual, 1000, 1.0) is True
        scale_upem(expected, 1000)

        assert actual["vhea"].ascent == expected["vhea"].ascent
        assert actual["vhea"].descent == expected["vhea"].descent
        assert actual["vmtx"].metrics == expected["vmtx"].metrics
        assert actual["hmtx"].metrics == expected["hmtx"].metrics


def test_scale_font_avoids_visitor_and_coord_getitem_on_prepared_ttf(tmp_path, monkeypatch):
    from fontTools.misc.visitor import Visitor
    from fontTools.ttLib.tables._g_l_y_f import GlyphCoordinates

    font_path = tmp_path / "prepared_no_gpos.ttf"
    _build_rich_ttf(font_path, upem=2048, with_gpos_gdef=False)

    def fail_visitors_for(cls, thing, *args, **kwargs):
        raise AssertionError(f"Visitor._visitorsFor should not be called (got {type(thing).__name__})")

    def fail_getitem(self, k):
        raise AssertionError("GlyphCoordinates.__getitem__ should not be called")

    monkeypatch.setattr(Visitor, "_visitorsFor", classmethod(fail_visitors_for))
    monkeypatch.setattr(GlyphCoordinates, "__getitem__", fail_getitem)

    with TTFont(font_path) as font:
        assert "GPOS" not in font and "GDEF" not in font
        assert scale_font(font, 1000, 1.0) is True
        assert font["head"].unitsPerEm == 1000
        assert font["hmtx"]["uni0061"] == (293, 24)
        assert list(font["glyf"]["uni0061"].coordinates.array) == [24.0, 0.0, 122.0, 0.0, 122.0, 342.0, 24.0, 342.0]


def test_subset_discards_oversized_unreferenced_custom_names(tmp_path):
    src = build_font(tmp_path / "names.ttf", "Names", "Regular", cps("ab"))
    with TTFont(src) as font:
        for name_id in range(256, 260):
            font["name"].setName(str(name_id) + "x" * 12000, name_id, 3, 1, 0x409)
        subset_font(font, cps("a"))
        assert all(record.nameID < 256 for record in font["name"].names)
        font.save(tmp_path / "part.ttf")


def test_subset_font_and_final_subset_bypass_name_record_visitor(tmp_path, monkeypatch):
    from fontTools.subset import NameRecordVisitor

    src = build_font(tmp_path / "names.ttf", "Names", "Regular", cps("ab"))

    def fail_visit(self, font):
        raise AssertionError("NameRecordVisitor.visit should not be called")

    monkeypatch.setattr(NameRecordVisitor, "visit", fail_visit)

    with TTFont(src) as font:
        subset_font(font, cps("a"))
        assert "prune_post_subset" not in font["name"].__dict__
        assert set(font.getBestCmap() or {}) == cps("a")

    with TTFont(src) as font:
        final_subset(font, cps("a"))
        assert "prune_post_subset" not in font["name"].__dict__
        assert set(font.getBestCmap() or {}) == cps("a")


def test_prepare_reports_weighted_substage_progress(tmp_path):
    cff_path = build_font(tmp_path / "SubstageCFF.otf", "SubstageCFF", "Regular", cps("abc"), cff=True)
    face = read_faces(cff_path)[0]
    ticks: list[float] = []
    prepare(
        MaterialSpec(face),
        cps("ab"),
        target_upem=2048,
        weight=700,
        scale=1.0,
        workdir=tmp_path,
        index=0,
        progress=ticks.append,
    )
    # CFF + embolden + scale + subset + save => 5 sub-stage checkpoints.
    assert len(ticks) == 5
    assert all(0.0 < value <= 1.0 for value in ticks)
    assert ticks == sorted(ticks)
    assert len(set(ticks)) == 5
    assert ticks[-1] == pytest.approx(1.0)
