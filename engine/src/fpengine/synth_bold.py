"""Fake bold: stroke every outline and union it with the fill."""

from __future__ import annotations

from array import array
from dataclasses import dataclass, field
from math import floor

import pathops
from fontTools.misc.fixedTools import floatToFixed as fl2fi
from fontTools.misc.roundTools import otRound
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import ttProgram
from fontTools.ttLib.tables._g_l_y_f import (
    Glyph,
    GlyphCoordinates,
    flagCubic,
    flagOnCurve,
    flagXsame,
    flagXShort,
    flagYsame,
    flagYShort,
)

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
        coords_a = glyph.coordinates._a
        px = 0
        py = 0
        last_flag = -1
        repeat = 0
        idx = 0
        # Exact mirror of Glyph.compileDeltasGreedy() without allocating output bytearrays.
        for f in glyph.flags:
            cx = coords_a[idx]
            cy = coords_a[idx + 1]
            idx += 2
            ix = int(cx) if cx.is_integer() else otRound(cx)
            iy = int(cy) if cy.is_integer() else otRound(cy)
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


def _simple_glyph_to_path(glyph: Glyph, offset: float) -> pathops.Path | None:
    """Build a pathops.Path directly from a simple glyf Glyph, or None to defer to Glyph.draw().

    None for cubic flags and for malformed contour ends, so fontTools raises on those as it always did
    instead of the fast path dropping or rewinding contours silently (AGENTS.md rule 7).
    """
    flags = glyph.flags
    if flags and max(flags) >= flagCubic:
        return None
    end_pts = glyph.endPtsOfContours
    prev = -1
    for end_pt in end_pts:
        if end_pt <= prev:
            return None
        prev = end_pt
    if prev >= len(flags):
        return None
    path = pathops.Path()
    coords = glyph.coordinates._a
    move_to = path.moveTo
    line_to = path.lineTo
    quad_to = path.quadTo
    close = path.close
    start = 0
    for end_pt in end_pts:
        end = end_pt + 1
        first_on = -1
        for i in range(start, end):
            if flags[i] & flagOnCurve:
                first_on = i
                break
        if first_on == -1:
            # All off-curve contour: start at implied midpoint between last and first point.
            lx = coords[2 * (end - 1)] + offset
            ly = coords[2 * (end - 1) + 1]
            fx = coords[2 * start] + offset
            fy = coords[2 * start + 1]
            sx = 0.5 * (lx + fx)
            sy = 0.5 * (ly + fy)
            move_to(sx, sy)
            x1 = fx
            y1 = fy
            for i in range(start + 1, end):
                x2 = coords[2 * i] + offset
                y2 = coords[2 * i + 1]
                quad_to(x1, y1, 0.5 * (x1 + x2), 0.5 * (y1 + y2))
                x1 = x2
                y1 = y2
            quad_to(x1, y1, sx, sy)
            close()
        else:
            count = end - start
            sx = coords[2 * first_on] + offset
            sy = coords[2 * first_on + 1]
            move_to(sx, sy)
            if count > 1:
                has_off = False
                ox = 0.0
                oy = 0.0
                idx = first_on + 1
                if idx == end:
                    idx = start
                remaining = count
                while remaining > 0:
                    px = coords[2 * idx] + offset
                    py = coords[2 * idx + 1]
                    if flags[idx] & flagOnCurve:
                        if has_off:
                            quad_to(ox, oy, px, py)
                            has_off = False
                        elif remaining > 1:
                            # Skip closing lineTo to first_on; close() implies it.
                            line_to(px, py)
                    elif has_off:
                        quad_to(ox, oy, 0.5 * (ox + px), 0.5 * (oy + py))
                        ox = px
                        oy = py
                    else:
                        ox = px
                        oy = py
                        has_off = True
                    idx += 1
                    if idx == end:
                        idx = start
                    remaining -= 1
            close()
        start = end
    return path


class _FusedTTGlyphPen:
    """TTGlyphPen(None) plus otRound in one pass; contour closure mirrors TTGlyphPen.closePath exactly."""

    __slots__ = (
        "coords",
        "flags",
        "end_pts",
        "_n_pts",
        "_start_pt",
        "_start_raw",
        "_last_raw",
        "saw_cubic",
    )

    def __init__(self) -> None:
        self.coords: list[int] = []
        self.flags = bytearray()
        self.end_pts: list[int] = []
        self._n_pts = 0
        # Like TTGlyphPen, a contour starts after the previous endPt, not at moveTo: pathops draws an
        # all-off-curve contour as a bare qCurveTo(..., None) with no moveTo.
        self._start_pt = 0
        self._start_raw: tuple[float, float] | None = None
        self._last_raw: tuple[float, float] | None = None
        self.saw_cubic = False

    def moveTo(self, pt: tuple[float, float]) -> None:
        x, y = pt
        self._start_raw = self._last_raw = pt
        # floor(v + 0.5) is otRound, which TTGlyphPen.glyph() applies.
        self.coords.append(floor(x + 0.5))
        self.coords.append(floor(y + 0.5))
        self.flags.append(flagOnCurve)
        self._n_pts += 1

    def lineTo(self, pt: tuple[float, float]) -> None:
        x, y = pt
        if self._n_pts == self._start_pt:
            self._start_raw = pt
        self._last_raw = pt
        self.coords.append(floor(x + 0.5))
        self.coords.append(floor(y + 0.5))
        self.flags.append(flagOnCurve)
        self._n_pts += 1

    def qCurveTo(self, *points: tuple[float, float] | None) -> None:
        coords = self.coords
        flags = self.flags
        floor_fn = floor
        last_idx = len(points) - 1
        if self._n_pts == self._start_pt:
            self._start_raw = points[0]
        for i in range(last_idx):
            pt = points[i]
            x, y = pt  # type: ignore[misc]
            coords.append(floor_fn(x + 0.5))
            coords.append(floor_fn(y + 0.5))
            flags.append(0)
        self._n_pts += last_idx
        last_pt = points[last_idx]
        if last_pt is not None:
            x, y = last_pt
            self._last_raw = last_pt
            coords.append(floor_fn(x + 0.5))
            coords.append(floor_fn(y + 0.5))
            flags.append(flagOnCurve)
            self._n_pts += 1
        elif last_idx > 0:
            self._last_raw = points[last_idx - 1]

    def curveTo(self, *points: tuple[float, float] | None) -> None:
        self.saw_cubic = True

    def closePath(self) -> None:
        end_pt = self._n_pts - 1
        if end_pt < self._start_pt:
            return
        if end_pt == self._start_pt:
            # One-point contour (anchor): TTGlyphPen drops it.
            del self.coords[-2:]
            self.flags.pop()
            self._n_pts -= 1
            return
        if self._start_raw == self._last_raw:
            del self.coords[-2:]
            self.flags.pop()
            self._n_pts -= 1
            end_pt -= 1
        self.end_pts.append(end_pt)
        self._start_pt = self._n_pts

    def endPath(self) -> None:
        self.closePath()


