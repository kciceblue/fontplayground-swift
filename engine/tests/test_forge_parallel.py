"""Tests for the workload-gated bounded spawn worker pool in forge."""

from __future__ import annotations

import os
import signal
import time
from pathlib import Path

import pytest
from fontTools.ttLib import TTFont

from fpengine import forge as forge_module
from fpengine.commands.forge import ForgeProgress
from fpengine.face import read_faces
from fpengine.forge import _prepare_parallel, _should_parallel_prepare, forge
from fpengine.naming import new_stamp
from fpengine.planner import plan
from fpengine.prepare import PreparedFont, prepare
from fpengine.protocol import cancel
from fpengine.protocol.errors import ErrorCode, Stage, map_forge_error
from fpengine.spec import ForgeError, ForgeSpec, MaterialSpec
from fpengine.testing.make_fonts import make_fonts


@pytest.fixture(scope="module")
def fixture_fonts(tmp_path_factory) -> Path:
    directory = tmp_path_factory.mktemp("make_fonts")
    make_fonts(directory)
    return directory


def _fixture_faces(fixture_fonts: Path, *names: str):
    return [read_faces(fixture_fonts / name)[0] for name in names]


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _out_of_order_prepare(
    material: MaterialSpec, codepoints, target_upem: int, weight: int | None, scale: float, workdir: Path, index: int
) -> PreparedFont:
    # Delay index 0 longest so workers complete out of order (2, 1, 0).
    delays = {0: 0.25, 1: 0.08, 2: 0.0}
    time.sleep(delays.get(index, 0.0))
    pf = prepare(material, codepoints, target_upem, weight, scale, workdir, index)
    pf.warnings.append(f"prepared-index-{index}")
    return pf


def _failing_worker_prepare(
    material: MaterialSpec, codepoints, target_upem: int, weight: int | None, scale: float, workdir: Path, index: int
) -> PreparedFont:
    (workdir / f"worker-{index}.pid").write_text(str(os.getpid()))
    if index == 1:
        time.sleep(0.05)
        raise ForgeError("prepare", material.face.display_name, "synthetic worker failure")
    # Sibling workers block until terminated by the parent coordinator.
    while True:
        time.sleep(0.1)


def _runtime_error_worker_prepare(
    material: MaterialSpec, codepoints, target_upem: int, weight: int | None, scale: float, workdir: Path, index: int
) -> PreparedFont:
    if index == 2:
        raise RuntimeError("corrupt outline")
    return prepare(material, codepoints, target_upem, weight, scale, workdir, index)


def _abrupt_exit_prepare(material, codepoints, target_upem, weight, scale, workdir, index):
    if index == 1:
        os._exit(7)
    return _blocking_worker_prepare(material, codepoints, target_upem, weight, scale, workdir, index)


def _blocking_worker_prepare(
    material: MaterialSpec, codepoints, target_upem: int, weight: int | None, scale: float, workdir: Path, index: int
) -> PreparedFont:
    (workdir / f"worker-{index}.pid").write_text(str(os.getpid()))
    while True:
        time.sleep(0.1)


