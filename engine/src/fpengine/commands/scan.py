"""Stream one file at a time (or via a bounded worker pool) so a catalog scan does not retain every font."""

import inspect
import logging
import multiprocessing
import os
import queue
import stat
import sys
from time import monotonic

from fpengine.face import read_faces
from fpengine.protocol import cancel, watchdog
from fpengine.protocol.events import EventWriter
from fpengine.protocol.records import face_payload
from fpengine.protocol.requests import ScanRequest

DEFAULT_MAX_WORKERS = 4
MIN_POOL_FILES = 32
_REAL_READ_FACES = read_faces
_TERMINATE_GRACE_S = 0.5

_FileOutcome = tuple[list[dict[str, object]] | None, tuple[str, str] | None]


class _NotRegular(Exception):
    pass


def _worker_budget() -> int:
    cpu_default = min(DEFAULT_MAX_WORKERS, max(1, os.cpu_count() or 1))
    raw = os.environ.get("FPENGINE_SCAN_WORKERS", "").strip()
    if not raw:
        return cpu_default
    try:
        value = int(raw)
    except ValueError:
        return cpu_default
    return max(1, value)


def _call_read_faces(path: str, st: os.stat_result):
    if read_faces is _REAL_READ_FACES:
        return read_faces(path, stat_result=st)
    params = inspect.signature(read_faces).parameters
    if "stat_result" in params or any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values()):
        return read_faces(path, stat_result=st)
    return read_faces(path)


def _scan_file(path: str) -> _FileOutcome:
    faces = records = None
    try:
        st = os.stat(path)
        if not stat.S_ISREG(st.st_mode):
            raise _NotRegular
        faces = _call_read_faces(path, st)
    except _NotRegular:
        return None, ("io_error", "Not a regular file.")
    except FileNotFoundError:
        return None, ("not_found", "File not found.")
    except OSError as exc:
        return None, ("io_error", f"Can't read this file ({exc.strerror or exc}).")
    except Exception as exc:
        return None, ("unreadable", f"Not a font file fontTools can read ({type(exc).__name__}: {exc}).")
    try:
        records = [face_payload(face, request_path=path) for face in faces]
    except Exception as exc:
        return None, ("internal", f"Unexpected error while reading this file ({type(exc).__name__}: {exc}).")
    return records, None


def _worker_main(task_q: multiprocessing.Queue, result_q: multiprocessing.Queue) -> None:
    """Process scan items in a spawned worker without touching protocol stdout."""
    try:
        os.dup2(sys.stderr.fileno(), 1)
    except (OSError, ValueError, AttributeError):
        pass
    sys.stdout = sys.stderr
    log_level = os.environ.get("FPENGINE_LOG", "info").lower()
    logging.getLogger("fontTools").setLevel(logging.WARNING if log_level == "debug" else logging.ERROR)
    watchdog.start_parent_watchdog()
    try:
        while True:
            item = task_q.get()
            if item is None:
                return
            idx, path = item
            result_q.put((idx, _scan_file(path)))
    except KeyboardInterrupt:
        return


def _terminate_workers(procs: list[multiprocessing.process.BaseProcess], *, force: bool) -> None:
    started = [proc for proc in procs if proc.pid is not None]
    if force:
        for proc in started:
            if proc.is_alive():
                proc.terminate()
    deadline = monotonic() + _TERMINATE_GRACE_S
    for proc in started:
        remaining = max(0.0, deadline - monotonic())
        proc.join(timeout=remaining)
    for proc in started:
        if proc.is_alive():
            proc.kill()
            proc.join(timeout=_TERMINATE_GRACE_S)


def run(req: ScanRequest, out: EventWriter) -> int:
    files = list(dict.fromkeys(req.files))
    n, faces_sent, errors = len(files), 0, 0

    def emit_outcome(path: str, outcome: _FileOutcome) -> None:
        nonlocal faces_sent, errors
        records, err = outcome
        if err is not None:
            code, message = err
            out.emit("file_error", path=path, code=code, message=message)
            errors += 1
        elif records is not None:
            for record in records:
                out.emit("face", face=record)
                faces_sent += 1

    if n:
        out.emit("progress", stage="scan", fraction=0.0, done=0, total=n)
    last = monotonic()

    def maybe_progress(done: int) -> None:
        nonlocal last
        if done == n or monotonic() - last >= 0.25:
            out.emit("progress", stage="scan", fraction=round(done / n, 4), done=done, total=n)
            last = monotonic()

    workers = _worker_budget()
    patched_in_process = read_faces is not _REAL_READ_FACES and not os.environ.get("FPENGINE_SCAN_ALLOW_PATCHED_POOL")
    if n < MIN_POOL_FILES or workers <= 1 or patched_in_process:
        for k, path in enumerate(files, 1):
            cancel.checkpoint()
            outcome = _scan_file(path)
            emit_outcome(path, outcome)
            outcome = None
            maybe_progress(k)
    else:
        pool_size = min(workers, n)
        max_in_flight = 2 * pool_size
        ctx = multiprocessing.get_context("spawn")
        task_q = ctx.Queue()
        result_q = ctx.Queue()
        procs = [ctx.Process(target=_worker_main, args=(task_q, result_q)) for _ in range(pool_size)]
        aborted = False
        try:
            for proc in procs:
                cancel.checkpoint()
                proc.start()

            next_submit = 0
            next_emit = 0
            reorder: dict[int, _FileOutcome] = {}

            while next_submit < n and (next_submit - next_emit) < max_in_flight:
                task_q.put((next_submit, files[next_submit]))
                next_submit += 1

            while next_emit < n:
                cancel.checkpoint()
                try:
                    idx, outcome = result_q.get(timeout=0.1)
                except queue.Empty:
                    if any(proc.exitcode is not None for proc in procs):
                        raise RuntimeError("Scan worker exited unexpectedly.") from None
                    continue
                reorder[idx] = outcome
                outcome = None
                while next_emit in reorder:
                    cancel.checkpoint()
                    ready = reorder.pop(next_emit)
                    emit_outcome(files[next_emit], ready)
                    ready = None
                    next_emit += 1
                    maybe_progress(next_emit)
                while next_submit < n and (next_submit - next_emit) < max_in_flight:
                    task_q.put((next_submit, files[next_submit]))
                    next_submit += 1

            for _ in procs:
                task_q.put(None)
        except BaseException:
            aborted = True
            raise
        finally:
            with cancel.critical():
                _terminate_workers(procs, force=aborted)
                task_q.close()
                result_q.close()
                if aborted:
                    task_q.cancel_join_thread()
                    result_q.cancel_join_thread()
                else:
                    task_q.join_thread()
                    result_q.join_thread()

    out.terminal(
        "result",
        command="scan",
        summary={
            "files": n,
            "faces": faces_sent,
            "file_errors": errors,
            "duplicates": len(req.files) - n,
        },
    )
    return 0
