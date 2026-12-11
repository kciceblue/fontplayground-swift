import pathops
import pytest
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.recordingPen import RecordingPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import ttProgram
from fontTools.ttLib.tables._g_l_y_f import Glyph

from fpengine import synth_bold
from fpengine.face import read_faces
from fpengine.prepare import prepare
from fpengine.spec import MaterialSpec
from fpengine.synth_bold import (
    _compiled_glyph_bytes,
    _path_to_glyph_and_bytes,
    _simple_glyph_to_path,
    embolden,
    stroke_width,
)
from tests.fixtures import cps


def test_stroke_width():
    assert stroke_width(300, 1000) == 60 and stroke_width(300, 2048) == 2048 * 0.06


def test_embolden_widens_glyph_and_advance(font_dir):
    f = TTFont(str(font_dir / "A.ttf"))
    embolden(f, 300)
    g = f["glyf"]["uni0061"]
    g.recalcBounds(f["glyf"])
    assert g.xMin == 50 and abs(g.xMax - 210) <= 1  # stem 100 -> 160, shifted so lsb stays 50
    assert f["hmtx"]["uni0061"] == (260, 50)
    assert f["hhea"].advanceWidthMax == 260


def test_prepare_applies_synthetic_bold_only_when_needed(font_dir, tmp_path):
    (a,) = read_faces(font_dir / "A.ttf")
    pf = prepare(MaterialSpec(a), cps("a"), 1000, 700, 1.0, tmp_path, 0)
    assert pf.warnings == ["synthetic bold (+300)"] and TTFont(pf.path)["hmtx"]["uni0061"][0] == 260
    light = prepare(MaterialSpec(a), cps("a"), 1000, 100, 1.0, tmp_path, 1)
    assert light.warnings == ["cannot make lighter than source; weight left as is"]
    same = prepare(MaterialSpec(a), cps("a"), 1000, 420, 1.0, tmp_path, 2)
    assert same.warnings == []
    (v,) = read_faces(font_dir / "V.ttf")
    assert prepare(MaterialSpec(v), cps("a"), 1000, 900, 1.0, tmp_path, 3).warnings == []


def test_composite_glyph_is_emboldened_once(font_dir):
    f = TTFont(str(font_dir / "K.ttf"))
    embolden(f, 300)
    base, comp = f["glyf"]["uni0061"], f["glyf"]["uni00E0"]
    base.recalcBounds(f["glyf"])
    comp.recalcBounds(f["glyf"])
    assert (comp.xMin, comp.xMax) == (base.xMin, base.xMax)
    assert f["hmtx"]["uni00E0"] == f["hmtx"]["uni0061"] == (260, 50)
    assert comp.numberOfContours >= 1  # decomposed into a simple glyph


def test_embolden_does_not_compile_glyphs(font_dir, monkeypatch):
    def fail_compile(*args, **kwargs):
        raise AssertionError("embolden() should measure glyph bytes without calling Glyph.compile()")

    monkeypatch.setattr(Glyph, "compile", fail_compile)
    for filename in ("A.ttf", "K.ttf"):
        with TTFont(str(font_dir / filename)) as font:
            result = embolden(font, 300)
            assert result.emboldened > 0
            assert result.added_bytes > 0


def test_compiled_glyph_bytes_matches_glyph_compile_exactly(font_dir):
    # Empty glyph
    empty = Glyph()
    empty.numberOfContours = 0
    assert _compiled_glyph_bytes(empty) == 0

    # Simple glyphs (raw, expanded, hinted, large 2-byte deltas, repeated flags) and composites
    for filename in ("A.ttf", "C.ttf", "K.ttf"):
        with TTFont(str(font_dir / filename)) as font:
            glyf = font["glyf"]
            for name in font.getGlyphOrder():
                g = glyf.glyphs[name]
                assert _compiled_glyph_bytes(g) == len(g.compile(glyf, recalcBBoxes=False))
                g.expand(glyf)
                assert _compiled_glyph_bytes(g) == len(g.compile(glyf, recalcBBoxes=False))

    # Hinted simple glyph + large (>255) delta coordinates + long repeat runs
    with TTFont(str(font_dir / "A.ttf")) as font:
        glyf = font["glyf"]
        pen = TTGlyphPen(None)
        pen.moveTo((0, 0))
        pen.lineTo((600, 0))
        pen.lineTo((600, 800))
        pen.lineTo((300, 800))
        pen.lineTo((300, 400))
        pen.lineTo((100, 400))
        pen.lineTo((100, 200))
        pen.closePath()
        g = pen.glyph()
        g.recalcBounds(glyf)
        g.program = ttProgram.Program()
        g.program.fromBytecode(b"\x01\x02\x03\x04\x05")
        assert _compiled_glyph_bytes(g) == len(g.compile(glyf, recalcBBoxes=False))

    # Embolden added_bytes must match exact compiled before/after delta across A.ttf, C.ttf, K.ttf
    for filename in ("A.ttf", "C.ttf", "K.ttf"):
        with TTFont(str(font_dir / filename)) as font:
            glyf = font["glyf"]
            before_by_name = {
                name: len(glyf[name].compile(glyf, recalcBBoxes=False))
                for name in font.getGlyphOrder()
                if glyf[name].numberOfContours != 0
            }
            result = embolden(font, 300)
            after_by_name = {name: len(glyf[name].compile(glyf, recalcBBoxes=False)) for name in before_by_name}
            expected_added = sum(after_by_name[n] - before_by_name[n] for n in before_by_name)
            assert result.added_bytes == expected_added


