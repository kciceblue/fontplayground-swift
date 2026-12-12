from dataclasses import replace

from fpengine.face import read_face, read_faces
from fpengine.records import FACE_RECORD_KEYS, face_record
from tests.fixtures import build_font, cps


def test_output_framing_utf8_lines(run_helper, tmp_path):
    path = build_font(tmp_path / "Chinese.ttf", "合体测试", "Regular", cps("abc"))
    events, code, _, raw = run_helper("scan", {"files": [str(path)]})
    assert code == 0 and "合体测试".encode() in raw and b"\\u" not in raw
    assert raw.endswith(b"\n")
    assert events[1]["face"]["family"] == "合体测试"


def test_scan_streams_faces_in_request_order(run_helper, font_dir, tmp_path):
    text = tmp_path / "NotAFont.ttf"
    text.write_bytes(b"x" * 75)
    paths = [str(font_dir / "A.ttf"), str(font_dir / "T.ttc"), str(tmp_path / "missing/X.ttf"), str(text)]
    events, code, _, _ = run_helper("scan", {"files": paths})
    assert code == 0
    progress = [e for e in events if e["type"] == "progress"]
    assert [e["done"] for e in progress] == sorted(e["done"] for e in progress)
    assert progress[0]["done"] == 0 and progress[-1]["done"] == 4 and progress[-1]["fraction"] == 1
    middle = [e for e in events if e["type"] not in ("progress", "result")]
    assert [(e["face"]["path"], e["face"]["index"]) for e in middle[:3]] == [
        (paths[0], 0),
        (paths[1], 0),
        (paths[1], 1),
    ]
    assert middle[3]["code"] == "not_found" and middle[3]["message"] == "File not found."
    assert middle[4]["code"] == "unreadable"
    assert middle[4]["message"].startswith("Not a font file fontTools can read (")
    assert events[-1]["summary"] == {"files": 4, "faces": 3, "file_errors": 2, "duplicates": 0}


def test_scan_face_record_matches_reader(run_helper, font_dir, schemas):
    paths = [str(font_dir) + "//" + name for name in ("A.ttf", "B.otf", "T.ttc", "V.ttf")]
    events, _, _, _ = run_helper("scan", {"files": paths})
    faces = [e["face"] for e in events if e["type"] == "face"]
    expected = []
    for path in paths:
        for face in read_faces(path):
            record = face_record(face)
            record["path"] = path
            expected.append(record)
    assert faces == expected
    assert all(list(face) == schemas["face-record.schema.json"]["required"] == list(FACE_RECORD_KEYS) for face in faces)


def test_scan_duplicates_empty_and_directory(run_helper, font_dir):
    path = str(font_dir / "A.ttf")
    events, _, _, _ = run_helper("scan", {"files": [path, path]})
    assert events[-1]["summary"] == {"files": 1, "faces": 1, "file_errors": 0, "duplicates": 1}
    events, _, _, _ = run_helper("scan", {"files": []})
    assert len(events) == 1
    assert events[0]["summary"] == {"files": 0, "faces": 0, "file_errors": 0, "duplicates": 0}
    events, _, _, _ = run_helper("scan", {"files": [str(font_dir)]})
    assert events[1]["code"] == "io_error" and events[1]["message"] == "Not a regular file."


def test_scan_output_is_deterministic(run_helper, font_dir):
    request = {"files": [str(font_dir / name) for name in ("A.ttf", "T.ttc", "missing.ttf")]}
    left = run_helper("scan", request)[0]
    right = run_helper("scan", request)[0]
    assert [e for e in left if e["type"] != "progress"] == [e for e in right if e["type"] != "progress"]


def test_scan_serializes_all_faces_before_sending(monkeypatch, inprocess, font_dir):
    from fpengine.commands import scan

    real = scan.face_payload

    def fail_second(face, request_path):
        if face.index == 1:
            raise RuntimeError("bad metadata")
        return real(face, request_path)

    monkeypatch.setattr(scan, "face_payload", fail_second)
    events, code, _ = inprocess("scan", {"files": [str(font_dir / "T.ttc")]})
    assert code == 0 and not any(e["type"] == "face" for e in events)
    assert events[1]["code"] == "internal"


