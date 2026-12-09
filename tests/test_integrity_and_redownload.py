import asyncio
import base64
import hashlib
from pathlib import Path
import struct
from types import SimpleNamespace
import zipfile
import zlib

from aiohttp import web
import aiohttp
import pytest

from core.engine.chunk_planner import Chunk, ChunkPlanner
from core.engine.downloader import DownloadEngine
from core.engine.host_coordinator import HostCoordinator
from core.engine.integrity import (
    RAR4_MAGIC,
    RAR5_MAGIC,
    SEVENZ_MAGIC,
    verify_downloaded_file,
)
from core.engine.storage import StorageEngine
from core.engine import worker as worker_mod
from core.engine.worker import ChunkWorker
from core.network.models import NetworkAdapter
from core.scheduler.queue_manager import QueueManager
from core.scheduler.state_store import StateStore
from core.scheduler.task import DownloadStatus, DownloadTask


def _encode_vint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            break
    return bytes(out)


def _make_rar5_block(head_type: int, head_flags: int = 0, payload: bytes = b"") -> bytes:
    body = bytearray()
    body.extend(_encode_vint(head_type))
    body.extend(_encode_vint(head_flags))
    if payload:
        body.extend(_encode_vint(len(payload)))
    head_size_vint = _encode_vint(len(body))
    crc = zlib.crc32(head_size_vint + bytes(body)) & 0xFFFFFFFF
    return struct.pack("<I", crc) + head_size_vint + bytes(body) + payload


def _build_valid_rar5(payload: bytes = b"hello rar5 data") -> bytes:
    # Main archive header (type 1), File header with data flag (type 2, flags 0x0002), End of archive (type 5)
    main_blk = _make_rar5_block(head_type=1, head_flags=0)
    data_blk = _make_rar5_block(head_type=2, head_flags=0x0002, payload=payload)
    end_blk = _make_rar5_block(head_type=5, head_flags=0)
    return RAR5_MAGIC + main_blk + data_blk + end_blk


def _make_rar4_block(head_type: int, head_flags: int = 0, payload: bytes = b"") -> bytes:
    has_add_size = bool((head_flags & 0x8000) or head_type == 0x74)
    head_size = 11 if has_add_size else 7
    hdr_wo_crc = bytearray(struct.pack("<BHH", head_type, head_flags, head_size))
    if has_add_size:
        hdr_wo_crc.extend(struct.pack("<I", len(payload)))
    crc16 = zlib.crc32(bytes(hdr_wo_crc)) & 0xFFFF
    return struct.pack("<H", crc16) + bytes(hdr_wo_crc) + payload


def _build_valid_rar4(payload: bytes = b"hello rar4 data") -> bytes:
    main_blk = _make_rar4_block(head_type=0x73, head_flags=0)
    file_blk = _make_rar4_block(head_type=0x74, head_flags=0x8000, payload=payload)
    end_blk = _make_rar4_block(head_type=0x7B, head_flags=0)
    return RAR4_MAGIC + main_blk + file_blk + end_blk


def _build_valid_7z(next_header: bytes = b"\x17\x06\x00\x00") -> bytes:
    packed_body = b"packed_7z_stream"
    next_off = len(packed_body)
    next_size = len(next_header)
    next_crc = zlib.crc32(next_header) & 0xFFFFFFFF
    start_fields = struct.pack("<QQI", next_off, next_size, next_crc)
    start_crc = zlib.crc32(start_fields) & 0xFFFFFFFF
    return SEVENZ_MAGIC + b"\x00\x04" + struct.pack("<I", start_crc) + start_fields + packed_body + next_header