def _path_to_glyph_and_bytes(result: pathops.Path, shift_x: float, glyf) -> tuple[Glyph, int]:
    """Fuse conic guard, TTGlyph conversion, bounds, and byte counting; output is identical to the reference."""
    # Keep the reference's order: (conics to quads), translate in Skia's float32, then otRound. Adding the
    # shift in Python doubles rounds some points differently (e.g. 1000 upem, +145: x=0 -> 14 instead of 15).
    shifted = result.transform(translateX=shift_x)  # keep the left side bearing
    pen = _FusedTTGlyphPen()
    try:
        shifted.draw(pen)
    except pathops.UnsupportedVerbError:
        # Guarded conic conversion: only pay Skia's conic-to-quad pass if a CONIC verb actually appears.
        result.convertConicsToQuads()
        shifted = result.transform(translateX=shift_x)
        pen = _FusedTTGlyphPen()
        shifted.draw(pen)

    if pen.saw_cubic:
        fallback_pen = TTGlyphPen(None)
        shifted.draw(fallback_pen)
        glyph = fallback_pen.glyph()
        glyph.recalcBounds(glyf)
        return glyph, _compiled_glyph_bytes(glyph)

    coords = pen.coords
    flags = pen.flags
    end_pts = pen.end_pts
    glyph = Glyph()
    glyph.endPtsOfContours = end_pts
    glyph.flags = array("B", flags)
    glyph.numberOfContours = len(end_pts)
    glyph.program = ttProgram.Program()
    glyph.program.fromBytecode(b"")
    if not end_pts:
        glyph.coordinates = GlyphCoordinates()
        glyph.xMin = glyph.yMin = glyph.xMax = glyph.yMax = 0
        return glyph, 0

    gc = GlyphCoordinates()
    gc._a = array("d", coords)
    glyph.coordinates = gc

    # Single pass over finalized integer points for bounds + compiled byte length.
    x_min = x_max = coords[0]
    y_min = y_max = coords[1]
    total = 12 + 2 * len(end_pts)
    px = 0
    py = 0
    last_flag = -1
    repeat = 0
    idx = 0
    for f in flags:
        ix = coords[idx]
        iy = coords[idx + 1]
        idx += 2
        if ix < x_min:
            x_min = ix
        elif ix > x_max:
            x_max = ix
        if iy < y_min:
            y_min = iy
        elif iy > y_max:
            y_max = iy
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

    glyph.xMin = x_min
    glyph.yMin = y_min
    glyph.xMax = x_max
    glyph.yMax = y_max
    return glyph, total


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
    glyph_set = None
    w = stroke_width(delta, font["head"].unitsPerEm)
    half_w = w / 2
    round_w = round(w)

    # Pass 1: snapshot every outline (components decomposed) BEFORE anything is modified.
    # A composite drawn after its base glyph would otherwise be thickened twice.
    paths: dict[str, tuple[pathops.Path, int]] = {}
    for name in font.getGlyphOrder():
        glyph = glyf.glyphs[name]
        # Capture raw compiled length before expand()/draw() unpacks the glyph.
        before = _compiled_glyph_bytes(glyph)
        if getattr(glyph, "data", None) is None and glyph.numberOfContours == 0:
            continue
        glyph.expand(glyf)
        if glyph.numberOfContours == 0:
            continue
        path = None
        if glyph.numberOfContours > 0:
            offset = hmtx[name][1] - glyph.xMin if hasattr(glyph, "xMin") else 0
            path = _simple_glyph_to_path(glyph, offset)
        if path is None:
            if glyph_set is None:
                glyph_set = font.getGlyphSet()
            path = pathops.Path()
            glyph_set[name].draw(path.getPen(glyphSet=glyph_set))
        if path:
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
        glyph, after = _path_to_glyph_and_bytes(result, half_w, glyf)
        glyf.glyphs[name] = glyph
        advance, _ = hmtx[name]
        hmtx[name] = (advance + round_w, glyph.xMin)
        summary.added_bytes += after - before
    font["hhea"].advanceWidthMax = max(a for a, _ in hmtx.metrics.values())
    return summary
