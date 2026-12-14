"""Merge prepared parts into one font, then set names, metrics and flags."""

from __future__ import annotations

import re
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path

from fontTools.merge import Merger
from fontTools.otlLib.maxContextCalc import maxCtxFont
from fontTools.subset import Subsetter
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables import otTables
from fontTools.ttLib.tables.otBase import BaseTable, ValueRecord

from fpengine.naming import FORGED_NOTICE as FORGED_NOTICE
from fpengine.naming import ForgeStamp, clean_name, font_revision, unique_id, version_string
from fpengine.naming import postscript_name as postscript_name
from fpengine.prepare import (
    _keep_name_table,
    disable_hb_repacker,
    normalize_cmap,
    repair_bounds_and_maxp,
    subset_options,
)
from fpengine.spec import ForgeError, ForgeSpec

STANDARD_STYLES = {"Regular", "Bold", "Italic", "Bold Italic"}
MAX_GLYPHS = 65535
LEFTOVER_TABLES = ("DSIG", "fpgm", "prep", "cvt ")
# 'name' addresses its strings with 16-bit offsets, so every record together must fit in 64 KB.
NAME_TABLE_LIMIT = 0xFFFF
_DUPLICATE_NOTDEF_RE = re.compile(r"^\.notdef\.\d+$")
_GDEF_SUBTABLE_ATTRS = (
    "GlyphClassDef",
    "AttachList",
    "LigCaretList",
    "MarkAttachClassDef",
    "MarkGlyphSetsDef",
    "VarStore",
)


def merge_fonts(paths: list[str]) -> TTFont:
    font = Merger().merge(paths)
    # Keep recalcBBoxes=False so final save avoids expanding and re-encoding raw glyf outlines;
    # finish() repairs stale glyph headers and head/hhea/maxp in place after final_subset().
    font.recalcBBoxes = False
    disable_hb_repacker(font)
    return font


def final_subset(font: TTFont, codepoints) -> None:
    """Drop every glyph not reachable from the planned code points (e.g. a duplicate .notdef)."""
    s = Subsetter(subset_options())
    s.populate(unicodes=sorted(codepoints))
    name = font["name"] if "name" in font else None
    if name is not None:
        name.prune_post_subset = _keep_name_table
    try:
        s.subset(font)
    finally:
        if name is not None and "prune_post_subset" in name.__dict__:
            del name.prune_post_subset


def _remove_glyphs(font: TTFont, drop: set[str]) -> None:
    """Remove `drop` from GlyphOrder, glyf (remapping raw composites), hmtx, post, and maxp."""
    order = font.getGlyphOrder()
    new_order = [g for g in order if g not in drop]
    glyf = font["glyf"]
    old_order = getattr(glyf, "glyphOrder", order)
    indices = [i for i, g in enumerate(old_order) if g not in drop]
    glyphmap = {old_id: new_id for new_id, old_id in enumerate(indices)}
    for g in drop:
        glyf.glyphs.pop(g, None)
    for glyph in glyf.glyphs.values():
        if hasattr(glyph, "data"):
            glyph.remapComponentsFast(glyphmap)
    glyf.glyphOrder = [g for g in old_order if g not in drop]

    if "hmtx" in font:
        metrics = font["hmtx"].metrics
        for g in drop:
            metrics.pop(g, None)

    if "post" in font:
        post = font["post"]
        if hasattr(post, "glyphOrder") and post.glyphOrder is not None:
            post.glyphOrder = [g for g in post.glyphOrder if g not in drop]
        if hasattr(post, "mapping") and isinstance(post.mapping, dict):
            for g in drop:
                post.mapping.pop(g, None)
        if hasattr(post, "extraNames") and post.extraNames is not None:
            post.extraNames = [g for g in post.extraNames if g not in drop]

    font.setGlyphOrder(new_order)
    if "maxp" in font:
        font["maxp"].numGlyphs = len(new_order)