def test_face_payload_repairs_surrogates(font_dir):
    from fpengine.protocol.records import face_payload

    face = replace(
        read_faces(font_dir / "A.ttf")[0],
        family="x\ud800",
        local_names=("x\udc00",),
        axes=(("w\ud800ht", 100.0, 400.0, 900.0),),
        ot_gsub=("la\ud800n",),
        ot_gpos=("ar\udc00b",),
        licence_class="open\ud800",
        vendor_id="V\udc00ND",
        licence_notice="Notice \ud800 text",
        shapes_groups=("arab\udc00",),
        codepoint_ranges=((65, 90), (97, 122)),
        unshaped=frozenset({160, 161, 200}),
    )
    record = face_payload(face, "/a//b.ttf")
    assert list(record) == list(FACE_RECORD_KEYS)
    assert record["family"] == "x\ufffd"
    assert record["local_names"] == ["x\ufffd"]
    assert record["axes"] == [{"tag": "w\ufffdht", "min": 100.0, "default": 400.0, "max": 900.0}]
    assert record["ot_scripts"] == {"gsub": ["la\ufffdn"], "gpos": ["ar\ufffdb"]}
    assert record["licence"] == {"class": "open\ufffd", "vendor_id": "V\ufffdND", "notice": "Notice \ufffd text"}
    assert record["shapes_groups"] == ["arab\ufffd"]
    assert record["coverage"] == [[65, 90], [97, 122]]
    assert record["unshaped"] == [[160, 161], [200, 200]]
    assert record["path"] == "/a//b.ttf"


def test_face_payload_skips_clean_strings_on_numeric_ranges(font_dir, monkeypatch):
    from fpengine.protocol import records as proto_records

    base_face = read_faces(font_dir / "A.ttf")[0]
    small_face = replace(base_face, codepoint_ranges=((65, 66),), unshaped=frozenset())
    large_face = replace(
        base_face,
        codepoint_ranges=tuple((i * 2, i * 2) for i in range(500)),
        unshaped=frozenset(i * 2 for i in range(100)),
    )

    real_clean = proto_records.clean_strings
    calls = 0

    def counting_clean(value: object) -> object:
        nonlocal calls
        calls += 1
        return real_clean(value)

    monkeypatch.setattr(proto_records, "clean_strings", counting_clean)

    small_record = proto_records.face_payload(small_face, "/small.ttf")
    small_calls = calls
    calls = 0
    large_record = proto_records.face_payload(large_face, "/large.ttf")
    large_calls = calls

    assert large_calls == small_calls
    assert large_calls < 100
    assert list(large_record) == list(FACE_RECORD_KEYS)
    assert small_record["coverage"] == [[65, 66]]
    assert small_record["unshaped"] == []
    assert large_record["coverage"] == [[i * 2, i * 2] for i in range(500)]
    assert large_record["unshaped"] == [[i * 2, i * 2] for i in range(100)]


def test_read_face_only_builds_requested_metadata(font_dir, monkeypatch):
    import fpengine.face as reader

    real, seen = reader._face, []

    def record(font, path, index, *args):
        seen.append(index)
        return real(font, path, index, *args)

    expected = read_faces(font_dir / "T.ttc")[1]
    monkeypatch.setattr(reader, "_face", record)
    assert read_face(font_dir / "T.ttc", 1) == expected
    assert seen == [1]


def test_scan_pool_preserves_request_order_and_matches_single_worker(run_helper, font_dir, tmp_path):
    import shutil

    paths = []
    for i in range(30):
        src = font_dir / ("T.ttc" if i % 3 == 0 else "A.ttf")
        dst = tmp_path / f"font_{i:02d}{src.suffix}"
        shutil.copyfile(src, dst)
        paths.append(str(dst))
    bad = tmp_path / "NotAFont.ttf"
    bad.write_bytes(b"not a font")
    paths.extend([str(tmp_path / "missing.ttf"), str(bad), str(tmp_path)])

    seq_events, seq_code, _, _ = run_helper("scan", {"files": paths}, env={"FPENGINE_SCAN_WORKERS": "1"})
    pool_events, pool_code, _, _ = run_helper("scan", {"files": paths}, env={"FPENGINE_SCAN_WORKERS": "2"})

    assert seq_code == 0 and pool_code == 0
    assert [e for e in pool_events if e["type"] != "progress"] == [e for e in seq_events if e["type"] != "progress"]
    progress = [e for e in pool_events if e["type"] == "progress"]
    assert [e["done"] for e in progress] == sorted(e["done"] for e in progress)
    assert progress[0]["done"] == 0 and progress[-1]["done"] == len(paths) and progress[-1]["fraction"] == 1


def test_scan_monkeypatched_read_faces_stays_in_process(font_dir, tmp_path, monkeypatch):
    import io
    import shutil

    from fpengine.commands import scan as scan_cmd
    from fpengine.protocol.events import EventWriter
    from fpengine.protocol.requests import ScanRequest

    paths = []
    for i in range(scan_cmd.MIN_POOL_FILES):
        dst = tmp_path / f"font_{i:02d}.ttf"
        shutil.copyfile(font_dir / "A.ttf", dst)
        paths.append(str(dst))

    seen: list[str] = []
    real = scan_cmd.read_faces

    def patched(path):
        seen.append(path)
        return real(path)

    monkeypatch.setattr(scan_cmd, "read_faces", patched)
    monkeypatch.setenv("FPENGINE_SCAN_WORKERS", "2")
    buf = io.BytesIO()
    assert scan_cmd.run(ScanRequest(files=tuple(paths)), EventWriter(buf)) == 0
    assert seen == paths
