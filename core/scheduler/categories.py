"""
Automatic File Classification and Category Routing for Getly.
Categorizes files by extension and MIME type into dedicated subdirectories.
"""

from pathlib import Path
import posixpath
import re
from typing import Dict, List, Optional, Set
import urllib.parse


CATEGORY_COMPRESSED = "Compressi"
CATEGORY_PROGRAMS = "Programmi"
CATEGORY_VIDEO = "Video"
CATEGORY_AUDIO = "Audio"
CATEGORY_DOCUMENTS = "Documenti"
CATEGORY_IMAGES_ISO = "Immagini_ISO"
CATEGORY_TORRENTS = "Torrents"
CATEGORY_OTHER = "Altro"

ALL_CATEGORIES: List[str] = [
    CATEGORY_COMPRESSED,
    CATEGORY_PROGRAMS,
    CATEGORY_VIDEO,
    CATEGORY_AUDIO,
    CATEGORY_DOCUMENTS,
    CATEGORY_IMAGES_ISO,
    CATEGORY_TORRENTS,
    CATEGORY_OTHER,
]

CATEGORY_ALIASES: Dict[str, str] = {
    "archivi": CATEGORY_COMPRESSED,
    "archivio": CATEGORY_COMPRESSED,
    "archive": CATEGORY_COMPRESSED,
    "archives": CATEGORY_COMPRESSED,
    "compressi": CATEGORY_COMPRESSED,
    "compressed": CATEGORY_COMPRESSED,
    "programmi": CATEGORY_PROGRAMS,
    "programs": CATEGORY_PROGRAMS,
    "software": CATEGORY_PROGRAMS,
    "video": CATEGORY_VIDEO,
    "videos": CATEGORY_VIDEO,
    "audio": CATEGORY_AUDIO,
    "music": CATEGORY_AUDIO,
    "documenti": CATEGORY_DOCUMENTS,
    "documents": CATEGORY_DOCUMENTS,
    "immagini": CATEGORY_IMAGES_ISO,
    "immagini_iso": CATEGORY_IMAGES_ISO,
    "iso": CATEGORY_IMAGES_ISO,
    "images": CATEGORY_IMAGES_ISO,
    "torrents": CATEGORY_TORRENTS,
    "torrent": CATEGORY_TORRENTS,
}

