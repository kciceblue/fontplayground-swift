from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import ttProgram
from fontTools.ttLib.tables._g_l_y_f import Glyph

from fpengine.face import read_faces
from fpengine.prepare import prepare
from fpengine.spec import MaterialSpec
from fpengine.synth_bold import _compiled_glyph_bytes, embolden, stroke_width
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
