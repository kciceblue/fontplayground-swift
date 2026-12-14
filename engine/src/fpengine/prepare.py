"""Turn one material into a merge-ready TrueType part."""

from __future__ import annotations

import re
import struct
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path

from fontTools.fontBuilder import FontBuilder
from fontTools.misc.fixedTools import otRound
from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.subset import Options, Subsetter
from fontTools.ttLib import TTFont, TTLibError, newTable
from fontTools.ttLib.scaleUpem import ScalerVisitor, scale_upem
from fontTools.ttLib.tables._c_m_a_p import CmapSubtable
from fontTools.ttLib.tables._g_l_y_f import (
    SCALE_COMPONENT_OFFSET_DEFAULT,
    SCALED_COMPONENT_OFFSET,
    UNSCALED_COMPONENT_OFFSET,
    Glyph,
    GlyphComponent,
    GlyphCoordinates,
    flagRepeat,
    flagXsame,
    flagXShort,
    flagYsame,
    flagYShort,
)
from fontTools.ttLib.tables._p_o_s_t import standardGlyphOrder
from fontTools.ttLib.tables.otBase import USE_HARFBUZZ_REPACKER
from fontTools.varLib.instancer import instantiateVariableFont

from fpengine.face import FontFace, script_tags, source_notices
from fpengine.kern import has_kern_feature, kern_to_gpos
from fpengine.shaping import SCRIPT_SHAPING, explain_unshaped, join_names, responsible_scripts
from fpengine.spec import ForgeError, Issue, MaterialSpec
from fpengine.synth_bold import embolden

KEEP_TABLES = {
    "head",
    "hhea",
    "maxp",
    "OS/2",
    "hmtx",
    "cmap",
    "loca",
    "glyf",
    "name",
    "post",
    "GSUB",
    "GPOS",
    "GDEF",
    "kern",
}
PREPARE_TABLES = frozenset(KEEP_TABLES | {"CFF "})
VARIATION_TABLES = frozenset({"fvar", "gvar", "avar", "HVAR", "VVAR", "MVAR", "STAT", "vhea", "vmtx"})
BITMAP_TABLES = frozenset({"EBDT", "EBLC", "EBSC", "bdat", "bloc", "bhed"})
MAX_UPEM = 16384
FORMAT4_MAX_BYTES = 65535
_STANDARD_GLYPH_ORDER = frozenset(standardGlyphOrder)
_POST_FORMAT2_MAX_EXTRA_NAMES = 65536 - len(standardGlyphOrder)
_GLYPH_HEADER = struct.Struct(">hhhhh")
_UINT16_BE = struct.Struct(">H")
_INT16_BE = struct.Struct(">h")
_MAX_COMPOSITE_POINTS = 65535


@dataclass
class PreparedFont:
    path: str
    upem: int
    warnings: list[str] = field(default_factory=list)
    issues: list[Issue] = field(default_factory=list)
    dropped_tables: list[str] = field(default_factory=list)
    bold_added_bytes: int = 0
    aat_losses: frozenset[str] = frozenset()
    notices: tuple[tuple[int, str], ...] = ()  # the source's copyright and licence notices (face.source_notices)


def _note(warnings: list[str], issues: list[Issue], code: str, note: str, index: int, display_name: str) -> None:
    """Every per-material issue is also a human-readable note (the text report stays complete)."""
    warnings.append(note)
    issues.append(Issue(code, "warning", index, None, f"{display_name}: {note}"))


def load_face(material: MaterialSpec) -> TTFont:
    face = material.face
    return TTFont(face.path, fontNumber=face.index if face.is_collection else -1)


def ensure_os2(font: TTFont) -> bool:
    """ENGINE-M1: derive missing metrics before the subsetter, instancer and merger need them."""
    if "OS/2" in font:
        return False
    head, hhea = font["head"], font["hhea"]
    upem = head.unitsPerEm
    cmap = font.getBestCmap() or {}
    glyph_set = font.getGlyphSet()

    def height(codepoint: int) -> int:
        glyph_name = cmap.get(codepoint)
        if glyph_name is None:
            return 0
        pen = BoundsPen(glyph_set)
        glyph_set[glyph_name].draw(pen)
        return round(pen.bounds[3]) if pen.bounds is not None else 0

    x_height, cap_height = height(0x78), height(0x48)
    selection = (0x01 if head.macStyle & 2 else 0) | (0x20 if head.macStyle & 1 else 0)
    underline = font["post"].underlineThickness if "post" in font else 0
    FontBuilder(font=font).setupOS2(
        version=4,
        usWeightClass=700 if head.macStyle & 1 else 400,
        usWidthClass=5,
        fsType=0,
        fsSelection=selection or 0x40,
        achVendID="NONE",
        sTypoAscender=hhea.ascent,
        sTypoDescender=hhea.descent,
        sTypoLineGap=hhea.lineGap,
        usWinAscent=max(hhea.ascent, head.yMax, 0),
        usWinDescent=max(-hhea.descent, -head.yMin, 0),
        sxHeight=x_height,
        sCapHeight=cap_height,
        ySubscriptXSize=round(upem * 0.65),
        ySuperscriptXSize=round(upem * 0.65),
        ySubscriptYSize=round(upem * 0.6),
        ySuperscriptYSize=round(upem * 0.6),
        ySubscriptXOffset=0,
        ySuperscriptXOffset=0,
        ySubscriptYOffset=round(upem * 0.075),
        ySuperscriptYOffset=round(upem * 0.35),
        yStrikeoutSize=underline if underline > 0 else round(upem * 0.05),
        yStrikeoutPosition=round(x_height * 0.6) if x_height else round(upem * 0.22),
        ulCodePageRange1=0,
        ulCodePageRange2=0,
        usDefaultChar=0,
        usBreakChar=32,
        usMaxContext=0,
    )
    return True


