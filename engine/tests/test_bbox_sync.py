"""Regression, parity, and guard tests for header-only bbox sync and recalcBBoxes=False."""

from __future__ import annotations

import hashlib
import statistics
import time
from datetime import UTC, datetime
from pathlib import Path

import pytest
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont, TTLibError
from fontTools.ttLib.tables._g_l_y_f import (
    SCALED_COMPONENT_OFFSET,
    Glyph,
    GlyphComponent,
)

from fpengine import merge as M
from fpengine.face import read_faces
from fpengine.forge import forge
from fpengine.naming import ForgeStamp
from fpengine.planner import plan
from fpengine.prepare import prepare, repair_bounds_and_maxp, sync_bounds_from_headers
from fpengine.spec import ForgeSpec, MaterialSpec
from fpengine.testing.make_fonts import make_fonts
from tests.fixtures import build_font, cps, glyph_name

FIXED_STAMP = ForgeStamp(datetime(2026, 1, 2, 3, 4, 5, tzinfo=UTC), "deadbeef")


def _rect(pen: TTGlyphPen, x0: int, y0: int, x1: int, y1: int) -> None:
    pen.moveTo((x0, y0))
    pen.lineTo((x1, y0))
    pen.lineTo((x1, y1))
    pen.lineTo((x0, y1))
    pen.closePath()


def _metrics_snapshot(path: Path) -> dict[str, object]:
    with TTFont(str(path)) as f:
        head = f["head"]
        hhea = f["hhea"]
        return {
            "glyf_sha256": hashlib.sha256(f.getTableData("glyf")).hexdigest(),
            "head_bbox": (head.xMin, head.yMin, head.xMax, head.yMax),
            "head_flag_bit1": bool(head.flags & 0x2),
            "hhea_extents": (
                hhea.advanceWidthMax,
                hhea.minLeftSideBearing,
                hhea.minRightSideBearing,
                hhea.xMaxExtent,
            ),
            "num_glyphs": f["maxp"].numGlyphs,
        }


def _maxp_snapshot(path: Path) -> dict[str, int]:
    with TTFont(str(path)) as f:
        maxp = f["maxp"]
        return {
            "numGlyphs": maxp.numGlyphs,
            "maxPoints": maxp.maxPoints,
            "maxContours": maxp.maxContours,
            "maxCompositePoints": maxp.maxCompositePoints,
            "maxCompositeContours": maxp.maxCompositeContours,
            "maxComponentElements": maxp.maxComponentElements,
            "maxComponentDepth": maxp.maxComponentDepth,
        }


def _glyph_bounds_snapshot(path: Path) -> dict[str, tuple[int, int, int, int] | None]:
    with TTFont(str(path)) as f:
        glyf = f["glyf"]
        result: dict[str, tuple[int, int, int, int] | None] = {}
        for name in f.getGlyphOrder():
            g = glyf[name]
            result[name] = None if g.numberOfContours == 0 else (g.xMin, g.yMin, g.xMax, g.yMax)
        return result


def _save_reference_with_recalc(src: Path, dst: Path) -> dict[str, object]:
    with TTFont(str(src)) as ref:
        ref.recalcBBoxes = True
        # Force glyf/head/hhea/maxp tables to load so fontTools recalculates them on save.
        _ = ref["glyf"], ref["head"], ref["hhea"], ref["maxp"]
        ref.save(str(dst))
    return _metrics_snapshot(dst)


def _build_custom_rect_font(
    path: Path,
    family: str,
    rects: dict[str, tuple[int, int, int, int] | None],
    cmap: dict[int, str],
    metrics: dict[str, tuple[int, int]],
    *,
    upem: int = 1000,
) -> Path:
    order = list(rects.keys())
    fb = FontBuilder(upem, isTTF=True)
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap(cmap)
    glyphs = {}
    for name, box in rects.items():
        pen = TTGlyphPen(None)
        if box is not None:
            _rect(pen, *box)
        glyphs[name] = pen.glyph()
    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics(metrics)
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": family, "styleName": "Regular"})
    fb.setupOS2(
        sTypoAscender=800,
        sTypoDescender=-200,
        usWinAscent=800,
        usWinDescent=200,
        usWeightClass=400,
        fsType=0,
    )
    fb.setupPost()
    fb.save(str(path))
    return path


def test_sync_bounds_from_headers_empty_outline_font(tmp_path: Path) -> None:
    empty_path = _build_custom_rect_font(
        tmp_path / "empty.ttf",
        "EmptyFont",
        {".notdef": None, "space": None},
        {0x20: "space"},
        {".notdef": (500, 0), "space": (250, 0)},
    )
    ref_path = tmp_path / "empty_ref.ttf"
    ref_snap = _save_reference_with_recalc(empty_path, ref_path)

    out_path = tmp_path / "empty_fast.ttf"
    with TTFont(str(empty_path)) as font:
        # Dirty head/hhea to prove sync_bounds_from_headers resets them to 0.
        font["head"].xMin = font["head"].yMin = -999
        font["head"].xMax = font["head"].yMax = 999
        font["head"].flags &= ~0x2
        font["hhea"].minLeftSideBearing = -123
        font["hhea"].minRightSideBearing = -456
        font["hhea"].xMaxExtent = 999
        font["hhea"].advanceWidthMax = 0
        font.recalcBBoxes = False
        sync_bounds_from_headers(font)
        font.save(str(out_path))

    fast_snap = _metrics_snapshot(out_path)
    assert fast_snap == ref_snap
    assert fast_snap["head_bbox"] == (0, 0, 0, 0)
    assert fast_snap["head_flag_bit1"] is True
    assert fast_snap["hhea_extents"] == (500, 0, 0, 0)


def test_sync_bounds_from_headers_keeps_raw_glyphs_unexpanded_and_handles_composites(tmp_path: Path) -> None:
    comp_path = build_font(
        tmp_path / "comp.ttf",
        "CompFont",
        "Regular",
        cps("ab"),
        composites={ord("c"): ord("a")},
    )
    ref_snap = _save_reference_with_recalc(comp_path, tmp_path / "comp_ref.ttf")

    out_path = tmp_path / "comp_fast.ttf"
    with TTFont(str(comp_path)) as font:
        glyf = font["glyf"]
        # Expand only the composite glyph: when xMax is present, neither simple glyph is expanded.
        comp_glyph = glyf[glyph_name(ord("c"))]
        assert hasattr(glyf.glyphs[glyph_name(ord("a"))], "data")
        assert hasattr(glyf.glyphs[glyph_name(ord("b"))], "data")

        font.recalcBBoxes = False
        sync_bounds_from_headers(font)
        assert hasattr(glyf.glyphs[glyph_name(ord("a"))], "data")
        assert hasattr(glyf.glyphs[glyph_name(ord("b"))], "data")

        # Drop cached xMax on the composite to exercise the recalcBounds fallback; unrelated 'b' stays unexpanded.
        del comp_glyph.xMax
        sync_bounds_from_headers(font)
        assert hasattr(comp_glyph, "xMax")
        assert hasattr(glyf.glyphs[glyph_name(ord("b"))], "data")
        font.save(str(out_path))

    assert _metrics_snapshot(out_path) == ref_snap


