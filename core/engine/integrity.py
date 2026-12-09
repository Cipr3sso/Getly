from __future__ import annotations

import base64
from dataclasses import dataclass
import hashlib
import logging
from pathlib import Path
import struct
from typing import Optional
import zipfile
import zlib

logger = logging.getLogger(__name__)

RAR5_MAGIC = b"Rar!\x1a\x07\x01\x00"
RAR4_MAGIC = b"Rar!\x1a\x07\x00"
SEVENZ_MAGIC = b"7z\xbc\xaf\x27\x1c"

BINARY_NO_HTML_EXTENSIONS = {
    ".rar", ".zip", ".7z", ".gz", ".tgz", ".xz", ".bz2", ".tar",
    ".exe", ".msi", ".dll", ".iso",
    ".mp4", ".mkv", ".webm", ".m4a", ".mp3", ".flac",
    ".pdf", ".apk", ".ipa", ".dmg",
}

ARCHIVE_ZERO_SCAN_EXTENSIONS = {".rar", ".zip", ".7z", ".gz", ".tgz", ".xz", ".bz2"}

HTML_PREFIXES = (
    b"<!doctype html",
    b"<html",
    b"<head",
    b"<body",
    b"<script",
)


@dataclass
class IntegrityResult:
    ok: bool
    status: str  # "ok" | "failed" | "skipped"
    message: str
    actual_size: int = 0
    expected_size: int = 0
    sha256: Optional[str] = None


def _read_vint(buf: bytes, pos: int) -> tuple[int, int, int]:
    """Reads a RAR5 variable-length integer starting at `pos`.

    Returns (value, new_pos, byte_count).
    """
    value = 0
    shift = 0
    start = pos
    length = len(buf)
    while pos < length and (pos - start) < 10:
        b = buf[pos]
        pos += 1
        value |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return value, pos, pos - start
        shift += 7
    raise ValueError("Truncated or oversized RAR5 vint")


def _verify_rar5(f, actual_size: int) -> tuple[bool, str]:
    offset = len(RAR5_MAGIC)
    blocks_parsed = 0
    while offset < actual_size:
        if offset + 7 > actual_size:
            return False, "Header RAR5 troncato"
        f.seek(offset)
        lead = f.read(16)
        if len(lead) < 6:
            return False, "Header RAR5 troncato"
        head_crc = struct.unpack_from("<I", lead, 0)[0]
        try:
            head_size, vint_end, vint_len = _read_vint(lead, 4)
        except ValueError:
            return False, "Dimensione header RAR5 non valida"

        if head_size <= 0 or head_size > 16 * 1024 * 1024:
            return False, "Dimensione header RAR5 anomala"

        hdr_start = offset + vint_end
        if hdr_start + head_size > actual_size:
            return False, "Blocco RAR5 incompleto o troncato"

        raw_vint_size = lead[4:vint_end]
        f.seek(hdr_start)
        hdr_bytes = f.read(head_size)
        if len(hdr_bytes) != head_size:
            return False, "Impossibile leggere header RAR5 completo"

        calc_crc = zlib.crc32(raw_vint_size + hdr_bytes) & 0xFFFFFFFF
        if calc_crc != head_crc:
            return False, f"Checksum header RAR5 corrotto (blocco {blocks_parsed + 1})"

        pos = 0
        try:
            head_type, pos, _ = _read_vint(hdr_bytes, pos)
            head_flags, pos, _ = _read_vint(hdr_bytes, pos)
            if head_flags & 0x0001:
                _extra_size, pos, _ = _read_vint(hdr_bytes, pos)
            data_size = 0
            if head_flags & 0x0002:
                data_size, pos, _ = _read_vint(hdr_bytes, pos)
        except ValueError:
            return False, "Campi header RAR5 malformati"

        next_off = hdr_start + head_size + data_size
        if next_off > actual_size:
            return False, "Dati archivio RAR5 troncati rispetto alla dimensione dichiarata"

        blocks_parsed += 1
        offset = next_off
        if head_type == 5:  # End of archive block
            break

    if blocks_parsed == 0:
        return False, "Nessun blocco valido trovato nell'archivio RAR5"
    return True, "Archivio RAR5 valido"


