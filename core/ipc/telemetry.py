"""
High-Performance Telemetry Dispatcher for Getly IPC.
Runs an asynchronous loop throttled at 10 Hz (100 ms) broadcasting
aggregate network statistics and delta-compressed task updates over Named Pipes.
"""

import asyncio
import logging
import time
from typing import Any, Dict, List, Optional, Tuple

from core.ipc.pipe_server import NamedPipeServer, serialize_task
from core.network.session_pool import MultiInterfaceSessionPool
from core.scheduler.queue_manager import QueueManager
from core.scheduler.task import DownloadTask, DownloadStatus

logger = logging.getLogger(__name__)


class TelemetryDispatcher:
    """
    10 Hz Telemetry Dispatcher that streams live speed metrics and delta-only task updates
    to connected UI clients via NDJSON frames.
    """

    def __init__(
        self,
        pipe_server: NamedPipeServer,
        queue_manager: QueueManager,
        session_pool: MultiInterfaceSessionPool,
        hz: float = 10.0,
    ):
        self.pipe_server = pipe_server
        self.queue_manager = queue_manager
        self.session_pool = session_pool
        self.interval = 1.0 / max(1.0, hz)

        self._task: Optional[asyncio.Task] = None
        self._is_running = False
        self._last_task_snapshots: Dict[str, Tuple[Any, ...]] = {}

    @property
    def is_running(self) -> bool:
        return self._is_running

    def start(self) -> None:
        """Starts the periodic 10 Hz telemetry loop."""
        if self._is_running:
            return
        self._is_running = True
        self._task = asyncio.create_task(self._run_loop())
        logger.info("TelemetryDispatcher: started at %.1f Hz (interval: %.3f s)", 1.0 / self.interval, self.interval)

    async def stop(self) -> None:
        """Stops the telemetry loop."""
        self._is_running = False
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
            self._task = None
        logger.info("TelemetryDispatcher: stopped.")

    async def _run_loop(self) -> None:
        """Main periodic broadcast loop."""
        while self._is_running:
            start_time = time.monotonic()
            try:
                await self._dispatch_tick()
            except asyncio.CancelledError:
                break
            except Exception as exc:
                logger.debug("TelemetryDispatcher loop error: %s", exc)

            elapsed = time.monotonic() - start_time
            sleep_time = max(0.005, self.interval - elapsed)
            try:
                await asyncio.sleep(sleep_time)
            except asyncio.CancelledError:
                break

    async def _dispatch_tick(self) -> None:
        """Collects metrics, computes task deltas, and broadcasts the frame if clients are connected."""
        # Only compute and broadcast when at least one client is connected
        if self.pipe_server.connected_client_count == 0:
            return

        # Periodic check for files moved or deleted outside Getly and dynamic network adapters (every ~2.5s)
        self._tick_counter = getattr(self, "_tick_counter", 0) + 1
        if self._tick_counter % 25 == 0:
            try:
                await asyncio.to_thread(self.queue_manager.check_files_status)
            except Exception as exc:
                logger.debug("Error checking file status: %s", exc)
            try:
                if hasattr(self.session_pool, "refresh_adapters_async"):
                    await self.session_pool.refresh_adapters_async()
                elif hasattr(self.session_pool, "refresh_adapters"):
                    await asyncio.to_thread(self.session_pool.refresh_adapters)
            except Exception as exc:
                logger.debug("Error refreshing network adapters: %s", exc)

        all_tasks = self.queue_manager.get_all_tasks()
        active_tasks = [t for t in all_tasks if t.status == DownloadStatus.DOWNLOADING]

        # Bandwidth generated strictly by Getly's active downloads
        total_dl = sum(getattr(t, "speed_bps", 0.0) for t in active_tasks)
        total_ul = sum(getattr(t, "upload_speed_bps", 0.0) for t in active_tasks)
        total_downloaded = sum(getattr(t, "downloaded_bytes", 0) for t in all_tasks)

        # Collect per-NIC live throughput attributed strictly to Getly's download engines
        adapter_speeds = self.queue_manager.get_adapter_transfer_rates()

        interfaces_data = []
        for ad in getattr(self.session_pool, "all_adapters", []):
            is_enabled = getattr(self.session_pool, "is_adapter_enabled", lambda n: True)(ad.name)
            rx_spd, tx_spd = adapter_speeds.get(ad.name, (0.0, 0.0))

            interfaces_data.append({
                "name": ad.name,
                "friendly_name": ad.friendly_name,
                "ip": ad.ip,
                "is_up": ad.is_up,
                "is_primary": getattr(ad, "is_primary", False),
                "speed_mbps": ad.speed_mbps,
                "download_speed_bps": rx_spd,
                "upload_speed_bps": tx_spd,
                "is_vpn": getattr(ad, "is_vpn", False),
                "is_enabled": is_enabled,
            })

        # Delta updates: only include tasks whose status, downloaded_bytes, or speed changed
        changed_tasks: List[Dict[str, Any]] = []
        current_task_ids = set()

        for task in all_tasks:
            current_task_ids.add(task.task_id)
            status_val = task.status.value if hasattr(task.status, "value") else str(task.status)
            speed_val = int(getattr(task, "speed_bps", 0.0))
            files_count = len(getattr(task, "files_status", None) or [])
            curr_state = (
                status_val,
                task.downloaded_bytes,
                task.total_size,
                speed_val,
                task.error_message,
                files_count,
                getattr(task, "pieces_completed", 0),
                getattr(task, "pieces_total", 0),
                getattr(task, "seeds", 0),
                getattr(task, "peers", 0),
                task.filename,
                task.category,
                task.destination_dir,
                getattr(task, "created_at", 0.0),
            )
            last_state = self._last_task_snapshots.get(task.task_id)

            if last_state != curr_state:
                self._last_task_snapshots[task.task_id] = curr_state
                changed_tasks.append(serialize_task(task))

        # Evict deleted tasks from snapshot cache
        for cached_id in list(self._last_task_snapshots.keys()):
            if cached_id not in current_task_ids:
                del self._last_task_snapshots[cached_id]

        frame = {
            "event": "tick",
            "timestamp": time.time(),
            "stats": {
                "download_speed_bps": total_dl,
                "upload_speed_bps": total_ul,
                "total_downloaded_bytes": total_downloaded,
                "interfaces": interfaces_data,
            },
            "tasks": changed_tasks,
        }

        await self.pipe_server.broadcast(frame)
