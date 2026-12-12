"""Regression, parity, and guard tests for header-only bbox sync and recalcBBoxes=False."""

from __future__ import annotations

import hashlib
import time
from datetime import UTC, datetime
from pathlib import Path

import pytest
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

from fpengine import merge as M
from fpengine.face import read_faces
from fpengine.forge import forge
from fpengine.naming import ForgeStamp
from fpengine.planner import plan
from fpengine.prepare import prepare, sync_bounds_from_headers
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


def test_final_subset_dropped_oversized_notdef_syncs_bounds(tmp_path: Path) -> None:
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
            ".notdef": (-400, -300, 1800, 1600),  # oversized .notdef dropped by final_subset()
            "uni6F22": (60, -20, 220, 760),
        },
        {ord("漢"): "uni6F22"},
        {".notdef": (2000, -400), "uni6F22": (300, 60)},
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
