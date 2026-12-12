import base64
from pathlib import Path
from unittest.mock import MagicMock
import aiohttp
from aiohttp import web
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives import padding
from cryptography.hazmat.backends import default_backend
import pytest

from core.cnl.decryptor import CNLDecryptor
from core.cnl.models import CNL2Payload, CNLDecryptedPackage
from core.cnl.server import CNLServer
from core.engine import host_coordinator as hc_mod
from core.engine import probe as probe_mod
from core.engine.host_coordinator import HostCoordinator
from core.engine.probe import (
    ProbeError,
    ResourceProbe,
    is_datanodes_page_url,
    is_dynamic_hoster_url,
    is_ephemeral_cdn_url,
)
from core.scheduler.queue_manager import QueueManager
from core.scheduler.state_store import StateStore


def _encrypt_cnl2(hex_key: str, urls: list[str]) -> str:
    key = bytes.fromhex(hex_key)
    raw_bytes = "\r\n".join(urls).encode("utf-8")
    padder = padding.PKCS7(128).padder()
    padded = padder.update(raw_bytes) + padder.finalize()
    cipher = Cipher(algorithms.AES(key), modes.CBC(key), backend=default_backend())
    encryptor = cipher.encryptor()
    ct = encryptor.update(padded) + encryptor.finalize()
    return base64.b64encode(ct).decode("ascii")


def test_cnl_decryptor_fast_path_and_aes():
    hex_key = "0123456789abcdef0123456789abcdef"
    assert CNLDecryptor.evaluate_jk(hex_key) == hex_key
    assert CNLDecryptor.evaluate_jk(f"function f(){{ return '{hex_key}'; }}") == hex_key
    assert CNLDecryptor.evaluate_jk(f'function jk() {{ return "{hex_key}"; }};') == hex_key

    urls = [
        "https://datanodes.to/abc123/game.part1.rar",
        "https://datanodes.to/def456/game.part2.rar",
    ]
    pkg = CNLDecryptor.decrypt(
        CNL2Payload(
            crypted=_encrypt_cnl2(hex_key, urls),
            jk=hex_key,
            package="FitGirl: Game/Pack*v1?",
            source="https://filecrypt.cc/Container/123.html",
        )
    )
    assert pkg.urls == urls
    assert pkg.package_name == "FitGirl: Game/Pack*v1?"


@pytest.mark.asyncio
async def test_cnl_server_cors_pna_and_endpoints():
    received: list[CNLDecryptedPackage] = []

    async def on_pkg(pkg: CNLDecryptedPackage):
        received.append(pkg)

    server = CNLServer(host="127.0.0.1", port=0, on_package_received=on_pkg)
    await server.start()
    port = server._site._server.sockets[0].getsockname()[1]
    base = f"http://127.0.0.1:{port}"

    try:
        async with aiohttp.ClientSession() as session:
            # 1. OPTIONS preflight with Origin & Private Network Access headers
            async with session.options(
                f"{base}/flash/addcrypted2",
                headers={
                    "Origin": "https://filecrypt.cc",
                    "Access-Control-Request-Method": "POST",
                    "Access-Control-Request-Headers": "Content-Type, X-Custom",
                    "Access-Control-Request-Private-Network": "true",
                },
            ) as opt_resp:
                assert opt_resp.status == 200
                assert opt_resp.headers.get("Access-Control-Allow-Private-Network") == "true"
                assert opt_resp.headers.get("Access-Control-Allow-Origin") == "https://filecrypt.cc"
                assert opt_resp.headers.get("Access-Control-Allow-Credentials") == "true"
                assert opt_resp.headers.get("Vary") == "Origin"
                assert "X-Custom" in (opt_resp.headers.get("Access-Control-Allow-Headers") or "")

            # 2. GET /jdcheck.js
            async with session.get(f"{base}/jdcheck.js") as jd_resp:
                assert jd_resp.status == 200
                assert jd_resp.headers.get("Access-Control-Allow-Private-Network") == "true"
                assert "jdownloader=true" in await jd_resp.text()

            # 3. POST /flash/addcrypted2 from Filecrypt Origin
            hex_key = "fedcba9876543210fedcba9876543210"
            expected_urls = ["https://fuckingfast.co/abc#Test.part1.rar"]
            async with session.post(
                f"{base}/flash/addcrypted2",
                data={
                    "crypted": _encrypt_cnl2(hex_key, expected_urls),
                    "jk": f"function f() {{ return '{hex_key}'; }}",
                    "package": "CNL2_Test",
                    "source": "https://filecrypt.cc/Container/XYZ.html",
                },
                headers={"Origin": "https://filecrypt.cc"},
            ) as post_resp:
                assert post_resp.status == 200
                assert post_resp.headers.get("Access-Control-Allow-Private-Network") == "true"
                assert post_resp.headers.get("Access-Control-Allow-Origin") == "https://filecrypt.cc"
                assert "success" in await post_resp.text()

            assert len(received) == 1
            assert received[0].urls == expected_urls
            assert received[0].package_name == "CNL2_Test"
    finally:
        await server.stop()