def test_embolden_skips_convert_conics_to_quads_on_quad_only_union(font_dir, monkeypatch):
    """Pass 2 must not call convertConicsToQuads() when union_with_stroke already yields quads."""
    real_union = synth_bold.union_with_stroke
    conic_calls = 0

    class _GuardedPath:
        def __init__(self, inner: pathops.Path) -> None:
            self._inner = inner

        def draw(self, pen) -> None:
            self._inner.draw(pen)

        def convertConicsToQuads(self) -> None:
            nonlocal conic_calls
            conic_calls += 1
            self._inner.convertConicsToQuads()

        def transform(self, *args, **kwargs):
            return self._inner.transform(*args, **kwargs)

    def guarded_union(path: pathops.Path, width: float):
        return _GuardedPath(real_union(path, width))

    monkeypatch.setattr(synth_bold, "union_with_stroke", guarded_union)
    with TTFont(str(font_dir / "A.ttf")) as font:
        result = embolden(font, 300)
        assert result.emboldened > 0
        assert conic_calls == 0


def test_path_to_glyph_retries_once_on_conic_and_handles_empty_and_cubic(font_dir):
    with TTFont(str(font_dir / "A.ttf")) as font:
        glyf = font["glyf"]

        # Conic path triggers convertConicsToQuads() and matches TTGlyphPen output exactly.
        conic_path = pathops.Path()
        conic_path.moveTo(0, 0)
        conic_path.conicTo(50, 0, 50, 50, 0.70710678)
        conic_path.lineTo(0, 50)
        conic_path.close()
        ref_conic = pathops.Path(conic_path)
        ref_conic.convertConicsToQuads()
        ref_conic = ref_conic.transform(translateX=30.0)
        pen = TTGlyphPen(None)
        ref_conic.draw(pen)
        expected = pen.glyph()
        expected.recalcBounds(glyf)
        actual, actual_bytes = _path_to_glyph_and_bytes(conic_path, 30.0, glyf)
        assert list(actual.coordinates) == list(expected.coordinates)
        assert list(actual.flags) == list(expected.flags)
        assert actual.endPtsOfContours == expected.endPtsOfContours
        assert (actual.xMin, actual.yMin, actual.xMax, actual.yMax) == (
            expected.xMin,
            expected.yMin,
            expected.xMax,
            expected.yMax,
        )
        assert actual_bytes == len(actual.compile(glyf, recalcBBoxes=False))

        # Degenerate 1-point contour collapses to an empty glyph with zero bounds and zero bytes.
        degenerate = pathops.Path()
        degenerate.moveTo(12, 34)
        degenerate.close()
        empty_glyph, empty_bytes = _path_to_glyph_and_bytes(degenerate, 30.0, glyf)
        assert empty_glyph.numberOfContours == 0
        assert (empty_glyph.xMin, empty_glyph.yMin, empty_glyph.xMax, empty_glyph.yMax) == (0, 0, 0, 0)
        assert empty_bytes == 0

        # Cubic path falls back to TTGlyphPen and preserves exact bounds and bytes.
        cubic_path = pathops.Path()
        cubic_path.moveTo(0, 0)
        cubic_path.cubicTo(10, 40, 40, 40, 50, 0)
        cubic_path.close()
        ref_cubic = pathops.Path(cubic_path).transform(translateX=30.0)
        cubic_pen = TTGlyphPen(None)
        ref_cubic.draw(cubic_pen)
        expected_cubic = cubic_pen.glyph()
        expected_cubic.recalcBounds(glyf)
        cubic_glyph, cubic_bytes = _path_to_glyph_and_bytes(cubic_path, 30.0, glyf)
        assert cubic_glyph.numberOfContours == 1
        assert list(cubic_glyph.coordinates) == list(expected_cubic.coordinates)
        assert list(cubic_glyph.flags) == list(expected_cubic.flags)
        assert (cubic_glyph.xMin, cubic_glyph.yMin, cubic_glyph.xMax, cubic_glyph.yMax) == (
            expected_cubic.xMin,
            expected_cubic.yMin,
            expected_cubic.xMax,
            expected_cubic.yMax,
        )
        assert cubic_bytes == len(cubic_glyph.compile(None, recalcBBoxes=False))