def _ot_table_references_any(root: object, candidates: set[str]) -> bool:
    """Return True if any glyph name in `candidates` appears inside an OpenType layout table."""
    stack: list[object] = [root]
    visited: set[int] = set()
    while stack:
        obj = stack.pop()
        if obj is None or isinstance(obj, (int, float, bool, bytes, ValueRecord)):
            continue
        if isinstance(obj, str):
            if obj in candidates:
                return True
            continue
        obj_id = id(obj)
        if obj_id in visited:
            continue
        visited.add(obj_id)
        if isinstance(obj, otTables.ClassDef):
            class_defs = getattr(obj, "classDefs", None)
            if class_defs and not candidates.isdisjoint(class_defs):
                return True
            continue
        if isinstance(obj, otTables.Coverage):
            glyphs = getattr(obj, "glyphs", None)
            if glyphs and not candidates.isdisjoint(glyphs):
                return True
            continue
        if isinstance(obj, dict):
            if not candidates.isdisjoint(obj):
                return True
            for val in obj.values():
                if isinstance(val, str):
                    if val in candidates:
                        return True
                elif val is not None and not isinstance(val, (int, float, bool, bytes, ValueRecord)):
                    stack.append(val)
        elif isinstance(obj, (list, tuple, set)):
            for item in obj:
                if isinstance(item, str):
                    if item in candidates:
                        return True
                elif item is not None and not isinstance(item, (int, float, bool, bytes, ValueRecord)):
                    stack.append(item)
        elif isinstance(obj, BaseTable):
            for val in obj.__dict__.values():
                if isinstance(val, str):
                    if val in candidates:
                        return True
                elif val is not None and not isinstance(val, (int, float, bool, bytes, ValueRecord)):
                    stack.append(val)
    return False


def _cmap_has_extra_codepoints_or_refs(font: TTFont, codepoints: set[int], candidates: set[str]) -> bool:
    for table in font["cmap"].tables:
        if table.format == 14:
            for selector, entries in table.uvsDict.items():
                if selector not in codepoints:
                    return True
                for cp, glyph_name in entries:
                    if cp not in codepoints or (glyph_name is not None and glyph_name in candidates):
                        return True
        else:
            cmap = table.cmap
            if not (cmap.keys() <= codepoints):
                return True
            if candidates and not candidates.isdisjoint(cmap.values()):
                return True
    return False


def _prune_gdef_glyph_class_def(font: TTFont, drop: set[str]) -> None:
    """Delete pruned glyphs from GDEF.GlyphClassDef and drop empty GlyphClassDef/GDEF tables."""
    if "GDEF" not in font:
        return
    gdef_table = font["GDEF"].table
    glyph_class_def = getattr(gdef_table, "GlyphClassDef", None)
    if glyph_class_def is not None:
        classes = getattr(glyph_class_def, "classDefs", None)
        if classes:
            for name in drop:
                classes.pop(name, None)
        if not classes:
            gdef_table.GlyphClassDef = None
    if not any(getattr(gdef_table, attr, None) is not None for attr in _GDEF_SUBTABLE_ATTRS):
        del font["GDEF"]


def _cmap_glyphs(font: TTFont) -> set[str]:
    order = font.getGlyphOrder()
    reachable = {order[0]}
    for table in font["cmap"].tables:
        if table.format == 14:
            for entries in table.uvsDict.values():
                reachable.update(name for _, name in entries if name is not None)
        else:
            reachable.update(table.cmap.values())
    return reachable


def _include_components(font: TTFont, reachable: set[str]) -> None:
    # An emboldened composite can lose its last reference to a component after preparation.
    glyf = font["glyf"]
    pending = list(reachable)
    while pending:
        for component in glyf.glyphs[pending.pop()].getComponentNames(glyf):
            if component not in reachable:
                reachable.add(component)
                pending.append(component)


def prune_duplicate_notdefs(font: TTFont, codepoints) -> None:
    """Prune unreachable outlines directly only when layout cannot reference any of them."""
    codepoints = set(codepoints)
    # A deferred OpenType subtable can hide glyph references from the direct traversal.
    if font.lazy or "glyf" not in font or "cmap" not in font or "kern" in font:
        final_subset(font, codepoints)
        return

    order = font.getGlyphOrder()
    named_duplicates = {g for g in order[1:] if _DUPLICATE_NOTDEF_RE.fullmatch(g)}
    if _cmap_has_extra_codepoints_or_refs(font, codepoints, named_duplicates):
        final_subset(font, codepoints)
        return

    # GID zero can have any name. Synthetic bold can also orphan components of decomposed
    # glyphs, so prove reachability even when there are no conventional duplicate names.
    reachable = _cmap_glyphs(font)
    # GDEF describes shaped glyphs. Component-only outlines must survive in glyf but their
    # classes must not suppress automatic mark classification.
    unencoded = set(order) - reachable
    for tag in ("GSUB", "GPOS"):
        if tag not in font:
            continue
        layout = font[tag].table
        # The merger can concatenate feature records per script (dist, kern, dist, kern).
        # The subsetter deduplicates these and remaps script and variation feature indices.
        if features := getattr(layout, "FeatureList", None):
            tags = [record.FeatureTag for record in features.FeatureRecord]
            if tags != sorted(set(tags)):
                final_subset(font, codepoints)
                return
        # Unencoded substitution outputs need full GSUB closure, including their components.
        if unencoded and _ot_table_references_any(layout, unencoded):
            final_subset(font, codepoints)
            return

    if not unencoded:
        _prune_gdef_glyph_class_def(font, unencoded)
        return

    if "GDEF" in font:
        gdef_table = font["GDEF"].table
        for attr, val in gdef_table.__dict__.items():
            if attr != "GlyphClassDef" and _ot_table_references_any(val, unencoded):
                final_subset(font, codepoints)
                return

    # Layout fallbacks already traverse the component graph in the subsetter.
    _include_components(font, reachable)
    if not named_duplicates.isdisjoint(reachable):
        final_subset(font, codepoints)
        return

    _prune_gdef_glyph_class_def(font, unencoded)
    if drop := unencoded - reachable:
        _remove_glyphs(font, drop)