def refuse_lost_mark_positioning(face: FontFace, codepoints, material_index: int | None = None) -> None:
    """Assigned marks that were planned on this face only because of its GPOS can't survive dropping it."""
    assigned = set(codepoints)
    needed = explain_unshaped(face.codepoints, face.ot_gsub, ())
    lost = {cp: code for cp, code in needed.items() if cp in assigned and cp not in face.unshaped}
    if lost:
        names = join_names(SCRIPT_SHAPING[code].name for code in responsible_scripts(lost))
        raise ForgeError(
            "prepare",
            face.display_name,
            f"{names} marks need this font's positioning rules, but its variable positioning data (GPOS) is "
            f"broken and has to be dropped. Let another font draw {names}.",
            material_index=material_index,
        )


def instance_variable(font: TTFont, weight: int | None) -> TTFont:
    fvar = font["fvar"]
    limits = {a.axisTag: a.defaultValue for a in fvar.axes}
    if weight is not None and "wght" in limits:
        a = next(a for a in fvar.axes if a.axisTag == "wght")
        limits["wght"] = min(max(weight, a.minValue), a.maxValue)
    return instantiateVariableFont(font, limits, inplace=True)


def subset_options() -> Options:
    o = Options()
    o.layout_features = ["*"]
    o.hinting = False
    o.notdef_outline = True
    o.glyph_names = True
    o.desubroutinize = True
    o.name_IDs = ["*"]
    o.name_legacy = True
    o.name_languages = ["*"]
    # ENGINE-M2: final_subset also needs to avoid Apple's bitmap table readers.
    o.drop_tables = list(dict.fromkeys([*o.drop_tables, "DSIG", "bdat", "bloc", "bhed"]))
    return o


def drop_unused_tables(font: TTFont, keep_variation: bool = False) -> list[str]:
    """Remove tables preparation cannot use without decompiling their potentially malformed data."""
    # ENGINE-M2: the subsetter would otherwise try Apple's bloc data with the EBLC reader.
    allowed = PREPARE_TABLES | VARIATION_TABLES if keep_variation else PREPARE_TABLES
    dropped = sorted(tag for tag in font.keys() if tag != "GlyphOrder" and tag not in allowed)
    for tag in dropped:
        del font[tag]
    return dropped


DROPPED_FEATURES = frozenset({"locl"})
ALWAYS_DROPPED = frozenset({"aalt"})
DISCRETIONARY_FEATURES = frozenset(
    {
        "salt",
        "swsh",
        "cswh",
        "titl",
        "ornm",
        "nalt",
        "hist",
        "smpl",
        "trad",
        "tnam",
        "jp78",
        "jp83",
        "jp90",
        "jp04",
        "hojo",
        "nlck",
        "expt",
        "dlig",
        "hlig",
    }
)
_SS_CV = re.compile(r"ss(0[1-9]|1[0-9]|20)|cv(0[1-9]|[1-9][0-9])")


def is_discretionary(tag: str) -> bool:
    """Keep default-on shaping features even when they share a locale lookup."""
    return tag in DISCRETIONARY_FEATURES or _SS_CV.fullmatch(tag) is not None


def kept_features(font: TTFont) -> list[str]:
    """ENGINE-3: exclude locale aliases and palette alternates from glyph closure."""
    tags: set[str] = set()
    drop: set[str] = set()
    for table in ("GSUB", "GPOS"):
        if table not in font or not getattr(font[table].table, "FeatureList", None):
            continue
        records = font[table].table.FeatureList.FeatureRecord
        tags.update(record.FeatureTag for record in records)
        # GSUB and GPOS have separate lookup index spaces.
        dropped_lookups = {
            index
            for record in records
            if record.FeatureTag in DROPPED_FEATURES
            for index in record.Feature.LookupListIndex
        }
        drop.update(
            record.FeatureTag
            for record in records
            if is_discretionary(record.FeatureTag) and dropped_lookups.intersection(record.Feature.LookupListIndex)
        )
    return sorted(tags - DROPPED_FEATURES - ALWAYS_DROPPED - drop)


def disable_hb_repacker(font: TTFont) -> None:
    """ENGINE-3: avoid HarfBuzz's overflow/repack loop on large Apple layout tables."""
    font.cfg[USE_HARFBUZZ_REPACKER] = False


def sync_bounds_from_headers(font: TTFont) -> None:
    """Recompute head bounds, head.flags bit 1, and hhea extents from glyf headers without expanding outlines."""
    if "glyf" not in font or "hmtx" not in font:
        return
    glyf = font["glyf"]
    hmtx = font["hmtx"]
    head = font["head"]
    hhea = font["hhea"]
    hhea.advanceWidthMax = max((adv for adv, _ in hmtx.metrics.values()), default=0)

    has_bounds = False
    x_min = y_min = x_max = y_max = 0
    min_lsb = min_rsb = x_max_extent = 0
    all_xmin_is_lsb = True
    glyphs = glyf.glyphs
    metrics = hmtx.metrics
    unpack_header = _GLYPH_HEADER.unpack_from

    for name in font.getGlyphOrder():
        g = glyphs[name]
        data = getattr(g, "data", None)
        if data is not None:
            if len(data) < 10:
                continue
            n_contours, gx_min, gy_min, gx_max, gy_max = unpack_header(data)
            if n_contours == 0:
                continue
        else:
            if g.numberOfContours == 0:
                continue
            if not hasattr(g, "xMax"):
                g.recalcBounds(glyf)
            gx_min, gy_min, gx_max, gy_max = g.xMin, g.yMin, g.xMax, g.yMax

        advance, lsb = metrics[name]
        if lsb != gx_min:
            all_xmin_is_lsb = False
        bounds_width = gx_max - gx_min
        rsb = advance - lsb - bounds_width
        extent = lsb + bounds_width
        if not has_bounds:
            has_bounds = True
            x_min, y_min, x_max, y_max = gx_min, gy_min, gx_max, gy_max
            min_lsb, min_rsb, x_max_extent = lsb, rsb, extent
        else:
            if gx_min < x_min:
                x_min = gx_min
            if gy_min < y_min:
                y_min = gy_min
            if gx_max > x_max:
                x_max = gx_max
            if gy_max > y_max:
                y_max = gy_max
            if lsb < min_lsb:
                min_lsb = lsb
            if rsb < min_rsb:
                min_rsb = rsb
            if extent > x_max_extent:
                x_max_extent = extent

    if has_bounds:
        head.xMin, head.yMin, head.xMax, head.yMax = x_min, y_min, x_max, y_max
        hhea.minLeftSideBearing = min_lsb
        hhea.minRightSideBearing = min_rsb
        hhea.xMaxExtent = x_max_extent
    else:
        head.xMin = head.yMin = head.xMax = head.yMax = 0
        hhea.minLeftSideBearing = 0
        hhea.minRightSideBearing = 0
        hhea.xMaxExtent = 0

    if all_xmin_is_lsb:
        head.flags |= 0x2
    else:
        head.flags &= ~0x2