def _reference_embolden(font: TTFont, delta_weight: int) -> synth_bold.BoldResult:
    delta = min(delta_weight, synth_bold.MAX_DELTA)
    summary = synth_bold.BoldResult(delta)
    glyf, hmtx = font["glyf"], font["hmtx"]
    glyph_set = font.getGlyphSet()
    w = stroke_width(delta, font["head"].unitsPerEm)
    paths: dict[str, tuple[pathops.Path, int]] = {}
    for name in font.getGlyphOrder():
        before = _compiled_glyph_bytes(glyf.glyphs[name])
        path = pathops.Path()
        glyph_set[name].draw(path.getPen(glyphSet=glyph_set))
        if list(path.contours):
            paths[name] = (path, before)
    for name, (path, before) in paths.items():
        try:
            result = synth_bold.union_with_stroke(path, w)
        except pathops.PathOpsError:
            summary.skipped.append(name)
            result = pathops.Path(path)
        else:
            summary.emboldened += 1
        result.convertConicsToQuads()
        result = result.transform(translateX=w / 2)
        pen = TTGlyphPen(None)
        result.draw(pen)
        glyph = pen.glyph()
        glyph.recalcBounds(glyf)
        glyf.glyphs[name] = glyph
        advance, _ = hmtx[name]
        hmtx[name] = (advance + round(w), glyph.xMin)
        summary.added_bytes += _compiled_glyph_bytes(glyph) - before
    font["hhea"].advanceWidthMax = max(a for a, _ in hmtx.metrics.values())
    return summary


