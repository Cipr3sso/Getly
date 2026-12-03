import io
from pathlib import Path
import zipfile

from core.engine import ffmpeg_manager


def _build_mock_ffmpeg_zip(zip_path: Path) -> None:
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("ffmpeg-7.1-essentials/README.txt", "mock readme")
        zf.writestr("ffmpeg-7.1-essentials/bin/ffmpeg.exe", b"MZ-MOCK-FFMPEG-BINARY")
        zf.writestr("ffmpeg-7.1-essentials/bin/ffplay.exe", b"MZ-MOCK-FFPLAY-BINARY")
        zf.writestr("ffmpeg-7.1-essentials/bin/ffprobe.exe", b"MZ-MOCK-FFPROBE-BINARY")


def test_find_existing_ffmpeg_prefers_managed_path(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path))
    managed = ffmpeg_manager.get_managed_ffmpeg_path()
    managed.parent.mkdir(parents=True, exist_ok=True)
    managed.write_bytes(b"MZ-LOCAL-MANAGED")

    found = ffmpeg_manager.find_existing_ffmpeg()
    assert found == str(managed)


def test_ensure_ffmpeg_downloads_and_extracts_only_ffmpeg_exe(tmp_path, monkeypatch):
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path / "appdata"))
    monkeypatch.setattr(ffmpeg_manager.shutil, "which", lambda *_args, **_kwargs: None)

    mock_zip = tmp_path / "mock-ffmpeg.zip"
    _build_mock_ffmpeg_zip(mock_zip)
    zip_bytes = mock_zip.read_bytes()

    class _MockResponse(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *_args):
            self.close()

    def _fake_urlopen(req, timeout=180.0):
        return _MockResponse(zip_bytes)

    monkeypatch.setattr(ffmpeg_manager.urllib.request, "urlopen", _fake_urlopen)

    resolved = ffmpeg_manager.ensure_ffmpeg(urls=["https://example.invalid/ffmpeg.zip"])
    expected = tmp_path / "appdata" / "Getly" / "tools" / "ffmpeg.exe"

    assert resolved == str(expected)
    assert expected.is_file()
    assert expected.read_bytes() == b"MZ-MOCK-FFMPEG-BINARY"
    assert not (expected.parent / "ffplay.exe").exists()
    assert not (expected.parent / "ffprobe.exe").exists()
    assert list(expected.parent.glob("*.zip")) == []