def _raw_simple_glyph_bounds(data: bytes, n_contours: int) -> tuple[int, int, int, int, int]:
    """Decode raw simple-glyph deltas to compute exact (xMin, yMin, xMax, yMax, nPoints) without expanding."""
    end_pts_end = 10 + 2 * n_contours
    if len(data) < end_pts_end + 2:
        raise TTLibError("truncated glyph contour data")
    n_points = _UINT16_BE.unpack_from(data, end_pts_end - 2)[0] + 1
    instr_len = _UINT16_BE.unpack_from(data, end_pts_end)[0]
    pos = end_pts_end + 2 + instr_len

    runs: list[tuple[int, int]] = []
    x_data_len = 0
    y_data_len = 0
    j = 0
    while j < n_points:
        if pos >= len(data):
            raise TTLibError("truncated glyph flags")
        flag = data[pos]
        pos += 1
        if flag & flagRepeat:
            if pos >= len(data):
                raise TTLibError("truncated glyph flag repeat")
            repeat = data[pos] + 1
            pos += 1
        else:
            repeat = 1
        if flag & flagXShort:
            x_data_len += repeat
        elif not (flag & flagXsame):
            x_data_len += 2 * repeat
        if flag & flagYShort:
            y_data_len += repeat
        elif not (flag & flagYsame):
            y_data_len += 2 * repeat
        runs.append((flag, repeat))
        j += repeat
    if j != n_points:
        raise TTLibError("bad glyph flags")
    # A short slice silently produces a smaller sum for repeated deltas.
    if pos + x_data_len + y_data_len > len(data):
        raise TTLibError("truncated glyph coordinate data")

    unpack_h = _INT16_BE.unpack_from
    x_pos = pos
    y_pos = pos + x_data_len

    x = 0
    x_min = x_max = 0
    first_x = True
    for flag, repeat in runs:
        if flag & flagXShort:
            if flag & flagXsame:
                if first_x:
                    x = data[x_pos]
                    x_min = x
                    if repeat > 1:
                        x += sum(data[x_pos + 1 : x_pos + repeat])
                    x_max = x
                    first_x = False
                else:
                    x += data[x_pos] if repeat == 1 else sum(data[x_pos : x_pos + repeat])
                    if x > x_max:
                        x_max = x
            else:
                if first_x:
                    x = -data[x_pos]
                    x_max = x
                    if repeat > 1:
                        x -= sum(data[x_pos + 1 : x_pos + repeat])
                    x_min = x
                    first_x = False
                else:
                    x -= data[x_pos] if repeat == 1 else sum(data[x_pos : x_pos + repeat])
                    if x < x_min:
                        x_min = x
            x_pos += repeat
        elif flag & flagXsame:
            if first_x:
                x_min = x_max = 0
                first_x = False
        elif repeat == 1:
            x += unpack_h(data, x_pos)[0]
            x_pos += 2
            if first_x:
                x_min = x_max = x
                first_x = False
            elif x < x_min:
                x_min = x
            elif x > x_max:
                x_max = x
        else:
            for dx in struct.unpack_from(f">{repeat}h", data, x_pos):
                x += dx
                if first_x:
                    x_min = x_max = x
                    first_x = False
                elif x < x_min:
                    x_min = x
                elif x > x_max:
                    x_max = x
            x_pos += 2 * repeat

    y = 0
    y_min = y_max = 0
    first_y = True
    for flag, repeat in runs:
        if flag & flagYShort:
            if flag & flagYsame:
                if first_y:
                    y = data[y_pos]
                    y_min = y
                    if repeat > 1:
                        y += sum(data[y_pos + 1 : y_pos + repeat])
                    y_max = y
                    first_y = False
                else:
                    y += data[y_pos] if repeat == 1 else sum(data[y_pos : y_pos + repeat])
                    if y > y_max:
                        y_max = y
            else:
                if first_y:
                    y = -data[y_pos]
                    y_max = y
                    if repeat > 1:
                        y -= sum(data[y_pos + 1 : y_pos + repeat])
                    y_min = y
                    first_y = False
                else:
                    y -= data[y_pos] if repeat == 1 else sum(data[y_pos : y_pos + repeat])
                    if y < y_min:
                        y_min = y
            y_pos += repeat
        elif flag & flagYsame:
            if first_y:
                y_min = y_max = 0
                first_y = False
        elif repeat == 1:
            y += unpack_h(data, y_pos)[0]
            y_pos += 2
            if first_y:
                y_min = y_max = y
                first_y = False
            elif y < y_min:
                y_min = y
            elif y > y_max:
                y_max = y
        else:
            for dy in struct.unpack_from(f">{repeat}h", data, y_pos):
                y += dy
                if first_y:
                    y_min = y_max = y
                    first_y = False
                elif y < y_min:
                    y_min = y
                elif y > y_max:
                    y_max = y
            y_pos += 2 * repeat

    return x_min, y_min, x_max, y_max, n_points


