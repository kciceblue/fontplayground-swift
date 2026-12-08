"""Fake bold: stroke every outline and union it with the fill."""

from __future__ import annotations

from dataclasses import dataclass, field

import pathops
from fontTools.misc.fixedTools import floatToFixed as fl2fi
from fontTools.misc.roundTools import otRound
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables._g_l_y_f import Glyph, flagXsame, flagXShort, flagYsame, flagYShort

MAX_DELTA = 500


def stroke_width(delta_weight: int, upem: int) -> float:
    """+300 weight on a 1000-upem font thickens stems by 60 units."""
    return delta_weight / 1000 * 0.2 * upem


@dataclass
class BoldResult:
    delta: int
    emboldened: int = 0
    skipped: list[str] = field(default_factory=list)
    added_bytes: int = 0


def _compiled_glyph_bytes(glyph: Glyph) -> int:
    """Compute exact compiled glyf byte length without building throwaway bytearrays."""
    data = getattr(glyph, "data", None)
    if data is not None:
        return len(data)
    n_contours = glyph.numberOfContours
    if n_contours == 0:
        return 0
    if n_contours > 0:
        program = getattr(glyph, "program", None)
        instructions = len(program.getBytecode()) if program else 0
        # 10-byte header + 2*n_contours endPts + 2-byte instructionLength + instructions.
        total = 12 + 2 * n_contours + instructions
        px = 0
        py = 0
        last_flag = -1
        repeat = 0
        # Exact mirror of Glyph.compileDeltasGreedy() without allocating output bytearrays.
        for f, (cx, cy) in zip(glyph.flags, glyph.coordinates):
            ix = cx if isinstance(cx, int) else otRound(cx)
            iy = cy if isinstance(cy, int) else otRound(cy)
            dx = ix - px
            dy = iy - py
            px = ix
            py = iy
            flag = f
            if dx == 0:
                flag |= flagXsame
            elif -255 <= dx <= 255:
                flag |= flagXShort | (flagXsame if dx > 0 else 0)
                total += 1
            else:
                total += 2
            if dy == 0:
                flag |= flagYsame
            elif -255 <= dy <= 255:
                flag |= flagYShort | (flagYsame if dy > 0 else 0)
                total += 1
            else:
                total += 2
            if flag == last_flag and repeat != 255:
                repeat += 1
                if repeat == 1:
                    total += 1
            else:
                repeat = 0
                total += 1
            last_flag = flag
        return total
    if n_contours == -1:
        total = 10
        for comp in glyph.components:
            total += 4  # flags + glyphIndex
            if hasattr(comp, "firstPt"):
                total += 2 if (0 <= comp.firstPt <= 255 and 0 <= comp.secondPt <= 255) else 4
            else:
                x = otRound(comp.x)
                y = otRound(comp.y)
                total += 2 if (-128 <= x <= 127 and -128 <= y <= 127) else 4
            if hasattr(comp, "transform"):
                t = [[fl2fi(v, 14) for v in row] for row in comp.transform]
                if t[0][1] or t[1][0]:
                    total += 8
                elif t[0][0] != t[1][1]:
                    total += 4
                else:
                    total += 2
        if hasattr(glyph, "program"):
            total += 2 + len(glyph.program.getBytecode())
        return total
    return 0


def union_with_stroke(path: pathops.Path, width: float) -> pathops.Path:
    """ENGINE-4: simplified operands can rescue a failed outline union."""
    stroked = pathops.Path(path)
    stroked.stroke(width, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 4.0)
    stroked.convertConicsToQuads()
    try:
        return pathops.op(path, stroked, pathops.PathOp.UNION)
    except pathops.PathOpsError:
        return pathops.op(pathops.simplify(path), pathops.simplify(stroked), pathops.PathOp.UNION)


def embolden(font: TTFont, delta_weight: int) -> BoldResult:
    delta = min(delta_weight, MAX_DELTA)
    summary = BoldResult(delta)
    glyf, hmtx = font["glyf"], font["hmtx"]
    glyph_set = font.getGlyphSet()
    w = stroke_width(delta, font["head"].unitsPerEm)

    # Pass 1: snapshot every outline (components decomposed) BEFORE anything is modified.
    # A composite drawn after its base glyph would otherwise be thickened twice.
    paths: dict[str, tuple[pathops.Path, int]] = {}
    for name in font.getGlyphOrder():
        # Capture raw compiled length before draw() expands the glyph.
        before = _compiled_glyph_bytes(glyf.glyphs[name])
        path = pathops.Path()
        glyph_set[name].draw(path.getPen(glyphSet=glyph_set))
        if list(path.contours):
            paths[name] = (path, before)

    # Pass 2: stroke + union each snapshot and write the (now simple) glyph back.
    for name, (path, before) in paths.items():
        try:
            result = union_with_stroke(path, w)
        except pathops.PathOpsError:
            # ENGINE-4: retain the regular outline and uniform bold spacing, then report it.
            summary.skipped.append(name)
            result = pathops.Path(path)
        else:
            summary.emboldened += 1
        result.convertConicsToQuads()
        result = result.transform(translateX=w / 2)  # keep the left side bearing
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
