import asyncio
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
import logging
import os
import random
import re
import socket
import urllib.parse
from dataclasses import dataclass
from typing import Optional, Any
import aiohttp

from .host_coordinator import HostCoordinator

try:
    from curl_cffi.requests import AsyncSession as CurlAsyncSession
    HAVE_CURL_CFFI = True
except ImportError:
    HAVE_CURL_CFFI = False

logger = logging.getLogger(__name__)

DYNAMIC_HOSTER_DOMAINS = (
    "fuckingfast.co",
    "datanodes.to",
    "filekeeper.net",
    "filekeeper.com",
    "gofile.io",
    "pixeldrain.com",
    "mediafire.com",
    "1fichier.com",
    "qiwi.gg",
    "krakenfiles.com",
)

FILEKEEPER_CANONICAL_HOSTS = (
    "filekeeper.net",
    "www.filekeeper.net",
    "filekeeper.com",
    "www.filekeeper.com",
)

FILEKEEPER_RESERVED_PATHS = {"d", "dl", "files", "cgi-bin", "static", "assets"}

DATANODES_CANONICAL_HOSTS = (
    "datanodes.to",
    "www.datanodes.to",
)

DATANODES_RESERVED_PATHS = {"download", "d", "dl", "files", "static", "assets", "login", "register"}


def is_ephemeral_cdn_url(url: Optional[str]) -> bool:
    """Returns True if URL points to a temporary/tokenized CDN download path (e.g. dl.fuckingfast.co/dl/...)."""
    if not url or not isinstance(url, str):
        return False
    try:
        parsed = urllib.parse.urlparse(url.strip().lower())
        netloc = parsed.netloc.split(":")[0]
        path = parsed.path
        if netloc.startswith("dl.") and any(d in netloc for d in DYNAMIC_HOSTER_DOMAINS):
            return True
        if "/dl/" in path and any(d in netloc for d in DYNAMIC_HOSTER_DOMAINS):
            return True
        if (netloc.endswith(".filekeeper.net") or netloc.endswith(".filekeeper.com")) and netloc not in FILEKEEPER_CANONICAL_HOSTS:
            return True
        if netloc in FILEKEEPER_CANONICAL_HOSTS and (path.startswith("/d/") or path.startswith("/dl/")):
            return True
        if netloc.endswith(".datanodes.to") and netloc not in DATANODES_CANONICAL_HOSTS:
            return True
        if netloc in DATANODES_CANONICAL_HOSTS and (path.startswith("/d/") or path.startswith("/dl/") or path == "/download"):
            return True
    except Exception:
        pass
    return False


def is_datanodes_page_url(url: Optional[str]) -> bool:
    """Returns True when URL is a canonical DataNodes landing page (e.g. datanodes.to/<id>/<filename>)."""
    if not url or not isinstance(url, str):
        return False
    try:
        parsed = urllib.parse.urlparse(url.strip())
        netloc = parsed.netloc.lower().split(":")[0]
        if netloc not in DATANODES_CANONICAL_HOSTS:
            return False
        parts = [p for p in parsed.path.strip("/").split("/") if p]
        if not parts:
            return False
        return parts[0].lower() not in DATANODES_RESERVED_PATHS
    except Exception:
        return False


def is_filekeeper_page_url(url: Optional[str]) -> bool:
    """Returns True when URL is a canonical FileKeeper landing page (e.g. filekeeper.net/<id>/<filename>)."""
    if not url or not isinstance(url, str):
        return False
    try:
        parsed = urllib.parse.urlparse(url.strip())
        netloc = parsed.netloc.lower().split(":")[0]
        if netloc not in FILEKEEPER_CANONICAL_HOSTS:
            return False
        parts = [p for p in parsed.path.strip("/").split("/") if p]
        if not parts:
            return False
        return parts[0].lower() not in FILEKEEPER_RESERVED_PATHS
    except Exception:
        return False


def is_dynamic_hoster_url(url: Optional[str]) -> bool:
    """
    Returns True when URL is a permanent hoster page link (e.g. fuckingfast.co/<id> or filekeeper.net/<id>/...)
    that resolves to a short-lived CDN download URL at runtime, excluding already-resolved CDN links.
    """
    if not url or not isinstance(url, str):
        return False
    if is_ephemeral_cdn_url(url):
        return False
    try:
        netloc = urllib.parse.urlparse(url.strip().lower()).netloc.split(":")[0]
        return any(netloc == d or netloc.endswith(f".{d}") for d in DYNAMIC_HOSTER_DOMAINS)
    except Exception:
        return False