def _decompile_raw_components(data: bytes, glyf) -> list[GlyphComponent]:
    """Parse composite components from raw glyf bytes without expanding any glyph."""
    components: list[GlyphComponent] = []
    comp_data = data[10:]
    more = 1
    while more:
        component = GlyphComponent()
        more, _, comp_data = component.decompile(comp_data, glyf)
        components.append(component)
    return components


def _temporary_glyph_coordinates(
    name: str,
    glyf,
    components_by_name: dict[str, list[GlyphComponent]],
    coords_cache: dict[str, tuple[GlyphCoordinates, bool]],
    visiting: set[str],
) -> tuple[GlyphCoordinates, bool]:
    """Decode coordinates for transformed or point-matched composites without expanding raw glyphs."""
    cached = coords_cache.get(name)
    if cached is not None:
        return cached
    if name in visiting:
        raise TTLibError(f"glyph '{name}' contains a recursive component reference")

    g = glyf.glyphs[name]
    data = getattr(g, "data", None)
    if data is not None:
        if len(data) < 10:
            result = (GlyphCoordinates(), False)
            coords_cache[name] = result
            return result
        n_contours = _INT16_BE.unpack_from(data, 0)[0]
        if n_contours == 0:
            result = (GlyphCoordinates(), False)
            coords_cache[name] = result
            return result
        if n_contours > 0:
            temp = Glyph()
            temp.numberOfContours = n_contours
            temp.decompileCoordinates(data[10:])
            result = (temp.coordinates, True)
            coords_cache[name] = result
            return result
        components = components_by_name.get(name)
        if components is None:
            components = _decompile_raw_components(data, glyf)
            components_by_name[name] = components
    else:
        if g.numberOfContours == 0:
            result = (GlyphCoordinates(), False)
            coords_cache[name] = result
            return result
        if g.numberOfContours > 0:
            result = (g.coordinates, True)
            coords_cache[name] = result
            return result
        components = g.components

    visiting.add(name)
    try:
        all_coords = GlyphCoordinates()
        for compo in components:
            comp_name = compo.glyphName
            comp_coords, is_simple = _temporary_glyph_coordinates(
                comp_name, glyf, components_by_name, coords_cache, visiting
            )
            coordinates = GlyphCoordinates(comp_coords)
            if is_simple:
                coordinates.toInt(round=otRound)
            if hasattr(compo, "firstPt"):
                if hasattr(compo, "transform"):
                    coordinates.transform(compo.transform)
                x1, y1 = all_coords[compo.firstPt]
                x2, y2 = coordinates[compo.secondPt]
                coordinates.translate((x1 - x2, y1 - y2))
            else:
                move = (otRound(compo.x), otRound(compo.y))
                if not hasattr(compo, "transform"):
                    coordinates.translate(move)
                else:
                    apple_way = compo.flags & SCALED_COMPONENT_OFFSET
                    ms_way = compo.flags & UNSCALED_COMPONENT_OFFSET
                    assert not (apple_way and ms_way)
                    scale_component_offset = (
                        bool(apple_way) if (apple_way or ms_way) else bool(SCALE_COMPONENT_OFFSET_DEFAULT)
                    )
                    if scale_component_offset:
                        coordinates.translate(move)
                        coordinates.transform(compo.transform)
                    else:
                        coordinates.transform(compo.transform)
                        coordinates.translate(move)
            all_coords.extend(coordinates)
            if len(all_coords) > _MAX_COMPOSITE_POINTS:
                raise TTLibError(
                    f"composite glyph with component '{comp_name}' has more than {_MAX_COMPOSITE_POINTS} points"
                )
    finally:
        visiting.remove(name)

    return all_coords, False


