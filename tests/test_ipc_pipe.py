"""
Unit and Integration Tests for Getly Windows Named Pipe IPC Server and Telemetry.
"""

import asyncio
from contextlib import asynccontextmanager
import json
from pathlib import Path
import time
from unittest.mock import patch
import uuid
import pytest

from core.engine.speed_limiter import SpeedLimiter
from core.ipc.pipe_server import NamedPipeServer, connect_pipe_client, serialize_task
from core.ipc.telemetry import TelemetryDispatcher
from core.network.session_pool import MultiInterfaceSessionPool
from core.scheduler.queue_manager import QueueManager
from core.scheduler.state_store import StateStore
from core.scheduler.task import DownloadTask, DownloadStatus
from engine_service import run_test_client


@asynccontextmanager
async def ipc_server_context(tmp_path: Path):
    pipe_name = rf"\\.\pipe\test_getly_ipc_{uuid.uuid4().hex[:10]}"
    pool = MultiInterfaceSessionPool(adapters=[])
    store = StateStore(tmp_path / "ipc_test.db")
    qm = QueueManager(session_pool=pool, state_store=store, default_download_dir=tmp_path)
    await qm.start()

    server = NamedPipeServer(queue_manager=qm, session_pool=pool, pipe_name=pipe_name)
    await server.start()

    try:
        yield {
            "pool": pool,
            "store": store,
            "qm": qm,
            "server": server,
            "pipe_name": pipe_name,
            "dir": tmp_path,
        }
    finally:
        await server.stop()
        await qm.stop()
        await pool.close()


