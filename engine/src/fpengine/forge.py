"""Orchestrate a forge run: validate -> plan -> prepare -> merge -> finish -> verify."""

from __future__ import annotations

import inspect
import logging
import multiprocessing
import os
import queue
import sys
import tempfile
import time
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from multiprocessing.process import BaseProcess
from pathlib import Path

from fontTools.ttLib import TTFont

from fpengine import merge as M
from fpengine.licence import EMBEDDING_NOTES, FS_LABELS, LICENCE_NOTES, NOTICE_IDS, OPEN_NOTE, output_fs_type
from fpengine.naming import ForgeStamp, clean_name, new_stamp, postscript_name
from fpengine.planner import plan, source_of
from fpengine.prepare import PreparedFont, prepare
from fpengine.protocol import cancel, watchdog
from fpengine.scripts import GROUP_IDS, groups_covered
from fpengine.shaping import SCRIPT_SHAPING, explain_unshaped, join_names, responsible_scripts, rule_errors
from fpengine.spec import ForgeError, ForgeReport, ForgeSpec, Issue, LicenceNote, MaterialReport, MaterialSpec, Plan

ProgressFn = Callable[[str, float], None]
_default_prepare = prepare
PARALLEL_PREPARE_THRESHOLD = 0.40  # estimated seconds of parallelisable work to beat macOS spawn startup
DEFAULT_PREPARE_WORKERS = 2
_PREPARE_POLL_INTERVAL = 0.05
_WORKER_TERMINATE_TIMEOUT = 0.2


@dataclass(frozen=True)
class _PrepareTask:
    index: int
    material: MaterialSpec
    codepoints: set[int]
    target_upem: int
    weight: int | None
    scale: float
    workdir: str


@dataclass(frozen=True)
class _PrepareError:
    stage: str
    material: str | None
    message: str
    code: str | None
    material_index: int | None


@dataclass(frozen=True)
class _PrepareProgress:
    index: int
    fraction: float


@dataclass(frozen=True)
class _PrepareResult:
    index: int
    prepared: PreparedFont | None = None
    error: _PrepareError | None = None


def _accepts_progress(fn) -> bool:
    try:
        params = inspect.signature(fn).parameters
    except (TypeError, ValueError):
        return False
    return "progress" in params or any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())


def _estimate_material_prepare_cost(
    material: MaterialSpec, assigned_count: int, target_upem: int, weight: int | None, scale: float
) -> float:
    """Rough preparation cost in seconds for deciding whether spawn parallelism beats startup overhead."""
    if assigned_count <= 0:
        return 0.0
    face = material.face
    cost = assigned_count * 0.00012
    if face.outline == "CFF":
        cost += assigned_count * 0.00015
    if face.is_variable:
        cost += 0.15 + assigned_count * 0.00015
    if weight is not None and not face.has_wght_axis and weight - face.weight_class >= 50:
        cost += assigned_count * 0.00045
    if round(target_upem * scale) != face.upem:
        cost += assigned_count * 0.00005
    return cost


def _should_parallel_prepare(spec: ForgeSpec, p: Plan, target_upem: int) -> bool:
    """Enable bounded spawn preparation only when 2+ active materials have enough overlap to beat spawn cost."""
    if prepare is not _default_prepare:
        return False
    costs = [
        _estimate_material_prepare_cost(
            material, len(p.assignments[i]), target_upem, spec.resolved_weight(i), spec.resolved_scale(i)
        )
        for i, material in enumerate(spec.materials)
    ]
    active = sum(1 for i in range(len(spec.materials)) if p.assignments[i])
    if active < 2:
        return False
    total = sum(costs)
    overlap = min(total - max(costs), total / 2.0)
    return overlap >= PARALLEL_PREPARE_THRESHOLD


