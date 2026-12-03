import pytest
from pathlib import Path
import tempfile
from core.scheduler.categories import (
    CATEGORY_COMPRESSED,
    CATEGORY_PROGRAMS,
    CATEGORY_VIDEO,
    CATEGORY_AUDIO,
    CATEGORY_DOCUMENTS,
    CATEGORY_IMAGES_ISO,
    CATEGORY_OTHER,
    ALL_CATEGORIES,
    detect_category,
    get_category_subfolder,
)
from core.scheduler.task import DownloadTask, DownloadStatus
from core.scheduler.state_store import StateStore
from core.scheduler.queue_manager import QueueManager
from core.network.session_pool import MultiInterfaceSessionPool


def test_detect_category_by_extension():
    # Compressi
    assert detect_category("archive.zip") == CATEGORY_COMPRESSED
    assert detect_category("archive.rar") == CATEGORY_COMPRESSED
    assert detect_category("archive.7z") == CATEGORY_COMPRESSED
    assert detect_category("archive.tar.gz") == CATEGORY_COMPRESSED
    assert detect_category("archive.bz2") == CATEGORY_COMPRESSED
    assert detect_category("archive.xz") == CATEGORY_COMPRESSED

    # Programmi
    assert detect_category("setup.exe") == CATEGORY_PROGRAMS
    assert detect_category("installer.msi") == CATEGORY_PROGRAMS
    assert detect_category("app.apk") == CATEGORY_PROGRAMS
    assert detect_category("app.dmg") == CATEGORY_PROGRAMS
    assert detect_category("package.deb") == CATEGORY_PROGRAMS
    assert detect_category("program.AppImage") == CATEGORY_PROGRAMS

    # Video
    assert detect_category("movie.mp4") == CATEGORY_VIDEO
    assert detect_category("clip.mkv") == CATEGORY_VIDEO
    assert detect_category("film.avi") == CATEGORY_VIDEO
    assert detect_category("video.webm") == CATEGORY_VIDEO

    # Audio
    assert detect_category("song.mp3") == CATEGORY_AUDIO
    assert detect_category("track.flac") == CATEGORY_AUDIO
    assert detect_category("sound.wav") == CATEGORY_AUDIO
    assert detect_category("podcast.m4a") == CATEGORY_AUDIO

    # Documenti & 3D
    assert detect_category("paper.pdf") == CATEGORY_DOCUMENTS
    assert detect_category("sheet.xlsx") == CATEGORY_DOCUMENTS
    assert detect_category("doc.docx") == CATEGORY_DOCUMENTS
    assert detect_category("model.stl") == CATEGORY_DOCUMENTS
    assert detect_category("cad.step") == CATEGORY_DOCUMENTS

    # Immagini & ISO
    assert detect_category("os.iso") == CATEGORY_IMAGES_ISO
    assert detect_category("disk.img") == CATEGORY_IMAGES_ISO
    assert detect_category("photo.jpg") == CATEGORY_IMAGES_ISO
    assert detect_category("image.png") == CATEGORY_IMAGES_ISO
    assert detect_category("graphic.webp") == CATEGORY_IMAGES_ISO

    # Altro
    assert detect_category("unknown.dat") == CATEGORY_OTHER
    assert detect_category("file_without_extension") == CATEGORY_OTHER


def test_detect_category_by_mime_and_url_query():
    # MIME detection
    assert detect_category("download", mime_type="application/zip") == CATEGORY_COMPRESSED
    assert detect_category("stream", mime_type="video/mp4; charset=binary") == CATEGORY_VIDEO
    assert detect_category("audio_stream", mime_type="audio/mpeg") == CATEGORY_AUDIO
    assert detect_category("document", mime_type="application/pdf") == CATEGORY_DOCUMENTS
    assert detect_category("avatar", mime_type="image/png") == CATEGORY_IMAGES_ISO

    # URL query parameter
    url_with_param = "https://example.com/api/get?file=documento_importante.pdf&auth=123"
    assert detect_category(url_with_param) == CATEGORY_DOCUMENTS

    url_zip = "https://example.com/download.php?name=backup_2026.7z"
    assert detect_category(url_zip) == CATEGORY_COMPRESSED