def test_workload_gate_small_and_single_take_serial(fixture_fonts):
    sans, sans_bold, cjk, hangul = _fixture_faces(
        fixture_fonts,
        "FixtureSans-Regular.ttf",
        "FixtureSans-Bold.ttf",
        "FixtureCJK-Regular.otf",
        "FixtureHangul-Regular.ttf",
    )
    # Single material
    spec_single = ForgeSpec(materials=[MaterialSpec(cjk, weight=700)])
    assert not _should_parallel_prepare(spec_single, plan(spec_single), cjk.upem)

    # Two materials where second contributes 0 codepoints
    spec_one_active = ForgeSpec(materials=[MaterialSpec(cjk, weight=700), MaterialSpec(sans, weight=700)])
    p_one_active = plan(spec_one_active)
    p_one_active.assignments[1] = set()
    assert not _should_parallel_prepare(spec_one_active, p_one_active, cjk.upem)

    # Small 2-font Latin (both Regular and Synthetic Bold) stay on serial fast path
    for weight in (None, 700):
        spec_latin = ForgeSpec(materials=[MaterialSpec(sans), MaterialSpec(sans_bold)], default_weight=weight)
        assert not _should_parallel_prepare(spec_latin, plan(spec_latin), sans.upem)

    # 3-font Regular (low overlap cost) stays on serial fast path
    spec_regular = ForgeSpec(
        materials=[MaterialSpec(sans), MaterialSpec(cjk), MaterialSpec(hangul)],
        script_rules={"han": 1, "kana": 1, "cjk_symbols": 1, "hangul": 2},
    )
    assert not _should_parallel_prepare(spec_regular, plan(spec_regular), sans.upem)


def test_workload_gate_heavy_multi_font_enables_parallel(fixture_fonts):
    sans, cjk, hangul = _fixture_faces(
        fixture_fonts,
        "FixtureSans-Regular.ttf",
        "FixtureCJK-Regular.otf",
        "FixtureHangul-Regular.ttf",
    )
    spec_bold = ForgeSpec(
        materials=[MaterialSpec(sans), MaterialSpec(cjk), MaterialSpec(hangul)],
        script_rules={"han": 1, "kana": 1, "cjk_symbols": 1, "hangul": 2},
        default_weight=700,
    )
    assert _should_parallel_prepare(spec_bold, plan(spec_bold), sans.upem)


def test_parallel_prepare_deterministic_order_when_workers_finish_out_of_order(font_dir, tmp_path):
    a, b, c = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf", "C.ttf")]
    spec = ForgeSpec(
        materials=[MaterialSpec(a), MaterialSpec(b), MaterialSpec(c)],
        script_rules={"han": 1},
    )
    p = plan(spec)
    events: list[tuple[str, float]] = []
    prepared = _prepare_parallel(
        spec,
        p,
        a.upem,
        tmp_path,
        lambda stage, fraction: events.append((stage, fraction)),
        max_workers=2,
        prepare_fn=_out_of_order_prepare,
    )
    assert len(prepared) == 3
    for i, pf in enumerate(prepared):
        assert Path(pf.path) == tmp_path / f"{i}.ttf"
        assert f"prepared-index-{i}" in pf.warnings
    assert [stage for stage, _ in events] == ["prepare"] * len(spec.materials)
    fractions = [fraction for _, fraction in events]
    assert fractions == sorted(fractions)
    assert all(0.05 <= fraction <= 0.65 for fraction in fractions)


def test_parallel_worker_exit_identifies_the_assigned_material(font_dir, tmp_path):
    faces = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf")]
    spec = ForgeSpec(materials=[MaterialSpec(face) for face in faces], script_rules={"han": 1})
    events = []

    class Output:
        def emit(self, event, **fields):
            events.append(fields)

    progress = ForgeProgress(Output(), len(faces))
    with pytest.raises(ForgeError, match="exit code 7") as failure:
        _prepare_parallel(spec, plan(spec), faces[0].upem, tmp_path, progress, prepare_fn=_abrupt_exit_prepare)
    assert map_forge_error(failure.value, progress, faces).material_index == 1
    assert events == [{"stage": "prepare", "fraction": 0.05, "done": 0, "total": 2}]
    assert all(not _pid_alive(int(path.read_text())) for path in tmp_path.glob("worker-*.pid"))