def _prepare_worker(task_queue, result_queue, workdir_str: str, prepare_fn) -> None:
    """Top-level spawn worker: prepare disjoint materials and return PreparedFont metadata or structured errors."""
    try:
        os.dup2(sys.stderr.fileno(), 1)
    except (OSError, ValueError, AttributeError):
        pass
    sys.stdout = sys.stderr
    log_level = os.environ.get("FPENGINE_LOG", "info").lower()
    logging.getLogger("fontTools").setLevel(logging.WARNING if log_level == "debug" else logging.ERROR)
    watchdog.start_parent_watchdog()
    tempfile.tempdir = workdir_str
    try:
        while True:
            task: _PrepareTask | None = task_queue.get()
            if task is None:
                return
            try:
                if _accepts_progress(prepare_fn):
                    pf = prepare_fn(
                        task.material,
                        task.codepoints,
                        task.target_upem,
                        task.weight,
                        task.scale,
                        Path(task.workdir),
                        task.index,
                        progress=lambda fraction, idx=task.index: result_queue.put(
                            _PrepareProgress(index=idx, fraction=fraction)
                        ),
                    )
                else:
                    pf = prepare_fn(
                        task.material,
                        task.codepoints,
                        task.target_upem,
                        task.weight,
                        task.scale,
                        Path(task.workdir),
                        task.index,
                    )
                result_queue.put(_PrepareResult(index=task.index, prepared=pf))
            except ForgeError as exc:
                result_queue.put(
                    _PrepareResult(
                        index=task.index,
                        error=_PrepareError(
                            exc.stage,
                            exc.material,
                            exc.message,
                            exc.code,
                            task.index if exc.material_index is None else exc.material_index,
                        ),
                    )
                )
                return
            except Exception as exc:
                result_queue.put(
                    _PrepareResult(
                        index=task.index,
                        error=_PrepareError(
                            "prepare",
                            task.material.face.display_name,
                            f"{type(exc).__name__}: {exc}",
                            None,
                            task.index,
                        ),
                    )
                )
                return
    except KeyboardInterrupt:
        return


def _stop_workers(workers: Sequence[BaseProcess], timeout: float = _WORKER_TERMINATE_TIMEOUT) -> None:
    """Terminate all workers, wait briefly, then kill and join any survivors before temp cleanup."""
    with cancel.critical():
        for worker in workers:
            if worker.is_alive():
                try:
                    worker.terminate()
                except OSError:
                    pass
        deadline = time.monotonic() + timeout
        for worker in workers:
            if worker.is_alive():
                worker.join(max(0.0, deadline - time.monotonic()))
        for worker in workers:
            if worker.is_alive():
                try:
                    worker.kill()
                except OSError:
                    pass
        for worker in workers:
            worker.join()


def _join_workers_interruptible(workers: Sequence[BaseProcess]) -> None:
    """Join finished workers in short cancel-checked slices so memory is reclaimed before merge_fonts."""
    while True:
        cancel.checkpoint()
        alive = [worker for worker in workers if worker.is_alive()]
        if not alive:
            break
        alive[0].join(_PREPARE_POLL_INTERVAL)
    for worker in workers:
        worker.join()


def _close_queues(*queues, cancel_join: bool = False) -> None:
    for q in queues:
        if cancel_join:
            q.cancel_join_thread()
        q.close()
        if not cancel_join:
            q.join_thread()


def _prepare_serial(
    spec: ForgeSpec, p: Plan, target_upem: int, workdir: Path, report_progress: ProgressFn
) -> list[PreparedFont]:
    prepared: list[PreparedFont] = []
    n = len(spec.materials)
    accepts_progress = _accepts_progress(prepare)
    for i, m in enumerate(spec.materials):
        stage_label = f"prepare:{i}:{m.face.display_name}"
        report_progress(stage_label, 0.05 + 0.6 * i / n)
        try:
            if accepts_progress:

                def on_substage(local_fraction: float, idx: int = i, label: str = stage_label) -> None:
                    clamped = min(1.0, max(0.0, local_fraction))
                    report_progress(label, 0.05 + 0.6 * (idx + clamped) / n)

                pf = prepare(
                    m,
                    p.assignments[i],
                    target_upem,
                    spec.resolved_weight(i),
                    spec.resolved_scale(i),
                    workdir,
                    i,
                    progress=on_substage,
                )
            else:
                pf = prepare(
                    m, p.assignments[i], target_upem, spec.resolved_weight(i), spec.resolved_scale(i), workdir, i
                )
            prepared.append(pf)
        except ForgeError as e:
            if e.material_index is None:
                e.material_index = i
            raise
        except Exception as e:
            raise ForgeError("prepare", m.face.display_name, f"{type(e).__name__}: {e}", material_index=i) from e
    return prepared