def test_embolden_exact_parity_simple_composite_offset_lsb_and_all_off_curve(font_dir, tmp_path, monkeypatch):
    # Composite + simple glyphs from K.ttf
    with TTFont(str(font_dir / "K.ttf")) as f_ref, TTFont(str(font_dir / "K.ttf")) as f_opt:
        assert embolden(f_opt, 300) == _reference_embolden(f_ref, 300)
        for name in f_ref.getGlyphOrder():
            g_ref, g_opt = f_ref["glyf"][name], f_opt["glyf"][name]
            assert g_opt.numberOfContours == g_ref.numberOfContours
            if g_ref.numberOfContours > 0:
                assert list(g_opt.coordinates) == list(g_ref.coordinates)
                assert list(g_opt.flags) == list(g_ref.flags)
                assert g_opt.endPtsOfContours == g_ref.endPtsOfContours
                assert (g_opt.xMin, g_opt.yMin, g_opt.xMax, g_opt.yMax) == (
                    g_ref.xMin,
                    g_ref.yMin,
                    g_ref.xMax,
                    g_ref.yMax,
                )
            assert f_opt["hmtx"][name] == f_ref["hmtx"][name]

    # Synthetic font with: empty glyph, offset-LSB glyph (hmtx lsb != xMin),
    # all-off-curve contour, implied on-curve midpoints, and contour starting on off-curve.
    fb = FontBuilder(1000, isTTF=True)
    order = [".notdef", "space", "offset_lsb", "all_off", "implied_mid"]
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap({0x20: "space", 0x61: "offset_lsb", 0x62: "all_off", 0x63: "implied_mid"})

    def rect_glyph(x0: int, y0: int, x1: int, y1: int) -> Glyph:
        p = TTGlyphPen(None)
        p.moveTo((x0, y0))
        p.lineTo((x1, y0))
        p.lineTo((x1, y1))
        p.lineTo((x0, y1))
        p.closePath()
        return p.glyph()

    all_off_pen = TTGlyphPen(None)
    all_off_pen.qCurveTo((100, 100), (300, 100), (300, 300), (100, 300), None)
    all_off_pen.closePath()

    mid_pen = TTGlyphPen(None)
    mid_pen.moveTo((100, 100))
    mid_pen.qCurveTo((200, 50), (300, 150), (350, 300), (200, 400))
    mid_pen.lineTo((100, 300))
    mid_pen.closePath()
    mid_glyph = mid_pen.glyph()
    # Rotate contour so it starts on an off-curve point.
    mid_glyph.coordinates = type(mid_glyph.coordinates)(list(mid_glyph.coordinates)[1:] + [mid_glyph.coordinates[0]])
    mid_glyph.flags = type(mid_glyph.flags)(mid_glyph.flags.typecode, list(mid_glyph.flags)[1:] + [mid_glyph.flags[0]])

    glyphs = {
        ".notdef": rect_glyph(50, 0, 150, 700),
        "space": Glyph(),
        "offset_lsb": rect_glyph(50, 0, 200, 500),
        "all_off": all_off_pen.glyph(),
        "implied_mid": mid_glyph,
    }
    fb.setupGlyf(glyphs)
    # Give offset_lsb an explicit LSB of 120 while its outline xMin is 50 (offset = +70).
    fb.setupHorizontalMetrics(
        {
            ".notdef": (250, 50),
            "space": (250, 0),
            "offset_lsb": (350, 120),
            "all_off": (450, 100),
            "implied_mid": (450, 100),
        }
    )
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "Edge", "styleName": "Regular"})
    fb.setupOS2()
    fb.setupPost()
    edge_ttf = tmp_path / "edge.ttf"
    fb.save(edge_ttf)

    # Verify Pass 1 direct extraction matches Glyph.draw on every non-empty glyph.
    with TTFont(edge_ttf) as font:
        gs = font.getGlyphSet()
        glyf, hmtx = font["glyf"], font["hmtx"]
        for name in ("offset_lsb", "all_off", "implied_mid"):
            g = glyf[name]
            offset = hmtx[name][1] - g.xMin
            p_fast = _simple_glyph_to_path(g, offset)
            p_ref = pathops.Path()
            gs[name].draw(p_ref.getPen(glyphSet=gs))
            assert p_fast is not None
            assert list(p_fast) == list(p_ref)

    with TTFont(edge_ttf) as f_ref, TTFont(edge_ttf) as f_opt:
        assert embolden(f_opt, 300) == _reference_embolden(f_ref, 300)
        for name in order:
            g_ref, g_opt = f_ref["glyf"][name], f_opt["glyf"][name]
            assert g_opt.numberOfContours == g_ref.numberOfContours
            if g_ref.numberOfContours > 0:
                assert list(g_opt.coordinates) == list(g_ref.coordinates)
                assert list(g_opt.flags) == list(g_ref.flags)
                assert g_opt.endPtsOfContours == g_ref.endPtsOfContours
                assert (g_opt.xMin, g_opt.yMin, g_opt.xMax, g_opt.yMax) == (
                    g_ref.xMin,
                    g_ref.yMin,
                    g_ref.xMax,
                    g_ref.yMax,
                )
            assert f_opt["hmtx"][name] == f_ref["hmtx"][name]
        assert f_opt["hhea"].advanceWidthMax == f_ref["hhea"].advanceWidthMax

    # +145 on 1000 upem shifts by a fraction that Skia's float32 translate rounds differently from a double sum.
    # Skipped glyphs (PathOpsError) are written back unbolded, so their all-off-curve contours reach the pen
    # as a bare qCurveTo(..., None) with no moveTo.
    def failing_op(*args, **kwargs):
        raise pathops.PathOpsError("forced")

    for delta, fail in ((145, False), (145, True), (300, True)):
        with monkeypatch.context() as m:
            if fail:
                m.setattr(pathops, "op", failing_op)
            with TTFont(edge_ttf) as f_ref, TTFont(edge_ttf) as f_opt:
                summary = embolden(f_opt, delta)
                assert summary == _reference_embolden(f_ref, delta)
                assert len(summary.skipped) == (4 if fail else 0)
                for name in order:
                    g_ref, g_opt = f_ref["glyf"][name], f_opt["glyf"][name]
                    assert g_opt.numberOfContours == g_ref.numberOfContours
                    if g_ref.numberOfContours > 0:
                        _assert_same_glyph(g_opt, 0, g_ref, 0)
                    assert f_opt["hmtx"][name] == f_ref["hmtx"][name]