def repair_bounds_and_maxp(font: TTFont) -> None:
    """Repair glyf headers, head bounds/flags, hhea extents, and maxp limits in place without expanding raw glyphs."""
    if "glyf" not in font or "hmtx" not in font:
        return
    glyf = font["glyf"]
    hmtx = font["hmtx"]
    head = font["head"]
    hhea = font["hhea"]
    maxp = font["maxp"]
    order = font.getGlyphOrder()
    glyphs = glyf.glyphs
    metrics = hmtx.metrics
    unpack_header = _GLYPH_HEADER.unpack_from
    pack_header = _GLYPH_HEADER.pack

    hhea.advanceWidthMax = max((adv for adv, _ in metrics.values()), default=0)

    # Resolved per-glyph info:
    #   (kind, bounds, n_points, n_contours, comp_elements, comp_depth)
    # where kind is 0 (empty), 1 (simple), or -1 (composite).
    resolved: dict[str, tuple[int, tuple[int, int, int, int] | None, int, int, int, int]] = {}
    components_by_name: dict[str, list[GlyphComponent]] = {}
    visiting: set[str] = set()

    def resolve(name: str) -> tuple[int, tuple[int, int, int, int] | None, int, int, int, int]:
        cached = resolved.get(name)
        if cached is not None:
            return cached
        if name in visiting:
            raise TTLibError(f"glyph '{name}' contains a recursive component reference")

        g = glyphs[name]
        data = getattr(g, "data", None)
        if data is not None:
            if len(data) < 10:
                if data:
                    raise TTLibError(f"truncated glyph header for '{name}'")
                info = (0, None, 0, 0, 0, 0)
                resolved[name] = info
                return info
            n_contours, hdr_x_min, hdr_y_min, hdr_x_max, hdr_y_max = unpack_header(data)
            if n_contours == 0:
                # A recalculating save discards empty records, including any stale header bounds.
                g.data = b""
                info = (0, None, 0, 0, 0, 0)
                resolved[name] = info
                return info
            if n_contours > 0:
                gx_min, gy_min, gx_max, gy_max, n_points = _raw_simple_glyph_bounds(data, n_contours)
                if (gx_min, gy_min, gx_max, gy_max) != (hdr_x_min, hdr_y_min, hdr_x_max, hdr_y_max):
                    g.data = pack_header(n_contours, gx_min, gy_min, gx_max, gy_max) + bytes(data[10:])
                info = (1, (gx_min, gy_min, gx_max, gy_max), n_points, n_contours, 0, 0)
                resolved[name] = info
                return info
            components = _decompile_raw_components(data, glyf)
            components_by_name[name] = components
        else:
            n_contours = g.numberOfContours
            if n_contours == 0:
                info = (0, None, 0, 0, 0, 0)
                resolved[name] = info
                return info
            if n_contours > 0:
                gx_min, gy_min, gx_max, gy_max = g.coordinates.calcIntBounds()
                g.xMin, g.yMin, g.xMax, g.yMax = gx_min, gy_min, gx_max, gy_max
                n_points, n_c = g.getMaxpValues()
                info = (1, (gx_min, gy_min, gx_max, gy_max), n_points, n_c, 0, 0)
                resolved[name] = info
                return info
            components = g.components

        # Composite glyph (n_contours < 0).
        visiting.add(name)
        try:
            comp_points = 0
            comp_contours = 0
            comp_depth = 1
            only_int_translate = True
            for compo in components:
                if not compo._hasOnlyIntegerTranslate():
                    only_int_translate = False
                c_kind, _, c_pts, c_cnts, _, c_depth = resolve(compo.glyphName)
                if c_kind == 0:
                    continue
                comp_points += c_pts
                comp_contours += c_cnts
                if comp_points > _MAX_COMPOSITE_POINTS or comp_contours > 65535:
                    raise TTLibError(f"composite glyph '{name}' exceeds maxp limits")
                if c_kind < 0:
                    depth = 1 + c_depth
                    if depth > comp_depth:
                        comp_depth = depth

            if only_int_translate:
                has_comp_bounds = False
                gx_min = gy_min = gx_max = gy_max = 0
                for compo in components:
                    _, c_bounds, _, _, _, _ = resolved[compo.glyphName]
                    if c_bounds is None:
                        continue
                    cx_min, cy_min, cx_max, cy_max = c_bounds
                    if cx_min == cx_max and cy_min == cy_max:
                        continue
                    dx = int(compo.x)
                    dy = int(compo.y)
                    tx_min, ty_min, tx_max, ty_max = cx_min + dx, cy_min + dy, cx_max + dx, cy_max + dy
                    if not has_comp_bounds:
                        has_comp_bounds = True
                        gx_min, gy_min, gx_max, gy_max = tx_min, ty_min, tx_max, ty_max
                    else:
                        if tx_min < gx_min:
                            gx_min = tx_min
                        if ty_min < gy_min:
                            gy_min = ty_min
                        if tx_max > gx_max:
                            gx_max = tx_max
                        if ty_max > gy_max:
                            gy_max = ty_max
                if not has_comp_bounds:
                    gx_min = gy_min = gx_max = gy_max = 0
            else:
                # Cache simple components only for this outline. Flattened coordinates can dwarf
                # the original font when many transformed glyphs share the same base.
                coords, _ = _temporary_glyph_coordinates(name, glyf, components_by_name, {}, set())
                gx_min, gy_min, gx_max, gy_max = coords.calcIntBounds()
        finally:
            visiting.remove(name)

        if data is not None:
            if (gx_min, gy_min, gx_max, gy_max) != (hdr_x_min, hdr_y_min, hdr_x_max, hdr_y_max):
                g.data = pack_header(n_contours, gx_min, gy_min, gx_max, gy_max) + bytes(data[10:])
        else:
            g.xMin, g.yMin, g.xMax, g.yMax = gx_min, gy_min, gx_max, gy_max

        info = (-1, (gx_min, gy_min, gx_max, gy_max), comp_points, comp_contours, len(components), comp_depth)
        resolved[name] = info
        return info

    has_bounds = False
    x_min = y_min = x_max = y_max = 0
    min_lsb = min_rsb = x_max_extent = 0
    all_xmin_is_lsb = True
    max_points = 0
    max_contours = 0
    max_composite_points = 0
    max_composite_contours = 0
    max_component_elements = 0
    max_component_depth = 0

    for name in order:
        kind, bounds, n_points, n_contours, comp_elements, comp_depth = resolve(name)
        if kind == 0 or bounds is None:
            continue
        gx_min, gy_min, gx_max, gy_max = bounds
        advance, lsb = metrics[name]
        if lsb != gx_min:
            all_xmin_is_lsb = False
        bounds_width = gx_max - gx_min
        rsb = advance - lsb - bounds_width
        extent = lsb + bounds_width
        if not has_bounds:
            has_bounds = True
            x_min, y_min, x_max, y_max = gx_min, gy_min, gx_max, gy_max
            min_lsb, min_rsb, x_max_extent = lsb, rsb, extent
        else:
            if gx_min < x_min:
                x_min = gx_min
            if gy_min < y_min:
                y_min = gy_min
            if gx_max > x_max:
                x_max = gx_max
            if gy_max > y_max:
                y_max = gy_max
            if lsb < min_lsb:
                min_lsb = lsb
            if rsb < min_rsb:
                min_rsb = rsb
            if extent > x_max_extent:
                x_max_extent = extent

        if kind > 0:
            if n_points > max_points:
                max_points = n_points
            if n_contours > max_contours:
                max_contours = n_contours
        else:
            if n_points > max_composite_points:
                max_composite_points = n_points
            if n_contours > max_composite_contours:
                max_composite_contours = n_contours
            if comp_elements > max_component_elements:
                max_component_elements = comp_elements
            if comp_depth > max_component_depth:
                max_component_depth = comp_depth

    if has_bounds:
        head.xMin, head.yMin, head.xMax, head.yMax = x_min, y_min, x_max, y_max
        hhea.minLeftSideBearing = min_lsb
        hhea.minRightSideBearing = min_rsb
        hhea.xMaxExtent = x_max_extent
    else:
        head.xMin = head.yMin = head.xMax = head.yMax = 0
        hhea.minLeftSideBearing = 0
        hhea.minRightSideBearing = 0
        hhea.xMaxExtent = 0

    if all_xmin_is_lsb:
        head.flags |= 0x2
    else:
        head.flags &= ~0x2

    maxp.numGlyphs = len(order)
    if maxp.tableVersion != 0x00005000:
        maxp.maxPoints = max_points
        maxp.maxContours = max_contours
        maxp.maxCompositePoints = max_composite_points
        maxp.maxCompositeContours = max_composite_contours
        maxp.maxComponentElements = max_component_elements
        maxp.maxComponentDepth = max_component_depth