def test_sync_bounds_from_headers_all_xmin_is_lsb_flag(tmp_path: Path) -> None:
    mismatch_path = _build_custom_rect_font(
        tmp_path / "mismatch.ttf",
        "MismatchLsb",
        {".notdef": (50, 0, 150, 700), "uni0061": (60, 0, 160, 700)},
        {0x61: "uni0061"},
        {".notdef": (200, 50), "uni0061": (200, 40)},  # lsb=40 != xMin=60
    )
    ref_snap = _save_reference_with_recalc(mismatch_path, tmp_path / "mismatch_ref.ttf")
    assert ref_snap["head_flag_bit1"] is False

    out_path = tmp_path / "mismatch_fast.ttf"
    with TTFont(str(mismatch_path)) as font:
        font["head"].flags |= 0x2
        font.recalcBBoxes = False
        sync_bounds_from_headers(font)
        font.save(str(out_path))

    assert _metrics_snapshot(out_path) == ref_snap


@pytest.mark.parametrize("secondary_gid_zero", [".notdef", "missing"])
def test_final_subset_dropped_oversized_notdef_syncs_bounds(tmp_path: Path, secondary_gid_zero: str) -> None:
    primary_path = _build_custom_rect_font(
        tmp_path / "primary.ttf",
        "Primary",
        {".notdef": (50, 0, 150, 700), "uni0061": (50, 0, 150, 700)},
        {ord("a"): "uni0061"},
        {".notdef": (200, 50), "uni0061": (200, 50)},
    )
    secondary_path = _build_custom_rect_font(
        tmp_path / "secondary.ttf",
        "Secondary",
        {
            secondary_gid_zero: (-400, -300, 1800, 1600),
            "uni6F22": (60, -20, 220, 760),
        },
        {ord("漢"): "uni6F22"},
        {secondary_gid_zero: (2000, -400), "uni6F22": (300, 60)},
    )

    p_face = read_faces(primary_path)[0]
    s_face = read_faces(secondary_path)[0]
    spec = ForgeSpec(
        materials=[MaterialSpec(p_face), MaterialSpec(s_face)],
        family_name="DroppedNotdef",
        style_name="Regular",
    )
    out = tmp_path / "forged.ttf"
    forge(spec, out, stamp=FIXED_STAMP)

    fast_snap = _metrics_snapshot(out)
    ref_snap = _save_reference_with_recalc(out, tmp_path / "forged_ref.ttf")
    assert fast_snap == ref_snap
    # Confirm oversized secondary .notdef did not leak into head or hhea.
    assert fast_snap["head_bbox"] == (50, -20, 220, 760)
    assert fast_snap["hhea_extents"] == (300, 50, 50, 220)