def get_browser_headers(
    url: Optional[str] = None,
    referer: Optional[str] = None,
    cookies: Optional[str] = None,
    user_agent: Optional[str] = None,
    custom_headers: Optional[dict] = None,
) -> dict:
    """
    Constructs a complete set of standard browser headers including Anti-Hotlinking Referer,
    session Cookies, User-Agent, and Sec-Ch-Ua / Sec-Fetch client hints to bypass common CDN protections.
    Respects custom_headers and prevents sending mismatched Chromium client hints on mobile/VisionOS UAs
    or token-gated googlevideo CDN streams.
    """
    effective_ua = user_agent
    effective_referer = referer
    effective_cookies = cookies

    if custom_headers:
        for k, v in custom_headers.items():
            lk = k.lower()
            if lk == "user-agent" and v and not effective_ua:
                effective_ua = v
            elif lk == "referer" and v and not effective_referer:
                effective_referer = v
            elif lk == "cookie" and v and not effective_cookies:
                effective_cookies = v

    if not effective_ua:
        effective_ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"

    headers = {
        "User-Agent": effective_ua,
        "Accept": "*/*",
        "Accept-Encoding": "identity",
        "Connection": "keep-alive",
    }

    is_googlevideo = bool(url and "googlevideo.com" in url.lower())
    is_chromium_desktop = "Chrome" in effective_ua and "Windows" in effective_ua and not is_googlevideo

    if is_chromium_desktop:
        if not custom_headers:
            headers.update({
                "Sec-Ch-Ua": '"Chromium";v="125", "Not.A/Brand";v="24"',
                "Sec-Ch-Ua-Mobile": "?0",
                "Sec-Ch-Ua-Platform": '"Windows"',
                "Sec-Fetch-Dest": "empty",
                "Sec-Fetch-Mode": "cors",
                "Sec-Fetch-Site": "cross-site",
            })
        else:
            headers.update({
                "Sec-Fetch-Dest": "empty",
                "Sec-Fetch-Mode": "cors",
                "Sec-Fetch-Site": "cross-site",
            })

    if effective_referer:
        if "twimg.com" in effective_referer.lower():
            headers["Referer"] = "https://x.com/"
        elif "googlevideo.com" in effective_referer.lower():
            headers["Referer"] = "https://www.youtube.com/"
        else:
            headers["Referer"] = effective_referer
    elif url:
        parsed = urllib.parse.urlparse(url)
        if parsed.netloc and "twimg.com" in parsed.netloc.lower():
            headers["Referer"] = "https://x.com/"
        elif is_googlevideo:
            headers["Referer"] = "https://www.youtube.com/"
        elif parsed.scheme and parsed.netloc:
            # Dynamic Referer derived from URL root (e.g. 'https://testfile.org/')
            headers["Referer"] = f"{parsed.scheme}://{parsed.netloc}/"

    if effective_cookies:
        headers["Cookie"] = effective_cookies

    if custom_headers:
        for ck, cv in custom_headers.items():
            for hk in list(headers.keys()):
                if hk.lower() == ck.lower():
                    del headers[hk]
            headers[ck] = cv

    return headers


def sanitize_headers_for_impersonation(headers: Optional[dict]) -> dict:
    """
    Sanitizes custom headers when delegating to curl_cffi with browser impersonation (e.g. impersonate="chrome").
    Strips discordant client hints (Sec-Ch-Ua, Sec-Ch-Ua-Mobile, Sec-Ch-Ua-Platform) and User-Agent
    that conflict with curl_cffi's impersonated profile, while strictly preserving Cookie
    (including cf_clearance), Referer, Range, and other custom headers.
    """
    if not headers:
        return {}
    strip_keys = {
        "user-agent",
        "sec-ch-ua",
        "sec-ch-ua-mobile",
        "sec-ch-ua-platform",
    }
    return {k: v for k, v in headers.items() if k.lower() not in strip_keys}


DEFAULT_HTTP_HEADERS = get_browser_headers()


class ProbeError(aiohttp.ClientError):
    """Raised when probing a remote resource fails due to connection or HTTP errors."""
    pass


@dataclass
class RemoteResourceInfo:
    url: str
    total_size: int
    supports_ranges: bool
    etag: Optional[str] = None
    last_modified: Optional[str] = None
    filename: str = "downloaded_file"
    content_type: Optional[str] = None
    content_md5: Optional[str] = None