def _prepare_parallel(
    spec: ForgeSpec,
    p: Plan,
    target_upem: int,
    workdir: Path,
    report_progress: ProgressFn,
    *,
    max_workers: int = DEFAULT_PREPARE_WORKERS,
    prepare_fn=None,
) -> list[PreparedFont]:
    n = len(spec.materials)
    active = sum(1 for i in range(n) if p.assignments[i])
    worker_count = min(max(active, 1), max_workers, n)
    fn = prepare if prepare_fn is None else prepare_fn
    ctx = multiprocessing.get_context("spawn")
    # One outstanding assignment per worker lets the parent attribute an abrupt exit
    # even when no Python exception or result reached the shared result queue.
    task_queues = [ctx.Queue() for _ in range(worker_count)]
    assigned: dict[int, int] = {}
    result_queue = ctx.Queue()
    workers: list[BaseProcess] = []
    prepared: list[PreparedFont | None] = [None] * n
    workdir_str = str(workdir)
    order = sorted(
        range(n),
        key=lambda i: (
            -_estimate_material_prepare_cost(
                spec.materials[i], len(p.assignments[i]), target_upem, spec.resolved_weight(i), spec.resolved_scale(i)
            ),
            i,
        ),
    )
    pending = iter(order)

    def dispatch(slot: int) -> None:
        i = next(pending, None)
        if i is None:
            task_queues[slot].put(None)
            return
        assigned[i] = slot
        task_queues[slot].put(
            _PrepareTask(
                index=i,
                material=spec.materials[i],
                codepoints=p.assignments[i],
                target_upem=target_upem,
                weight=spec.resolved_weight(i),
                scale=spec.resolved_scale(i),
                workdir=workdir_str,
            )
        )

    cancelled_or_failed = False
    try:
        report_progress("prepare", 0.05)
        for slot, task_queue in enumerate(task_queues):
            cancel.checkpoint()
            worker = ctx.Process(target=_prepare_worker, args=(task_queue, result_queue, workdir_str, fn))
            with cancel.critical():
                worker.start()
                workers.append(worker)
            dispatch(slot)
        completed = 0
        material_progress = [0.0] * n
        last_fraction = 0.05
        while completed < n:
            cancel.checkpoint()
            try:
                msg: _PrepareProgress | _PrepareResult = result_queue.get(timeout=_PREPARE_POLL_INTERVAL)
            except queue.Empty:
                lost = next((i for i, slot in assigned.items() if workers[slot].exitcode is not None), None)
                if lost is None:
                    continue
                # A worker can finish sending a structured failure just as the poll expires.
                res: _PrepareResult | None = None
                while True:
                    try:
                        drained: _PrepareProgress | _PrepareResult = result_queue.get_nowait()
                    except queue.Empty:
                        break
                    if isinstance(drained, _PrepareProgress):
                        continue
                    res = drained
                    break
                if res is None:
                    code = workers[assigned[lost]].exitcode
                    raise ForgeError(
                        "prepare",
                        spec.materials[lost].face.display_name,
                        f"prepare worker exited unexpectedly (exit code {code})",
                        material_index=lost,
                    ) from None
                msg = res
            if isinstance(msg, _PrepareProgress):
                clamped = min(1.0, max(0.0, msg.fraction))
                if clamped > material_progress[msg.index]:
                    material_progress[msg.index] = clamped
                    agg = 0.05 + 0.6 * sum(material_progress) / n
                    if completed < n and round(agg, 4) > round(last_fraction, 4):
                        last_fraction = agg
                        report_progress("prepare:progress", agg)
                continue
            res = msg
            if res.error is not None:
                raise ForgeError(
                    res.error.stage,
                    res.error.material,
                    res.error.message,
                    code=res.error.code,
                    material_index=res.error.material_index,
                )
            assert res.prepared is not None
            prepared[res.index] = res.prepared
            material_progress[res.index] = 1.0
            dispatch(assigned.pop(res.index))
            completed += 1
            if completed < n:
                agg = max(last_fraction, 0.05 + 0.6 * sum(material_progress) / n)
                last_fraction = agg
                report_progress("prepare", agg)
        _join_workers_interruptible(workers)
    except BaseException:
        cancelled_or_failed = True
        _stop_workers(workers)
        raise
    finally:
        _close_queues(*task_queues, result_queue, cancel_join=cancelled_or_failed)
    return [part for part in prepared if part is not None]