def test_get_category_subfolder():
    base = Path("C:/Downloads/ResilientDownloader")
    sub = get_category_subfolder(base, CATEGORY_VIDEO)
    assert sub == base / "Video"

    sub_comp = get_category_subfolder(base, CATEGORY_COMPRESSED)
    assert sub_comp == base / "Compressi"

    sub_fallback = get_category_subfolder(base, "NonExistentCategory")
    assert sub_fallback == base / "Altro"


def test_category_persistence_in_state_store(tmp_path):
    db_file = tmp_path / "test_state.db"
    store = StateStore(db_file)

    task = DownloadTask(
        url="https://example.com/test.zip",
        destination_dir=tmp_path / "Compressi",
        filename="test.zip",
        category=CATEGORY_COMPRESSED,
    )
    store.save_task(task)

    loaded = store.get_task(task.task_id)
    assert loaded is not None
    assert loaded.category == CATEGORY_COMPRESSED
    assert loaded.filename == "test.zip"


@pytest.mark.asyncio
async def test_queue_manager_category_auto_routing(tmp_path):
    db_file = tmp_path / "test_qm.db"
    store = StateStore(db_file)
    pool = MultiInterfaceSessionPool(max_connections_per_host=2, total_limit=4)

    base_dir = tmp_path / "Downloads"
    qm = QueueManager(
        session_pool=pool,
        state_store=store,
        default_download_dir=base_dir,
    )

    # 1. Add URL without specifying destination_dir -> auto-routed to category subfolder
    task_zip = await qm.add_url("https://example.com/archive.zip")
    assert task_zip.category == CATEGORY_COMPRESSED
    assert task_zip.destination_dir == base_dir / "Compressi"
    assert task_zip.status == DownloadStatus.PENDING

    # 2. Add URL in paused mode
    task_pdf = await qm.add_url("https://example.com/manual.pdf", start_paused=True)
    assert task_pdf.category == CATEGORY_DOCUMENTS
    assert task_pdf.destination_dir == base_dir / "Documenti"
    assert task_pdf.status == DownloadStatus.PAUSED

    await pool.close()



def test_detect_category_extended_and_signed_urls():
    assert detect_category("MegaBasterd_8.61.jar") == CATEGORY_PROGRAMS
    assert detect_category("app.msix") == CATEGORY_PROGRAMS
    assert detect_category("payload.tar.zst") == CATEGORY_COMPRESSED
    assert detect_category("archive.tar.lz4") == CATEGORY_COMPRESSED
    assert detect_category("lz4_win.lz4") == CATEGORY_COMPRESSED
    assert detect_category("data.zst") == CATEGORY_COMPRESSED
    assert detect_category("binomiale.c") == CATEGORY_DOCUMENTS
    assert detect_category("CorsiAmesci.html") == CATEGORY_DOCUMENTS
    assert detect_category("Verifica_Iscrizioni_Grest2026.xlsx") == CATEGORY_DOCUMENTS
    assert detect_category("config.json") == CATEGORY_DOCUMENTS
    assert detect_category("novpnphone.jpg") == CATEGORY_IMAGES_ISO
    assert detect_category("photo.heic") == CATEGORY_IMAGES_ISO
    # Keep MPEG-TS streams in Video rather than Documenti
    assert detect_category("segment01.ts") == CATEGORY_VIDEO

    # Signed URLs with rscd / response-content-disposition and fragments
    s3_url = (
        "https://bucket.s3.amazonaws.com/blob/12345"
        "?response-content-disposition=attachment%3B%20filename%3D%22photocraft-0.23.1-windows-x64.msi%22"
        "&X-Amz-Signature=deadbeef"
    )
    assert detect_category(s3_url) == CATEGORY_PROGRAMS

    gh_url = (
        "https://objects.githubusercontent.com/github-production-release-asset/123"
        "?rscd=attachment%3B%20filename%3DMegaBasterd_8.61.jar"
    )
    assert detect_category(gh_url) == CATEGORY_PROGRAMS
    assert detect_category("https://example.com/get#archive.tar.gz") == CATEGORY_COMPRESSED

    # Container extensions should not be downgraded by generic ZIP/octet-stream MIME headers
    assert detect_category("MegaBasterd_8.61.jar", mime_type="application/zip") == CATEGORY_PROGRAMS
    assert detect_category("Verifica.xlsx", mime_type="application/zip") == CATEGORY_DOCUMENTS
    assert detect_category("https://example.com/download", mime_type="application/x-msi") == CATEGORY_PROGRAMS