def drop_duplicate_notdefs(font: TTFont) -> None:
    """Prune by reachability, since a material's GID zero can have any name."""
    if "glyf" not in font or any(tag in font for tag in ("GSUB", "GPOS", "kern")):
        # Substitutions can produce unmapped glyphs, including a secondary missing glyph.
        final_subset(font, set(font.getBestCmap() or {}))
        return

    order = font.getGlyphOrder()
    reachable = _cmap_glyphs(font)

    # GDEF uses the shaped glyph set before component closure. An empty class definition can
    # suppress a shaper's automatic mark classification, so apply both fontTools pruning steps.
    if "GDEF" in font:
        subsetter = Subsetter(subset_options())
        subsetter.glyphs_gsubed = reachable
        gdef = font["GDEF"]
        if not gdef.subset_glyphs(subsetter) or not gdef.prune_post_subset(font, subsetter.options):
            del font["GDEF"]

    _include_components(font, reachable)
    drop = set(order) - reachable
    if not drop:
        return

    _remove_glyphs(font, drop)


def _mac_roman_safe(value: str) -> bool:
    try:
        value.encode("mac_roman")
        return True
    except UnicodeEncodeError:
        return False


def _record_bytes(value: str) -> int:
    """Room a record takes: UTF-16 in the Windows record, plus the Mac copy when it has one."""
    return len(value.encode("utf-16-be")) + (len(value) if _mac_roman_safe(value) else 0)


def notice_bytes(text: str) -> int:
    """Most room a carried notice adds: UTF-16 (Windows), a byte per character (Mac), a line break in each."""
    return len(text.encode("utf-16-be")) + len(text) + 3


def _set_name(name, name_id: int, value: str) -> None:
    name.setName(value, name_id, 3, 1, 0x409)
    if _mac_roman_safe(value):  # the Macintosh record cannot hold CJK etc.; platform 3 is enough everywhere
        name.setName(value, name_id, 1, 0, 0)


def _spec_names(spec: ForgeSpec) -> tuple[str, str, list[str]]:
    return clean_name(spec.family_name), clean_name(spec.style_name), [m.face.display_name for m in spec.materials]


def _own_names(family: str, style: str, sources: list[str], stamp: ForgeStamp) -> dict[int, str]:
    """Font Playground's own name records, before any source notice is added."""
    full = f"{family} {style}"
    records = {
        # FORGED_NOTICE must start name ID 0: is_forged() and the Swift ForgedMarker test for it.
        0: f"{FORGED_NOTICE} from: " + ", ".join(sources),
        3: unique_id(full, stamp),
        4: full,
        5: version_string(stamp),
        6: postscript_name(family, style),
    }
    if style in STANDARD_STYLES:
        records[1], records[2] = family, style
    else:
        legacy = "Bold" if "bold" in style.lower() else "Regular"
        if "italic" in style.lower() or "oblique" in style.lower():
            legacy = "Bold Italic" if legacy == "Bold" else "Italic"
        records[1], records[2], records[16], records[17] = full, legacy, family, style
    return records


def notice_budget(spec: ForgeSpec, stamp: ForgeStamp, licence_description: str | None) -> int:
    """Room left for carried notices: the name table's limit less the records Font Playground writes itself.

    Family and source names are not length-limited, so a fixed share could still overflow the table.
    """
    records = list(_own_names(*_spec_names(spec), stamp).values())
    if licence_description is not None:
        records.append(licence_description)
    return NAME_TABLE_LIMIT - sum(_record_bytes(value) for value in records)


def set_names(
    font: TTFont,
    family: str,
    style: str,
    sources: list[str],
    stamp: ForgeStamp,
    notices: Mapping[int, Sequence[str]] | None = None,
) -> None:
    """A fresh name table that keeps the sources' notices (ADR-0012): `notices[name_id]` go one per line."""
    notices = notices or {}
    records = _own_names(family, style, sources, stamp)
    records[0] = "\n".join([records[0], *notices.get(0, ())])
    for name_id in (7, 14):
        if notices.get(name_id):
            records[name_id] = "\n".join(notices[name_id])
    name = font["name"]
    name.names = []
    for name_id, value in records.items():
        _set_name(name, name_id, value)