_AAT_NOTES = {
    "morx": (
        "aat_morx_dropped",
        "Apple-only (AAT) ligatures and alternates are not carried over; the forged font uses plain letter forms",
    ),
    "kerning": ("aat_kerning_dropped", "Apple-only (AAT) kerning is not carried over"),
    "tracking": (
        "aat_tracking_dropped",
        "Apple tracking (trak) is not carried over; spacing can differ from the original at some sizes",
    ),
}


def _shaping_issues(spec: ForgeSpec, p: Plan, prepared: list[PreparedFont]) -> list[Issue]:
    issues = []
    raw_sets = [material.face.codepoints for material in spec.materials]
    for i, (material, pf) in enumerate(zip(spec.materials, prepared)):
        face = material.face
        if p.assignments[i]:
            for loss, (code, note) in _AAT_NOTES.items():
                if loss in pf.aat_losses:
                    issues.append(Issue(code, "warning", i, None, f"{face.display_name}: {note}"))
        would = {cp for cp in face.unshaped if source_of(cp, raw_sets, spec.script_rules) == i}
        if not would:
            continue
        explanation = explain_unshaped(face.codepoints, face.ot_gsub, face.ot_gpos)
        for group in GROUP_IDS:
            affected = {cp: explanation[cp] for cp in would if SCRIPT_SHAPING[explanation[cp]].group == group}
            if not affected:
                continue
            names = join_names(SCRIPT_SHAPING[code].name for code in responsible_scripts(affected))
            drawn = len(affected.keys() & p.source.keys())
            reason = (
                "shapes them with Apple-only rules (AAT) that can't be carried over"
                if face.aat_morx
                else "has no OpenType shaping rules for them"
            )
            note = (
                f"{names} characters are drawn by other fonts or left out "
                f"({drawn} drawn by other fonts, {len(affected) - drawn} left out): this font {reason}"
            )
            issues.append(Issue("unshaped_left_out", "warning", i, group, f"{face.display_name}: {note}"))
    return issues


def _licence_classes(face) -> tuple[str, ...]:
    return face.licence_classes or (face.licence_class,)


def _licence_summary(spec: ForgeSpec, p: Plan) -> tuple[int, list[LicenceNote], str | None]:
    contributors = [i for i in range(len(spec.materials)) if p.assignments[i]]
    fs_type = output_fs_type(spec.materials[i].face.fs_type for i in contributors)
    notes = []
    for licence_class, text in LICENCE_NOTES.items():
        indexes = tuple(i for i in contributors if licence_class in _licence_classes(spec.materials[i].face))
        if indexes:
            notes.append(LicenceNote(licence_class, indexes, text))
    description = " ".join(note.text for note in notes) if notes else (OPEN_NOTE if contributors else None)
    return fs_type, notes, description