@pytest.mark.asyncio
async def test_pipe_server_start_stop_and_client_connect(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        server: NamedPipeServer = env["server"]

        assert server.is_running is True
        assert server.connected_client_count == 0

        reader, writer = await connect_pipe_client(pipe_name=pipe_name)
        await asyncio.sleep(0.05)
        assert server.connected_client_count == 1

        # Send ping
        req = {"id": "1", "method": "ping"}
        writer.write((json.dumps(req) + "\n").encode("utf-8"))
        await writer.drain()

        resp_line = await reader.readline()
        resp = json.loads(resp_line.decode("utf-8").strip())
        assert resp["id"] == "1"
        assert resp["result"]["pong"] is True

        # Disconnect
        writer.close()
        await writer.wait_closed()
        await asyncio.sleep(0.05)
        assert server.connected_client_count == 0


@pytest.mark.asyncio
async def test_pipe_server_multiple_clients_and_reconnection(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        server: NamedPipeServer = env["server"]

        # 1. Connect two clients simultaneously
        r1, w1 = await connect_pipe_client(pipe_name=pipe_name)
        r2, w2 = await connect_pipe_client(pipe_name=pipe_name)
        await asyncio.sleep(0.05)
        assert server.connected_client_count == 2

        # Query both
        w1.write((json.dumps({"id": "c1", "method": "ping"}) + "\n").encode())
        w2.write((json.dumps({"id": "c2", "method": "ping"}) + "\n").encode())
        await w1.drain()
        await w2.drain()

        res1 = json.loads((await r1.readline()).decode())
        res2 = json.loads((await r2.readline()).decode())
        assert res1["id"] == "c1"
        assert res2["id"] == "c2"

        # Close client 1
        w1.close()
        await w1.wait_closed()
        await asyncio.sleep(0.05)
        assert server.connected_client_count == 1

        # Reconnect client 1
        r1_new, w1_new = await connect_pipe_client(pipe_name=pipe_name)
        await asyncio.sleep(0.05)
        assert server.connected_client_count == 2

        w1_new.write((json.dumps({"id": "c1_reconnect", "method": "ping"}) + "\n").encode())
        await w1_new.drain()
        res1_new = json.loads((await r1_new.readline()).decode())
        assert res1_new["id"] == "c1_reconnect"

        w1_new.close()
        w2.close()
        await w1_new.wait_closed()
        await w2.wait_closed()


@pytest.mark.asyncio
async def test_rpc_tasks_lifecycle(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        qm: QueueManager = env["qm"]
        reader, writer = await connect_pipe_client(pipe_name=pipe_name)

        async def call_rpc(method: str, params: dict = None, req_id: str = "test-rpc"):
            payload = {"id": req_id, "method": method, "params": params or {}}
            writer.write((json.dumps(payload) + "\n").encode("utf-8"))
            await writer.drain()
            line = await reader.readline()
            return json.loads(line.decode("utf-8").strip())

        # 1. tasks.list (empty initially)
        resp = await call_rpc("tasks.list")
        assert resp["error"] is None
        assert isinstance(resp["result"], list)
        assert len(resp["result"]) == 0

        # 2. task.add
        add_resp = await call_rpc(
            "task.add",
            {
                "url": "https://example.com/sample.mp4",
                "category": "Video",
                "filename": "sample.mp4",
                "start_paused": True,
            },
        )
        assert add_resp["error"] is None
        task_data = add_resp["result"]
        assert task_data["url"] == "https://example.com/sample.mp4"
        assert task_data["filename"] == "sample.mp4"
        assert task_data["category"] == "Video"
        assert task_data["status"] == "PAUSED"
        tid = task_data["task_id"]

        # 3. task.get
        get_resp = await call_rpc("task.get", {"task_id": tid})
        assert get_resp["error"] is None
        assert get_resp["result"]["task_id"] == tid

        # 4. task.resume and task.pause
        resume_resp = await call_rpc("task.resume", {"task_id": tid})
        assert resume_resp["result"]["success"] is True

        pause_resp = await call_rpc("task.pause", {"task_id": tid})
        assert pause_resp["result"]["success"] is True

        # 4b. task.download_now (priority elevation & immediate start)
        dl_now_resp = await call_rpc("task.download_now", {"task_id": tid, "pause_others": True})
        assert dl_now_resp["result"]["success"] is True
        assert qm.get_task(tid).priority == 1

        # 5. task.update_url
        update_resp = await call_rpc(
            "task.update_url",
            {"task_id": tid, "new_url": "https://example.com/fresh_sample.mp4", "restart": False},
        )
        assert update_resp["result"]["success"] is True
        assert update_resp["result"]["new_url"] == "https://example.com/fresh_sample.mp4"

        # Verify task updated in queue
        refreshed = qm.get_task(tid)
        assert refreshed.url == "https://example.com/fresh_sample.mp4"

        # 6. task.delete
        del_resp = await call_rpc("task.delete", {"task_id": tid, "delete_files": True})
        assert del_resp["result"]["success"] is True
        assert qm.get_task(tid) is None

        writer.close()
        await writer.wait_closed()


@pytest.mark.asyncio
async def test_rpc_system_and_torrent_methods(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        reader, writer = await connect_pipe_client(pipe_name=pipe_name)

        async def call_rpc(method: str, params: dict = None, req_id: str = "sys-rpc"):
            payload = {"id": req_id, "method": method, "params": params or {}}
            writer.write((json.dumps(payload) + "\n").encode("utf-8"))
            await writer.drain()
            line = await reader.readline()
            return json.loads(line.decode("utf-8").strip())

        # 1. system.set_speed_limit
        limit_resp = await call_rpc("system.set_speed_limit", {"limit_bps": 2_500_000})
        assert limit_resp["error"] is None
        assert limit_resp["result"]["limit_bps"] == 2_500_000
        assert SpeedLimiter.get_instance().get_limit() == 2_500_000

        # 2. system.get_stats
        stats_resp = await call_rpc("system.get_stats")
        assert stats_resp["error"] is None
        stats = stats_resp["result"]
        assert "active_adapters" in stats
        assert "vpn_shield_enabled" in stats
        assert "download_speed_bps" in stats
        assert "memory" in stats
        assert stats["memory"]["process_rss_mb"] > 0
        assert stats["speed_limit_bps"] == 2_500_000
        assert "task_counts" in stats

        # 3. torrent.get_files with unknown task returns empty list
        tf_resp = await call_rpc("torrent.get_files", {"task_id": "nonexistent"})
        assert tf_resp["error"] is None
        assert tf_resp["result"] == []

        # 4. torrent.set_priority with unknown task returns False
        prio_resp = await call_rpc("torrent.set_priority", {"task_id": "nonexistent", "file_index": 0, "priority": 1})
        assert prio_resp["error"] is None
        assert prio_resp["result"]["success"] is False

        # 5. Invalid method error handling
        err_resp = await call_rpc("unknown.method")
        assert err_resp["error"] is not None
        assert "Unknown RPC method" in err_resp["error"]

        writer.close()
        await writer.wait_closed()


@pytest.mark.asyncio
async def test_telemetry_dispatcher_10hz_and_delta_updates(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        server: NamedPipeServer = env["server"]
        qm: QueueManager = env["qm"]
        pool = env["pool"]

        dispatcher = TelemetryDispatcher(pipe_server=server, queue_manager=qm, session_pool=pool, hz=10.0)
        dispatcher.start()
        assert dispatcher.is_running is True

        reader, writer = await connect_pipe_client(pipe_name=pipe_name)
        await asyncio.sleep(0.05)

        # Add a task so telemetry detects changes
        task = await qm.add_url("https://example.com/stream.bin", filename="stream.bin", start_paused=True)

        # Read the first tick broadcast frame
        tick_line = await asyncio.wait_for(reader.readline(), timeout=2.0)
        frame1 = json.loads(tick_line.decode("utf-8").strip())
        assert frame1["event"] == "tick"
        assert "stats" in frame1
        assert "interfaces" in frame1["stats"]
        # Task was newly added, so it should be in frame1["tasks"]
        assert len(frame1["tasks"]) == 1
        assert frame1["tasks"][0]["task_id"] == task.task_id

        # On next tick without any byte or status change, delta updates should send empty tasks
        tick_line2 = await asyncio.wait_for(reader.readline(), timeout=2.0)
        frame2 = json.loads(tick_line2.decode("utf-8").strip())
        assert frame2["event"] == "tick"
        assert len(frame2["tasks"]) == 0

        # Modify downloaded_bytes on task
        task.downloaded_bytes = 1048576
        tick_line3 = await asyncio.wait_for(reader.readline(), timeout=2.0)
        frame3 = json.loads(tick_line3.decode("utf-8").strip())
        assert len(frame3["tasks"]) == 1
        assert frame3["tasks"][0]["downloaded_bytes"] == 1048576

        writer.close()
        await writer.wait_closed()
        await dispatcher.stop()
        assert dispatcher.is_running is False


@pytest.mark.asyncio
async def test_engine_service_test_client_cli(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]

        # Test running test client against active server
        code = await run_test_client(pipe_name=pipe_name)
        assert code == 0

        # Test running with custom command
        code2 = await run_test_client(pipe_name=pipe_name, custom_cmd="tasks.list")
        assert code2 == 0


@pytest.mark.asyncio
async def test_ipc_pipe_site_grab(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        server = env["server"]
        pipe_name = env["pipe_name"]

        reader, writer = await connect_pipe_client(pipe_name, timeout=5.0)

        with patch("core.engine.site_grabber.SiteGrabber.crawl") as mock_crawl:
            from core.engine.site_grabber import GrabbedResource
            mock_crawl.return_value = [
                GrabbedResource(
                    url="https://example.com/files/setup.rar",
                    filename="setup.rar",
                    category="Compressi",
                    source_tag="link",
                )
            ]

            req = {
                "id": 99,
                "method": "site.grab",
                "params": {"url": "https://example.com/downloads", "depth": 2},
            }
            writer.write((json.dumps(req) + "\n").encode("utf-8"))
            await writer.drain()

            resp_line = await asyncio.wait_for(reader.readline(), timeout=3.0)
            resp = json.loads(resp_line.decode("utf-8").strip())

            assert resp["id"] == 99
            assert resp["error"] is None
            assert resp["result"]["total"] == 1
            assert resp["result"]["items"][0]["filename"] == "setup.rar"
            assert resp["result"]["items"][0]["category"] == "Compressi"

        writer.close()
        await writer.wait_closed()


@pytest.mark.asyncio
async def test_rpc_torrent_resolve_metadata_and_add_selected_files(tmp_path: Path):
    import libtorrent as lt

    torrent_path = tmp_path / "rpc_selective.torrent"
    fs = lt.file_storage()
    fs.add_file("Repack/setup.exe", 65536)
    fs.add_file("Repack/fg-optional-french.bin", 32768)
    ct = lt.create_torrent(fs, piece_size=16384)
    for i in range(ct.num_pieces()):
        ct.set_hash(i, b"12345678901234567890")
    torrent_path.write_bytes(lt.bencode(ct.generate()))

    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        qm = env["qm"]
        reader, writer = await connect_pipe_client(pipe_name, timeout=5.0)

        async def call_rpc(method: str, params: dict, req_id: str):
            payload = {"id": req_id, "method": method, "params": params}
            writer.write((json.dumps(payload) + "\n").encode("utf-8"))
            await writer.drain()
            line = await asyncio.wait_for(reader.readline(), timeout=5.0)
            return json.loads(line.decode("utf-8").strip())

        # 1. Resolve metadata via RPC
        meta_resp = await call_rpc("torrent.resolve_metadata", {"url": str(torrent_path), "timeout": 10.0}, "meta-1")
        assert meta_resp["error"] is None
        meta = meta_resp["result"]
        assert meta["has_metadata"] is True
        assert meta["num_files"] == 2
        assert len(meta["files"]) == 2
        by_name = {f["name"]: f for f in meta["files"]}
        assert "setup.exe" in by_name
        assert by_name["setup.exe"]["size"] == 65536
        assert "fg-optional-french.bin" in by_name
        setup_idx = by_name["setup.exe"]["index"]

        # 2. Add task with selected_files=[setup_idx] via RPC
        add_resp = await call_rpc(
            "task.add",
            {
                "url": str(torrent_path),
                "category": "Torrents",
                "filename": meta["name"],
                "start_paused": True,
                "selected_files": [setup_idx],
                "info_hash": meta["info_hash"],
                "total_size": 65536,
            },
            "add-sel-1",
        )
        assert add_resp["error"] is None
        tid = add_resp["result"]["task_id"]
        saved_task = qm.get_task(tid)
        assert saved_task is not None
        assert saved_task.selected_files == [setup_idx]
        assert saved_task.info_hash == meta["info_hash"]
        assert saved_task.total_size == 65536

        writer.close()
        await writer.wait_closed()


@pytest.mark.asyncio
async def test_rpc_tasks_add_batch_76_items(tmp_path: Path):
    async with ipc_server_context(tmp_path) as env:
        pipe_name = env["pipe_name"]
        store: StateStore = env["store"]
        reader, writer = await connect_pipe_client(pipe_name=pipe_name, timeout=5.0)

        items = [
            {
                "url": f"https://fuckingfast.co/id{i:02d}#Game_--_fitgirl-repacks.site_--_.part{i:02d}.rar",
                "category": "Compressi",
                "dest_dir": str(tmp_path / "Compressi"),
                "filename": f"Game_--_fitgirl-repacks.site_--_.part{i:02d}.rar",
                "start_paused": True,
            }
            for i in range(1, 77)
        ]

        t0 = time.perf_counter()
        payload = {"id": "batch-76", "method": "tasks.add_batch", "params": {"items": items}}
        writer.write((json.dumps(payload) + "\n").encode("utf-8"))
        await writer.drain()
        line = await asyncio.wait_for(reader.readline(), timeout=5.0)
        elapsed = time.perf_counter() - t0

        resp = json.loads(line.decode("utf-8").strip())
        assert resp["error"] is None
        result = resp["result"]
        assert len(result) == 76
        assert elapsed < 1.5, f"tasks.add_batch took too long: {elapsed:.2f}s"

        db_tasks = store.get_all_tasks()
        assert len(db_tasks) == 76

        writer.close()
        await writer.wait_closed()