def test_integrity_rar5_rar4_zip_7z_and_guards(tmp_path: Path):
    # 1. Valid RAR5
    rar5_ok = tmp_path / "ok.part01.rar"
    rar5_bytes = _build_valid_rar5()
    rar5_ok.write_bytes(rar5_bytes)
    res = verify_downloaded_file(rar5_ok, expected_size=len(rar5_bytes), compute_sha256=True)
    assert res.ok is True
    assert res.status == "ok"
    assert res.sha256 == hashlib.sha256(rar5_bytes).hexdigest()

    # 2. Corrupted RAR5 header CRC
    rar5_bad_crc = tmp_path / "bad_crc.rar"
    corrupted = bytearray(rar5_bytes)
    corrupted[10] ^= 0xFF
    rar5_bad_crc.write_bytes(bytes(corrupted))
    res_bad = verify_downloaded_file(rar5_bad_crc)
    assert res_bad.ok is False
    assert "Checksum header RAR5 corrotto" in res_bad.message

    # 3. Truncated RAR5
    rar5_trunc = tmp_path / "trunc.rar"
    rar5_trunc.write_bytes(rar5_bytes[:-10])
    res_trunc = verify_downloaded_file(rar5_trunc)
    assert res_trunc.ok is False

    # 4. Valid RAR4
    rar4_ok = tmp_path / "ok_v4.rar"
    rar4_bytes = _build_valid_rar4()
    rar4_ok.write_bytes(rar4_bytes)
    res_rar4 = verify_downloaded_file(rar4_ok, expected_size=len(rar4_bytes))
    assert res_rar4.ok is True

    # 5. Sparse zero-filled .rar (>= 1 MB with valid RAR5 header + zero holes inside)
    rar5_zeros = tmp_path / "holes.rar"
    hole_payload = b"\x00" * (2 * 1024 * 1024)
    rar5_zeros.write_bytes(_build_valid_rar5(payload=hole_payload))
    res_zeros = verify_downloaded_file(rar5_zeros)
    assert res_zeros.ok is False
    assert "blocchi vuoti" in res_zeros.message.lower()

    # 6. HTML error page saved as .rar
    html_rar = tmp_path / "error.rar"
    html_rar.write_bytes(b"<!DOCTYPE html><html><body>Cloudflare error</body></html>")
    res_html = verify_downloaded_file(html_rar)
    assert res_html.ok is False
    assert "HTML" in res_html.message

    # 7. Valid ZIP & corrupted ZIP CRC
    zip_ok = tmp_path / "ok.zip"
    with zipfile.ZipFile(zip_ok, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("hello.txt", b"Hello Getly Integrity!" * 100)
    assert verify_downloaded_file(zip_ok).ok is True

    zip_bad = tmp_path / "bad.zip"
    zbytes = bytearray(zip_ok.read_bytes())
    zbytes[len(zbytes) // 3] ^= 0x55
    zip_bad.write_bytes(bytes(zbytes))
    assert verify_downloaded_file(zip_bad).ok is False

    # 8. Valid 7z & corrupted 7z CRC
    sz_ok = tmp_path / "ok.7z"
    sz_bytes = _build_valid_7z()
    sz_ok.write_bytes(sz_bytes)
    assert verify_downloaded_file(sz_ok, expected_size=len(sz_bytes)).ok is True

    sz_bad = tmp_path / "bad.7z"
    bad7 = bytearray(sz_bytes)
    bad7[-1] ^= 0xAA
    sz_bad.write_bytes(bytes(bad7))
    assert verify_downloaded_file(sz_bad).ok is False

    # 9. Size mismatch
    res_size = verify_downloaded_file(rar5_ok, expected_size=len(rar5_bytes) + 123)
    assert res_size.ok is False
    assert "Dimensione non corrispondente" in res_size.message

    # 10. MD5 base64 match & mismatch
    md5_b64 = base64.b64encode(hashlib.md5(rar5_bytes).digest()).decode("ascii")
    assert verify_downloaded_file(rar5_ok, expected_md5=md5_b64).ok is True
    assert verify_downloaded_file(rar5_ok, expected_md5="0" * 32).ok is False


@pytest.mark.asyncio
async def test_chunk_worker_guards_and_overflow_clamping(tmp_path: Path, monkeypatch):
    adapter = NetworkAdapter(name="eth0", ip="127.0.0.1", is_up=True)
    host_coord = HostCoordinator()

    async def make_worker_and_run(app_handler, filepath: Path, chunk: Chunk, mock_curl=None):
        app = web.Application()
        app.router.add_get("/file.rar", app_handler)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        port = site._server.sockets[0].getsockname()[1]

        planner = ChunkPlanner(total_size=max(2048, chunk.end_byte + 1), active_interfaces_count=1, existing_chunks=[chunk])
        storage = StorageEngine(filepath=filepath, total_size=max(2048, chunk.end_byte + 1), sparse=False)
        await storage.open()

        try:
            async with aiohttp.ClientSession() as session:
                w = ChunkWorker(
                    worker_id=0,
                    adapter=adapter,
                    session=session,
                    url=f"http://127.0.0.1:{port}/file.rar",
                    planner=planner,
                    storage=storage,
                    max_retries=1,
                    host_coordinator=host_coord,
                )
                ok = await w._download_chunk(chunk)
                return ok, w, planner
        finally:
            await storage.close()
            await runner.cleanup()

    # Case A: HTTP 200 when start_offset > 0 must be rejected
    async def h200(_req):
        return web.Response(status=200, body=b"full_body_data", content_type="application/octet-stream")

    ok, w, _ = await make_worker_and_run(h200, tmp_path / "c200.rar", Chunk(0, 100, 199))
    assert ok is False
    assert w.last_error and "200" in w.last_error

    # Case B: Content-Range mismatch must be rejected
    async def h_bad_cr(_req):
        return web.Response(
            status=206,
            body=b"A" * 100,
            headers={"Content-Range": "bytes 0-99/2048"},
            content_type="application/octet-stream",
        )

    ok, w, _ = await make_worker_and_run(h_bad_cr, tmp_path / "c_cr.rar", Chunk(0, 100, 199))
    assert ok is False
    assert w.last_error and "Content-Range" in w.last_error

    # Case C: text/html on binary .rar must be rejected
    async def h_html(_req):
        return web.Response(
            status=206,
            body=b"<html>oops</html>",
            headers={"Content-Range": "bytes 0-16/2048"},
            content_type="text/html",
        )

    ok, w, _ = await make_worker_and_run(h_html, tmp_path / "c_html.rar", Chunk(0, 0, 16))
    assert ok is False
    assert w.last_error and "HTML" in w.last_error

    # Case D: Excess bytes returned beyond end_byte are clamped cleanly (next byte stays untouched)
    async def h_overflow(_req):
        return web.Response(
            status=206,
            body=b"B" * 200,  # 200 bytes when chunk only expects 100 (0..99)
            headers={"Content-Range": "bytes 0-199/2048"},
            content_type="application/octet-stream",
        )

    p_over = tmp_path / "c_over.rar"
    p_over.write_bytes(b"\xFF" * 2048)
    ok, w, planner = await make_worker_and_run(h_overflow, p_over, Chunk(0, 0, 99))
    assert ok is True
    assert planner.chunks[0].bytes_downloaded == 100
    raw = p_over.read_bytes()
    assert raw[:100] == b"B" * 100
    assert raw[100:110] == b"\xFF" * 10

    # Case E: Incomplete curl_cffi stream must NOT mark chunk completed
    class FakeCurlResp:
        status_code = 206
        reason = "Partial"
        headers = {"content-type": "application/octet-stream", "content-range": "bytes 0-99/2048"}

        async def aiter_content(self, _buf):
            yield b"X" * 40  # truncated before 100

    class FakeCurlSession:
        def __init__(self, **_kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_args):
            return False

        async def get(self, *_args, **_kwargs):
            return FakeCurlResp()

    monkeypatch.setattr(worker_mod, "HAVE_CURL_CFFI", True)
    monkeypatch.setattr(worker_mod, "CurlAsyncSession", FakeCurlSession)

    async def h403(_req):
        return web.Response(status=403, text="blocked")

    ok, w, planner = await make_worker_and_run(h403, tmp_path / "c_curl.rar", Chunk(0, 0, 99))
    assert ok is False
    assert planner.chunks[0].is_completed is False
    assert planner.chunks[0].bytes_downloaded == 40


@pytest.mark.asyncio
async def test_download_engine_truncated_single_stream_returns_false(tmp_path: Path):
    class FakeStreamContent:
        def __init__(self, data: bytes):
            self._data = data
            self._pos = 0

        async def read(self, n: int) -> bytes:
            if self._pos >= len(self._data):
                return b""
            out = self._data[self._pos : self._pos + n]
            self._pos += len(out)
            return out

    class FakeResponse:
        status = 200
        reason = "OK"
        headers = {"Content-Length": "1000", "Content-Type": "application/octet-stream"}
        content = FakeStreamContent(b"ONLY_300" * 30)  # 240 bytes < 1000

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_args):
            return False

    class FakeSession:
        def get(self, *_args, **_kwargs):
            return FakeResponse()

    adapter = NetworkAdapter(name="eth0", ip="127.0.0.1", is_up=True)
    pool = SimpleNamespace(
        is_initialized=True,
        active_adapters=[adapter],
        all_adapters=[adapter],
        primary_adapter=adapter,
        get_primary_adapter_and_session=lambda: (adapter, FakeSession()),
    )

    dest = tmp_path / "dl"
    dest.mkdir()
    engine = DownloadEngine(
        url="https://example.com/archive.rar",
        destination_dir=dest,
        session_pool=pool,
        custom_filename="archive.rar",
        host_coordinator=HostCoordinator(),
    )
    engine.info = SimpleNamespace(
        url="https://example.com/archive.rar",
        filename="archive.rar",
        total_size=1000,
        supports_ranges=False,
        content_type="application/octet-stream",
        content_md5=None,
    )

    ok = await engine.start()
    assert ok is False
    assert engine.error_message and "Download incompleto" in engine.error_message


@pytest.mark.asyncio
async def test_queue_manager_integrity_gate_redownload_and_sparse_guard(tmp_path: Path):
    db_file = tmp_path / "qm_test.db"
    dl_dir = tmp_path / "downloads"
    dl_dir.mkdir()
    store = StateStore(db_file)
    adapter = NetworkAdapter(name="eth0", ip="127.0.0.1", is_up=True)
    pool = SimpleNamespace(
        is_initialized=True,
        active_adapters=[adapter],
        all_adapters=[adapter],
        initialize=lambda: asyncio.sleep(0),
        close=lambda: asyncio.sleep(0),
    )

    qm = QueueManager(session_pool=pool, state_store=store, default_download_dir=dl_dir)
    qm._is_running = True

    # 1. Corrupt RAR written by DownloadEngine -> QueueManager must mark FAILED ("Integrità file non valida")
    corrupt_task = DownloadTask(
        url="https://example.com/bad.rar",
        destination_dir=dl_dir,
        filename="bad.rar",
        status=DownloadStatus.PENDING,
        total_size=512,
    )
    store.save_task(corrupt_task)
    qm._tasks[corrupt_task.task_id] = corrupt_task

    from core.scheduler import queue_manager as qm_mod

    class StubCorruptEngine:
        def __init__(self, **kwargs):
            self.target_filepath = dl_dir / "bad.rar"
            self.info = SimpleNamespace(total_size=512, content_md5=None)
            self._total_downloaded = 512
            self.error_message = None

        async def start(self):
            self.target_filepath.write_bytes(b"NOT_A_VALID_RAR_HEADER" + b"\x00" * (512 - 22))
            return True

        async def cancel(self):
            pass

    orig_engine_cls = qm_mod.DownloadEngine
    qm_mod.DownloadEngine = StubCorruptEngine
    try:
        await qm._task_queue.put(corrupt_task)
        await qm._run_task_guarded(corrupt_task)
    finally:
        qm_mod.DownloadEngine = orig_engine_cls

    assert corrupt_task.status == DownloadStatus.FAILED
    assert corrupt_task.error_message and corrupt_task.error_message.startswith("Integrità file non valida:")

    # 2. check_files_status must NOT promote a sparse FAILED HTTP file back to COMPLETED
    sparse_http = DownloadTask(
        url="https://example.com/sparse.rar",
        destination_dir=dl_dir,
        filename="sparse.rar",
        status=DownloadStatus.FAILED,
        task_type="HTTP",
        total_size=2048,
        downloaded_bytes=100,
    )
    (dl_dir / "sparse.rar").write_bytes(b"\x00" * 2048)
    store.save_task(sparse_http)
    qm._tasks[sparse_http.task_id] = sparse_http
    qm.check_files_status()
    assert sparse_http.status == DownloadStatus.FAILED

    # 3. verify_task_integrity & redownload_task
    valid_rar_path = dl_dir / "good.part01.rar"
    valid_rar_bytes = _build_valid_rar5()
    valid_rar_path.write_bytes(valid_rar_bytes)

    good_task = DownloadTask(
        url="https://example.com/good.part01.rar",
        destination_dir=dl_dir,
        filename="good.part01.rar",
        status=DownloadStatus.COMPLETED,
        total_size=len(valid_rar_bytes),
        downloaded_bytes=len(valid_rar_bytes),
    )
    store.save_task(good_task)
    store.save_chunks(good_task.task_id, [Chunk(0, 0, len(valid_rar_bytes) - 1, len(valid_rar_bytes), True)])
    qm._tasks[good_task.task_id] = good_task

    report_ok = await qm.verify_task_integrity(good_task.task_id)
    assert report_ok["ok"] is True
    assert report_ok["sha256"] == hashlib.sha256(valid_rar_bytes).hexdigest()

    # Corrupt it on disk -> verify_task_integrity marks FAILED
    valid_rar_path.write_bytes(b"corrupted bytes now")
    report_fail = await qm.verify_task_integrity(good_task.task_id)
    assert report_fail["ok"] is False
    assert good_task.status == DownloadStatus.FAILED

    # Redownload deletes file, deletes chunks, resets progress, and re-enqueues PENDING
    ok_redl = await qm.redownload_task(good_task.task_id)
    assert ok_redl is True
    assert not valid_rar_path.exists()
    assert store.load_chunks(good_task.task_id) == []
    assert good_task.downloaded_bytes == 0
    assert good_task.status == DownloadStatus.PENDING
    assert good_task.task_id in qm._enqueued_ids


def test_dense_zero_hole_detection_catches_localized_missing_chunk(tmp_path: Path):
    # Construct a ~12 MB RAR5 archive with non-zero compressed data except an 8 MB zero hole at 2..10 MB
    chunk_a = bytearray((i * 37) % 251 + 1 for i in range(2 * 1024 * 1024))
    hole = b"\x00" * (8 * 1024 * 1024)
    chunk_b = bytearray((i * 53) % 241 + 1 for i in range(2 * 1024 * 1024))
    payload = bytes(chunk_a) + hole + bytes(chunk_b)

    rar_path = tmp_path / "partial_hole.part4.rar"
    rar_bytes = _build_valid_rar5(payload=payload)
    rar_path.write_bytes(rar_bytes)

    res = verify_downloaded_file(rar_path, expected_size=len(rar_bytes))
    assert res.ok is False
    assert "blocchi vuoti" in res.message.lower()


@pytest.mark.asyncio
async def test_storage_engine_unbuffered_write_error_and_truncate(tmp_path: Path):
    target = tmp_path / "out.bin"
    se = StorageEngine(target, total_size=1024, sparse=True)
    await se.open()
    await se.write(0, b"HELLO")
    await se.write(512, b"WORLD")
    await se.truncate(600)
    await se.close()

    content = target.read_bytes()
    assert len(content) == 600
    assert content[:5] == b"HELLO"
    assert content[512:517] == b"WORLD"

    # Write error must propagate on flush() instead of silently succeeding
    err_target = tmp_path / "err.bin"
    se_err = StorageEngine(err_target, total_size=128, sparse=True)
    await se_err.open()

    def _boom(_offset, _data):
        raise OSError(28, "No space left on device")

    se_err._write_sync = _boom
    await se_err.write(0, b"fail-me")
    with pytest.raises(OSError, match="No space left on device"):
        await se_err.flush()
    await se_err.close()


@pytest.mark.asyncio
async def test_queue_manager_serializes_integrity_and_blocks_local_file_resume(tmp_path: Path):
    import time
    from core.scheduler import queue_manager as qm_mod

    db_file = tmp_path / "serial.db"
    dl_dir = tmp_path / "dl"
    dl_dir.mkdir()
    store = StateStore(db_file)
    adapter = NetworkAdapter(name="eth0", ip="127.0.0.1", is_up=True)
    pool = SimpleNamespace(
        is_initialized=True,
        active_adapters=[adapter],
        all_adapters=[adapter],
        initialize=lambda: asyncio.sleep(0),
        close=lambda: asyncio.sleep(0),
    )
    qm = QueueManager(session_pool=pool, state_store=store, default_download_dir=dl_dir)

    local_task = DownloadTask(
        url="file://imported.rar",
        destination_dir=dl_dir,
        filename="imported.rar",
        status=DownloadStatus.FAILED,
    )
    (dl_dir / "imported.rar").write_bytes(_build_valid_rar5())
    store.save_task(local_task)
    qm._tasks[local_task.task_id] = local_task

    assert await qm.resume_task(local_task.task_id) is False
    assert local_task.status == DownloadStatus.FAILED

    active = 0
    max_active = 0
    orig_verify = qm_mod.verify_downloaded_file

    def slow_verify(path, expected_size=0, expected_md5=None, compute_sha256=False):
        nonlocal active, max_active
        active += 1
        max_active = max(max_active, active)
        try:
            time.sleep(0.05)
            return orig_verify(path, expected_size, expected_md5, compute_sha256)
        finally:
            active -= 1

    qm_mod.verify_downloaded_file = slow_verify
    try:
        r1, r2, r3 = await asyncio.gather(
            qm.verify_task_integrity(local_task.task_id),
            qm.verify_task_integrity(local_task.task_id),
            qm.verify_task_integrity(local_task.task_id),
        )
        assert r1["ok"] is True and r2["ok"] is True and r3["ok"] is True
        assert max_active == 1
    finally:
        qm_mod.verify_downloaded_file = orig_verify