def _carried_notices(
    p: Plan, prepared: Sequence[PreparedFont], budget: int
) -> tuple[dict[int, list[str]], dict[int, int]]:
    """Contributing sources' notices, each kept once in material order, and how many each source had left out.

    NOTICE_IDS order decides what stays when `budget` (merge.notice_budget) runs out: copyright notices first.
    """
    kept: dict[int, list[str]] = {name_id: [] for name_id in NOTICE_IDS}
    left_out: dict[int, int] = {}
    for name_id in NOTICE_IDS:
        for i, part in enumerate(prepared):
            if not p.assignments[i]:
                continue
            for notice_id, text in part.notices:
                if notice_id != name_id or text in kept[name_id]:
                    continue
                cost = M.notice_bytes(text)
                if cost > budget:
                    left_out[i] = left_out.get(i, 0) + 1
                    continue
                budget -= cost
                kept[name_id].append(text)
    return kept, left_out


def _report(
    spec: ForgeSpec,
    p: Plan,
    prepared: list[PreparedFont],
    n_cps: int,
    n_glyphs: int,
    out: str,
    forge_issues: Sequence[Issue] = (),
    notices_left_out: Mapping[int, int] | None = None,
) -> ForgeReport:
    notices_left_out = notices_left_out or {}
    materials, warnings = [], []
    issues = [issue for part in prepared for issue in part.issues]
    shaping_issues = _shaping_issues(spec, p, prepared)
    for i, (m, pf) in enumerate(zip(spec.materials, prepared)):
        notes = list(pf.warnings)
        material_issues = [issue for issue in (*forge_issues, *shaping_issues) if issue.material_index == i]
        if p.assignments[i]:
            usage = output_fs_type([m.face.fs_type]) & 0x000E
            if usage:
                code = {2: "restricted", 4: "preview_print", 8: "editable"}[usage]
                material_issues.append(
                    Issue(f"embedding_{code}", "warning", i, None, f"{m.face.display_name}: {EMBEDDING_NOTES[usage]}")
                )
            for licence_class, text in LICENCE_NOTES.items():
                if licence_class in _licence_classes(m.face):
                    code = licence_class.replace("-", "_")
                    material_issues.append(
                        Issue(f"licence_{code}", "warning", i, None, f"{m.face.display_name}: {text}")
                    )
        if i in notices_left_out:
            note = (
                f"copyright and licence notices too long to keep in the forged font ({notices_left_out[i]} left out); "
                "keep the source font's own notices and licence with the forged font"
            )
            material_issues.append(Issue("notices_left_out", "warning", i, None, f"{m.face.display_name}: {note}"))
        notes.extend(
            issue.message.removeprefix(f"{m.face.display_name}: ")
            for issue in material_issues
            if not issue.code.startswith("licence_")
        )
        if not p.assignments[i]:
            notes.append("contributes no characters")
        materials.append(
            MaterialReport(m.face.display_name, len(p.assignments[i]), groups_covered(p.assignments[i]), notes)
        )
        warnings += [f"{m.face.display_name}: {n}" for n in notes]
        issues.extend(material_issues)
    report_issues = [issue for issue in forge_issues if issue.material_index is None]
    fs_type, licence_notes, _ = _licence_summary(spec, p)
    if fs_type:
        note = (
            f"The forged font is marked “{FS_LABELS[fs_type & 0x000E]}” (fsType {fs_type}) "
            "because that is the most restrictive embedding permission of the fonts it uses."
        )
        report_issues.append(Issue("output_fs_type", "warning", None, None, note))
    warnings.extend(issue.message for issue in report_issues)
    issues.extend(report_issues)
    issues.sort(key=lambda issue: (issue.material_index is None, issue.material_index or 0))
    family, style = clean_name(spec.family_name), clean_name(spec.style_name)
    return ForgeReport(
        materials,
        n_cps,
        n_glyphs,
        warnings,
        out,
        issues=issues,
        family_name=family,
        style_name=style,
        full_name=f"{family} {style}",
        postscript_name=postscript_name(family, style),
        fs_type=fs_type,
        licence_notes=licence_notes,
    )