def _reference_glyph(path: pathops.Path, shift_x: float, glyf) -> tuple[Glyph, int]:
    """The reference conversion: conics to quads, Skia translate, TTGlyphPen, recalcBounds, compiled length."""
    ref = pathops.Path(path)
    ref.convertConicsToQuads()
    ref = ref.transform(translateX=shift_x)
    pen = TTGlyphPen(None)
    ref.draw(pen)
    glyph = pen.glyph()
    glyph.recalcBounds(glyf)
    return glyph, len(glyph.compile(glyf, recalcBBoxes=False))


def _assert_same_glyph(actual: Glyph, actual_bytes: int, expected: Glyph, expected_bytes: int) -> None:
    assert list(actual.coordinates) == list(expected.coordinates)
    assert list(actual.flags) == list(expected.flags)
    assert list(actual.endPtsOfContours) == list(expected.endPtsOfContours)
    assert (actual.xMin, actual.yMin, actual.xMax, actual.yMax) == (
        expected.xMin,
        expected.yMin,
        expected.xMax,
        expected.yMax,
    )
    assert actual_bytes == expected_bytes


def test_path_to_glyph_all_off_curve_contours_match_ttglyphpen(font_dir):
    """A contour starts after the previous endPt, as in TTGlyphPen, not at a moveTo pathops may never send."""
    path = pathops.Path()
    pen = path.getPen()
    # First contour, last control at (0, 0): must not match a default start point and lose that control.
    pen.qCurveTo((100, 0), (100, 100), (0, 100), (0, 0), None)
    pen.closePath()
    pen.moveTo((300, 300))
    pen.lineTo((400, 300))
    pen.lineTo((400, 400))
    pen.closePath()
    # After an on-curve contour, last control equal to that contour's start point.
    pen.qCurveTo((500, 300), (500, 500), (300, 500), (300, 300), None)
    pen.closePath()
    drawn = RecordingPen()
    path.draw(drawn)
    assert [op for op, _ in drawn.value].count("moveTo") == 1  # premise: two contours arrive without moveTo
    with TTFont(str(font_dir / "A.ttf")) as font:
        glyf = font["glyf"]
        for shift in (0.0, 30.0):
            expected, expected_bytes = _reference_glyph(path, shift, glyf)
            assert list(expected.endPtsOfContours) == [3, 6, 10]
            actual, actual_bytes = _path_to_glyph_and_bytes(pathops.Path(path), shift, glyf)
            _assert_same_glyph(actual, actual_bytes, expected, expected_bytes)


def test_path_to_glyph_shifts_in_skia_float32_before_rounding(font_dir):
    """+145 on 1000 upem: w / 2 is 14.499999999999998; Skia's float32 translate makes it 14.5, so x=0 -> 15."""
    shift = stroke_width(145, 1000) / 2
    assert shift != 14.5
    path = pathops.Path()
    path.moveTo(0, 0)
    path.lineTo(100, 0)
    path.lineTo(100, 100)
    path.close()
    with TTFont(str(font_dir / "A.ttf")) as font:
        glyf = font["glyf"]
        expected, expected_bytes = _reference_glyph(path, shift, glyf)
        assert expected.xMin == 15
        actual, actual_bytes = _path_to_glyph_and_bytes(pathops.Path(path), shift, glyf)
        _assert_same_glyph(actual, actual_bytes, expected, expected_bytes)


@pytest.mark.parametrize("end_pts", [[1, 1, 3], [2, 1, 3]], ids=["repeated", "decreasing"])
def test_malformed_contour_ends_fail_instead_of_dropping_contours(font_dir, end_pts):
    """No silent drops: a non-increasing endPt raises as fontTools' Glyph.draw always did."""
    with TTFont(str(font_dir / "A.ttf")) as f_ref, TTFont(str(font_dir / "A.ttf")) as f_opt:
        for font in (f_ref, f_opt):
            glyph = font["glyf"]["uni0061"]
            assert glyph.numberOfContours == 1 and len(glyph.flags) == 4
            glyph.endPtsOfContours = end_pts
            glyph.numberOfContours = len(end_pts)
        assert _simple_glyph_to_path(f_opt["glyf"]["uni0061"], 0) is None
        with pytest.raises(IndexError):
            _reference_embolden(f_ref, 300)
        with pytest.raises(IndexError):
            embolden(f_opt, 300)
