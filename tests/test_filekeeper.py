import os
from pathlib import Path
from types import SimpleNamespace
from aiohttp import web
import aiohttp
import pytest

from core.engine import probe as probe_mod
from core.engine.downloader import DownloadEngine
from core.engine.host_coordinator import HostCoordinator
from core.engine.probe import (
    ProbeError,
    ResourceProbe,
    is_dynamic_hoster_url,
    is_ephemeral_cdn_url,
    is_filekeeper_page_url,
)
from core.engine.site_grabber import SiteGrabber
from core.network.models import NetworkAdapter
from core.scheduler.categories import CATEGORY_COMPRESSED
from core.scheduler.state_store import StateStore
from core.scheduler.task import DownloadStatus, DownloadTask


def test_filekeeper_url_classification_and_host_limits():
    fk_full = "https://filekeeper.net/u6m0tranbenr/RE4_Gold_--_fitgirl-repacks.site_--_.part083.rar"
    fk_short = "https://filekeeper.com/abc123def"
    fk_cdn = "https://s12.filekeeper.net/d/abc123/token/RE4.part083.rar"
    fk_path_dl = "https://filekeeper.net/dl/xyz987"

    assert is_filekeeper_page_url(fk_full) is True
    assert is_filekeeper_page_url(fk_short) is True
    assert is_filekeeper_page_url(fk_cdn) is False
    assert is_filekeeper_page_url(fk_path_dl) is False

    assert is_dynamic_hoster_url(fk_full) is True
    assert is_dynamic_hoster_url(fk_short) is True
    assert is_dynamic_hoster_url(fk_cdn) is False
    assert is_dynamic_hoster_url(fk_path_dl) is False

    assert is_ephemeral_cdn_url(fk_cdn) is True
    assert is_ephemeral_cdn_url(fk_path_dl) is True
    assert is_ephemeral_cdn_url(fk_full) is False

    coord = HostCoordinator()
    assert coord.get_concurrency_limit("filekeeper.net") == 3
    assert coord.get_concurrency_limit("s12.filekeeper.net") == 3
    assert coord.get_concurrency_limit("filekeeper.com") == 3


@pytest.mark.asyncio
async def test_site_grabber_extracts_filekeeper_links_with_and_without_filename():
    html = """
    <html><body>
        <a href="https://filekeeper.net/u6m0tranbenr/RE4_Gold_--_fitgirl-repacks.site_--_.part083.rar">Part 83</a>
        <a href="https://filekeeper.com/abc123def">Mirror Part 84</a>
    </body></html>
    """

    async def handler(_request):
        return web.Response(text=html, content_type="text/html")

    app = web.Application()
    app.router.add_get("/paste", handler)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]

    try:
        grabber = SiteGrabber()
        resources = await grabber.analyze_page(f"http://127.0.0.1:{port}/paste")
        by_url = {r.url: r for r in resources}

        fk1 = "https://filekeeper.net/u6m0tranbenr/RE4_Gold_--_fitgirl-repacks.site_--_.part083.rar"
        fk2 = "https://filekeeper.com/abc123def"
        assert fk1 in by_url
        assert by_url[fk1].filename == "RE4_Gold_--_fitgirl-repacks.site_--_.part083.rar"
        assert by_url[fk1].category == CATEGORY_COMPRESSED

        assert fk2 in by_url
        assert by_url[fk2].filename == "abc123def"
        assert by_url[fk2].category == CATEGORY_COMPRESSED
    finally:
        await runner.cleanup()


@pytest.mark.asyncio
async def test_resolve_filekeeper_stream_post_redirect_and_retry_429_503(monkeypatch):
    sleep_calls = []

    async def fast_sleep(delay):
        sleep_calls.append(delay)

    monkeypatch.setattr(probe_mod.asyncio, "sleep", fast_sleep)

    attempts = {"count": 0}
    seen_payloads = []

    async def handle_filekeeper_post(request):
        attempts["count"] += 1
        data = await request.post()
        seen_payloads.append(dict(data))

        if attempts["count"] == 1:
            return web.Response(status=429, headers={"Retry-After": "1"})
        if attempts["count"] == 2:
            return web.Response(status=503)

        file_id = request.match_info["file_id"]
        filename = request.match_info["filename"]
        return web.Response(
            status=302,
            headers={"Location": f"/dl/tok_abc/{filename}?id={file_id}"},
        )

    async def handle_missing_post(_request):
        return web.Response(status=404)

    app = web.Application()
    app.router.add_post("/{file_id}/{filename}", handle_filekeeper_post)
    app.router.add_post("/missing/file.rar", handle_missing_post)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]

    try:
        async with aiohttp.ClientSession() as session:
            target = f"http://127.0.0.1:{port}/u6m0tranbenr/Game_--_.part01.rar"
            resolved = await ResourceProbe._resolve_filekeeper_stream(session, target)

            assert resolved == f"http://127.0.0.1:{port}/dl/tok_abc/Game_--_.part01.rar?id=u6m0tranbenr"
            assert attempts["count"] == 3
            assert len(sleep_calls) == 2
            assert seen_payloads[0] == {
                "op": "download2",
                "id": "u6m0tranbenr",
                "rand": "",
                "referer": "",
                "method_free": "",
                "down_direct": "1",
            }

            with pytest.raises(ProbeError, match="HTTP 404"):
                await ResourceProbe._resolve_filekeeper_stream(
                    session, f"http://127.0.0.1:{port}/missing/file.rar"
                )
    finally:
        await runner.cleanup()