# Mapping extension (lowercase with leading dot) -> category
EXTENSION_MAP: Dict[str, str] = {
    # Compressi
    ".zip": CATEGORY_COMPRESSED,
    ".rar": CATEGORY_COMPRESSED,
    ".7z": CATEGORY_COMPRESSED,
    ".tar": CATEGORY_COMPRESSED,
    ".gz": CATEGORY_COMPRESSED,
    ".tgz": CATEGORY_COMPRESSED,
    ".bz2": CATEGORY_COMPRESSED,
    ".xz": CATEGORY_COMPRESSED,
    # Programmi
    ".exe": CATEGORY_PROGRAMS,
    ".msi": CATEGORY_PROGRAMS,
    ".bat": CATEGORY_PROGRAMS,
    ".ipa": CATEGORY_PROGRAMS,
    ".apk": CATEGORY_PROGRAMS,
    ".dmg": CATEGORY_PROGRAMS,
    ".deb": CATEGORY_PROGRAMS,
    ".appimage": CATEGORY_PROGRAMS,
    # Video
    ".mp4": CATEGORY_VIDEO,
    ".mkv": CATEGORY_VIDEO,
    ".avi": CATEGORY_VIDEO,
    ".mov": CATEGORY_VIDEO,
    ".webm": CATEGORY_VIDEO,
    ".flv": CATEGORY_VIDEO,
    ".ts": CATEGORY_VIDEO,
    # Audio
    ".mp3": CATEGORY_AUDIO,
    ".flac": CATEGORY_AUDIO,
    ".wav": CATEGORY_AUDIO,
    ".aac": CATEGORY_AUDIO,
    ".ogg": CATEGORY_AUDIO,
    ".m4a": CATEGORY_AUDIO,
    # Documenti & 3D
    ".pdf": CATEGORY_DOCUMENTS,
    ".doc": CATEGORY_DOCUMENTS,
    ".docx": CATEGORY_DOCUMENTS,
    ".ppt": CATEGORY_DOCUMENTS,
    ".pptx": CATEGORY_DOCUMENTS,
    ".xls": CATEGORY_DOCUMENTS,
    ".xlsx": CATEGORY_DOCUMENTS,
    ".txt": CATEGORY_DOCUMENTS,
    ".csv": CATEGORY_DOCUMENTS,
    ".stl": CATEGORY_DOCUMENTS,
    ".obj": CATEGORY_DOCUMENTS,
    ".step": CATEGORY_DOCUMENTS,
    # Immagini & ISO
    ".iso": CATEGORY_IMAGES_ISO,
    ".img": CATEGORY_IMAGES_ISO,
    ".bin": CATEGORY_IMAGES_ISO,
    ".jpg": CATEGORY_IMAGES_ISO,
    ".jpeg": CATEGORY_IMAGES_ISO,
    ".png": CATEGORY_IMAGES_ISO,
    ".webp": CATEGORY_IMAGES_ISO,
    ".avif": CATEGORY_IMAGES_ISO,
    # Torrents
    # Compound archives
    ".tbz": CATEGORY_COMPRESSED,
    ".tbz2": CATEGORY_COMPRESSED,
    ".txz": CATEGORY_COMPRESSED,
    ".tlz": CATEGORY_COMPRESSED,
    ".tzst": CATEGORY_COMPRESSED,
    ".tlz4": CATEGORY_COMPRESSED,
    ".zst": CATEGORY_COMPRESSED,
    ".zstd": CATEGORY_COMPRESSED,
    ".lz4": CATEGORY_COMPRESSED,
    ".lzma": CATEGORY_COMPRESSED,
    # Additional installers / runtimes
    ".jar": CATEGORY_PROGRAMS,
    ".msix": CATEGORY_PROGRAMS,
    ".msixbundle": CATEGORY_PROGRAMS,
    ".appx": CATEGORY_PROGRAMS,
    ".appxbundle": CATEGORY_PROGRAMS,
    ".vbs": CATEGORY_PROGRAMS,
    ".ps1": CATEGORY_PROGRAMS,
    ".cmd": CATEGORY_PROGRAMS,
    # Code, markup & office/ebook docs
    ".html": CATEGORY_DOCUMENTS,
    ".htm": CATEGORY_DOCUMENTS,
    ".xhtml": CATEGORY_DOCUMENTS,
    ".c": CATEGORY_DOCUMENTS,
    ".h": CATEGORY_DOCUMENTS,
    ".cpp": CATEGORY_DOCUMENTS,
    ".hpp": CATEGORY_DOCUMENTS,
    ".cc": CATEGORY_DOCUMENTS,
    ".cs": CATEGORY_DOCUMENTS,
    ".py": CATEGORY_DOCUMENTS,
    ".js": CATEGORY_DOCUMENTS,
    ".mjs": CATEGORY_DOCUMENTS,
    ".jsx": CATEGORY_DOCUMENTS,
    ".tsx": CATEGORY_DOCUMENTS,
    ".css": CATEGORY_DOCUMENTS,
    ".scss": CATEGORY_DOCUMENTS,
    ".json": CATEGORY_DOCUMENTS,
    ".jsonl": CATEGORY_DOCUMENTS,
    ".xml": CATEGORY_DOCUMENTS,
    ".yaml": CATEGORY_DOCUMENTS,
    ".yml": CATEGORY_DOCUMENTS,
    ".toml": CATEGORY_DOCUMENTS,
    ".ini": CATEGORY_DOCUMENTS,
    ".cfg": CATEGORY_DOCUMENTS,
    ".conf": CATEGORY_DOCUMENTS,
    ".log": CATEGORY_DOCUMENTS,
    ".sql": CATEGORY_DOCUMENTS,
    ".sh": CATEGORY_DOCUMENTS,
    ".tex": CATEGORY_DOCUMENTS,
    ".epub": CATEGORY_DOCUMENTS,
    ".mobi": CATEGORY_DOCUMENTS,
    ".odt": CATEGORY_DOCUMENTS,
    ".ods": CATEGORY_DOCUMENTS,
    ".odp": CATEGORY_DOCUMENTS,
    ".tsv": CATEGORY_DOCUMENTS,
    # Additional images
    ".tif": CATEGORY_IMAGES_ISO,
    ".tiff": CATEGORY_IMAGES_ISO,
    ".heic": CATEGORY_IMAGES_ISO,
    ".heif": CATEGORY_IMAGES_ISO,
    ".raw": CATEGORY_IMAGES_ISO,
    ".cr2": CATEGORY_IMAGES_ISO,
    ".nef": CATEGORY_IMAGES_ISO,
    ".dng": CATEGORY_IMAGES_ISO,
    ".torrent": CATEGORY_TORRENTS,
}