@pytest.mark.asyncio
async def test_queue_manager_ignores_generic_altro_and_recategorizes_post_probe(tmp_path: Path):
    import asyncio
    import aiohttp.web as web
    from core.network.models import NetworkAdapter
    from core.network.session_pool import MultiInterfaceSessionPool
    from core.scheduler.queue_manager import QueueManager
    from core.scheduler.state_store import StateStore
    from core.scheduler.task import DownloadStatus

    payload = b"MSI_TEST_PAYLOAD" * 128

    async def handle_dl(request: web.Request) -> web.Response:
        return web.Response(
            body=payload,
            headers={
                "Content-Length": str(len(payload)),
                "Content-Type": "application/x-msi",
                "Content-Disposition": 'attachment; filename="photocraft-0.23.1-windows-x64.msi"',
            },
        )

    app = web.Application()
    app.router.add_get("/download", handle_dl)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = runner.addresses[0][1]

    store = StateStore(tmp_path / "queue_cat.db")
    loopback = NetworkAdapter(name="loopback", friendly_name="Loopback", ip="127.0.0.1")
    pool = MultiInterfaceSessionPool(adapters=[loopback])
    await pool.initialize()

    try:
        qm = QueueManager(
            session_pool=pool,
            state_store=store,
            default_download_dir=tmp_path,
        )

        # 1. Generic "Altro" from browser extension must be ignored so .jar classifies as Programmi
        t1 = await qm.add_url(
            "https://example.com/dl?id=99",
            filename="MegaBasterd_8.61.jar",
            category="Altro",
            start_paused=True,
        )
        assert t1.category == CATEGORY_PROGRAMS
        assert Path(t1.destination_dir) == tmp_path / CATEGORY_PROGRAMS

        # Re-adding an existing URL refreshes created_at so it bubbles back to the top
        t1.created_at -= 120.0
        store.save_task(t1)
        old_created = t1.created_at
        t1_readded = await qm.add_url(
            "https://example.com/dl?id=99",
            filename="MegaBasterd_8.61.jar",
            category="Altro",
            start_paused=True,
        )
        assert t1_readded.task_id == t1.task_id
        assert t1_readded.created_at > old_created

        # 2. Extensionless URL defaults to Altro before probe, then re-routes post-probe into Programmi
        t2 = await qm.add_url(
            f"http://127.0.0.1:{port}/download?id=1",
            category="Altro",
            start_paused=True,
        )
        assert t2.category == CATEGORY_OTHER
        assert Path(t2.destination_dir) == tmp_path / CATEGORY_OTHER

        t2.status = DownloadStatus.PENDING
        await qm._task_queue.put(t2)
        await qm._task_queue.get()
        await qm._run_task_guarded(t2)

        assert t2.status == DownloadStatus.COMPLETED
        assert t2.filename == "photocraft-0.23.1-windows-x64.msi"
        assert t2.category == CATEGORY_PROGRAMS
        assert Path(t2.destination_dir) == tmp_path / CATEGORY_PROGRAMS
        assert (tmp_path / CATEGORY_PROGRAMS / "photocraft-0.23.1-windows-x64.msi").exists()

        # 3. Custom destination folder must NEVER be overridden by post-probe category refinement
        custom_dir = tmp_path / "CustomFolder"
        custom_dir.mkdir()
        t3 = await qm.add_url(
            f"http://127.0.0.1:{port}/download?id=2",
            category="Altro",
            destination_dir=str(custom_dir),
            start_paused=True,
        )
        t3.status = DownloadStatus.PENDING
        await qm._task_queue.put(t3)
        await qm._task_queue.get()
        await qm._run_task_guarded(t3)

        assert t3.status == DownloadStatus.COMPLETED
        assert Path(t3.destination_dir) == custom_dir
        assert t3.category == CATEGORY_PROGRAMS
        assert (custom_dir / "photocraft-0.23.1-windows-x64.msi").exists()
    finally:
        await pool.close()
        await runner.cleanup()