def test_parallel_prepare_error_attribution_and_sibling_termination(font_dir, tmp_path):
    a, b, c = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf", "C.ttf")]
    spec = ForgeSpec(
        materials=[MaterialSpec(a), MaterialSpec(b), MaterialSpec(c)],
        script_rules={"han": 1},
    )
    p = plan(spec)
    started = time.monotonic()
    with pytest.raises(ForgeError) as exc_info:
        _prepare_parallel(
            spec,
            p,
            a.upem,
            tmp_path,
            lambda stage, fraction: None,
            max_workers=2,
            prepare_fn=_failing_worker_prepare,
        )
    elapsed = time.monotonic() - started
    assert elapsed < 2.0
    err = exc_info.value
    assert err.stage == "prepare"
    assert err.material == b.display_name
    assert err.material_index == 1

    # Verify map_forge_error uses err.material_index even when progress is still at material 0.
    class _StubOut:
        def emit(self, *args, **kwargs):
            pass

    progress = ForgeProgress(_StubOut(), len(spec.materials))
    progress("prepare:0", 0.05)
    assert progress.material_index == 0
    mapped = map_forge_error(err, progress, [m.face for m in spec.materials])
    assert mapped.code == ErrorCode.PREPARE_FAILED
    assert mapped.stage == Stage.PREPARE
    assert mapped.material_index == 1

    # Every spawned worker PID must be reaped.
    for pid_file in tmp_path.glob("worker-*.pid"):
        assert not _pid_alive(int(pid_file.read_text()))


def test_parallel_prepare_wraps_generic_exception_with_material_index(font_dir, tmp_path):
    a, b, c = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf", "C.ttf")]
    spec = ForgeSpec(
        materials=[MaterialSpec(a), MaterialSpec(b), MaterialSpec(c)],
        script_rules={"han": 1},
    )
    with pytest.raises(ForgeError) as exc_info:
        _prepare_parallel(
            spec,
            plan(spec),
            a.upem,
            tmp_path,
            lambda stage, fraction: None,
            max_workers=2,
            prepare_fn=_runtime_error_worker_prepare,
        )
    err = exc_info.value
    assert err.stage == "prepare"
    assert err.material == c.display_name
    assert err.material_index == 2
    assert "RuntimeError: corrupt outline" in err.message


def test_parallel_prepare_cancelled_terminates_workers_cleanly(font_dir, tmp_path):
    a, b = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf")]
    spec = ForgeSpec(materials=[MaterialSpec(a), MaterialSpec(b)], script_rules={"han": 1})
    p = plan(spec)
    restore = cancel.install()
    triggered = False

    def trigger_cancel_on_poll():
        nonlocal triggered
        if not triggered and list(tmp_path.glob("worker-*.pid")):
            triggered = True
            cancel._state.pending = signal.SIGTERM
        real_checkpoint()

    real_checkpoint = cancel.checkpoint
    try:
        cancel.checkpoint = trigger_cancel_on_poll
        started = time.monotonic()
        with pytest.raises(cancel.Cancelled) as exc_info:
            _prepare_parallel(
                spec,
                p,
                a.upem,
                tmp_path,
                lambda stage, fraction: None,
                max_workers=2,
                prepare_fn=_blocking_worker_prepare,
            )
        elapsed = time.monotonic() - started
        assert exc_info.value.signum == signal.SIGTERM
        assert elapsed < 2.0
    finally:
        cancel.checkpoint = real_checkpoint
        restore()

    pid_files = list(tmp_path.glob("worker-*.pid"))
    assert pid_files
    for pid_file in pid_files:
        assert not _pid_alive(int(pid_file.read_text()))