def test_prepare_unmodified_ttf_drops_widest_glyph_with_recalc_disabled(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    src_path = _build_custom_rect_font(
        tmp_path / "wide.ttf",
        "WideFont",
        {
            ".notdef": (50, 0, 150, 700),
            "uni0061": (50, 0, 150, 700),
            "uni0062": (-250, -150, 1400, 1200),  # widest/tallest glyph, will be dropped by subsetting
        },
        {ord("a"): "uni0061", ord("b"): "uni0062"},
        {".notdef": (200, 50), "uni0061": (200, 50), "uni0062": (1600, -250)},
    )
    (face,) = read_faces(src_path)

    observed_recalc: list[bool] = []
    orig_save = TTFont.save

    def spy_save(self: TTFont, *args, **kwargs):
        observed_recalc.append(self.recalcBBoxes)
        return orig_save(self, *args, **kwargs)

    monkeypatch.setattr(TTFont, "save", spy_save)
    pf = prepare(MaterialSpec(face), cps("a"), target_upem=1000, weight=None, scale=1.0, workdir=tmp_path, index=0)

    assert observed_recalc == [False]
    fast_snap = _metrics_snapshot(Path(pf.path))
    ref_snap = _save_reference_with_recalc(Path(pf.path), tmp_path / "prepared_ref.ttf")
    assert fast_snap == ref_snap
    assert fast_snap["head_bbox"] == (50, 0, 150, 700)
    assert fast_snap["hhea_extents"] == (200, 50, 50, 150)


def test_prepare_recalc_flag_by_outline_modification(
    font_dir: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    observed: list[bool] = []
    orig_save = TTFont.save

    def spy_save(self: TTFont, *args, **kwargs):
        observed.append(self.recalcBBoxes)
        return orig_save(self, *args, **kwargs)

    monkeypatch.setattr(TTFont, "save", spy_save)

    def run_case(filename: str, codepoints: set[int], **kw) -> bool:
        observed.clear()
        (face,) = read_faces(font_dir / filename)
        kw.setdefault("target_upem", 1000)
        kw.setdefault("weight", None)
        kw.setdefault("scale", 1.0)
        prepare(MaterialSpec(face), codepoints, workdir=tmp_path, index=0, **kw)
        assert len(observed) == 1
        return observed[0]

    assert run_case("A.ttf", cps("ab")) is False  # unmodified TrueType
    assert run_case("B.otf", cps("a漢")) is True  # CFF -> glyf
    assert run_case("V.ttf", cps("a"), weight=900) is True  # variable instancing
    assert run_case("A.ttf", cps("a"), weight=700) is True  # synthetic bold
    assert run_case("A.ttf", cps("a"), scale=0.8) is True  # scaled
    assert run_case("C.ttf", cps("a"), target_upem=1000) is True  # upem normalised (2048 -> 1000)
    assert run_case("C.ttf", cps("a"), target_upem=2048) is False  # unmodified 2048-upem TrueType


def test_forge_repairs_stale_glyph_headers_after_final_subset(tmp_path: Path) -> None:
    # Like Hoefler Text's U+0123, the stored composite box stops short of its outline.
    source = build_font(tmp_path / "source.ttf", "Bounds", "Regular", cps("ab"), composites={ord("c"): ord("a")})
    stale = tmp_path / "stale.ttf"
    with TTFont(source, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        glyf[glyph_name(ord("c"))].yMax = 123
        glyf[glyph_name(ord("b"))].xMin = 100
        font["maxp"].maxPoints = 500
        font.save(stale)
    with TTFont(stale) as font:
        assert font["glyf"][glyph_name(ord("c"))].yMax == 123

    out = tmp_path / "forged.ttf"
    forge(ForgeSpec(materials=[MaterialSpec(read_faces(stale)[0])]), out, stamp=FIXED_STAMP)
    with TTFont(out) as font:
        glyf = font["glyf"]
        for cp in cps("bc"):
            glyph = glyf[font.getBestCmap()[cp]]
            assert (glyph.xMin, glyph.yMin, glyph.xMax, glyph.yMax) == glyph.getCoordinates(glyf)[0].calcIntBounds()
        assert font["maxp"].maxPoints == 4
    assert _metrics_snapshot(out) == _save_reference_with_recalc(out, tmp_path / "ref.ttf")


@pytest.mark.parametrize(
    "case",
    ["regular", "synthetic_bold", "mixed_scales", "cff_to_glyf", "variable"],
)
def test_parity_across_transform_paths(font_dir: Path, tmp_path: Path, case: str) -> None:
    a = read_faces(font_dir / "A.ttf")[0]
    b = read_faces(font_dir / "B.otf")[0]
    c = read_faces(font_dir / "C.ttf")[0]
    v = read_faces(font_dir / "V.ttf")[0]

    if case == "regular":
        spec = ForgeSpec(materials=[MaterialSpec(a), MaterialSpec(c)], family_name="ParityReg")
    elif case == "synthetic_bold":
        spec = ForgeSpec(
            materials=[MaterialSpec(a, weight=700), MaterialSpec(b)],
            script_rules={"han": 1},
            family_name="ParityBold",
            style_name="Bold",
        )
    elif case == "mixed_scales":
        spec = ForgeSpec(
            materials=[MaterialSpec(a), MaterialSpec(b, scale=1.2), MaterialSpec(c, scale=0.8)],
            script_rules={"han": 1},
            family_name="ParityScale",
        )
    elif case == "cff_to_glyf":
        spec = ForgeSpec(materials=[MaterialSpec(b)], family_name="ParityCff")
    else:
        spec = ForgeSpec(materials=[MaterialSpec(v, weight=900)], family_name="ParityVar")

    out = tmp_path / f"{case}.ttf"
    forge(spec, out, stamp=FIXED_STAMP)

    fast_snap = _metrics_snapshot(out)
    ref_snap = _save_reference_with_recalc(out, tmp_path / f"{case}_ref.ttf")
    assert fast_snap == ref_snap


def test_sync_bounds_from_headers_5699_glyph_fixture_speed_and_accuracy(tmp_path: Path) -> None:
    fdir = tmp_path / "fixtures"
    make_fonts(fdir)
    sans = read_faces(fdir / "FixtureSans-Regular.ttf")[0]
    cjk = read_faces(fdir / "FixtureCJK-Regular.otf")[0]
    hangul = read_faces(fdir / "FixtureHangul-Regular.ttf")[0]
    spec = ForgeSpec(materials=[MaterialSpec(sans), MaterialSpec(cjk), MaterialSpec(hangul)])

    p = plan(spec)
    workdir = tmp_path / "work"
    workdir.mkdir()
    prepared = [
        prepare(m, p.assignments[i], sans.upem, spec.resolved_weight(i), spec.resolved_scale(i), workdir, i)
        for i, m in enumerate(spec.materials)
    ]
    merged = M.merge_fonts([pf.path for pf in prepared])
    try:
        # Isolate the intermediate header-only path from production's final outline pass.
        merged.recalcBBoxes = False
        M.final_subset(merged, set(p.source))
        raw_before = sum(1 for g in merged["glyf"].glyphs.values() if hasattr(g, "data"))
        assert raw_before > 5000
        t0 = time.perf_counter()
        sync_bounds_from_headers(merged)
        elapsed_ms = (time.perf_counter() - t0) * 1000
        raw_after = sum(1 for g in merged["glyf"].glyphs.values() if hasattr(g, "data"))
        assert raw_after == raw_before
        assert elapsed_ms < 500.0, f"sync_bounds_from_headers took {elapsed_ms:.2f} ms"

        fast_out = tmp_path / "merged_fast.ttf"
        merged.save(str(fast_out))
    finally:
        merged.close()

    fast_snap = _metrics_snapshot(fast_out)
    ref_snap = _save_reference_with_recalc(fast_out, tmp_path / "merged_ref.ttf")
    assert fast_snap["num_glyphs"] == 5699
    assert fast_snap == ref_snap


def test_finish_drops_duplicate_notdefs_from_tables_and_gdef(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    primary_path = _build_custom_rect_font(
        tmp_path / "primary_gdef.ttf",
        "PrimaryGdef",
        {".notdef": (50, 0, 150, 700), "uni0061": (50, 0, 150, 700)},
        {ord("a"): "uni0061"},
        {".notdef": (200, 50), "uni0061": (200, 50)},
    )
    secondary_path = _build_custom_rect_font(
        tmp_path / "secondary_gdef.ttf",
        "SecondaryGdef",
        {".notdef": (-400, -300, 1800, 1600), "uni6F22": (60, -20, 220, 760)},
        {ord("漢"): "uni6F22"},
        {".notdef": (2000, -400), "uni6F22": (300, 60)},
    )
    with TTFont(str(secondary_path)) as sec:
        addOpenTypeFeaturesFromString(sec, "table GDEF { GlyphClassDef [.notdef uni6F22], [], [], []; } GDEF;")
        sec.save(str(secondary_path))

    p_face = read_faces(primary_path)[0]
    s_face = read_faces(secondary_path)[0]
    spec = ForgeSpec(materials=[MaterialSpec(p_face), MaterialSpec(s_face)], family_name="PrunedNotdef")
    p = plan(spec)
    workdir = tmp_path / "work"
    workdir.mkdir()
    prepared = [prepare(m, p.assignments[i], p_face.upem, None, 1.0, workdir, i) for i, m in enumerate(spec.materials)]

    merged = M.merge_fonts([pf.path for pf in prepared])
    base_font = TTFont(prepared[0].path)
    out = tmp_path / "finished.ttf"
    try:
        assert ".notdef.1" in merged.getGlyphOrder()
        assert ".notdef.1" in merged["glyf"].glyphs
        assert ".notdef.1" in merged["hmtx"].metrics
        assert ".notdef.1" in merged["GDEF"].table.GlyphClassDef.classDefs

        def fail_final_subset(*_args, **_kwargs):
            raise AssertionError("final_subset should not be called when cmap matches codepoints")

        monkeypatch.setattr(M, "final_subset", fail_final_subset)
        merged.recalcBBoxes = False
        M.finish(
            merged,
            spec,
            base_font,
            set(p.source),
            400,
            stamp=FIXED_STAMP,
            fs_type=0,
            licence_description=None,
        )
        assert ".notdef.1" not in merged.getGlyphOrder()
        assert ".notdef.1" not in merged["glyf"].glyphs
        assert ".notdef.1" not in merged["hmtx"].metrics
        assert ".notdef.1" not in merged["GDEF"].table.GlyphClassDef.classDefs
        assert merged["maxp"].numGlyphs == len(merged.getGlyphOrder())

        sync_bounds_from_headers(merged)
        merged.save(str(out))
    finally:
        base_font.close()
        merged.close()

    snap = _metrics_snapshot(out)
    assert snap["head_bbox"] == (50, -20, 220, 760)
    assert snap["hhea_extents"] == (300, 50, 50, 220)
    assert snap == _save_reference_with_recalc(out, tmp_path / "finished_ref.ttf")


def test_drop_duplicate_notdefs_preserves_referenced_notdefs(tmp_path: Path) -> None:
    from fontTools.ttLib.tables._c_m_a_p import CmapSubtable

    font_path = tmp_path / "ref_notdefs.ttf"
    fb = FontBuilder(1000, isTTF=True)
    order = [".notdef", "uni0061", "uni0062", ".notdef.1", ".notdef.2", ".notdef.3", ".notdef.4"]
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap({ord("a"): "uni0061", ord("b"): "uni0062", ord("c"): ".notdef.1"})

    glyph_set = dict.fromkeys(order)
    glyphs = {}
    for gname in order:
        pen = TTGlyphPen(glyph_set)
        if gname == "uni0062":
            pen.addComponent(".notdef.4", (1, 0, 0, 1, 0, 0))
        else:
            _rect(pen, 50, 0, 150, 700)
        glyphs[gname] = pen.glyph()

    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics({g: (200, 50) for g in order})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "RefNotdef", "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost()
    fb.save(str(font_path))

    with TTFont(str(font_path)) as font:
        uvs = CmapSubtable.newSubtable(14)
        uvs.platformID, uvs.platEncID, uvs.language = 0, 5, 0
        uvs.cmap = {}
        uvs.uvsDict = {0xFE00: [(ord("a"), ".notdef.3")]}
        font["cmap"].tables.append(uvs)

        M.drop_duplicate_notdefs(font)

        surviving = font.getGlyphOrder()
        assert ".notdef" in surviving
        assert ".notdef.1" in surviving  # referenced by regular cmap
        assert ".notdef.2" not in surviving  # unreferenced duplicate dropped
        assert ".notdef.3" in surviving  # referenced by format 14 UVS cmap
        assert ".notdef.4" in surviving  # referenced by composite glyph uni0062
        assert font["maxp"].numGlyphs == len(surviving)
        font.save(str(tmp_path / "ref_notdefs_out.ttf"))


@pytest.mark.parametrize("prune", [M.drop_duplicate_notdefs, lambda font: M.prune_duplicate_notdefs(font, cps("a"))])
def test_pruning_keeps_substitution_outputs_and_removes_orphan_outlines(tmp_path: Path, prune) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    order = [".notdef", "uni0061", ".notdef.alt", "missing", "orphan"]
    path = _build_custom_rect_font(
        tmp_path / "reachable.ttf",
        "Reachable",
        dict.fromkeys(order, (50, 0, 150, 700)),
        {ord("a"): "uni0061"},
        {g: (5000 if g == "orphan" else 200, 50) for g in order},
    )
    with TTFont(path) as font:
        addOpenTypeFeaturesFromString(font, "feature liga { sub uni0061 by .notdef.alt; } liga;")
        prune(font)
        assert font.getGlyphOrder() == order[:3]
        assert font["GSUB"].table.LookupList.Lookup[0].SubTable[0].mapping == {"uni0061": ".notdef.alt"}
    with TTFont(path) as font:
        prune(font)
        assert font.getGlyphOrder() == order[:2]
        assert set(font["hmtx"].metrics) == set(order[:2])
        sync_bounds_from_headers(font)
        assert font["hhea"].advanceWidthMax == 200


def test_pruning_drops_empty_gdef_class_after_removing_missing_glyph(tmp_path: Path) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    order = [".notdef", "acutecomb", ".notdef.1"]
    src = _build_custom_rect_font(
        tmp_path / "mark.ttf",
        "Mark",
        dict.fromkeys(order, (50, 0, 150, 700)),
        {0x301: "acutecomb"},
        dict.fromkeys(order, (200, 50)),
    )
    with TTFont(src) as font:
        addOpenTypeFeaturesFromString(font, "table GDEF { GlyphClassDef [.notdef.1], [], [], []; } GDEF;")
        assert "GDEF" in font
        M.drop_duplicate_notdefs(font)
        assert "GDEF" not in font
        assert font.getGlyphOrder() == order[:2]


def test_finish_falls_back_to_final_subset_on_narrower_codepoints(tmp_path: Path) -> None:
    src = build_font(tmp_path / "narrow.ttf", "Narrow", "Regular", cps("ab"))
    (face,) = read_faces(src)
    spec = ForgeSpec(materials=[MaterialSpec(face)], family_name="NarrowOut")
    with TTFont(str(src)) as font, TTFont(str(src)) as base_font:
        M.finish(
            font,
            spec,
            base_font,
            iter(cps("a")),
            400,
            stamp=FIXED_STAMP,
            fs_type=0,
            licence_description=None,
        )
        assert set(font.getBestCmap() or {}) == cps("a")
        assert glyph_name(ord("b")) not in font.getGlyphOrder()


def test_merge_and_final_forge_save_keep_recalc_disabled(
    font_dir: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    a = read_faces(font_dir / "A.ttf")[0]
    c = read_faces(font_dir / "C.ttf")[0]
    spec = ForgeSpec(materials=[MaterialSpec(a), MaterialSpec(c)], family_name="NoRecalcFinal")

    observed: list[tuple[str, bool]] = []
    orig_save = TTFont.save

    def spy_save(self: TTFont, file, *args, **kwargs):
        observed.append((str(file), self.recalcBBoxes))
        return orig_save(self, file, *args, **kwargs)

    monkeypatch.setattr(TTFont, "save", spy_save)
    out = tmp_path / "forged.ttf"
    forge(spec, out, stamp=FIXED_STAMP)

    final_saves = [flag for path, flag in observed if Path(path) == out]
    assert final_saves == [False]
    assert _metrics_snapshot(out) == _save_reference_with_recalc(out, tmp_path / "ref.ttf")
    assert _maxp_snapshot(out) == _maxp_snapshot(tmp_path / "ref.ttf")


def test_repair_bounds_and_maxp_keeps_raw_glyphs_unexpanded_and_fixes_stale_maxp(tmp_path: Path) -> None:
    source = build_font(
        tmp_path / "source.ttf",
        "RawRepair",
        "Regular",
        cps("ab"),
        composites={ord("c"): ord("a")},
    )
    stale = tmp_path / "stale.ttf"
    with TTFont(source, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        # Corrupt both simple and composite headers and all maxp limits.
        glyf[glyph_name(ord("a"))].xMin = -321
        glyf[glyph_name(ord("b"))].yMax = 999
        glyf[glyph_name(ord("c"))].yMax = 123
        maxp = font["maxp"]
        maxp.maxPoints = 999
        maxp.maxContours = 99
        maxp.maxCompositePoints = 888
        maxp.maxCompositeContours = 88
        maxp.maxComponentElements = 77
        maxp.maxComponentDepth = 7
        font.save(stale)

    out = tmp_path / "repaired.ttf"
    with TTFont(stale, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        raw_before = {name for name, g in glyf.glyphs.items() if hasattr(g, "data")}
        assert raw_before == set(font.getGlyphOrder())

        repair_bounds_and_maxp(font)

        raw_after = {name for name, g in glyf.glyphs.items() if hasattr(g, "data")}
        assert raw_after == raw_before
        font.save(out)

    ref = tmp_path / "ref.ttf"
    ref_snap = _save_reference_with_recalc(stale, ref)
    assert _metrics_snapshot(out) == ref_snap
    assert _maxp_snapshot(out) == _maxp_snapshot(ref)
    assert _glyph_bounds_snapshot(out) == _glyph_bounds_snapshot(ref)


def _make_composite(components: list[GlyphComponent]) -> Glyph:
    glyph = Glyph()
    glyph.numberOfContours = -1
    glyph.components = components
    return glyph


def _component(
    name: str,
    *,
    x: int | None = None,
    y: int | None = None,
    first_pt: int | None = None,
    second_pt: int | None = None,
    transform: tuple[tuple[float, float], tuple[float, float]] | None = None,
    flags: int = 0,
) -> GlyphComponent:
    comp = GlyphComponent()
    comp.glyphName = name
    comp.flags = flags
    if first_pt is not None and second_pt is not None:
        comp.firstPt = first_pt
        comp.secondPt = second_pt
    else:
        comp.x = 0 if x is None else x
        comp.y = 0 if y is None else y
    if transform is not None:
        comp.transform = transform
    return comp


def test_repair_bounds_and_maxp_transformed_point_matched_nested_and_empty_composites(tmp_path: Path) -> None:
    order = [
        ".notdef",
        "space",
        "base",
        "mark",
        "comp_scale",
        "comp_2x2_apple",
        "comp_anchor",
        "comp_nested",
        "comp_empty",
    ]
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap(
        {
            0x20: "space",
            0x61: "base",
            0x62: "mark",
            0x63: "comp_scale",
            0x64: "comp_2x2_apple",
            0x65: "comp_anchor",
            0x66: "comp_nested",
            0x67: "comp_empty",
        }
    )

    glyphs: dict[str, Glyph] = {}
    for name, box in [
        (".notdef", (50, 0, 150, 700)),
        ("space", None),
        ("base", (40, -10, 260, 620)),
        ("mark", (10, 500, 90, 610)),
    ]:
        pen = TTGlyphPen(None)
        if box is not None:
            _rect(pen, *box)
        glyphs[name] = pen.glyph()

    # 1. Scaled/sheared 2x2 composite (MS unscaled offset default).
    glyphs["comp_scale"] = _make_composite(
        [
            _component("base", x=25, y=-15, transform=((0.75, 0.25), (-0.125, 0.875))),
            _component("mark", x=120, y=40),
        ]
    )
    # 2. 2x2 composite with SCALED_COMPONENT_OFFSET (Apple offset scaling).
    glyphs["comp_2x2_apple"] = _make_composite(
        [
            _component(
                "base",
                x=60,
                y=30,
                transform=((0.5, 0.25), (0.0, 1.25)),
                flags=SCALED_COMPONENT_OFFSET,
            )
        ]
    )
    # 3. Point-matched composite (firstPt / secondPt) with transform on the attached component.
    glyphs["comp_anchor"] = _make_composite(
        [
            _component("base", x=10, y=5),
            _component("mark", first_pt=2, second_pt=0, transform=((1.0, 0.0), (0.0, 0.5))),
        ]
    )
    # 4. Nested composite (depth 2) containing an integer-translated transformed composite.
    glyphs["comp_nested"] = _make_composite(
        [
            _component("comp_scale", x=30, y=-20),
            _component("space", x=500, y=500),
        ]
    )
    # 5. Composite whose components are all empty.
    glyphs["comp_empty"] = _make_composite([_component("space", x=100, y=200)])

    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics({name: (500, 40) for name in order})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "CompCases", "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost()

    src = tmp_path / "comp_cases.ttf"
    fb.save(str(src))

    # Corrupt every composite header and maxp limit on disk so repair_bounds_and_maxp must fix them from raw data.
    stale = tmp_path / "comp_cases_stale.ttf"
    with TTFont(src, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        for name in ("comp_scale", "comp_2x2_apple", "comp_anchor", "comp_nested", "comp_empty"):
            glyf[name].xMin = -111
            glyf[name].yMax = 777
        font["maxp"].maxCompositePoints = 0
        font["maxp"].maxCompositeContours = 0
        font["maxp"].maxComponentElements = 0
        font["maxp"].maxComponentDepth = 0
        font.save(stale)

    out = tmp_path / "comp_cases_repaired.ttf"
    with TTFont(stale, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        repair_bounds_and_maxp(font)
        # Raw simple component glyphs must remain unexpanded even after transformed/anchor composite decoding.
        assert hasattr(glyf.glyphs["base"], "data")
        assert hasattr(glyf.glyphs["mark"], "data")
        assert hasattr(glyf.glyphs["comp_scale"], "data")
        assert hasattr(glyf.glyphs["comp_anchor"], "data")
        font.save(out)

    ref = tmp_path / "comp_cases_ref.ttf"
    ref_snap = _save_reference_with_recalc(stale, ref)
    assert _metrics_snapshot(out) == ref_snap
    assert _maxp_snapshot(out) == _maxp_snapshot(ref)
    assert _glyph_bounds_snapshot(out) == _glyph_bounds_snapshot(ref)
    assert _glyph_bounds_snapshot(out)["comp_empty"] == (0, 0, 0, 0)
    assert _maxp_snapshot(out)["maxComponentDepth"] == 2


def test_repair_normalizes_nonempty_zero_contour_record(tmp_path: Path) -> None:
    import struct

    src = build_font(tmp_path / "empty-record.ttf", "Empty", "Regular", cps("ab"))
    name = glyph_name(ord("b"))
    with TTFont(src, recalcBBoxes=False) as font:
        glyph = font["glyf"].glyphs[name]
        glyph.data = struct.pack(">hhhhhH", 0, 400, 500, -100, -200, 0)
        repair_bounds_and_maxp(font)
        assert glyph.data == b""
        font.save(tmp_path / "empty-normalized.ttf")
    with TTFont(tmp_path / "empty-normalized.ttf") as saved:
        assert saved["glyf"][name].numberOfContours == 0


@pytest.mark.parametrize(
    ("flags", "short", "dx", "dy"),
    [
        (0x3F, True, (10, 20, 30, 40), (7, 18, 29, 40)),
        (0x0F, True, (9, 19, 29, 39), (11, 21, 31, 41)),
        (0x09, False, (300, 800, -1500, 500), (-400, -700, 1800, -450)),
    ],
)
def test_repair_repeated_deltas_match_recalculation(tmp_path: Path, flags, short, dx, dy) -> None:
    import struct

    src = build_font(tmp_path / "runs.ttf", "Runs", "Regular", cps("ab"))
    stale = tmp_path / "stale.ttf"
    repaired = tmp_path / "repaired.ttf"
    reference = tmp_path / "reference.ttf"
    with TTFont(src, recalcBBoxes=False) as font:
        # Four on-curve points and one repeated flag. Signed runs reach both extrema before the last point.
        header = struct.pack(">hhhhhHHBB", 1, 0, 0, 0, 0, 3, 0, flags, 3)
        font["glyf"].glyphs[glyph_name(ord("a"))].data = header + struct.pack(">8B" if short else ">8h", *dx, *dy)
        font.save(stale)
    with TTFont(stale, recalcBBoxes=False) as font:
        repair_bounds_and_maxp(font)
        font.save(repaired)
    _save_reference_with_recalc(stale, reference)
    assert _glyph_bounds_snapshot(repaired) == _glyph_bounds_snapshot(reference)
    assert _metrics_snapshot(repaired) == _metrics_snapshot(reference)


def test_repair_rejects_truncated_repeated_deltas(tmp_path: Path) -> None:
    import struct

    source = build_font(tmp_path / "truncated.ttf", "Truncated", "Regular", cps("a"))
    with TTFont(source, recalcBBoxes=False) as font:
        glyph = font["glyf"].glyphs[glyph_name(ord("a"))]
        # Four points, repeated short positive y deltas. Only two of the four bytes are present.
        glyph.data = struct.pack(">hhhhhHH", 1, 0, 0, 0, 4, 3, 0) + bytes([0x3D, 3, 1, 1])
        with pytest.raises(TTLibError, match="truncated glyph coordinate"):
            repair_bounds_and_maxp(font)


def test_repair_scopes_temporary_coordinates_to_one_outline(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from fpengine import prepare as preparation

    source = build_font(
        tmp_path / "shared.ttf", "Shared", "Regular", cps("a"), composites={i: 97 for i in range(98, 198)}
    )
    original = preparation._temporary_glyph_coordinates
    roots = []

    def observe(name, glyf, components, cache, visiting):
        if not visiting:
            roots.append(name)
            assert not cache
        return original(name, glyf, components, cache, visiting)

    monkeypatch.setattr(preparation, "_temporary_glyph_coordinates", observe)
    with TTFont(source, recalcBBoxes=False) as font:
        for cp in range(98, 198):
            font["glyf"][glyph_name(cp)].components[0].transform = ((0.5, 0), (0, 0.5))
        repair_bounds_and_maxp(font)
        assert len(roots) == 100


def test_repair_bounds_and_maxp_guards_recursive_component_cycle(tmp_path: Path) -> None:
    source = build_font(
        tmp_path / "cycle.ttf",
        "CycleFont",
        "Regular",
        cps("a"),
        composites={ord("b"): ord("a")},
    )
    with TTFont(source, recalcBBoxes=False) as font:
        glyf = font["glyf"]
        b_name = glyph_name(ord("b"))
        b_glyph = glyf[b_name]
        b_glyph.components[0].glyphName = b_name
        with pytest.raises(TTLibError, match="recursive component reference"):
            repair_bounds_and_maxp(font)


def test_repair_bounds_and_maxp_5699_glyph_fixture_final_save_speedup_and_parity(tmp_path: Path) -> None:
    fdir = tmp_path / "fixtures"
    make_fonts(fdir)
    sans = read_faces(fdir / "FixtureSans-Regular.ttf")[0]
    cjk = read_faces(fdir / "FixtureCJK-Regular.otf")[0]
    hangul = read_faces(fdir / "FixtureHangul-Regular.ttf")[0]
    spec = ForgeSpec(materials=[MaterialSpec(sans), MaterialSpec(cjk), MaterialSpec(hangul)])

    p = plan(spec)
    workdir = tmp_path / "work"
    workdir.mkdir()
    prepared = [
        prepare(m, p.assignments[i], sans.upem, spec.resolved_weight(i), spec.resolved_scale(i), workdir, i)
        for i, m in enumerate(spec.materials)
    ]
    paths = [pf.path for pf in prepared]
    codepoints = set(p.source)

    fast_out = tmp_path / "merged_fast.ttf"
    slow_out = tmp_path / "merged_slow.ttf"

    def measure(recalc: bool, output: Path) -> float:
        with M.merge_fonts(paths) as merged:
            assert merged.recalcBBoxes is False
            merged.recalcBBoxes = recalc
            M.final_subset(merged, codepoints)
            glyphs = merged["glyf"].glyphs
            raw_before = sum(hasattr(g, "data") for g in glyphs.values())
            assert raw_before > 5000
            # Process CPU time excludes scheduling delays while CI also compiles Swift.
            start = time.process_time()
            if not recalc:
                repair_bounds_and_maxp(merged)
            merged.save(output)
            elapsed = time.process_time() - start
            if not recalc:
                assert sum(hasattr(g, "data") for g in glyphs.values()) == raw_before
            return elapsed

    pairs = [(measure(False, fast_out), measure(True, slow_out)) for _ in range(3)]
    fast_elapsed, slow_elapsed = (statistics.median(samples) for samples in zip(*pairs, strict=True))

    assert fast_elapsed < slow_elapsed, (
        f"expected repair+save ({fast_elapsed:.3f}s) < recalc save ({slow_elapsed:.3f}s)"
    )
    assert _metrics_snapshot(fast_out) == _metrics_snapshot(slow_out)
    assert _maxp_snapshot(fast_out) == _maxp_snapshot(slow_out)
    assert _glyph_bounds_snapshot(fast_out) == _glyph_bounds_snapshot(slow_out)


def test_prune_duplicate_notdefs_with_gsub_gpos_and_gdef_skips_subsetter(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    primary_path = _build_custom_rect_font(
        tmp_path / "primary_otl.ttf",
        "PrimaryOtl",
        {
            ".notdef": (50, 0, 150, 700),
            "uni0061": (50, 0, 150, 700),
            "uni0062": (60, 0, 160, 700),
        },
        {ord("a"): "uni0061", ord("b"): "uni0062"},
        {".notdef": (200, 50), "uni0061": (200, 50), "uni0062": (200, 60)},
    )
    with TTFont(str(primary_path)) as pri:
        addOpenTypeFeaturesFromString(
            pri,
            "feature kern { pos uni0061 uni0062 -40; } kern;feature liga { sub uni0061 uni0062 by uni0061; } liga;",
        )
        pri.save(str(primary_path))

    # Secondary font with oversized .notdef, a composite glyph, and GDEF.GlyphClassDef listing .notdef (like ipag.ttf).
    secondary_path = tmp_path / "secondary_otl.ttf"
    sec_order = [".notdef", "uni6F22", "uni6F23"]
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(sec_order)
    fb.setupCharacterMap({ord("漢"): "uni6F22", ord("韓"): "uni6F23"})
    glyph_set = dict.fromkeys(sec_order)
    sec_glyphs: dict[str, Glyph] = {}
    for name, box in [(".notdef", (-400, -300, 1800, 1600)), ("uni6F22", (60, -20, 220, 760))]:
        pen = TTGlyphPen(glyph_set)
        _rect(pen, *box)
        sec_glyphs[name] = pen.glyph()
    comp_pen = TTGlyphPen(glyph_set)
    comp_pen.addComponent("uni6F22", (1, 0, 0, 1, 10, 0))
    sec_glyphs["uni6F23"] = comp_pen.glyph()
    fb.setupGlyf(sec_glyphs)
    fb.setupHorizontalMetrics({".notdef": (2000, -400), "uni6F22": (300, 60), "uni6F23": (300, 70)})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "SecondaryOtl", "styleName": "Regular"})
    fb.setupOS2(
        sTypoAscender=800,
        sTypoDescender=-200,
        usWinAscent=800,
        usWinDescent=200,
        usWeightClass=400,
        fsType=0,
    )
    fb.setupPost()
    fb.save(str(secondary_path))
    with TTFont(str(secondary_path)) as sec:
        addOpenTypeFeaturesFromString(
            sec,
            "table GDEF { GlyphClassDef [.notdef uni6F22 uni6F23], [], [], []; } GDEF;"
            "feature kern { pos uni6F22 uni6F23 -25; } kern;",
        )
        sec.save(str(secondary_path))

    p_face = read_faces(primary_path)[0]
    s_face = read_faces(secondary_path)[0]
    spec = ForgeSpec(materials=[MaterialSpec(p_face), MaterialSpec(s_face)], family_name="PrunedOtl")
    p = plan(spec)
    workdir = tmp_path / "work"
    workdir.mkdir()
    prepared = [prepare(m, p.assignments[i], p_face.upem, None, 1.0, workdir, i) for i, m in enumerate(spec.materials)]

    merged = M.merge_fonts([pf.path for pf in prepared])
    base_font = TTFont(prepared[0].path)
    out = tmp_path / "finished_otl.ttf"
    try:
        assert "GSUB" in merged and "GPOS" in merged and "GDEF" in merged
        assert ".notdef.1" in merged.getGlyphOrder()
        assert ".notdef.1" in merged["GDEF"].table.GlyphClassDef.classDefs
        simple_names = [g for g in ("uni0061", "uni0062", "uni6F22") if hasattr(merged["glyf"].glyphs[g], "data")]
        assert len(simple_names) == 3

        def fail_subsetter(*_args, **_kwargs):
            raise AssertionError("Subsetter must not run on normal multi-font merges with GSUB/GPOS/GDEF")

        monkeypatch.setattr(M, "Subsetter", fail_subsetter)
        M.finish(
            merged,
            spec,
            base_font,
            set(p.source),
            400,
            stamp=FIXED_STAMP,
            fs_type=0,
            licence_description=None,
        )

        assert ".notdef.1" not in merged.getGlyphOrder()
        assert ".notdef.1" not in merged["glyf"].glyphs
        assert ".notdef.1" not in merged["hmtx"].metrics
        assert ".notdef.1" not in merged["GDEF"].table.GlyphClassDef.classDefs
        assert ".notdef.1" not in (getattr(merged["post"], "extraNames", None) or [])
        assert ".notdef.1" not in (getattr(merged["post"], "mapping", None) or {})
        assert merged["maxp"].numGlyphs == len(merged.getGlyphOrder())
        # Simple glyph outlines stayed unexpanded through prune_duplicate_notdefs() and repair_bounds_and_maxp().
        for name in simple_names:
            assert hasattr(merged["glyf"].glyphs[name], "data")

        merged.save(str(out))
    finally:
        base_font.close()
        merged.close()

    snap = _metrics_snapshot(out)
    assert snap["head_bbox"] == (50, -20, 230, 760)
    assert snap["hhea_extents"] == (300, 50, 40, 230)
    assert snap == _save_reference_with_recalc(out, tmp_path / "finished_otl_ref.ttf")
    with TTFont(str(out)) as saved:
        assert saved["glyf"]["uni6F23"].getComponentNames(saved["glyf"]) == ["uni6F22"]


@pytest.mark.parametrize(
    "trigger",
    [
        "extra_codepoint",
        "cmap_ref",
        "uvs_ref",
        "composite_ref",
        "gsub_ref",
        "gpos_ref",
        "gdef_other_ref",
    ],
)
def test_prune_duplicate_notdefs_falls_back_to_final_subset(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, trigger: str
) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString
    from fontTools.ttLib.tables._c_m_a_p import CmapSubtable

    font_path = tmp_path / f"fallback_{trigger}.ttf"
    order = [".notdef", "uni0061", "uni0062", ".notdef.1"]
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(order)
    cmap = {ord("a"): "uni0061", ord("b"): "uni0062"}
    if trigger == "cmap_ref":
        cmap[ord("c")] = ".notdef.1"
    fb.setupCharacterMap(cmap)

    glyph_set = dict.fromkeys(order)
    glyphs: dict[str, Glyph] = {}
    for gname in order:
        pen = TTGlyphPen(glyph_set)
        if trigger == "composite_ref" and gname == "uni0062":
            pen.addComponent(".notdef.1", (1, 0, 0, 1, 0, 0))
        else:
            _rect(pen, 50, 0, 150, 700)
        glyphs[gname] = pen.glyph()
    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics(dict.fromkeys(order, (200, 50)))
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "FallbackTest", "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost()
    fb.save(str(font_path))

    with TTFont(str(font_path)) as font:
        if trigger == "uvs_ref":
            uvs = CmapSubtable.newSubtable(14)
            uvs.platformID, uvs.platEncID, uvs.language = 0, 5, 0
            uvs.cmap = {}
            uvs.uvsDict = {0xFE00: [(ord("a"), ".notdef.1")]}
            font["cmap"].tables.append(uvs)
        elif trigger == "gsub_ref":
            addOpenTypeFeaturesFromString(font, "feature liga { sub uni0061 by .notdef.1; } liga;")
        elif trigger == "gpos_ref":
            addOpenTypeFeaturesFromString(font, "feature kern { pos uni0061 .notdef.1 -20; } kern;")
        elif trigger == "gdef_other_ref":
            addOpenTypeFeaturesFromString(font, "table GDEF { Attach .notdef.1 0; } GDEF;")

        calls: list[set[int]] = []
        orig_final_subset = M.final_subset

        def spy_final_subset(f: TTFont, cps_arg) -> None:
            calls.append(set(cps_arg))
            orig_final_subset(f, cps_arg)

        monkeypatch.setattr(M, "final_subset", spy_final_subset)
        if trigger in ("gsub_ref", "gpos_ref", "gdef_other_ref"):

            def unexpected_traversal(*args) -> None:
                pytest.fail("The subsetter already walks components for layout fallback")

            monkeypatch.setattr(M, "_include_components", unexpected_traversal)
        if trigger == "extra_codepoint":
            target_cps = cps("a")
        elif trigger == "uvs_ref":
            target_cps = set(cmap) | {0xFE00}
        else:
            target_cps = set(cmap)
        M.prune_duplicate_notdefs(font, target_cps)

        assert len(calls) == 1
        assert calls[0] == target_cps
        if trigger == "extra_codepoint":
            assert set(font.getBestCmap() or {}) == cps("a")
            assert "uni0062" not in font.getGlyphOrder()
        elif trigger in ("cmap_ref", "uvs_ref", "composite_ref", "gsub_ref"):
            assert ".notdef.1" in font.getGlyphOrder()


def test_component_only_missing_glyph_keeps_outline_but_loses_gdef_class(tmp_path: Path) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    order = [".notdef", "uni0061", "missing"]
    path = _build_custom_rect_font(
        tmp_path / "component.ttf",
        "Component",
        dict.fromkeys(order, (50, 0, 150, 700)),
        {ord("a"): "uni0061"},
        dict.fromkeys(order, (200, 50)),
    )
    with TTFont(path) as font:
        pen = TTGlyphPen(dict.fromkeys(order))
        pen.addComponent("missing", (1, 0, 0, 1, 0, 0))
        font["glyf"]["uni0061"] = pen.glyph()
        addOpenTypeFeaturesFromString(font, "table GDEF { GlyphClassDef [missing], [], [], []; } GDEF;")
        M.prune_duplicate_notdefs(font, cps("a"))
        assert "GDEF" not in font
        assert font.getGlyphOrder() == order
        assert font["glyf"]["uni0061"].getComponentNames(font["glyf"]) == ["missing"]


def test_lazy_gsub_preserves_unencoded_substitution_output(tmp_path: Path) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    order = [".notdef", "uni0061", "alt", "unused"]
    path = _build_custom_rect_font(
        tmp_path / "lazy.ttf",
        "Lazy",
        dict.fromkeys(order, (50, 0, 150, 700)),
        {ord("a"): "uni0061"},
        dict.fromkeys(order, (200, 50)),
    )
    with TTFont(path) as font:
        addOpenTypeFeaturesFromString(font, "feature liga { sub uni0061 by alt; } liga;")
        font.save(tmp_path / "layout.ttf")
    with TTFont(tmp_path / "layout.ttf", lazy=True) as font:
        M.prune_duplicate_notdefs(font, cps("a"))
        assert font.getGlyphOrder() == order[:3]
        font.save(tmp_path / "pruned.ttf")
    with TTFont(tmp_path / "pruned.ttf") as font:
        assert font["GSUB"].table.LookupList.Lookup[0].SubTable[0].mapping == {"uni0061": "alt"}


@pytest.mark.parametrize("unencoded", [False, True])
def test_pruning_discards_an_already_empty_gdef_class(tmp_path: Path, unencoded: bool) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    order = [".notdef", "uni0061"]
    if unencoded:
        order.append("unused")
    path = _build_custom_rect_font(
        tmp_path / "empty-class.ttf",
        "Empty Class",
        dict.fromkeys(order, (50, 0, 150, 700)),
        {ord("a"): "uni0061"},
        dict.fromkeys(order, (200, 50)),
    )
    with TTFont(path) as font:
        addOpenTypeFeaturesFromString(font, "table GDEF { GlyphClassDef [uni0061], [], [], []; } GDEF;")
        font["GDEF"].table.GlyphClassDef.classDefs.clear()
        M.prune_duplicate_notdefs(font, cps("a"))
        assert "GDEF" not in font
        assert font.getGlyphOrder() == order[:2]


def test_merged_scripts_keep_sorted_feature_lists_and_matching_indices(tmp_path: Path) -> None:
    from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

    paths = []
    for index, letter in enumerate("ab"):
        name = f"uni{ord(letter):04X}"
        order = [".notdef", name]
        path = _build_custom_rect_font(
            tmp_path / f"layout-{index}.ttf",
            f"Feature List {index}",
            dict.fromkeys(order, (50, 0, 150, 700)),
            {ord(letter): name},
            dict.fromkeys(order, (200, 50)),
        )
        with TTFont(path) as font:
            addOpenTypeFeaturesFromString(
                font,
                "languagesystem DFLT dflt; languagesystem latn dflt;"
                f"feature dist {{ pos {name} 10; }} dist; feature kern {{ pos {name} {name} -20; }} kern;",
            )
            font.save(path)
        paths.append(str(path))

    with M.merge_fonts(paths) as merged:
        M.prune_duplicate_notdefs(merged, cps("ab"))
        merged.save(tmp_path / "sorted.ttf")
    with TTFont(tmp_path / "sorted.ttf") as result:
        gpos = result["GPOS"].table
        tags = [record.FeatureTag for record in gpos.FeatureList.FeatureRecord]
        assert tags == ["dist", "kern"]
        assert [r.ScriptTag for r in gpos.ScriptList.ScriptRecord] == ["DFLT", "latn"]
        for record in gpos.ScriptList.ScriptRecord:
            assert [tags[i] for i in record.Script.DefaultLangSys.FeatureIndex] == ["dist", "kern"]
