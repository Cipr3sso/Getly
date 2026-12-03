"""
On-demand FFmpeg binary manager for Getly.
Uses a system-installed ffmpeg if present, otherwise downloads and extracts
only ffmpeg.exe from a lightweight essentials archive into %LOCALAPPDATA%/Getly/tools/ffmpeg.exe
on first HLS/DASH remux or audio extraction.
"""

from __future__ import annotations

import logging
import os
from pathlib import Path
import shutil
import sys
import tempfile
import threading
import urllib.request
import zipfile

logger = logging.getLogger("Getly.FFmpegManager")

_DOWNLOAD_LOCK = threading.Lock()

DEFAULT_FFMPEG_URLS = [
    "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip",
    "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-lgpl.zip",
]


def get_managed_ffmpeg_path() -> Path:
    """Returns the canonical managed path for Getly's on-demand ffmpeg.exe."""
    local_app_data = os.environ.get("LOCALAPPDATA", "").strip()
    if local_app_data:
        base_dir = Path(local_app_data) / "Getly" / "tools"
    else:
        base_dir = Path.home() / ".getly" / "tools"
    return base_dir / "ffmpeg.exe"


def find_existing_ffmpeg() -> str | None:
    """Locates an existing ffmpeg executable on PATH, Getly tools dir, or standard install paths."""
    managed = get_managed_ffmpeg_path()
    if managed.is_file() and managed.stat().st_size > 0:
        return str(managed)

    which_bin = shutil.which("ffmpeg") or shutil.which("ffmpeg.exe")
    if which_bin and Path(which_bin).is_file():
        return which_bin

    exe_dir = Path(sys.executable).resolve().parent
    candidates = [
        exe_dir / "ffmpeg.exe",
        exe_dir / "GetlyEngine" / "ffmpeg.exe",
        exe_dir.parent / "ffmpeg.exe",
        Path(os.environ.get("LOCALAPPDATA", "")) / "Microsoft" / "WinGet" / "Links" / "ffmpeg.exe",
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "ffmpeg" / "bin" / "ffmpeg.exe",
    ]
    for cand in candidates:
        try:
            if cand.is_file() and cand.stat().st_size > 0:
                return str(cand)
        except OSError:
            continue

    return None


def _extract_ffmpeg_from_zip(zip_path: Path, dest_exe: Path) -> bool:
    """Extracts only the ffmpeg.exe binary from an essentials archive atomically."""
    dest_exe.parent.mkdir(parents=True, exist_ok=True)
    tmp_exe = dest_exe.with_suffix(".exe.tmp")
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            target_member = None
            for info in zf.infolist():
                if info.is_dir():
                    continue
                normalized = info.filename.replace("\\", "/").lower()
                if normalized.endswith("/bin/ffmpeg.exe") or normalized == "ffmpeg.exe":
                    target_member = info
                    break

            if target_member is None:
                logger.warning("Archive %s does not contain bin/ffmpeg.exe", zip_path)
                return False

            with zf.open(target_member, "r") as src, open(tmp_exe, "wb") as dst:
                shutil.copyfileobj(src, dst, length=1024 * 1024)

        os.replace(tmp_exe, dest_exe)
        return dest_exe.is_file() and dest_exe.stat().st_size > 0
    except Exception as exc:
        logger.warning("Failed extracting ffmpeg.exe from %s: %s", zip_path, exc)
        try:
            if tmp_exe.exists():
                tmp_exe.unlink()
        except OSError:
            pass
        return False


def ensure_ffmpeg(urls: list[str] | None = None, timeout: float = 180.0) -> str | None:
    """
    Ensures ffmpeg.exe is available locally, downloading a lightweight build on demand
    into %LOCALAPPDATA%\\Getly\\tools\\ffmpeg.exe if no installation exists yet.
    """
    existing = find_existing_ffmpeg()
    if existing:
        return existing

    with _DOWNLOAD_LOCK:
        existing = find_existing_ffmpeg()
        if existing:
            return existing

        dest_exe = get_managed_ffmpeg_path()
        dest_exe.parent.mkdir(parents=True, exist_ok=True)
        download_urls = urls if urls else DEFAULT_FFMPEG_URLS

        for url in download_urls:
            tmp_zip: Path | None = None
            try:
                logger.info("Downloading lightweight FFmpeg on-demand from %s ...", url)
                fd, tmp_name = tempfile.mkstemp(prefix="getly_ffmpeg_", suffix=".zip", dir=str(dest_exe.parent))
                os.close(fd)
                tmp_zip = Path(tmp_name)

                req = urllib.request.Request(
                    url,
                    headers={"User-Agent": "Getly-Download-Manager/1.0 (+https://github.com/Cipr3sso/Getly)"},
                )
                with urllib.request.urlopen(req, timeout=timeout) as resp, open(tmp_zip, "wb") as out:
                    shutil.copyfileobj(resp, out, length=1024 * 1024)

                if _extract_ffmpeg_from_zip(tmp_zip, dest_exe):
                    logger.info("Managed FFmpeg ready at %s (%d bytes)", dest_exe, dest_exe.stat().st_size)
                    return str(dest_exe)
            except Exception as exc:
                logger.warning("On-demand FFmpeg download failed from %s: %s", url, exc)
            finally:
                if tmp_zip is not None:
                    try:
                        if tmp_zip.exists():
                            tmp_zip.unlink()
                    except OSError:
                        pass

    return None