def test_parallel_forge_sfnt_parity_with_serial(fixture_fonts, tmp_path, monkeypatch):
    sans, cjk, hangul = _fixture_faces(
        fixture_fonts,
        "FixtureSans-Regular.ttf",
        "FixtureCJK-Regular.otf",
        "FixtureHangul-Regular.ttf",
    )
    spec = ForgeSpec(
        materials=[MaterialSpec(sans), MaterialSpec(cjk), MaterialSpec(hangul)],
        script_rules={"han": 1, "kana": 1, "cjk_symbols": 1, "hangul": 2},
        default_weight=700,
        family_name="Parity Bold",
        style_name="Bold",
    )
    stamp = new_stamp()
    out_parallel = tmp_path / "parallel.ttf"
    out_serial = tmp_path / "serial.ttf"

    parallel_stages: list[tuple[str, float]] = []
    report_parallel = forge(spec, out_parallel, progress=lambda s, f: parallel_stages.append((s, f)), stamp=stamp)

    monkeypatch.setattr(forge_module, "_should_parallel_prepare", lambda *_args: False)
    serial_stages: list[tuple[str, float]] = []
    report_serial = forge(spec, out_serial, progress=lambda s, f: serial_stages.append((s, f)), stamp=stamp)

    # Both parallel and serial emit monotonic sub-stage progress through the same stages.
    for stages in (parallel_stages, serial_stages):
        fractions = [fraction for _, fraction in stages]
        assert fractions == sorted(fractions)
        assert all(0.0 <= fraction <= 1.0 for fraction in fractions)
        names = [stage.split(":")[0] for stage, _ in stages]
        runs = [names[0]] + [s for prev, s in zip(names, names[1:]) if s != prev]
        assert runs == ["plan", "prepare", "merge", "finish", "verify", "done"]
        assert sum(1 for s in names if s == "prepare") > len(spec.materials)
        finish_fractions = [f for s, f in stages if s == "finish"]
        assert len(finish_fractions) >= 4
        assert all(0.85 <= f < 0.95 for f in finish_fractions)

    # Reports match identically (modulo output_path)
    report_parallel.output_path = ""
    report_serial.output_path = ""
    assert report_parallel == report_serial

    # SFNT tables are byte-identical modulo head timestamps (created/modified)
    with TTFont(out_parallel) as fp, TTFont(out_serial) as fs:
        assert fp.getGlyphOrder() == fs.getGlyphOrder()
        assert sorted(fp.keys()) == sorted(fs.keys())
        fp["head"].created = fs["head"].created = 0
        fp["head"].modified = fs["head"].modified = 0
        fp["head"].checkSumAdjustment = fs["head"].checkSumAdjustment = 0
        for tag in sorted(fp.keys()):
            if tag == "GlyphOrder":
                continue
            assert fp.getTableData(tag) == fs.getTableData(tag), f"table {tag} differed"


def _worker_env_probe_prepare(
    material: MaterialSpec, codepoints, target_upem: int, weight: int | None, scale: float, workdir: Path, index: int
) -> PreparedFont:
    import logging
    import threading

    ft_level = logging.getLogger("fontTools").level
    has_watchdog = any(t.name == "fpengine-parent-watchdog" for t in threading.enumerate())
    # Writing directly to OS fd 1 must not corrupt protocol stdout; record worker state to a probe file.
    os.write(1, b"worker-fd1-noise\n")
    (workdir / f"probe-{index}.txt").write_text(f"{ft_level}:{int(has_watchdog)}")
    return prepare(material, codepoints, target_upem, weight, scale, workdir, index)


def test_parallel_worker_silences_fonttools_and_starts_watchdog(font_dir, tmp_path):
    import logging

    a, b = [read_faces(font_dir / name)[0] for name in ("A.ttf", "B.otf")]
    spec = ForgeSpec(materials=[MaterialSpec(a), MaterialSpec(b)], script_rules={"han": 1})
    _prepare_parallel(
        spec,
        plan(spec),
        a.upem,
        tmp_path,
        lambda stage, fraction: None,
        max_workers=2,
        prepare_fn=_worker_env_probe_prepare,
    )
    probes = [p.read_text() for p in sorted(tmp_path.glob("probe-*.txt"))]
    assert probes == [f"{logging.ERROR}:1", f"{logging.ERROR}:1"]