def _has_feature_variations(font: TTFont) -> bool:
    for tag in ("GSUB", "GPOS"):
        if tag in font:
            fv = getattr(font[tag].table, "FeatureVariations", None)
            if fv is not None and getattr(fv, "FeatureVariationRecord", None):
                return True
    return False


def _desubroutinize_cff_only(font: TTFont, _options) -> bool:
    """Stand-in for the 'CFF ' table's prune_post_subset while preparing.

    cff_to_glyf() redraws the outlines and deletes 'CFF ', so hint removal, unused-subroutine and FDArray pruning are
    wasted work. Desubroutinizing stays: it cuts each glyph at its first endchar, including one inside a subroutine,
    and T2CharString.draw() would otherwise keep drawing the caller's operators after it.
    """
    font["CFF "].cff.desubroutinize()
    return True


def _keep_name_table(_font: TTFont, _options) -> bool:
    """Skip NameRecordVisitor during subsetting: notices are read beforehand and set_names() rebuilds 'name'."""
    return True


def subset_font(font: TTFont, codepoints, *, layout_features: Sequence[str] | None = None) -> None:
    options = subset_options()
    options.layout_features = kept_features(font) if layout_features is None else list(layout_features)
    s = Subsetter(options)
    s.populate(unicodes=sorted(codepoints))
    cff = font["CFF "] if "CFF " in font else None
    if cff is not None:
        cff.prune_post_subset = _desubroutinize_cff_only
    name = font["name"] if "name" in font else None
    # The normal visitor drops unreferenced custom records, which can otherwise overflow the
    # prepared part's 16-bit name offsets when overlapping source strings are serialized.
    if name is not None and all(record.nameID < 256 for record in name.names):
        name.prune_post_subset = _keep_name_table
    try:
        s.subset(font)
    finally:
        if cff is not None and "prune_post_subset" in cff.__dict__:
            del cff.prune_post_subset
        if name is not None and "prune_post_subset" in name.__dict__:
            del name.prune_post_subset


def _subset_and_instance_variable(font: TTFont, codepoints, weight: int | None) -> TTFont:
    if _has_feature_variations(font):
        # Keep every layout feature until FeatureVariations resolve at the requested weight, then apply
        # kept_features() on the static lookups and prune glyphs only reachable at other axis positions.
        subset_font(font, codepoints, layout_features=["*"])
        font = instance_variable(font, weight)
        subset_font(font, codepoints)
        return font
    subset_font(font, codepoints)
    return instance_variable(font, weight)


def build_unicode_cmap(
    font: TTFont, best: Mapping[int, str], uvs: Sequence[CmapSubtable]
) -> tuple[list[CmapSubtable], int]:
    """Build merger-readable Unicode subtables; return their format 4 omission count."""
    # Format 4 reserves U+FFFF for its end-of-table sentinel, so a real U+FFFF mapping lives only in format 12.
    bmp = sorted(cp for cp in best if cp < 0xFFFF)

    def format4(prefix_length: int) -> CmapSubtable:
        table = CmapSubtable.newSubtable(4)
        table.platformID, table.platEncID, table.language = 3, 1, 0
        table.cmap = {cp: best[cp] for cp in bmp[:prefix_length]}
        return table

    def fits(table: CmapSubtable) -> bool:
        try:
            return len(table.compile(font)) <= FORMAT4_MAX_BYTES
        except struct.error:  # N-1: the compiler packs the uint16 length before returning it.
            return False

    basic = format4(len(bmp))
    kept = len(bmp)
    if not fits(basic):
        # N-1: keep the largest deterministic prefix; format 12 carries every mapping.
        lo, hi = 0, len(bmp) - 1
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if fits(format4(mid)):
                lo = mid
            else:
                hi = mid - 1
        kept = lo
        basic = format4(kept)
    omitted = sum(1 for cp in best if cp <= 0xFFFF) - kept
    tables = [basic]
    if omitted or any(cp > 0xFFFF for cp in best):
        full = CmapSubtable.newSubtable(12)
        full.platformID, full.platEncID, full.language = 3, 10, 0
        full.cmap = dict(best)
        tables.append(full)
    for table in uvs:
        table.platformID, table.platEncID = 0, 5
        tables.append(table)
    return tables, omitted


def normalize_cmap(font: TTFont) -> int:
    """ENGINE-1: preserve Apple's Unicode maps in encodings the merger understands."""
    cmap = font["cmap"]
    tables, omitted = build_unicode_cmap(
        font, font.getBestCmap() or {}, [table for table in cmap.tables if table.format == 14]
    )
    cmap.tableVersion = 0
    cmap.tables = tables
    return omitted


