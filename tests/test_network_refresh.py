import asyncio
from pathlib import Path
from types import SimpleNamespace

import pytest

from core.engine.downloader import DownloadEngine
from core.engine.host_coordinator import HostCoordinator
from core.engine.probe import ProbeError, RemoteResourceInfo, ResourceProbe
from core.network.interface_detector import InterfaceDetector
from core.network.models import NetworkAdapter
from core.network.session_pool import MultiInterfaceSessionPool


@pytest.mark.asyncio
async def test_refresh_adapters_from_worker_thread_detects_vpn_without_event_loop_error(monkeypatch):
    wifi = NetworkAdapter(
        name="Wi-Fi 3",
        friendly_name="Wi-Fi 3",
        ip="192.168.1.89",
        if_index=44,
        gateway="192.168.1.1",
        is_up=True,
        is_primary=True,
        is_vpn=False,
    )
    nord = NetworkAdapter(
        name="NordLynx",
        friendly_name="NordLynx",
        ip="100.65.161.172",
        if_index=70,
        gateway="100.64.0.1",
        is_up=True,
        is_primary=True,
        is_vpn=True,
    )

    current = [wifi]
    monkeypatch.setattr(InterfaceDetector, "get_active_internet_adapters", staticmethod(lambda: list(current)))

    pool = MultiInterfaceSessionPool(vpn_shield_enabled=True)
    await pool.initialize()
    try:
        assert [a.name for a in pool.active_adapters] == ["Wi-Fi 3"]

        # Simulate VPN connecting while telemetry calls refresh_adapters inside a worker thread
        wifi_non_primary = NetworkAdapter(
            name="Wi-Fi 3",
            friendly_name="Wi-Fi 3",
            ip="192.168.1.89",
            if_index=44,
            gateway="192.168.1.1",
            is_up=True,
            is_primary=False,
            is_vpn=False,
        )
        current[:] = [nord, wifi_non_primary]

        refreshed = await asyncio.to_thread(pool.refresh_adapters)
        assert {a.name for a in refreshed} == {"NordLynx", "Wi-Fi 3"}
        assert [a.name for a in pool.active_adapters] == ["NordLynx"]

        primary_ad, primary_sess = pool.get_primary_adapter_and_session()
        assert primary_ad.name == "NordLynx"
        assert primary_sess is not None and not primary_sess.closed
    finally:
        await pool.close()


@pytest.mark.asyncio
async def test_refresh_adapters_async_updates_ip_ifindex_and_recreates_session(monkeypatch):
    wifi = NetworkAdapter(
        name="Wi-Fi 3",
        friendly_name="Wi-Fi 3",
        ip="192.168.1.89",
        if_index=44,
        gateway="192.168.1.1",
        is_up=True,
        is_primary=True,
        is_vpn=False,
    )
    current = [wifi]
    monkeypatch.setattr(InterfaceDetector, "get_active_internet_adapters", staticmethod(lambda: list(current)))

    pool = MultiInterfaceSessionPool(vpn_shield_enabled=True)
    await pool.initialize()
    try:
        old_ad, old_sess = pool.get_primary_adapter_and_session()
        assert old_ad.if_index == 44

        nord = NetworkAdapter(
            name="NordLynx",
            friendly_name="NordLynx",
            ip="100.65.161.172",
            if_index=70,
            gateway="100.64.0.1",
            is_up=True,
            is_primary=True,
            is_vpn=True,
        )
        wifi_updated = NetworkAdapter(
            name="Wi-Fi 3",
            friendly_name="Wi-Fi 3",
            ip="192.168.1.120",
            if_index=45,
            gateway="192.168.1.1",
            is_up=True,
            is_primary=False,
            is_vpn=False,
        )
        current[:] = [nord, wifi_updated]

        await pool.refresh_adapters_async()
        # Allow any scheduled async closes to run cleanly
        await asyncio.sleep(0.05)

        primary_ad, primary_sess = pool.get_primary_adapter_and_session()
        assert primary_ad.name == "NordLynx"
        assert primary_ad.if_index == 70
        assert primary_sess is not None and not primary_sess.closed
        wifi_ref = next(a for a in pool.all_adapters if a.name == "Wi-Fi 3")
        assert wifi_ref.ip == "192.168.1.120"
        assert wifi_ref.if_index == 45
        assert old_sess.closed
    finally:
        await pool.close()


@pytest.mark.asyncio
async def test_download_engine_refreshes_adapters_and_retries_probe_on_winerror_1214(tmp_path: Path, monkeypatch):
    wifi = NetworkAdapter(name="Wi-Fi 3", ip="192.168.1.89", if_index=44, is_up=True, is_primary=True, is_vpn=False)
    nord = NetworkAdapter(name="NordLynx", ip="100.65.161.172", if_index=70, is_up=True, is_primary=True, is_vpn=True)

    probe_calls = []

    class StubSessionPool:
        is_initialized = True
        active_adapters = [wifi]
        all_adapters = [wifi]
        primary_adapter = wifi

        def __init__(self):
            self.current_primary = wifi
            self.wifi_sess = SimpleNamespace(tag="wifi-session")
            self.nord_sess = SimpleNamespace(tag="nord-session")

        def get_primary_adapter_and_session(self):
            sess = self.nord_sess if self.current_primary.name == "NordLynx" else self.wifi_sess
            return self.current_primary, sess

        async def refresh_adapters_async(self):
            self.current_primary = nord
            self.primary_adapter = nord
            self.active_adapters = [nord]
            self.all_adapters = [nord, wifi]
            return [nord, wifi]

    async def fake_probe(session, url, **_kwargs):
        probe_calls.append(getattr(session, "tag", "unknown"))
        if getattr(session, "tag", "") == "wifi-session":
            raise ProbeError("Network error probing url: Cannot connect [WinError 1214]")
        return RemoteResourceInfo(
            url=url,
            total_size=128,
            supports_ranges=False,
            filename="recovered.bin",
            content_type="application/octet-stream",
        )

    monkeypatch.setattr(ResourceProbe, "probe", staticmethod(fake_probe))

    pool = StubSessionPool()
    engine = DownloadEngine(
        url="https://edge01.fetchio.cc/f/token",
        destination_dir=tmp_path,
        session_pool=pool,
        host_coordinator=HostCoordinator(),
    )

    async def stub_single_stream(sess, filepath):
        assert getattr(sess, "tag", "") == "nord-session"
        filepath.write_bytes(b"ok" * 64)
        engine._total_downloaded = 128
        return True

    monkeypatch.setattr(engine, "_download_single_stream", stub_single_stream)

    ok = await engine.start()
    assert ok is True
    assert probe_calls == ["wifi-session", "nord-session"]