# MIME type mapping
MIME_MAP: Dict[str, str] = {
    "application/x-bittorrent": CATEGORY_TORRENTS,
    "application/x-torrent": CATEGORY_TORRENTS,
    "application/zip": CATEGORY_COMPRESSED,
    "application/x-zip-compressed": CATEGORY_COMPRESSED,
    "application/x-rar-compressed": CATEGORY_COMPRESSED,
    "application/x-7z-compressed": CATEGORY_COMPRESSED,
    "application/x-tar": CATEGORY_COMPRESSED,
    "application/gzip": CATEGORY_COMPRESSED,
    "application/x-bzip2": CATEGORY_COMPRESSED,
    "application/x-xz": CATEGORY_COMPRESSED,
    "application/x-msdownload": CATEGORY_PROGRAMS,
    "application/x-msdos-program": CATEGORY_PROGRAMS,
    "application/vnd.microsoft.portable-executable": CATEGORY_PROGRAMS,
    "application/vnd.android.package-archive": CATEGORY_PROGRAMS,
    "application/x-apple-diskimage": CATEGORY_PROGRAMS,
    "application/x-debian-package": CATEGORY_PROGRAMS,
    "application/pdf": CATEGORY_DOCUMENTS,
    "application/msword": CATEGORY_DOCUMENTS,
    "text/plain": CATEGORY_DOCUMENTS,
    "text/csv": CATEGORY_DOCUMENTS,
    "application/vnd.ms-excel": CATEGORY_DOCUMENTS,
    "application/x-iso9660-image": CATEGORY_IMAGES_ISO,
}

CATEGORY_COLORS: Dict[str, Dict[str, str]] = {
    CATEGORY_COMPRESSED: {"color": "#C084FC", "bg": "rgba(192, 132, 252, 0.15)", "border": "rgba(192, 132, 252, 0.35)"},
    CATEGORY_PROGRAMS: {"color": "#F43F5E", "bg": "rgba(244, 63, 94, 0.15)", "border": "rgba(244, 63, 94, 0.35)"},
    CATEGORY_VIDEO: {"color": "#38BDF8", "bg": "rgba(56, 189, 248, 0.15)", "border": "rgba(56, 189, 248, 0.35)"},
    CATEGORY_AUDIO: {"color": "#FBBF24", "bg": "rgba(251, 191, 36, 0.15)", "border": "rgba(251, 191, 36, 0.35)"},
    CATEGORY_DOCUMENTS: {"color": "#34D399", "bg": "rgba(52, 211, 153, 0.15)", "border": "rgba(52, 211, 153, 0.35)"},
    CATEGORY_IMAGES_ISO: {"color": "#EC4899", "bg": "rgba(236, 72, 153, 0.15)", "border": "rgba(236, 72, 153, 0.35)"},
    CATEGORY_TORRENTS: {"color": "#A855F7", "bg": "rgba(168, 85, 247, 0.15)", "border": "rgba(168, 85, 247, 0.35)"},
    CATEGORY_OTHER: {"color": "#948FA8", "bg": "rgba(148, 143, 168, 0.15)", "border": "rgba(148, 143, 168, 0.30)"},
}


def _extract_filename_from_disposition(raw_disp: str) -> str:
    """Extracts a filename from a Content-Disposition header or query parameter."""
    try:
        disp = urllib.parse.unquote(raw_disp)
        for part in disp.split(";"):
            p = part.strip()
            p_low = p.lower()
            if p_low.startswith("filename*="):
                val = p.split("=", 1)[1].strip().strip("\"'")
                if "''" in val:
                    val = val.split("''", 1)[1]
                return posixpath.basename(urllib.parse.unquote(val))
            if p_low.startswith("filename="):
                val = p.split("=", 1)[1].strip().strip("\"'")
                return posixpath.basename(urllib.parse.unquote(val))
    except Exception:
        pass
    return ""