def cff_to_glyf(font: TTFont) -> None:
    """Replace CFF outlines with TrueType quadratic outlines.

    Adapted from fontTools Snippets/otf2ttf.py, Copyright (c) 2017 Just van Rossum, MIT License
    (https://github.com/fonttools/fonttools/blob/main/Snippets/otf2ttf.py).
    """
    upem = font["head"].unitsPerEm
    glyph_set = font.getGlyphSet()
    order = font.getGlyphOrder()
    glyf = newTable("glyf")
    glyf.glyphOrder = order
    glyf.glyphs = {}
    for name in order:
        tt_pen = TTGlyphPen(glyph_set)
        glyph_set[name].draw(Cu2QuPen(tt_pen, max_err=upem / 1000, reverse_direction=True))
        glyf.glyphs[name] = tt_pen.glyph()
    font["loca"] = newTable("loca")
    font["glyf"] = glyf
    del font["CFF "]
    if "VORG" in font:
        del font["VORG"]
    # font.save compiles glyf, maxp and post again, so compute only what compiling them used to leave behind:
    # glyph bounds (empty glyphs keep their lsb), maxp limits and head's bbox, and the post format.
    bounds_done: set[str] = set()
    hmtx = font["hmtx"]
    for name, g in glyf.glyphs.items():
        if g.numberOfContours != 0:
            g.recalcBounds(glyf, boundsDone=bounds_done)
            hmtx[name] = (hmtx[name][0], g.xMin)
    maxp = font["maxp"] = newTable("maxp")
    maxp.tableVersion = 0x00010000
    maxp.maxZones = 1
    maxp.maxTwilightPoints = maxp.maxStorage = maxp.maxFunctionDefs = maxp.maxInstructionDefs = 0
    maxp.maxStackElements = maxp.maxSizeOfInstructions = 0
    maxp.maxComponentElements = max((len(getattr(g, "components", [])) for g in glyf.glyphs.values()), default=0)
    # Sets numGlyphs and the true point/contour/component limits (and head's bbox) from the bounds above,
    # so a later save with recalcBBoxes=False still writes correct limits.
    maxp.recalc(font)
    post = font["post"]
    post.formatType = 2.0
    post.extraNames = []
    post.mapping = {}
    post.glyphOrder = order
    # post 2.0 indexes extra names from 258 in a uint16, so more than 65,278 non-standard names overflow it.
    if (
        len(order) > _POST_FORMAT2_MAX_EXTRA_NAMES
        and len(set(order) - _STANDARD_GLYPH_ORDER) > _POST_FORMAT2_MAX_EXTRA_NAMES
    ):
        post.formatType = 3
    font.sfntVersion = "\x00\x01\x00\x00"


_SCALED_TABLE_ATTRS: tuple[tuple[str, tuple[str, ...]], ...] = (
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
    ("post", ("underlinePosition", "underlineThickness")),
)


class _CachedScalerVisitor(ScalerVisitor):
    """ScalerVisitor that caches MRO visitor lookups by concrete object type."""

    _visitors_cache: dict[type, dict] = {}

    @classmethod
    def _visitorsFor(cls, thing):
        typ = type(thing)
        cached = cls._visitors_cache.get(typ)
        if cached is not None:
            return cached
        result = super()._visitorsFor(thing)
        cls._visitors_cache[typ] = result
        return result


def _scale_table_attrs(font: TTFont, factor: float) -> None:
    round_fn = otRound
    for tag, attrs in _SCALED_TABLE_ATTRS:
        if tag not in font:
            continue
        table = font[tag]
        for attr in attrs:
            value = getattr(table, attr, None)
            if value is not None:
                setattr(table, attr, round_fn(value * factor))


def _scale_glyf(font: TTFont, factor: float) -> None:
    if "glyf" not in font:
        return
    glyf = font["glyf"]
    glyf.ensureDecompiled()
    round_fn = otRound
    for glyph in glyf.glyphs.values():
        for attr in ("xMin", "xMax", "yMin", "yMax"):
            value = getattr(glyph, attr, None)
            if value is not None:
                setattr(glyph, attr, round_fn(value * factor))
        if glyph.isComposite():
            for component in glyph.components:
                # Point-matched components carry firstPt/secondPt instead of x/y; point indices survive
                # uniform scaling unchanged (fontTools' scale_upem raises AttributeError on them).
                x = getattr(component, "x", None)
                if x is not None:
                    component.x = round_fn(x * factor)
                y = getattr(component, "y", None)
                if y is not None:
                    component.y = round_fn(y * factor)
            continue
        coordinates = getattr(glyph, "coordinates", None)
        if coordinates is not None:
            coords = coordinates.array
            for i, value in enumerate(coords):
                coords[i] = round_fn(value * factor)


def _scale_prepared_ttf(font: TTFont, factor: float) -> None:
    """Scale prepared TrueType tables directly without walking unscaled tables via TTVisitor."""
    round_fn = otRound
    _scale_table_attrs(font, factor)
    if "hmtx" in font:
        metrics = font["hmtx"].metrics
        for name, (advance, lsb) in metrics.items():
            metrics[name] = (round_fn(advance * factor), round_fn(lsb * factor))
    if "kern" in font:
        for subtable in font["kern"].kernTables:
            # Unparsed (format 2/3) subtables stay raw: the merger drops 'kern', and kerning_source
            # in prepare() already reports their loss.
            kern_table = getattr(subtable, "kernTable", None)
            if kern_table is not None:
                for pair, value in kern_table.items():
                    kern_table[pair] = round_fn(value * factor)
    _scale_glyf(font, factor)
    if "GPOS" in font or "GDEF" in font:
        visitor = _CachedScalerVisitor(factor)
        visitor.font = font
        try:
            for tag in ("GPOS", "GDEF"):
                if tag in font:
                    visitor.visit(font[tag])
        finally:
            del visitor.font


def scale_font(font: TTFont, target_upem: int, scale: float) -> bool:
    """Scale outlines and metrics by `scale`, expressed in `target_upem` units. Return whether outlines were scaled."""
    new_upem = round(target_upem * scale)
    upem = font["head"].unitsPerEm
    scaled = upem != new_upem
    if scaled:
        if set(font.keys()) - {"GlyphOrder"} <= KEEP_TABLES:
            _scale_prepared_ttf(font, new_upem / upem)
        else:
            scale_upem(font, new_upem)
    font["head"].unitsPerEm = target_upem
    return scaled


def strip_tables(font: TTFont) -> None:
    for tag in list(font.keys()):
        if tag != "GlyphOrder" and tag not in KEEP_TABLES:
            del font[tag]