def _verify_rar4(f, actual_size: int) -> tuple[bool, str]:
    offset = len(RAR4_MAGIC)
    blocks_parsed = 0
    while offset < actual_size:
        if offset + 7 > actual_size:
            return False, "Header RAR4 troncato"
        f.seek(offset)
        base_hdr = f.read(7)
        if len(base_hdr) < 7:
            return False, "Header RAR4 troncato"
        head_crc, head_type, head_flags, head_size = struct.unpack("<HBHH", base_hdr)
        if head_size < 7 or offset + head_size > actual_size:
            return False, "Blocco RAR4 incompleto o troncato"

        f.seek(offset)
        hdr_bytes = f.read(head_size)
        if len(hdr_bytes) != head_size:
            return False, "Impossibile leggere blocco RAR4 completo"

        if head_type != 0x72:
            calc_crc = zlib.crc32(hdr_bytes[2:]) & 0xFFFF
            if calc_crc != head_crc:
                return False, f"Checksum header RAR4 corrotto (blocco {blocks_parsed + 1})"

        add_size = 0
        if (head_flags & 0x8000) or head_type == 0x74:
            if len(hdr_bytes) < 11:
                return False, "Header esteso RAR4 incompleto"
            add_size = struct.unpack_from("<I", hdr_bytes, 7)[0]
            if head_type == 0x74 and (head_flags & 0x0100) and len(hdr_bytes) >= 36:
                high_pack = struct.unpack_from("<I", hdr_bytes, 32)[0]
                add_size |= high_pack << 32

        next_off = offset + head_size + add_size
        if next_off > actual_size:
            return False, "Dati archivio RAR4 troncati rispetto alla dimensione dichiarata"

        blocks_parsed += 1
        offset = next_off
        if head_type == 0x7B:  # End of archive block
            break

    if blocks_parsed == 0:
        return False, "Nessun blocco valido trovato nell'archivio RAR4"
    return True, "Archivio RAR4 valido"


def _verify_rar(filepath: Path, actual_size: int) -> tuple[bool, str]:
    with open(filepath, "rb") as f:
        head = f.read(8)
        if head.startswith(RAR5_MAGIC):
            return _verify_rar5(f, actual_size)
        if head.startswith(RAR4_MAGIC):
            return _verify_rar4(f, actual_size)
        return False, "Firma RAR non valida (header assente o corrotto)"