def _extract_filename_from_url(url: str) -> str:
    """Extracts the candidate filename from path, signed-URL query params, or fragment."""
    try:
        parsed = urllib.parse.urlparse(url)
        query = urllib.parse.parse_qs(parsed.query)

        # Signed URLs (S3, R2, B2, Azure, GitHub) often carry filename inside disposition params
        for key, vals in query.items():
            if key.lower() in ("rscd", "response-content-disposition") and vals:
                for raw_disp in vals:
                    candidate = _extract_filename_from_disposition(raw_disp)
                    if "." in candidate:
                        return candidate

        # Common direct filename query parameters
        for key in ("filename", "file", "name", "fn", "download", "attname"):
            if key in query and query[key]:
                candidate = posixpath.basename(urllib.parse.unquote(query[key][0]))
                if "." in candidate:
                    return candidate

        # Fallback to posix path basename
        path_name = posixpath.basename(urllib.parse.unquote(parsed.path))
        if path_name and "." in path_name:
            return path_name

        # Check URL fragment (e.g. #archive.zip) when path lacked an extension
        if parsed.fragment:
            frag_name = posixpath.basename(urllib.parse.unquote(parsed.fragment.split("?")[0]))
            if frag_name and "." in frag_name:
                frag_ext = posixpath.splitext(frag_name)[1].lower()
                if frag_ext in EXTENSION_MAP or frag_name.lower().endswith(
                    (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4", ".tar.lzma")
                ):
                    return frag_name

        if path_name:
            return path_name
    except Exception:
        pass
    return url


def detect_category(filename_or_url: str, mime_type: Optional[str] = None) -> str:
    """
    Intelligently detects file category from filename, URL, or MIME type.
    """
    clean_target = filename_or_url.strip() if filename_or_url else ""

    # 0. Check magnet link or torrent extension early
    if clean_target.startswith("magnet:") or clean_target.lower().endswith(".torrent"):
        return CATEGORY_TORRENTS

    # 1. Extract candidate filename early so container formats (.jar, .msix, .xlsx)
    # are not misclassified by a generic application/zip MIME header.
    candidate = clean_target
    if clean_target.startswith("http://") or clean_target.startswith("https://"):
        candidate = _extract_filename_from_url(clean_target)
    candidate_lower = candidate.lower()

    # Check compound archive extensions explicitly (e.g. .tar.gz, .tar.bz2, .tar.zst)
    if candidate_lower.endswith(
        (".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4", ".tar.lzma")
    ):
        return CATEGORY_COMPRESSED

    ext_category: Optional[str] = None
    ext = Path(candidate_lower).suffix
    if ext in EXTENSION_MAP:
        ext_category = EXTENSION_MAP[ext]
    else:
        # Regex search for known extension in candidate string (e.g., file.zip?version=1)
        for known_ext, cat in EXTENSION_MAP.items():
            escaped_ext = re.escape(known_ext)
            if re.search(rf"{escaped_ext}(?:[?&#/]|$)", candidate_lower):
                ext_category = cat
                break

    # 2. Check MIME type when provided
    if mime_type:
        clean_mime = mime_type.split(";")[0].strip().lower()
        # Let explicit non-archive extensions (.jar, .msix, .xlsx, etc.) beat generic zip/octet-stream headers
        if ext_category and clean_mime in (
            "application/octet-stream",
            "application/zip",
            "application/x-zip-compressed",
            "text/plain",
        ):
            return ext_category
        if clean_mime in MIME_MAP:
            return MIME_MAP[clean_mime]
        if clean_mime.startswith("video/"):
            return CATEGORY_VIDEO
        if clean_mime.startswith("audio/"):
            return CATEGORY_AUDIO
        if clean_mime.startswith("image/"):
            return CATEGORY_IMAGES_ISO
        if "wordprocessingml" in clean_mime or "spreadsheetml" in clean_mime or "presentationml" in clean_mime:
            return CATEGORY_DOCUMENTS
        if any(
            m in clean_mime
            for m in (
                "java-archive",
                "x-msdownload",
                "x-msi",
                "x-ms-installer",
                "portable-executable",
                "x-executable",
                "vnd.microsoft.appx",
                "msix",
            )
        ):
            return CATEGORY_PROGRAMS
        if any(
            m in clean_mime
            for m in (
                "x-zstd",
                "application/zstd",
                "x-lz4",
                "x-tar",
                "x-gzip",
                "application/gzip",
                "x-bzip2",
                "x-xz",
                "x-7z-compressed",
                "vnd.rar",
                "x-rar-compressed",
                "application/zip",
                "x-zip-compressed",
            )
        ):
            return CATEGORY_COMPRESSED
        if clean_mime in (
            "text/html",
            "application/xhtml+xml",
            "application/json",
            "application/xml",
            "text/xml",
            "text/csv",
            "text/markdown",
            "text/x-c",
            "text/x-c++",
            "text/x-python",
            "application/javascript",
            "text/javascript",
        ):
            return CATEGORY_DOCUMENTS

    if ext_category:
        return ext_category

    return CATEGORY_OTHER


def get_category_subfolder(base_dir: Path, category: str) -> Path:
    """
    Returns the dedicated subfolder inside base_dir for the given category.
    Example: base_dir / 'Video'
    """
    cat_clean = (category or "").strip().lower()
    resolved = CATEGORY_ALIASES.get(cat_clean, category)
    sub_name = resolved if resolved in ALL_CATEGORIES else CATEGORY_OTHER
    folder = Path(base_dir) / sub_name
    return folder