OS2_V4_FIELDS = (
    ("ulCodePageRange1", 0),
    ("ulCodePageRange2", 0),
    ("sxHeight", 0),
    ("sCapHeight", 0),
    ("usDefaultChar", 0),
    ("usBreakChar", 32),
    ("usMaxContext", 0),
)


def upgrade_os2(font: TTFont, base: TTFont) -> None:
    """Raise OS/2 to version 4 (needed for fsSelection bit 7), filling fields older tables lack."""
    os2, base_os2 = font["OS/2"], base["OS/2"]
    for attr, default in OS2_V4_FIELDS:
        if not hasattr(os2, attr):
            setattr(os2, attr, getattr(base_os2, attr, default))
    os2.version = max(int(os2.version), 4)


def set_style_bits(font: TTFont, style: str) -> None:
    s = style.lower()
    bold, italic = "bold" in s, ("italic" in s or "oblique" in s)
    font["head"].macStyle = (1 if bold else 0) | (2 if italic else 0)
    os2 = font["OS/2"]
    sel = os2.fsSelection & ~((1 << 0) | (1 << 5) | (1 << 6))
    if italic:
        sel |= 1 << 0
    if bold:
        sel |= 1 << 5
    if not bold and not italic:
        sel |= 1 << 6
    os2.fsSelection = sel | (1 << 7)  # USE_TYPO_METRICS; upgrade_os2() guarantees version >= 4


def copy_vertical_metrics(font: TTFont, base: TTFont) -> None:
    for attr in ("ascent", "descent", "lineGap"):
        setattr(font["hhea"], attr, getattr(base["hhea"], attr))
    for attr in ("sTypoAscender", "sTypoDescender", "sTypoLineGap", "usWinAscent", "usWinDescent"):
        setattr(font["OS/2"], attr, getattr(base["OS/2"], attr))
    for attr in ("sxHeight", "sCapHeight"):
        if hasattr(base["OS/2"], attr) and hasattr(font["OS/2"], attr):
            setattr(font["OS/2"], attr, getattr(base["OS/2"], attr))


def finish(
    font: TTFont,
    spec: ForgeSpec,
    base: TTFont,
    codepoints,
    weight_class: int,
    *,
    stamp: ForgeStamp,
    fs_type: int,
    licence_description: str | None,
    notices: Mapping[int, Sequence[str]] | None = None,
    progress: Callable[[float], None] | None = None,
) -> None:
    notices = notices or {}
    prune_duplicate_notdefs(font, codepoints)
    if progress is not None:
        progress(0.4)
    repair_bounds_and_maxp(font)
    if progress is not None:
        progress(0.75)
    set_names(font, *_spec_names(spec), stamp, notices)
    font["head"].fontRevision = font_revision(stamp)
    if licence_description is not None:
        # The class notes stay on the first line: classify_licence(forged=True) and re-forging rely on them.
        _set_name(font["name"], 13, "\n".join([licence_description, *notices.get(13, ())]))
    upgrade_os2(font, base)
    set_style_bits(font, spec.style_name)
    copy_vertical_metrics(font, base)
    os2 = font["OS/2"]
    os2.usWeightClass = weight_class
    os2.fsType = fs_type
    os2.recalcUnicodeRanges(font)
    os2.recalcCodePageRanges(font)
    os2.usMaxContext = maxCtxFont(font)
    for tag in LEFTOVER_TABLES:
        if tag in font:
            del font[tag]
    if progress is not None:
        progress(1.0)


def finalize_cmap(font: TTFont) -> tuple[int, int | None]:
    """N-1: make the merged map safe to save without losing any Unicode mappings."""
    best = font.getBestCmap() or {}
    omitted = normalize_cmap(font)
    if not omitted:
        return 0, None
    basic = font["cmap"].tables[0].cmap
    first = min(cp for cp in best if cp <= 0xFFFF and cp not in basic)
    return omitted, first


def verify(path: Path, codepoints: set[int]) -> tuple[int, int]:
    """Reload the saved font and check coverage. Returns (code points, glyphs)."""
    font = TTFont(str(path))
    try:
        got = set(font.getBestCmap() or {})
        missing, extra = codepoints - got, got - codepoints
        if missing or extra:
            raise ForgeError("verify", None, f"coverage mismatch: {len(missing)} missing, {len(extra)} unexpected")
        glyphs = font["maxp"].numGlyphs
        if glyphs > MAX_GLYPHS:
            raise ForgeError(
                "verify", None, f"{glyphs} glyphs exceed the TrueType limit of {MAX_GLYPHS}", code="glyph_limit"
            )
        return len(got), glyphs
    finally:
        font.close()