def _verify_zip(filepath: Path, actual_size: int) -> tuple[bool, str]:
    with open(filepath, "rb") as f:
        head = f.read(4)
    if head not in (b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08"):
        return False, "Firma ZIP non valida"
    try:
        with zipfile.ZipFile(filepath, "r") as zf:
            infos = zf.infolist()
            if actual_size <= 150 * 1024 * 1024 and infos:
                bad = zf.testzip()
                if bad is not None:
                    return False, f"CRC ZIP non valido per '{bad}'"
        return True, "Archivio ZIP valido"
    except zipfile.BadZipFile as exc:
        return False, f"Archivio ZIP corrotto: {exc}"
    except Exception as exc:
        return False, f"Errore verifica ZIP: {exc}"


def _verify_7z(filepath: Path, actual_size: int) -> tuple[bool, str]:
    with open(filepath, "rb") as f:
        hdr = f.read(32)
        if len(hdr) < 32 or not hdr.startswith(SEVENZ_MAGIC):
            return False, "Firma 7z non valida o header incompleto"
        start_crc, next_off, next_size, next_crc = struct.unpack("<IQQI", hdr[8:32])
        calc_start_crc = zlib.crc32(hdr[12:32]) & 0xFFFFFFFF
        if calc_start_crc != start_crc:
            return False, "StartHeader 7z corrotto (CRC non valido)"
        end_pos = 32 + next_off + next_size
        if end_pos > actual_size:
            return False, "Archivio 7z troncato (mancano byte finali)"
        if next_size > 0 and next_size <= 32 * 1024 * 1024:
            f.seek(32 + next_off)
            next_hdr = f.read(next_size)
            if len(next_hdr) != next_size:
                return False, "Impossibile leggere header finale 7z"
            if (zlib.crc32(next_hdr) & 0xFFFFFFFF) != next_crc:
                return False, "Checksum header 7z corrotto"
    return True, "Archivio 7z valido"


def _detect_sparse_zero_holes(filepath: Path, actual_size: int) -> bool:
    """Scans a 4 MB / adaptive dense grid of 16 KB windows for preallocation zero holes inside archives."""
    if actual_size < 512 * 1024:
        return False
    window_size = 16384
    step = min(4 * 1024 * 1024, max(65536, actual_size // 64))
    pos = max(window_size, step)
    limit = actual_size - window_size
    if pos >= limit:
        return False
    zero_block = b"\x00" * window_size
    zero_hits = 0
    with open(filepath, "rb") as f:
        while pos < limit:
            f.seek(pos)
            chunk = f.read(window_size)
            if len(chunk) == window_size and chunk == zero_block:
                zero_hits += 1
                if zero_hits >= 2:
                    return True
            pos += step
    return False


def _verify_magic_header(filepath: Path, actual_size: int) -> tuple[bool, str, bool]:
    """Validates container format signatures.

    Returns (ok, message, checked) where checked=False means unrecognized extension.
    """
    ext = filepath.suffix.lower()
    if ext == ".rar":
        ok, msg = _verify_rar(filepath, actual_size)
        return ok, msg, True
    if ext == ".zip":
        ok, msg = _verify_zip(filepath, actual_size)
        return ok, msg, True
    if ext == ".7z":
        ok, msg = _verify_7z(filepath, actual_size)
        return ok, msg, True

    with open(filepath, "rb") as f:
        head = f.read(512)

    if ext in (".gz", ".tgz"):
        if not head.startswith(b"\x1f\x8b"):
            return False, "Firma GZIP non valida", True
        return True, "Archivio GZIP valido", True

    if ext == ".pdf":
        if not head.startswith(b"%PDF-"):
            return False, "Firma PDF non valida", True
        tail_size = min(4096, actual_size)
        with open(filepath, "rb") as f:
            f.seek(actual_size - tail_size)
            tail = f.read(tail_size)
        if b"%%EOF" not in tail:
            return False, "File PDF troncato (marker %%EOF assente)", True
        return True, "Documento PDF valido", True

    if ext in (".exe", ".dll"):
        if len(head) < 64 or not head.startswith(b"MZ"):
            return False, "Intestazione PE/MZ non valida", True
        pe_off = struct.unpack_from("<I", head, 0x3C)[0]
        if pe_off + 4 > actual_size:
            return False, "Offset header PE fuori dai limiti del file", True
        with open(filepath, "rb") as f:
            f.seek(pe_off)
            if f.read(4) != b"PE\x00\x00":
                return False, "Firma PE non valida", True
        return True, "Eseguibile Windows PE valido", True

    if ext == ".msi":
        if not head.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
            return False, "Firma MSI OLE non valida", True
        return True, "Pacchetto MSI valido", True

    if ext in (".mp4", ".m4a", ".mov"):
        if b"ftyp" not in head[:32]:
            return False, "Atom 'ftyp' assente nel file MP4/M4A", True
        return True, "Contenitore MP4 valido", True

    if ext in (".mkv", ".webm"):
        if not head.startswith(b"\x1a\x45\xdf\xa3"):
            return False, "Firma EBML Matroska/WebM non valida", True
        return True, "Contenitore Matroska/WebM valido", True

    if ext == ".png":
        if not head.startswith(b"\x89PNG\r\n\x1a\n"):
            return False, "Firma PNG non valida", True
        return True, "Immagine PNG valida", True

    if ext in (".jpg", ".jpeg"):
        if not head.startswith(b"\xff\xd8\xff"):
            return False, "Firma JPEG non valida", True
        return True, "Immagine JPEG valida", True

    return True, "Controllo firma saltato per questo formato", False


def _normalize_expected_md5(expected_md5: str) -> Optional[str]:
    val = expected_md5.strip()
    if not val:
        return None
    if len(val) == 32 and all(c in "0123456789abcdefABCDEF" for c in val):
        return val.lower()
    if len(val) in (22, 24):
        try:
            raw = base64.b64decode(val, validate=True)
            if len(raw) == 16:
                return raw.hex().lower()
        except Exception:
            return None
    return None


def _compute_file_hashes(
    filepath: Path,
    need_md5: bool = False,
    need_sha256: bool = False,
) -> tuple[Optional[str], Optional[str]]:
    md5_h = hashlib.md5() if need_md5 else None
    sha_h = hashlib.sha256() if need_sha256 else None
    if md5_h is None and sha_h is None:
        return None, None
    with open(filepath, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            if md5_h is not None:
                md5_h.update(chunk)
            if sha_h is not None:
                sha_h.update(chunk)
    return (
        md5_h.hexdigest().lower() if md5_h is not None else None,
        sha_h.hexdigest().lower() if sha_h is not None else None,
    )


def verify_downloaded_file(
    filepath: Path,
    expected_size: int = 0,
    expected_md5: Optional[str] = None,
    compute_sha256: bool = False,
) -> IntegrityResult:
    """Performs post-download size, HTML-spoof, container structure, sparse-hole, and optional MD5/SHA-256 checks."""
    path = Path(filepath)
    if not path.is_file():
        return IntegrityResult(
            ok=False,
            status="failed",
            message="File non trovato su disco",
            actual_size=0,
            expected_size=expected_size,
        )

    actual_size = path.stat().st_size
    if actual_size <= 0:
        return IntegrityResult(
            ok=False,
            status="failed",
            message="File vuoto (0 byte)",
            actual_size=0,
            expected_size=expected_size,
        )

    if expected_size > 0 and actual_size != expected_size:
        return IntegrityResult(
            ok=False,
            status="failed",
            message=f"Dimensione non corrispondente (attesi {expected_size:,} B, trovati {actual_size:,} B)",
            actual_size=actual_size,
            expected_size=expected_size,
        )

    ext = path.suffix.lower()
    if ext in BINARY_NO_HTML_EXTENSIONS:
        with open(path, "rb") as f:
            prefix = f.read(512).lstrip(b"\xef\xbb\xbf \t\r\n").lower()
        if any(prefix.startswith(tag) for tag in HTML_PREFIXES):
            return IntegrityResult(
                ok=False,
                status="failed",
                message="Il file scaricato è una pagina HTML anziché un archivio o binario valido",
                actual_size=actual_size,
                expected_size=expected_size,
            )

    magic_ok, magic_msg, checked_magic = _verify_magic_header(path, actual_size)
    if not magic_ok:
        return IntegrityResult(
            ok=False,
            status="failed",
            message=magic_msg,
            actual_size=actual_size,
            expected_size=expected_size,
        )

    if ext in ARCHIVE_ZERO_SCAN_EXTENSIONS and _detect_sparse_zero_holes(path, actual_size):
        return IntegrityResult(
            ok=False,
            status="failed",
            message="Rilevati blocchi vuoti (file incompleto o corrotto)",
            actual_size=actual_size,
            expected_size=expected_size,
        )

    norm_expected_md5 = _normalize_expected_md5(expected_md5) if expected_md5 else None
    actual_md5, actual_sha256 = _compute_file_hashes(
        path,
        need_md5=norm_expected_md5 is not None,
        need_sha256=compute_sha256,
    )

    if norm_expected_md5 is not None and actual_md5 != norm_expected_md5:
        return IntegrityResult(
            ok=False,
            status="failed",
            message=f"Checksum MD5 non corrispondente (atteso {norm_expected_md5}, calcolato {actual_md5})",
            actual_size=actual_size,
            expected_size=expected_size,
            sha256=actual_sha256,
        )

    if checked_magic or norm_expected_md5 is not None or expected_size > 0:
        summary = magic_msg if checked_magic else "Dimensione e integrità verificate"
        return IntegrityResult(
            ok=True,
            status="ok",
            message=summary,
            actual_size=actual_size,
            expected_size=expected_size,
            sha256=actual_sha256,
        )

    return IntegrityResult(
        ok=True,
        status="skipped",
        message="Controllo base superato (nessuna firma strutturale specifica per il formato)",
        actual_size=actual_size,
        expected_size=expected_size,
        sha256=actual_sha256,
    )