def prepare(
    material: MaterialSpec,
    codepoints,
    target_upem: int,
    weight: int | None,
    scale: float,
    workdir: Path,
    index: int,
    *,
    progress: Callable[[float], None] | None = None,
) -> PreparedFont:
    face = material.face
    warnings: list[str] = []
    issues: list[Issue] = []
    bold_added_bytes = 0
    outlines_modified = False
    will_cff = face.outline == "CFF"
    will_embolden = weight is not None and not face.has_wght_axis and (weight - face.weight_class) >= 50
    will_scale = round(target_upem * scale) != face.upem
    subset_w = 0.45 if face.is_variable else 0.40
    cff_w = 0.25 if will_cff else 0.0
    bold_w = 0.35 if will_embolden else 0.0
    scale_w = 0.15 if will_scale else 0.0
    save_w = 0.25
    total_w = subset_w + cff_w + bold_w + scale_w + save_w
    done_w = 0.0

    def advance(weight_delta: float) -> None:
        nonlocal done_w
        if progress is None or weight_delta <= 0.0:
            return
        done_w = min(total_w, done_w + weight_delta)
        progress(done_w / total_w)

    font = load_face(material)
    notices = source_notices(font["name"])  # ADR-0012: read before instancing and subsetting change the font
    # ENGINE-7: inspect source capabilities before the early table filter removes AAT.
    aat_losses = set()
    if ("morx" in font or "mort" in font) and not script_tags(font, "GSUB"):
        aat_losses.add("morx")
    if "trak" in font:
        aat_losses.add("tracking")
    kerning_source = "kerx" in font or (
        "kern" in font and any(getattr(subtable, "format", 0) != 0 for subtable in font["kern"].kernTables)
    )
    synthesized = ensure_os2(font)
    if face.is_variable:
        dropped = drop_unused_tables(font, keep_variation=True)
        try:
            font = _subset_and_instance_variable(font, codepoints, weight)
        except Exception:
            # Some system fonts (e.g. Segoe UI Variable) carry GPOS variation indices that point
            # outside their VarStore; fontTools cannot subset or instance those. Retry without GPOS.
            font.close()
            refuse_lost_mark_positioning(face, codepoints, material_index=index)
            font = load_face(material)
            synthesized = ensure_os2(font) or synthesized
            if "GPOS" in font:
                del font["GPOS"]
            drop_unused_tables(font, keep_variation=True)
            try:
                font = _subset_and_instance_variable(font, codepoints, weight)
            except Exception as e:
                font.close()
                raise ForgeError(
                    "prepare",
                    face.display_name,
                    f"cannot instance this variable font: {type(e).__name__}: {e}",
                    material_index=index,
                ) from e
            warnings.append(
                "GPOS dropped: the font's variable positioning data is broken, so kerning and mark positioning are lost"
            )
        dropped = sorted(set(dropped) | set(drop_unused_tables(font)))
        outlines_modified = True
    else:
        dropped = drop_unused_tables(font)
        subset_font(font, codepoints)
    advance(subset_w)
    if synthesized:
        _note(
            warnings,
            issues,
            "os2_synthesized",
            "has no OS/2 table; one was made from its other tables, so its embedding permissions are unknown",
            index,
            face.display_name,
        )
    bitmaps = sorted(set(dropped) & BITMAP_TABLES)
    if bitmaps:
        # ENGINE-12: explain the lost bitmap strikes even though outline forging succeeds.
        note = f"embedded bitmaps ({', '.join(bitmaps)}) are not kept; the forged font draws outlines at every size"
        _note(warnings, issues, "bitmaps_dropped", note, index, face.display_name)
    normalize_cmap(font)
    kern_to_gpos(font)  # legacy 'kern' would be dropped by the merger; GPOS survives
    if kerning_source and not has_kern_feature(font):
        aat_losses.add("kerning")
    if face.outline == "CFF":
        cff_to_glyf(font)
        outlines_modified = True
        advance(cff_w)
    # Synthetic bold runs in the material's own units, before scaling, so the extra
    # stem thickness shrinks or grows together with the glyphs.
    if weight is not None and not face.has_wght_axis:
        delta = weight - face.weight_class
        if delta >= 50:
            result = embolden(font, delta)
            outlines_modified = True
            bold_added_bytes = result.added_bytes
            _note(warnings, issues, "synthetic_bold", f"synthetic bold (+{result.delta})", index, face.display_name)
            if result.skipped:
                shown = ", ".join(result.skipped[:5]) + (", …" if len(result.skipped) > 5 else "")
                note = (
                    f"{len(result.skipped):,} of {result.emboldened + len(result.skipped):,} glyphs could not be made "
                    f"bolder and keep their regular outline ({shown})"
                )
                _note(warnings, issues, "bold_glyphs_skipped", note, index, face.display_name)
            advance(bold_w)
        elif delta <= -50:
            warnings.append("cannot make lighter than source; weight left as is")
    if scale_font(font, target_upem, scale):
        outlines_modified = True
    if will_scale:
        advance(scale_w)
    strip_tables(font)
    out = Path(workdir) / f"{index}.ttf"
    try:
        disable_hb_repacker(font)
        if not outlines_modified:
            font.recalcBBoxes = False
            sync_bounds_from_headers(font)
        font.save(str(out))
        advance(save_w)
    except (struct.error, OverflowError, ValueError) as e:
        raise ForgeError(
            "prepare",
            face.display_name,
            f"scale {scale * 100:g}% pushes this font's coordinates past the TrueType limit; "
            f"use a smaller scale ({type(e).__name__}: {e})",
            material_index=index,
        ) from e
    finally:
        font.close()
    return PreparedFont(
        str(out),
        target_upem,
        warnings,
        issues,
        dropped,
        bold_added_bytes=bold_added_bytes,
        aat_losses=frozenset(aat_losses),
        notices=notices,
    )