def test_parallel_forge_sigterm_exits_143_within_1s(fixture_fonts, tmp_path):
    """Subprocess SIGTERM during real parallel spawn prepare exits 143 in < 1.0 s with clean TMPDIR."""
    import json
    import subprocess
    import sys

    tmp_base = tmp_path / "tmp"
    out_path = tmp_path / "builds" / "out.ttf"
    request = {
        "spec": {
            "materials": [
                {"path": str(fixture_fonts / name), "index": 0}
                for name in ("FixtureSans-Regular.ttf", "FixtureCJK-Regular.otf", "FixtureHangul-Regular.ttf")
            ],
            "script_rules": {"han": 1, "kana": 1, "cjk_symbols": 1, "hangul": 2},
            "default_weight": 700,
            "family_name": "Cancel Parallel",
            "style_name": "Bold",
        },
        "output_path": str(out_path),
    }
    proc = subprocess.Popen(
        [sys.executable, "-I", "-B", "-m", "fpengine", "forge"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env={**os.environ, "TMPDIR": str(tmp_base)},
    )
    sent_at: float | None = None
    try:
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write(json.dumps(request).encode())
        proc.stdin.close()
        proc.stdin = None
        events = []
        while line := proc.stdout.readline():
            event = json.loads(line)
            events.append(event)
            # Synchronize with actual worker activity. On fast hosts a fixed sleep can outlast the forge.
            if event.get("stage") == "prepare" and event["fraction"] > 0.05 and sent_at is None:
                sent_at = time.monotonic()
                proc.send_signal(signal.SIGTERM)
        _, stderr = proc.communicate(timeout=10)
        assert sent_at is not None
        elapsed = time.monotonic() - sent_at
        assert proc.returncode == 143
        assert elapsed < 1.0, f"SIGTERM took {elapsed:.3f}s; stderr={stderr.decode()}"
        assert list(tmp_base.iterdir()) == []
        assert not out_path.exists()
        assert not list(out_path.parent.glob(".fpengine-*"))
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.communicate()


def test_forge_progress_substage_updates_are_monotonic_and_preserve_counts():
    emitted: list[dict] = []

    class Output:
        def emit(self, event, **fields):
            assert event == "progress"
            emitted.append(fields)

    # Serial mode: repeated sub-stage events for the same material do not over-increment material_index.
    serial = ForgeProgress(Output(), 2)
    serial("prepare:0:Font A", 0.05)
    serial("prepare:0:Font A", 0.20)
    serial("prepare:0:Font A", 0.35)
    serial("prepare:1:Font B", 0.35)
    serial("prepare:1:Font B", 0.50)
    serial("prepare:1:Font B", 0.65)
    serial("finish", 0.85)
    serial("finish", 0.89)
    serial("finish", 0.94)
    assert [(e["stage"], e.get("material_index"), e["fraction"]) for e in emitted] == [
        ("prepare", 0, 0.05),
        ("prepare", 0, 0.2),
        ("prepare", 0, 0.35),
        ("prepare", 1, 0.35),
        ("prepare", 1, 0.5),
        ("prepare", 1, 0.65),
        ("finish", None, 0.85),
        ("finish", None, 0.89),
        ("finish", None, 0.94),
    ]

    # Parallel mode: prepare:progress advances fraction while keeping done < total without incrementing done.
    emitted.clear()
    parallel = ForgeProgress(Output(), 3)
    parallel("prepare", 0.05)
    parallel("prepare:progress", 0.15)
    parallel("prepare:progress", 0.12)  # out-of-order regression clamped monotonically
    parallel("prepare", 0.25)
    parallel("prepare:progress", 0.40)
    parallel("prepare", 0.45)
    parallel("prepare:progress", 0.65)
    assert [(e["done"], e["total"], e["fraction"]) for e in emitted] == [
        (0, 3, 0.05),
        (0, 3, 0.15),
        (0, 3, 0.15),
        (1, 3, 0.25),
        (1, 3, 0.4),
        (2, 3, 0.45),
        (2, 3, 0.65),
    ]
    assert all("material_index" not in e for e in emitted)
