import asyncio
import email.utils
import logging
from pathlib import Path
import random
import re
from datetime import datetime, timezone
from typing import Any, Callable, Optional
import aiohttp

try:
    from curl_cffi.requests import AsyncSession as CurlAsyncSession
    HAVE_CURL_CFFI = True
except ImportError:
    HAVE_CURL_CFFI = False

from core.network.models import NetworkAdapter
from .probe import DEFAULT_HTTP_HEADERS, get_browser_headers, sanitize_headers_for_impersonation
from .chunk_planner import Chunk, ChunkPlanner
from .storage import StorageEngine
from .host_coordinator import HostCoordinator
from .speed_limiter import SpeedLimiter
from .downloader import DownloadError

logger = logging.getLogger(__name__)


class ChunkWorker:
    """
    Dedicated worker coroutine bound to a specific network adapter and ClientSession.
    Pulls discrete chunks from ChunkPlanner, streams partial content, and pushes
    blocks to the StorageEngine I/O queue.
    Features robust Exponential Backoff, HTTP 429 / Retry-After handling, and connection pooling.
    """

    def __init__(
        self,
        worker_id: int,
        adapter: NetworkAdapter,
        session: aiohttp.ClientSession,
        url: str,
        planner: ChunkPlanner,
        storage: StorageEngine,
        read_buffer_size: int = 256 * 1024,  # 256KB buffer for reduced event loop overhead
        max_retries: int = 5,
        on_bytes_received: Optional[Callable[[int, NetworkAdapter], None]] = None,
        on_ip_forbidden: Optional[Callable[[NetworkAdapter], None]] = None,
        host_coordinator: Optional[HostCoordinator] = None,
        cookies: Optional[str] = None,
        referer: Optional[str] = None,
        user_agent: Optional[str] = None,
        custom_headers: Optional[dict] = None,
        speed_limiter: Optional[SpeedLimiter] = None,
    ):
        self.worker_id = worker_id
        self.adapter = adapter
        self.session = session
        self.url = url
        self.planner = planner
        self.storage = storage
        self.read_buffer_size = read_buffer_size
        self.max_retries = max_retries
        self.on_bytes_received = on_bytes_received
        self.on_ip_forbidden = on_ip_forbidden
        self.host_coordinator = host_coordinator or HostCoordinator.get_instance()
        self.host = HostCoordinator.extract_host(self.url)
        self.cookies = cookies
        self.referer = referer
        self.user_agent = user_agent
        self.custom_headers = custom_headers
        self.speed_limiter = speed_limiter or SpeedLimiter.get_instance()

        self._is_stopped = False
        self.last_error: Optional[str] = None

    def stop(self) -> None:
        self._is_stopped = True

    @staticmethod
    def _is_unexpected_html_response(content_type: Optional[str], filepath: Optional[Path]) -> bool:
        if not content_type:
            return False
        ctype = content_type.lower()
        if "text/html" not in ctype and "application/xhtml" not in ctype:
            return False
        ext = filepath.suffix.lower() if filepath is not None else ""
        return ext not in {"", ".html", ".htm", ".xhtml", ".txt", ".php", ".asp", ".aspx"}

    @staticmethod
    def _parse_content_range_start(header_val: Optional[str]) -> Optional[int]:
        if not header_val:
            return None
        match = re.search(r"bytes\s+(\d+)-(\d+)/(\d+|\*)", header_val, re.IGNORECASE)
        if not match:
            return None
        return int(match.group(1))

    @classmethod
    def _validate_chunk_response(
        cls,
        status: int,
        headers: Any,
        start_offset: int,
        filepath: Optional[Path],
    ) -> Optional[str]:
        ctype = None
        content_range = None
        if headers:
            ctype = headers.get("Content-Type") or headers.get("content-type")
            content_range = headers.get("Content-Range") or headers.get("content-range")

        if cls._is_unexpected_html_response(ctype, filepath):
            return f"Ricevuta pagina HTML anziché dati binari ({ctype})"

        if status == 200 and start_offset > 0:
            return "Server ignored Range header (HTTP 200 instead of 206)"

        if status == 206 and content_range:
            cr_start = cls._parse_content_range_start(content_range)
            if cr_start is not None and cr_start != start_offset:
                return f"Content-Range mismatch (expected {start_offset}, got {cr_start})"

        return None

    @staticmethod
    def parse_retry_after(header_value: Optional[str]) -> Optional[float]:
        """
        Parses Retry-After header which can be either integer seconds or an HTTP-date.
        Returns float delay in seconds, or None if invalid.
        """
        if not header_value:
            return None
        val = header_value.strip()
        if val.isdigit():
            return float(val)
        try:
            dt = email.utils.parsedate_to_datetime(val)
            now = datetime.now(timezone.utc)
            return max(0.0, (dt - now).total_seconds())
        except Exception:
            return None

    async def run(self) -> None:
        """Main worker loop: pulls chunks and downloads them until queue is empty."""
        logger.debug("Worker %d [%s] started", self.worker_id, self.adapter.name)

        while not self._is_stopped:
            chunk = await self.planner.get_next_chunk()
            if chunk is None:
                # No more chunks left
                break

            success = await self._download_chunk(chunk)
            if not success and not self._is_stopped:
                # If all internal backoff retries failed, requeue chunk with cooldown
                requeued = self.planner.requeue_chunk(chunk)
                if not requeued:
                    logger.warning("Chunk %d exceeded maximum attempts and was not requeued", chunk.chunk_id)
                await asyncio.sleep(0.5)

        logger.debug("Worker %d [%s] finished", self.worker_id, self.adapter.name)

    async def _download_chunk(self, chunk: Chunk) -> bool:
        """
        Downloads a single chunk via HTTP Range request with internal retry loop,
        exponential backoff with jitter, and HTTP 429 Retry-After compliance.
        """
        end_offset = chunk.end_byte
        chunk_mb = chunk.size / (1024 * 1024)

        logger.info(
            "Worker %d [%s] preso in carico chunk %d (range %d-%d, %.2f MB)",
            self.worker_id,
            self.adapter.name,
            chunk.chunk_id,
            chunk.start_byte,
            chunk.end_byte,
            chunk_mb,
        )

        for attempt in range(self.max_retries):
            if self._is_stopped:
                return False

            start_offset = chunk.start_byte + chunk.bytes_downloaded
            if start_offset > end_offset:
                if hasattr(self.storage, "flush"):
                    await self.storage.flush()
                self.planner.mark_completed(chunk.chunk_id)
                downloaded_mb = chunk.bytes_downloaded / (1024 * 1024)
                logger.info(
                    "Worker %d [%s] completato e confermato su disco chunk %d (range %d-%d, %.2f MB scaricati)",
                    self.worker_id,
                    self.adapter.name,
                    chunk.chunk_id,
                    chunk.start_byte,
                    chunk.end_byte,
                    downloaded_mb,
                )
                return True

            headers = {
                **get_browser_headers(
                    self.url,
                    referer=self.referer,
                    cookies=self.cookies,
                    user_agent=self.user_agent,
                    custom_headers=self.custom_headers,
                ),
                "Range": f"bytes={start_offset}-{end_offset}",
            }

            try:
                await self.host_coordinator.wait_if_blocked(self.host)
                async with self.host_coordinator.connection_slot(self.host):
                    async with self.session.get(self.url, headers=headers, allow_redirects=True) as resp:
                        if str(resp.url) != self.url:
                            self.url = str(resp.url)
                        # 1. Handle HTTP 429 Too Many Requests
                        if resp.status == 429:
                            self.last_error = "HTTP 429 Too Many Requests"
                            delay = self.parse_retry_after(resp.headers.get("Retry-After"))
                            if delay is None:
                                # Exponential backoff with jitter: min(2^attempt + random(0.5, 1.5), 30)
                                delay = min(2 ** attempt + random.uniform(0.5, 1.5), 30.0)
                            else:
                                delay = max(1.0, min(delay, 60.0))

                            # Trip circuit breaker globally for all workers targeting this host
                            self.host_coordinator.trip_circuit_breaker(self.host, delay)

                            logger.warning(
                                "Worker %d [%s] HTTP 429 Too Many Requests on chunk %d. "
                                "Host '%s' circuit breaker activated for %.2fs (attempt %d/%d)...",
                                self.worker_id,
                                self.adapter.name,
                                chunk.chunk_id,
                                self.host,
                                delay,
                                attempt + 1,
                                self.max_retries,
                            )
                            await asyncio.sleep(delay)
                            continue

                        # 2. Handle HTTP 401 / 403 Forbidden (e.g. Cloudflare TLS challenge or IP lock)
                        if resp.status in (401, 403):
                            self.last_error = "HTTP 403 Forbidden (Cloudflare WAF)" if resp.status == 403 else f"HTTP {resp.status} Unauthorized"
                            logger.warning(
                                "Worker %d [%s] received HTTP %d. Attempting TLS impersonation (chrome) fallback...",
                                self.worker_id,
                                self.adapter.name,
                                resp.status,
                            )
                            if HAVE_CURL_CFFI:
                                curl_partial = False
                                try:
                                    req_headers = sanitize_headers_for_impersonation(headers)
                                    if self.user_agent:
                                        req_headers["User-Agent"] = self.user_agent
                                    async with CurlAsyncSession(impersonate="chrome") as curl_session:
                                        curl_resp = await curl_session.get(self.url, headers=req_headers, stream=True, allow_redirects=True)
                                        if curl_resp.status_code >= 400:
                                            reason = getattr(curl_resp, "reason", "")
                                            err_msg = f"HTTP {curl_resp.status_code} {reason}".strip()
                                            if curl_resp.status_code == 403:
                                                err_msg = "HTTP 403 Forbidden (Cloudflare WAF)"
                                            self.last_error = err_msg
                                            raise DownloadError(err_msg)
                                        if curl_resp.status_code in (200, 206):
                                            validation_err = self._validate_chunk_response(
                                                curl_resp.status_code,
                                                getattr(curl_resp, "headers", None),
                                                start_offset,
                                                getattr(self.storage, "filepath", None),
                                            )
                                            if validation_err:
                                                self.last_error = validation_err
                                                raise DownloadError(validation_err)
                                            write_offset = start_offset
                                            async for chunk_bytes in curl_resp.aiter_content(self.read_buffer_size):
                                                if self._is_stopped:
                                                    return False
                                                remaining = (end_offset + 1) - write_offset
                                                if remaining <= 0:
                                                    break
                                                if chunk_bytes:
                                                    if len(chunk_bytes) > remaining:
                                                        chunk_bytes = chunk_bytes[:remaining]
                                                    await self.storage.write(write_offset, chunk_bytes)
                                                    write_offset += len(chunk_bytes)
                                                    chunk.bytes_downloaded += len(chunk_bytes)
                                                    if self.on_bytes_received:
                                                        self.on_bytes_received(len(chunk_bytes), self.adapter)
                                            if write_offset >= end_offset + 1:
                                                if hasattr(self.storage, "flush"):
                                                    await self.storage.flush()
                                                self.planner.mark_completed(chunk.chunk_id)
                                                logger.info(
                                                    "Worker %d [%s] successfully completed chunk %d via curl_cffi fallback",
                                                    self.worker_id,
                                                    self.adapter.name,
                                                    chunk.chunk_id,
                                                )
                                                return True
                                            self.last_error = (
                                                f"curl_cffi stream disconnected mid-chunk {chunk.chunk_id} "
                                                f"({chunk.bytes_downloaded}/{chunk.size} bytes)"
                                            )
                                            logger.warning("Worker %d %s", self.worker_id, self.last_error)
                                            if write_offset > start_offset:
                                                curl_partial = True
                                except DownloadError as de:
                                    self.last_error = str(de)
                                    logger.warning("Worker %d curl_cffi fallback failed: %s", self.worker_id, de)
                                except Exception as curl_err:
                                    self.last_error = str(curl_err)
                                    logger.warning("Worker %d curl_cffi fallback failed: %s", self.worker_id, curl_err)

                                if curl_partial:
                                    delay = min(2 ** attempt + random.uniform(0.5, 1.5), 15.0)
                                    await asyncio.sleep(delay)
                                    continue

                            if self.on_ip_forbidden:
                                self.on_ip_forbidden(self.adapter)
                            self.stop()
                            return False

                        # 3. Handle Transient Server Errors (500, 502, 503, 504)
                        if resp.status in (500, 502, 503, 504):
                            self.last_error = f"HTTP {resp.status} Server Error"
                            delay = self.parse_retry_after(resp.headers.get("Retry-After"))
                            if delay is None:
                                delay = min(2 ** attempt + random.uniform(0.5, 1.5), 30.0)
                            logger.warning(
                                "Worker %d [%s] HTTP %d on chunk %d. Retrying in %.2fs (attempt %d/%d)...",
                                self.worker_id,
                                self.adapter.name,
                                resp.status,
                                chunk.chunk_id,
                                delay,
                                attempt + 1,
                                self.max_retries,
                            )
                            await asyncio.sleep(delay)
                            continue

                        # 4. Handle unexpected non-success status or mismatched range/HTML payload
                        if resp.status not in (200, 206):
                            self.last_error = f"HTTP {resp.status}"
                            logger.warning(
                                "Worker %d [%s] unexpected HTTP %d for chunk %d (range %d-%d)",
                                self.worker_id,
                                self.adapter.name,
                                resp.status,
                                chunk.chunk_id,
                                start_offset,
                                end_offset,
                            )
                            return False

                        validation_err = self._validate_chunk_response(
                            resp.status,
                            resp.headers,
                            start_offset,
                            getattr(self.storage, "filepath", None),
                        )
                        if validation_err:
                            self.last_error = validation_err
                            logger.warning(
                                "Worker %d [%s] invalid response for chunk %d: %s",
                                self.worker_id,
                                self.adapter.name,
                                chunk.chunk_id,
                                validation_err,
                            )
                            return False

                        # 5. Stream content blocks (clamped strictly to [start_offset, end_offset])
                        current_offset = start_offset
                        while not self._is_stopped:
                            remaining = (end_offset + 1) - current_offset
                            if remaining <= 0:
                                break

                            block = await resp.content.read(self.read_buffer_size)
                            if not block:
                                break

                            if len(block) > remaining:
                                block = block[:remaining]

                            block_len = len(block)
                            if self.speed_limiter:
                                await self.speed_limiter.acquire(block_len)

                            # Enqueue to positional storage
                            await self.storage.write(current_offset, block, chunk_id=chunk.chunk_id)
                            current_offset += block_len
                            chunk.bytes_downloaded += block_len

                            if self.on_bytes_received:
                                self.on_bytes_received(block_len, self.adapter)

                        # Verify full chunk was received
                        if current_offset >= end_offset + 1:
                            if hasattr(self.storage, "flush"):
                                await self.storage.flush()
                            self.planner.mark_completed(chunk.chunk_id)
                            downloaded_mb = chunk.bytes_downloaded / (1024 * 1024)
                            logger.info(
                                "Worker %d [%s] completato e confermato su disco chunk %d (range %d-%d, %.2f MB scaricati)",
                                self.worker_id,
                                self.adapter.name,
                                chunk.chunk_id,
                                chunk.start_byte,
                                chunk.end_byte,
                                downloaded_mb,
                            )
                            return True
                        else:
                            logger.warning(
                                "Worker %d [%s] stream disconnected mid-chunk %d (%d/%d bytes). Retrying remaining bytes...",
                                self.worker_id,
                                self.adapter.name,
                                chunk.chunk_id,
                                chunk.bytes_downloaded,
                                chunk.size,
                            )
                            delay = min(2 ** attempt + random.uniform(0.5, 1.5), 15.0)
                            await asyncio.sleep(delay)
                            continue

            except (
                aiohttp.ClientPayloadError,
                aiohttp.ClientConnectionError,
                asyncio.TimeoutError,
                OSError,
            ) as exc:
                self.last_error = str(exc)
                delay = min(2 ** attempt + random.uniform(0.5, 1.5), 15.0)
                logger.warning(
                    "Worker %d [%s] connection/payload error on chunk %d: %s. "
                    "Retrying in %.2fs (attempt %d/%d)...",
                    self.worker_id,
                    self.adapter.name,
                    chunk.chunk_id,
                    exc,
                    delay,
                    attempt + 1,
                    self.max_retries,
                )
                await asyncio.sleep(delay)
                continue

        logger.error(
            "Worker %d [%s] failed chunk %d after %d attempts",
            self.worker_id,
            self.adapter.name,
            chunk.chunk_id,
            self.max_retries,
        )
        return False