class ResourceProbe:
    """Probes remote HTTP/HTTPS resources to detect size, range support, and metadata."""

    @classmethod
    async def probe(
        cls,
        session_or_url: Any,
        url: Optional[str] = None,
        referer: Optional[str] = None,
        cookies: Optional[str] = None,
        user_agent: Optional[str] = None,
        custom_headers: Optional[dict] = None,
        known_total_size: int = 0,
    ) -> RemoteResourceInfo:
        """
        Executes HEAD or fallback GET Range: bytes=0-0 to discover file metadata.
        Uses realistic Chrome User-Agent, Sec-Ch-Ua headers, and dynamic/custom Referer and Cookies.
        Gracefully falls back to GET Range if HEAD is rejected (e.g. 403 Forbidden or 405).
        Strictly propagates connection and timeout errors to prevent 0-byte fallbacks.
        Configures family=socket.AF_INET to prevent unroutable IPv6 queries on dual-stack CDN hosts.
        Falls back to curl_cffi with chrome124 TLS impersonation when Cloudflare WAF issues 403/405 challenges.
        """
        if isinstance(session_or_url, str):
            actual_url = session_or_url
            actual_session = None
        else:
            actual_session = session_or_url
            actual_url = url or ""

        if actual_session is None:
            connector = aiohttp.TCPConnector(
                family=socket.AF_INET,
                force_close=False,
                keepalive_timeout=60.0,
            )
            async with aiohttp.ClientSession(
                connector=connector,
                headers=get_browser_headers(actual_url, referer=referer, cookies=cookies, user_agent=user_agent, custom_headers=custom_headers),
            ) as standalone_session:
                return await cls.probe(
                    standalone_session,
                    actual_url,
                    referer=referer,
                    cookies=cookies,
                    user_agent=user_agent,
                    custom_headers=custom_headers,
                    known_total_size=known_total_size,
                )

        session = actual_session
        url = actual_url
        resolved_url = url
        etag = None
        last_modified = None
        content_type = None
        content_md5 = None
        filename = cls._extract_filename_from_url(url)
        supports_ranges = False
        total_size = known_total_size if known_total_size > 0 else 0
        head_failed = False
        head_error: Optional[Exception] = None

        async def _probe_curl_cffi(target_url: str) -> Optional[RemoteResourceInfo]:
            if not HAVE_CURL_CFFI:
                return None
            try:
                cf_headers = get_browser_headers(
                    target_url,
                    referer=referer,
                    cookies=cookies,
                    user_agent=user_agent,
                    custom_headers=custom_headers,
                )
                req_headers = sanitize_headers_for_impersonation(cf_headers)
                if user_agent:
                    req_headers["User-Agent"] = user_agent
                logger.info("Attempting Cloudflare TLS impersonation probe (curl_cffi chrome) for %s", target_url)
                async with CurlAsyncSession(impersonate="chrome") as curl_session:
                    curl_resp = await curl_session.get(target_url, headers=req_headers, stream=True, allow_redirects=True)
                    res_url = str(curl_resp.url)
                    headers_map = {k.lower(): v for k, v in curl_resp.headers.items()}
                    status = curl_resp.status_code
                    if status in (200, 206):
                        cl = headers_map.get("content-length")
                        c_size = int(cl) if cl and cl.isdigit() else known_total_size
                        ar = headers_map.get("accept-ranges", "").lower()
                        c_ranges = "bytes" in ar or status == 206
                        cd = headers_map.get("content-disposition")
                        c_filename = cls._parse_content_disposition(cd) if cd else cls._extract_filename_from_url(res_url)
                        logger.info("curl_cffi probe successful: size=%d, ranges=%s, filename=%s", c_size, c_ranges, c_filename)
                        return RemoteResourceInfo(
                            url=res_url,
                            total_size=c_size,
                            supports_ranges=c_ranges,
                            etag=headers_map.get("etag"),
                            last_modified=headers_map.get("last-modified"),
                            filename=c_filename or filename or "downloaded_file",
                            content_type=headers_map.get("content-type"),
                            content_md5=headers_map.get("content-md5"),
                        )
                    elif status == 403 and known_total_size > 0:
                        logger.info("curl_cffi challenged (403), using verified browser dimension (%d bytes)", known_total_size)
                        return RemoteResourceInfo(
                            url=res_url,
                            total_size=known_total_size,
                            supports_ranges=True,
                            filename=cls._extract_filename_from_url(res_url) or filename or "downloaded_file",
                        )
            except Exception as exc:
                logger.debug("curl_cffi TLS impersonation probe error: %s", exc)
            return None

        # Resolve known hosters (e.g. fuckingfast.co/<id>, filekeeper.net/<id>/<filename>)
        parsed_probe = urllib.parse.urlparse(url)
        if (
            parsed_probe.netloc.lower() in ("fuckingfast.co", "www.fuckingfast.co")
            and not parsed_probe.path.lower().startswith("/dl/")
        ):
            resolved_ff = await cls._resolve_fuckingfast_stream(session, url)
            if resolved_ff:
                resolved_url = resolved_ff
                url = resolved_ff
        elif is_filekeeper_page_url(url):
            resolved_fk = await cls._resolve_filekeeper_stream(session, url)
            if resolved_fk:
                if not referer:
                    referer = urllib.parse.urlunparse(
                        (parsed_probe.scheme, parsed_probe.netloc, parsed_probe.path, "", parsed_probe.query, "")
                    )
                resolved_url = resolved_fk
                url = resolved_fk
        elif is_datanodes_page_url(url):
            resolved_dn = await cls._resolve_datanodes_stream(session, url)
            if resolved_dn:
                if not referer:
                    referer = "https://datanodes.to/download"
                resolved_url = resolved_dn
                url = resolved_dn

        # 1. Try HEAD request first with realistic browser headers, dynamic/custom Referer and Cookies
        head_headers = get_browser_headers(
            url,
            referer=referer,
            cookies=cookies,
            user_agent=user_agent,
            custom_headers=custom_headers,
        )
        try:
            async with session.head(url, headers=head_headers, allow_redirects=True) as resp:
                resolved_url = str(resp.url)
                if resp.status < 400:
                    etag = resp.headers.get("ETag")
                    last_modified = resp.headers.get("Last-Modified")
                    content_type = resp.headers.get("Content-Type")
                    content_md5 = resp.headers.get("Content-MD5")

                    # Extract Content-Length
                    cl = resp.headers.get("Content-Length")
                    if cl and cl.isdigit():
                        total_size = int(cl)

                    # Check Accept-Ranges
                    ar = resp.headers.get("Accept-Ranges", "").lower()
                    if "bytes" in ar:
                        supports_ranges = True

                    # Extract filename from Content-Disposition
                    cd = resp.headers.get("Content-Disposition")
                    if cd:
                        parsed_name = cls._parse_content_disposition(cd)
                        if parsed_name:
                            filename = parsed_name
                    elif resolved_url != url:
                        alt_name = cls._extract_filename_from_url(resolved_url)
                        if cls._should_replace_filename(filename, alt_name):
                            filename = alt_name
                else:
                    head_failed = True
                    logger.debug(
                        "HEAD request rejected with HTTP %d for %s. Gracefully attempting GET Range: bytes=0-0 fallback.",
                        resp.status,
                        url,
                    )
                    if resp.status in (401, 403, 405):
                        cf_info = await _probe_curl_cffi(url)
                        if cf_info:
                            return cf_info
        except (
            aiohttp.ClientConnectorError,
            aiohttp.ClientConnectionError,
            aiohttp.ClientPayloadError,
            aiohttp.ServerTimeoutError,
            asyncio.TimeoutError,
            ConnectionError,
            OSError,
        ) as exc:
            head_failed = True
            head_error = exc
            logger.debug(
                "HEAD request connection error for %s: %s. Gracefully attempting GET Range: bytes=0-0 fallback.",
                url,
                exc,
            )
        except Exception as exc:
            head_failed = True
            head_error = exc
            logger.debug("HEAD request error for %s: %s. Gracefully attempting GET Range: bytes=0-0 fallback.", url, exc)

        # 2. If HEAD failed (403, 405, 501, etc.) or didn't confirm ranges/size, test with GET Range: bytes=0-0
        if head_failed or not supports_ranges or total_size <= 0:
            try:
                get_headers = get_browser_headers(
                    resolved_url,
                    referer=referer,
                    cookies=cookies,
                    user_agent=user_agent,
                    custom_headers=custom_headers,
                )
                get_headers["Range"] = "bytes=0-0"
                async with session.get(resolved_url, headers=get_headers, allow_redirects=True) as resp:
                    resolved_url = str(resp.url)
                    if resp.status == 206:
                        supports_ranges = True
                        content_range = resp.headers.get("Content-Range", "")
                        # e.g., "bytes 0-0/10485760"
                        match = re.search(r"/(\d+)$", content_range)
                        if match:
                            total_size = int(match.group(1))

                        if not etag:
                            etag = resp.headers.get("ETag")
                        if not last_modified:
                            last_modified = resp.headers.get("Last-Modified")
                        if not content_type:
                            content_type = resp.headers.get("Content-Type")
                        if not content_md5:
                            content_md5 = resp.headers.get("Content-MD5")

                        cd = resp.headers.get("Content-Disposition")
                        if cd:
                            parsed_name = cls._parse_content_disposition(cd)
                            if parsed_name:
                                filename = parsed_name
                        elif resolved_url != url:
                            alt_name = cls._extract_filename_from_url(resolved_url)
                            if cls._should_replace_filename(filename, alt_name):
                                filename = alt_name
                    elif resp.status == 200:
                        # Server returned entire content: ranges NOT supported
                        supports_ranges = False
                        cl = resp.headers.get("Content-Length")
                        if cl and cl.isdigit():
                            total_size = int(cl)
                        if not etag:
                            etag = resp.headers.get("ETag")
                        if not last_modified:
                            last_modified = resp.headers.get("Last-Modified")
                        if not content_type:
                            content_type = resp.headers.get("Content-Type")
                        if not content_md5:
                            content_md5 = resp.headers.get("Content-MD5")
                        cd = resp.headers.get("Content-Disposition")
                        if cd:
                            parsed_name = cls._parse_content_disposition(cd)
                            if parsed_name:
                                filename = parsed_name
                        elif resolved_url != url:
                            alt_name = cls._extract_filename_from_url(resolved_url)
                            if cls._should_replace_filename(filename, alt_name):
                                filename = alt_name
                    elif resp.status in (403, 405, 416):
                        logger.debug(
                            "GET Range request returned %d for %s. Attempting fallback GET without Range header.",
                            resp.status,
                            resolved_url,
                        )
                        plain_headers = get_browser_headers(
                            resolved_url,
                            referer=referer,
                            cookies=cookies,
                            user_agent=user_agent,
                            custom_headers=custom_headers,
                        )
                        plain_headers.pop("Range", None)
                        async with session.get(resolved_url, headers=plain_headers, allow_redirects=True) as plain_resp:
                            resolved_url = str(plain_resp.url)
                            if plain_resp.status == 200:
                                supports_ranges = False
                                cl = plain_resp.headers.get("Content-Length")
                                if cl and cl.isdigit():
                                    total_size = int(cl)
                                if not etag:
                                    etag = plain_resp.headers.get("ETag")
                                if not last_modified:
                                    last_modified = plain_resp.headers.get("Last-Modified")
                                if not content_type:
                                    content_type = plain_resp.headers.get("Content-Type")
                                if not content_md5:
                                    content_md5 = plain_resp.headers.get("Content-MD5")
                                cd = plain_resp.headers.get("Content-Disposition")
                                if cd:
                                    parsed_name = cls._parse_content_disposition(cd)
                                    if parsed_name:
                                        filename = parsed_name
                                elif resolved_url != url:
                                    alt_name = cls._extract_filename_from_url(resolved_url)
                                    if cls._should_replace_filename(filename, alt_name):
                                        filename = alt_name
                            else:
                                if plain_resp.status in (401, 403, 405):
                                    cf_info = await _probe_curl_cffi(resolved_url)
                                    if cf_info:
                                        return cf_info
                                    if known_total_size > 0:
                                        return RemoteResourceInfo(
                                            url=resolved_url,
                                            total_size=known_total_size,
                                            supports_ranges=True,
                                            filename=filename,
                                        )
                                error_msg = f"Probe failed: server returned HTTP {plain_resp.status} for {url}"
                                logger.error(error_msg)
                                raise ProbeError(error_msg)
                    else:
                        # Server returned HTTP error on GET Range as well
                        if resp.status in (401, 403, 405):
                            cf_info = await _probe_curl_cffi(resolved_url)
                            if cf_info:
                                return cf_info
                            if known_total_size > 0:
                                return RemoteResourceInfo(
                                    url=resolved_url,
                                    total_size=known_total_size,
                                    supports_ranges=True,
                                    filename=filename,
                                )
                        error_msg = f"Probe failed: server returned HTTP {resp.status} for {url}"
                        logger.error(error_msg)
                        raise ProbeError(error_msg)
            except (
                aiohttp.ClientConnectorError,
                aiohttp.ClientConnectionError,
                aiohttp.ClientPayloadError,
                aiohttp.ServerTimeoutError,
                asyncio.TimeoutError,
                ConnectionError,
                OSError,
            ) as exc:
                # Do NOT swallow connection/timeout errors
                logger.error("Network connection error probing %s: %s", url, exc)
                raise ProbeError(f"Network error probing {url}: {exc}") from exc
            except ProbeError:
                raise
            except Exception as exc:
                logger.error("Unexpected error probing %s: %s", url, exc)
                raise ProbeError(f"Failed to probe {url}: {exc}") from exc

        # If resource size is still 0 and ranges not confirmed, check if connection failed
        if total_size <= 0 and not supports_ranges and head_failed:
            if known_total_size > 0:
                return RemoteResourceInfo(
                    url=resolved_url,
                    total_size=known_total_size,
                    supports_ranges=True,
                    filename=filename,
                )
            if head_error:
                raise ProbeError(f"Failed to reach host for {url}: {head_error}") from head_error
            raise ProbeError(f"Unable to discover resource metadata or size for {url}")

        logger.info(
            "Probed %s: size=%d bytes, ranges=%s, filename='%s'%s",
            url,
            total_size,
            supports_ranges,
            filename,
            f" (redirected to {resolved_url})" if resolved_url != url else "",
        )

        return RemoteResourceInfo(
            url=resolved_url,
            total_size=total_size,
            supports_ranges=supports_ranges,
            etag=etag,
            last_modified=last_modified,
            filename=filename,
            content_type=content_type,
            content_md5=content_md5,
        )

    @staticmethod
    def _parse_content_disposition(disposition: str) -> Optional[str]:
        """Parses filename from Content-Disposition header."""
        # e.g. attachment; filename="file.zip" or filename*=UTF-8''file%20name.zip
        fn_match = re.search(r"filename\*=UTF-8''([^;\r\n]+)", disposition, re.IGNORECASE)
        if fn_match:
            return urllib.parse.unquote(fn_match.group(1).strip("\"'"))

        fn_match = re.search(r'filename="?([^";\r\n]+)"?', disposition, re.IGNORECASE)
        if fn_match:
            return fn_match.group(1).strip("\"'")

        return None

    @staticmethod
    def _should_replace_filename(current_name: str, candidate_name: Optional[str]) -> bool:
        """Prevents tokenized redirect paths without extensions from overwriting a valid filename."""
        if not candidate_name or candidate_name == "downloaded_file":
            return False
        if not current_name or current_name == "downloaded_file":
            return True
        if "." not in current_name and "." in candidate_name:
            return True
        return "." in candidate_name and "." in current_name

    @staticmethod
    def _parse_retry_after(value: Optional[str]) -> Optional[float]:
        """Parses HTTP Retry-After header (numeric seconds or HTTP-date), clamped to [0.5, 60.0]."""
        if not value:
            return None
        val = value.strip()
        try:
            return max(0.5, min(float(val), 60.0))
        except ValueError:
            pass
        try:
            dt = parsedate_to_datetime(val)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            delta = (dt - datetime.now(timezone.utc)).total_seconds()
            return max(0.5, min(delta, 60.0))
        except Exception:
            return None

    @classmethod
    async def _resolve_datanodes_stream(cls, session: aiohttp.ClientSession, url: str) -> str:
        """Resolves DataNodes landing page links via POST https://datanodes.to/download API."""
        parsed = urllib.parse.urlparse(url.strip())
        parts = [p for p in parsed.path.strip("/").split("/") if p]
        if not parts:
            raise ProbeError(f"DataNodes: URL non valido per {url}")

        file_code = parts[0].encode("latin-1", "ignore").decode("latin-1")
        file_name = parts[-1].encode("latin-1", "ignore").decode("latin-1")
        post_url = "https://datanodes.to/download"
        form_data = {
            "op": "download2",
            "id": file_code,
            "rand": "",
            "referer": "https://datanodes.to/download",
            "method_free": "Free Download >>",
            "method_premium": "",
            "dl": "1",
        }
        headers = {
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": f"lang=english; file_name={file_name}; file_code={file_code};",
            "Origin": "https://datanodes.to",
            "Referer": "https://datanodes.to/download",
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
        }

        coordinator = HostCoordinator.get_instance()
        last_error: Optional[str] = None

        for attempt in range(4):
            try:
                async with coordinator.connection_slot("datanodes.to"):
                    async with session.post(post_url, data=form_data, headers=headers, allow_redirects=False) as resp:
                        if resp.status == 200:
                            try:
                                payload = await resp.json(content_type=None)
                            except Exception as json_exc:
                                raise ProbeError(f"DataNodes: risposta JSON non valida per {url}: {json_exc}") from json_exc
                            direct_raw = payload.get("url") if isinstance(payload, dict) else None
                            if direct_raw:
                                direct_url = urllib.parse.unquote(str(direct_raw))
                                logger.info("Successfully resolved DataNodes stream: %s -> %s", url, direct_url)
                                return direct_url
                            raise ProbeError(f"DataNodes: campo 'url' mancante nella risposta per {url}")

                        if resp.status in (301, 302, 303, 307, 308):
                            location = resp.headers.get("Location")
                            if location and "/download" not in urllib.parse.urlparse(location).path.lower().rstrip("/"):
                                direct_url = urllib.parse.urljoin(post_url, location)
                                logger.info("Successfully resolved DataNodes redirect stream: %s -> %s", url, direct_url)
                                return direct_url

                        if resp.status == 404:
                            raise ProbeError(f"DataNodes: file non trovato (HTTP 404) per {url}")

                        if resp.status == 403 and HAVE_CURL_CFFI:
                            try:
                                cf_headers = sanitize_headers_for_impersonation(headers)
                                async with CurlAsyncSession(impersonate="chrome") as curl_session:
                                    curl_resp = await curl_session.post(
                                        post_url,
                                        data=form_data,
                                        headers=cf_headers,
                                        allow_redirects=False,
                                    )
                                    if curl_resp.status_code == 200:
                                        cf_json = curl_resp.json()
                                        if isinstance(cf_json, dict) and cf_json.get("url"):
                                            direct_url = urllib.parse.unquote(str(cf_json["url"]))
                                            logger.info("Resolved DataNodes stream via curl_cffi: %s -> %s", url, direct_url)
                                            return direct_url
                                    elif curl_resp.status_code in (301, 302, 303, 307, 308):
                                        cf_loc = curl_resp.headers.get("Location") or curl_resp.headers.get("location")
                                        if cf_loc:
                                            direct_url = urllib.parse.urljoin(post_url, cf_loc)
                                            logger.info("Resolved DataNodes redirect via curl_cffi: %s -> %s", url, direct_url)
                                            return direct_url
                            except Exception as cf_exc:
                                logger.debug("DataNodes curl_cffi fallback failed for %s: %s", url, cf_exc)

                        if resp.status == 429 or resp.status >= 500:
                            last_error = f"DataNodes rate limit/server HTTP {resp.status} per {url}"
                            retry_after = cls._parse_retry_after(resp.headers.get("Retry-After")) if resp.status == 429 else None
                            delay = retry_after if retry_after is not None else min(2 ** attempt + random.uniform(0.5, 1.5), 30.0)
                            if resp.status == 429:
                                coordinator.trip_circuit_breaker("datanodes.to", delay)
                            if attempt < 3:
                                logger.warning(
                                    "DataNodes HTTP %d on %s. Retrying in %.2fs (attempt %d/4)...",
                                    resp.status,
                                    post_url,
                                    delay,
                                    attempt + 1,
                                )
                                await asyncio.sleep(delay)
                                continue
                            raise ProbeError(last_error)

                        raise ProbeError(f"DataNodes: impossibile risolvere il link diretto (HTTP {resp.status}) per {url}")

            except ProbeError:
                raise
            except (
                aiohttp.ClientConnectorError,
                aiohttp.ClientConnectionError,
                aiohttp.ClientPayloadError,
                aiohttp.ServerTimeoutError,
                asyncio.TimeoutError,
                ConnectionError,
                OSError,
            ) as exc:
                last_error = f"DataNodes: errore di rete risolvendo {url}: {exc}"
                if attempt < 3:
                    delay = min(2 ** attempt + random.uniform(0.5, 1.5), 30.0)
                    logger.warning("DataNodes network error on %s (%s). Retrying in %.2fs...", post_url, exc, delay)
                    await asyncio.sleep(delay)
                    continue
                raise ProbeError(last_error) from exc

        raise ProbeError(last_error or f"DataNodes: impossibile risolvere {url}")

    @classmethod
    async def _resolve_filekeeper_stream(cls, session: aiohttp.ClientSession, url: str) -> str:
        """Resolves FileKeeper landing page links to direct CDN stream URLs via op=download2 POST."""
        parsed = urllib.parse.urlparse(url.strip())
        parts = [p for p in parsed.path.strip("/").split("/") if p]
        if not parts:
            raise ProbeError(f"FileKeeper: URL non valido per {url}")

        file_id = parts[0]
        post_url = urllib.parse.urlunparse((parsed.scheme, parsed.netloc, parsed.path, "", parsed.query, ""))
        form_data = {
            "op": "download2",
            "id": file_id,
            "rand": "",
            "referer": "",
            "method_free": "",
            "down_direct": "1",
        }
        headers = {
            "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
            "Referer": post_url,
            "Origin": f"{parsed.scheme}://{parsed.netloc}",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        }

        delays = [2.0, 4.0, 8.0]
        last_error: Optional[str] = None

        for attempt in range(4):
            try:
                async with session.post(post_url, data=form_data, headers=headers, allow_redirects=False) as resp:
                    if resp.status in (301, 302, 303, 307, 308):
                        location = resp.headers.get("Location")
                        if location:
                            direct_url = urllib.parse.urljoin(post_url, location)
                            logger.info("Successfully resolved FileKeeper stream: %s -> %s", url, direct_url)
                            return direct_url

                    if resp.status == 404:
                        raise ProbeError(f"FileKeeper: file non trovato (HTTP 404) per {url}")

                    if resp.status == 403 and HAVE_CURL_CFFI:
                        try:
                            cf_headers = sanitize_headers_for_impersonation(headers)
                            async with CurlAsyncSession(impersonate="chrome") as curl_session:
                                curl_resp = await curl_session.post(
                                    post_url,
                                    data=form_data,
                                    headers=cf_headers,
                                    allow_redirects=False,
                                )
                                if curl_resp.status_code in (301, 302, 303, 307, 308):
                                    cf_loc = curl_resp.headers.get("Location") or curl_resp.headers.get("location")
                                    if cf_loc:
                                        direct_url = urllib.parse.urljoin(post_url, cf_loc)
                                        logger.info("Resolved FileKeeper stream via curl_cffi: %s -> %s", url, direct_url)
                                        return direct_url
                        except Exception as cf_exc:
                            logger.debug("FileKeeper curl_cffi fallback failed for %s: %s", url, cf_exc)

                    if resp.status == 429 or resp.status >= 500:
                        last_error = f"FileKeeper rate limit/server HTTP {resp.status} per {url}"
                        if attempt < 3:
                            retry_after = cls._parse_retry_after(resp.headers.get("Retry-After")) if resp.status == 429 else None
                            delay = retry_after if retry_after is not None else (delays[attempt] + random.uniform(0.1, 1.0))
                            logger.warning(
                                "FileKeeper HTTP %d on %s. Retrying in %.2fs (attempt %d/4)...",
                                resp.status,
                                post_url,
                                delay,
                                attempt + 1,
                            )
                            await asyncio.sleep(delay)
                            continue
                        raise ProbeError(last_error)

                    raise ProbeError(f"FileKeeper: impossibile risolvere il link diretto (HTTP {resp.status}) per {url}")

            except ProbeError:
                raise
            except (
                aiohttp.ClientConnectorError,
                aiohttp.ClientConnectionError,
                aiohttp.ClientPayloadError,
                aiohttp.ServerTimeoutError,
                asyncio.TimeoutError,
                ConnectionError,
                OSError,
            ) as exc:
                last_error = f"FileKeeper: errore di rete risolvendo {url}: {exc}"
                if attempt < 3:
                    delay = delays[attempt] + random.uniform(0.1, 1.0)
                    logger.warning("FileKeeper network error on %s (%s). Retrying in %.2fs...", post_url, exc, delay)
                    await asyncio.sleep(delay)
                    continue
                raise ProbeError(last_error) from exc

        raise ProbeError(last_error or f"FileKeeper: impossibile risolvere {url}")

    @classmethod
    async def _resolve_fuckingfast_stream(cls, session: aiohttp.ClientSession, url: str) -> Optional[str]:
        """Resolves fuckingfast.co intermediate link to direct CDN download stream."""
        try:
            parsed = urllib.parse.urlparse(url)
            parts = [p for p in parsed.path.strip("/").split("/") if p]
            if not parts:
                return None
            file_id = parts[-1]
            if file_id == "go" and len(parts) > 1:
                file_id = parts[-2]
            if not file_id:
                return None

            post_url = f"https://fuckingfast.co/f/{file_id}/go"
            headers = {
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36",
                "HX-Request": "true",
                "HX-Trigger": "link-button",
                "HX-Target": "link-button",
                "HX-Current-URL": url,
                "Referer": f"https://fuckingfast.co/{file_id}",
            }
            async with session.post(post_url, headers=headers, allow_redirects=False) as resp:
                hx_redirect = resp.headers.get("HX-Redirect") or resp.headers.get("Hx-Redirect")
                if hx_redirect:
                    logger.info("Successfully resolved fuckingfast.co stream: %s -> %s", url, hx_redirect)
                    return hx_redirect
        except Exception as exc:
            logger.debug("Failed to resolve fuckingfast.co direct stream: %s", exc)
        return None

    @staticmethod
    def _extract_filename_from_url(url: str) -> str:
        """Derives a filename from the URL, inspecting fragment, query params, and path."""
        try:
            parsed = urllib.parse.urlparse(url)
            # 1. Fragment (used by file indexers / pastes e.g. fuckingfast.co/<id>#<filename>)
            if parsed.fragment:
                frag = parsed.fragment.split("&")[0]
                frag = urllib.parse.unquote(frag)
                if "." in frag and len(frag) > 3:
                    cand = os.path.basename(frag.replace("\\", "/"))
                    if cand and "." in cand:
                        return cand

            # 2. Query parameter
            if parsed.query:
                qs = urllib.parse.parse_qs(parsed.query)
                for key in ("filename", "file", "name", "fn", "download"):
                    if key in qs and qs[key]:
                        q_cand = urllib.parse.unquote(qs[key][0])
                        if "." in q_cand:
                            return os.path.basename(q_cand.replace("\\", "/"))

            # 3. Path basename
            path = parsed.path
            name = os.path.basename(path)
            if name and name != "/":
                clean_name = re.split(r"[?#]", name)[0]
                clean_name = urllib.parse.unquote(clean_name)
                if clean_name and clean_name != "/":
                    return clean_name
        except Exception:
            pass

        return "downloaded_file"