def test_datanodes_url_classification_and_host_limit():
    page_full = "https://datanodes.to/khn6ly4dn4vq/Grand_Theft_Auto_VI_--_.part62.rar"
    page_short = "https://www.datanodes.to/abc123xyz"
    dl_endpoint = "https://datanodes.to/download"
    cdn_url = "https://cdn01.datanodes.to/d/token/Grand_Theft_Auto_VI.part62.rar"

    assert is_datanodes_page_url(page_full) is True
    assert is_datanodes_page_url(page_short) is True
    assert is_datanodes_page_url(dl_endpoint) is False
    assert is_datanodes_page_url(cdn_url) is False

    assert is_dynamic_hoster_url(page_full) is True
    assert is_dynamic_hoster_url(cdn_url) is False
    assert is_ephemeral_cdn_url(cdn_url) is True
    assert is_ephemeral_cdn_url(dl_endpoint) is True

    coord = HostCoordinator()
    assert coord.get_concurrency_limit("datanodes.to") == 2


class _FakePostResponse:
    def __init__(self, status: int, json_data=None, headers=None):
        self.status = status
        self._json_data = json_data
        self.headers = headers or {}

    async def json(self, content_type=None):
        if isinstance(self._json_data, Exception):
            raise self._json_data
        return self._json_data

    async def __aenter__(self):
        return self

    async def __aexit__(self, exc_type, exc, tb):
        return False


class _FakeSession:
    def __init__(self, responses):
        self._responses = list(responses)
        self.calls = []

    def post(self, url, data=None, headers=None, allow_redirects=False):
        self.calls.append({"url": url, "data": data, "headers": headers, "allow_redirects": allow_redirects})
        return self._responses.pop(0)


@pytest.mark.asyncio
async def test_resolve_datanodes_stream_json_redirect_and_429_retry(monkeypatch):
    HostCoordinator.get_instance().reset()
    sleep_calls: list[float] = []

    async def fast_sleep(delay):
        sleep_calls.append(delay)

    monkeypatch.setattr(probe_mod.asyncio, "sleep", fast_sleep)
    monkeypatch.setattr(hc_mod.asyncio, "sleep", fast_sleep)

    try:
        # Case 1: 429 with Retry-After -> Circuit Breaker -> 200 JSON {"url": "..."}
        fake_session_1 = _FakeSession([
            _FakePostResponse(status=429, headers={"Retry-After": "2"}),
            _FakePostResponse(
                status=200,
                json_data={"url": "https://cdn05.datanodes.to/d/tok%20123/Test_--_.part01.rar"},
            ),
        ])
        target = "https://datanodes.to/khn6ly4dn4vq/Test_--_.part01.rar"
        resolved = await ResourceProbe._resolve_datanodes_stream(fake_session_1, target)
        assert resolved == "https://cdn05.datanodes.to/d/tok 123/Test_--_.part01.rar"
        assert len(fake_session_1.calls) == 2
        assert fake_session_1.calls[0]["url"] == "https://datanodes.to/download"
        assert fake_session_1.calls[0]["data"]["id"] == "khn6ly4dn4vq"
        assert fake_session_1.calls[0]["data"]["op"] == "download2"
        assert fake_session_1.calls[0]["data"]["dl"] == "1"
        assert "file_code=khn6ly4dn4vq" in fake_session_1.calls[0]["headers"]["Cookie"]
        assert "file_name=Test_--_.part01.rar" in fake_session_1.calls[0]["headers"]["Cookie"]
        assert any(d >= 2.0 for d in sleep_calls)

        # Case 2: 302 redirect directly to CDN file URL
        HostCoordinator.get_instance().reset()
        fake_session_2 = _FakeSession([
            _FakePostResponse(
                status=302,
                headers={"Location": "https://cdn09.datanodes.to/d/xyz/Test_--_.part02.rar"},
            ),
        ])
        resolved_302 = await ResourceProbe._resolve_datanodes_stream(
            fake_session_2,
            "https://datanodes.to/abcd1234/Test_--_.part02.rar",
        )
        assert resolved_302 == "https://cdn09.datanodes.to/d/xyz/Test_--_.part02.rar"

        # Case 3: 404 raises ProbeError
        HostCoordinator.get_instance().reset()
        fake_session_404 = _FakeSession([_FakePostResponse(status=404)])
        with pytest.raises(ProbeError, match="HTTP 404"):
            await ResourceProbe._resolve_datanodes_stream(
                fake_session_404,
                "https://datanodes.to/missing/Test.rar",
            )
    finally:
        HostCoordinator.get_instance().reset()


@pytest.mark.asyncio
async def test_queue_manager_on_cnl_package_sanitizes_package_name(tmp_path):
    store = StateStore(tmp_path / "test_cnl_pkg.db")
    mock_pool = MagicMock()
    qm = QueueManager(
        session_pool=mock_pool,
        state_store=store,
        default_download_dir=tmp_path,
    )
    added_calls = []

    async def fake_add_url(**kwargs):
        added_calls.append(kwargs)
        return MagicMock()

    qm.add_url = fake_add_url  # type: ignore[method-assign]

    pkg = CNLDecryptedPackage(
        package_name='FitGirl: "Game" <Repack> / Part?*.  ',
        urls=["https://example.com/part1.rar"],
    )
    await qm.on_cnl_package(pkg)

    assert len(added_calls) == 1
    dest_dir: Path = added_calls[0]["destination_dir"]
    assert dest_dir.parent == tmp_path
    folder_name = dest_dir.name
    for bad in '<>:"/\\|?*':
        assert bad not in folder_name
    assert not folder_name.endswith((".", " "))