@pytest.mark.asyncio
async def test_download_engine_filekeeper_end_to_end_and_expired_token_refresh(tmp_path, monkeypatch):
    monkeypatch.setattr(
        "core.engine.chunk_planner.ChunkPlanner.calculate_adaptive_chunk_size",
        classmethod(lambda cls, total_size, active_interfaces_count=1: 128 * 1024),
    )
    payload = bytes((i % 251 for i in range(640 * 1024)))  # 5 chunks of 128 KB

    post_count = {"count": 0}
    token1_hits = {"count": 0}
    token2_referers = []

    canonical_path = "/u6m0tranbenr/Game_--_fitgirl-repacks.site_--_.part01.rar"

    async def handle_post(request):
        post_count["count"] += 1
        data = await request.post()
        assert data.get("op") == "download2"
        assert data.get("id") == "u6m0tranbenr"
        assert data.get("down_direct") == "1"
        tok = "tok1" if post_count["count"] == 1 else "tok2"
        return web.Response(status=302, headers={"Location": f"/d/{tok}/opaque_stream_id"})

    async def handle_head(request):
        return web.Response(
            status=200,
            headers={
                "Content-Length": str(len(payload)),
                "Accept-Ranges": "bytes",
            },
        )

    async def handle_get(request):
        tok = request.match_info["tok"]
        range_hdr = request.headers.get("Range")
        assert range_hdr and range_hdr.startswith("bytes=")
        start_s, end_s = range_hdr.replace("bytes=", "").split("-")
        start = int(start_s)
        end = int(end_s)

        if tok == "tok1":
            token1_hits["count"] += 1
            if token1_hits["count"] > 2:
                # Simulate expired FileKeeper token mid-download
                return web.Response(status=403)
        elif tok == "tok2":
            token2_referers.append(request.headers.get("Referer", ""))

        chunk = payload[start : end + 1]
        return web.Response(
            status=206,
            body=chunk,
            headers={
                "Content-Length": str(len(chunk)),
                "Content-Range": f"bytes {start}-{end}/{len(payload)}",
                "Accept-Ranges": "bytes",
            },
        )

    app = web.Application()
    app.router.add_post(canonical_path, handle_post)
    app.router.add_head("/d/{tok}/opaque_stream_id", handle_head)
    app.router.add_get("/d/{tok}/opaque_stream_id", handle_get, allow_head=False)

    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]

    canonical_url = f"http://127.0.0.1:{port}{canonical_path}"

    monkeypatch.setattr(probe_mod, "is_filekeeper_page_url", lambda u: bool(u and canonical_path in u))
    monkeypatch.setattr(probe_mod, "is_dynamic_hoster_url", lambda u: bool(u and canonical_path in u))
    monkeypatch.setattr(probe_mod, "is_ephemeral_cdn_url", lambda u: bool(u and "/d/" in u))
    monkeypatch.setattr("core.engine.downloader.is_dynamic_hoster_url", lambda u: bool(u and canonical_path in u))
    monkeypatch.setattr("core.engine.downloader.is_ephemeral_cdn_url", lambda u: bool(u and "/d/" in u))

    state_store = StateStore(tmp_path / "downloads.db")
    task = DownloadTask(
        url=canonical_url,
        destination_dir=tmp_path,
        filename="Game_--_fitgirl-repacks.site_--_.part01.rar",
        status=DownloadStatus.DOWNLOADING,
    )
    state_store.save_task(task)

    adapter = NetworkAdapter(name="eth0", friendly_name="Ethernet", ip="127.0.0.1", is_up=True)
    session_pool = None
    try:
        async with aiohttp.ClientSession() as client_session:
            session_pool = SimpleNamespace(
                is_initialized=True,
                active_adapters=[adapter],
                all_adapters=[adapter],
                get_primary_adapter_and_session=lambda: (adapter, client_session),
                get_session_by_name=lambda _name: client_session,
            )

            engine = DownloadEngine(
                url=canonical_url,
                destination_dir=tmp_path,
                session_pool=session_pool,
                workers_per_interface=1,
                host_coordinator=HostCoordinator(),
                task_id=task.task_id,
                state_store=state_store,
            )

            ok = await engine.start()
            assert ok is True
            assert post_count["count"] == 2
            assert len(token2_referers) >= 1
            assert all(canonical_url in ref for ref in token2_referers)

            # Filename preserved despite opaque redirect path (/opaque_stream_id)
            out_file = tmp_path / "Game_--_fitgirl-repacks.site_--_.part01.rar"
            assert out_file.exists()
            assert out_file.read_bytes() == payload

            # Canonical FileKeeper URL preserved in SQLite state store
            persisted = state_store.get_task(task.task_id)
            assert persisted is not None
            assert persisted.url == canonical_url
    finally:
        await runner.cleanup()