def forge(
    spec: ForgeSpec, output_path: str | Path, progress: ProgressFn | None = None, *, stamp: ForgeStamp | None = None
) -> ForgeReport:
    report_progress = progress or (lambda stage, fraction: None)
    errors = spec.validate()
    if errors:
        raise ForgeError("validate", None, " ".join(errors))
    shaping_errors = rule_errors(spec)
    if shaping_errors:
        index = shaping_errors[0][0]
        raise ForgeError(
            "validate",
            spec.materials[index].face.display_name,
            " ".join(message for _, _, message in shaping_errors),
            code="aat_unsupported_script",
            material_index=index,
        )
    stamp = stamp or new_stamp()
    report_progress("plan", 0.0)
    p = plan(spec)
    fs_type, _, licence_description = _licence_summary(spec, p)
    base = spec.materials[spec.base_index]
    out = Path(output_path)
    with tempfile.TemporaryDirectory(prefix="fontplayground-") as tmp:
        workdir = Path(tmp)
        if _should_parallel_prepare(spec, p, base.face.upem):
            prepared = _prepare_parallel(spec, p, base.face.upem, workdir, report_progress)
        else:
            prepared = _prepare_serial(spec, p, base.face.upem, workdir, report_progress)
        notices, notices_left_out = _carried_notices(p, prepared, M.notice_budget(spec, stamp, licence_description))
        report_progress("merge", 0.7)
        try:
            font = M.merge_fonts([pf.path for pf in prepared])
        except Exception as e:
            raise ForgeError("merge", None, f"{type(e).__name__}: {e}") from e
        glyphs = len(font.getGlyphOrder())
        if glyphs > M.MAX_GLYPHS:
            raise ForgeError(
                "merge",
                None,
                f"result has {glyphs} glyphs; TrueType allows {M.MAX_GLYPHS}. "
                "Assign fewer scripts or remove a material.",
                code="glyph_limit",
            )
        report_progress("finish", 0.85)
        base_font = TTFont(prepared[spec.base_index].path)
        try:
            weight = spec.resolved_weight(spec.base_index) or base.face.weight_class
            finish_kwargs: dict[str, object] = {
                "stamp": stamp,
                "fs_type": fs_type,
                "licence_description": licence_description,
                "notices": notices,
            }
            if _accepts_progress(M.finish):
                finish_kwargs["progress"] = lambda f: report_progress("finish", 0.85 + 0.05 * min(1.0, max(0.0, f)))
            M.finish(font, spec, base_font, set(p.source), weight, **finish_kwargs)
            omitted, first = M.finalize_cmap(font)
            report_progress("finish", 0.92)
            out.parent.mkdir(parents=True, exist_ok=True)
            font.save(str(out))
            report_progress("finish", 0.94)
        except ForgeError:
            raise
        except Exception as e:
            raise ForgeError("finish", None, f"{type(e).__name__}: {e}") from e
        finally:
            base_font.close()
            font.close()
    report_progress("verify", 0.95)
    n_cps, n_glyphs = M.verify(out, set(p.source))
    forge_issues = []
    if omitted:
        note = (
            f"{omitted:,} characters from U+{first:04X} up are only in the font's full Unicode character map; "
            "current apps read it, but very old apps that read only the basic map will not show them"
        )
        forge_issues.append(Issue("cmap_format4_partial", "warning", None, None, note))
    added = sum(part.bold_added_bytes for part in prepared)
    final_size = out.stat().st_size
    if added > 0 and added > final_size - added:
        index = max(range(len(prepared)), key=lambda i: prepared[i].bold_added_bytes)

        def size(number: int) -> str:
            return f"{number / 1_000_000:.1f} MB" if number >= 1_000_000 else f"{max(1, round(number / 1000))} KB"

        note = (
            f"synthetic bold more than doubled the file size ({size(final_size - added)} without it, "
            f"{size(final_size)} with it); a heavier weight of this font, if you have one, gives a smaller, "
            "better-looking result"
        )
        forge_issues.append(
            Issue("bold_size_doubled", "warning", index, None, f"{spec.materials[index].face.display_name}: {note}")
        )
    report = _report(spec, p, prepared, n_cps, n_glyphs, str(out), forge_issues, notices_left_out)
    report_progress("done", 1.0)
    return report
