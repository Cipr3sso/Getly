"""
Build and Packaging System for Getly.
Generates a lean, clean Windows distribution:
1. HD Brand Icons & Splash (assets/app_icon.ico, assets/app_icon.png, assets/splash.png, extensions/chrome/icons/)
2. Compiled Python Headless Engine (dist/Getly/GetlyEngine/GetlyEngine.exe) without bundled 217 MB FFmpeg
3. Compiled WinUI 3 Desktop Application (dist/Getly/Getly.exe) stripped of PDBs and keeping only IT & EN locales
4. Velopack Auto-Update Release Package (dist/Releases/Getly-win-Setup.exe, .nupkg, releases.win.json)
   or legacy setup (--legacy-installer -> dist/Getly_Setup.exe)
"""

import argparse
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import time
import zipfile

from core.system.icon_generator import ensure_app_icons

PROJECT_ROOT = Path(__file__).resolve().parent
DIST_DIR = PROJECT_ROOT / "dist"
BUILD_DIR = PROJECT_ROOT / "build"
GETLY_DIST_DIR = DIST_DIR / "Getly"
RELEASES_DIR = DIST_DIR / "Releases"
GITHUB_REPO_URL = "https://github.com/Cipr3sso/Getly"


def read_project_version(default: str = "1.1.0") -> str:
    version_file = PROJECT_ROOT / "VERSION"
    if version_file.is_file():
        val = version_file.read_text(encoding="utf-8").strip()
        if val:
            return val
    return default


def _safe_rmtree(path: Path) -> bool:
    """Rimuove ricorsivamente una directory tollerando attributi read-only o lock transitori."""
    if not path.exists():
        return True

    def _on_rm_error(func, p, exc) -> None:
        try:
            os.chmod(p, stat.S_IWRITE)
        except OSError:
            pass
        func(p)

    for attempt in range(5):
        try:
            shutil.rmtree(path, onexc=_on_rm_error)
            return True
        except OSError:
            if attempt < 4:
                time.sleep(0.4)
    return not path.exists()

ENGINE_EXCLUDES = [
    "tkinter",
    "numpy",
    "scipy",
    "matplotlib",
    "PIL",
    "pytest",
    "jedi",
    "IPython",
]

SETUP_EXCLUDES = [
    "libtorrent",
    "numpy",
    "scipy",
    "matplotlib",
    "PIL",
    "cryptography",
    "aiohttp",
    "curl_cffi",
    "bs4",
    "pydantic",
    "pydantic_core",
    "yt_dlp",
    "pytest",
    "jedi",
    "IPython",
    "quickjs",
    "dukpy",
    "psutil",
]

ALLOWED_ROOT_SUBDIRS = {
    "GetlyEngine",
    "assets",
    "extensions",
    "Microsoft.UI.Xaml",
    "it-IT",
    "en-US",
    "en-us",
}


def step_1_generate_icons() -> tuple[Path, Path, Path]:
    print("=" * 70)
    print("[1/4] GENERAZIONE ICONE ALTA DEFINIZIONE & SPLASH GETLY")
    print("=" * 70)
    icons = ensure_app_icons(project_root=PROJECT_ROOT, force=True)
    ico_path = Path(icons["ico"])
    png_path = Path(icons["png"])
    splash_path = Path(icons["splash"])
    print(f"  -> Icona ICO generata: {ico_path} ({os.path.getsize(ico_path)} bytes)")
    print(f"  -> Icona PNG generata: {png_path} ({os.path.getsize(png_path)} bytes)")
    print(f"  -> Splash PNG generata: {splash_path} ({os.path.getsize(splash_path)} bytes)")
    return ico_path, png_path, splash_path


def step_2_build_engine(ico_path: Path, workpath: Path | None = None) -> Path:
    print("\n" + "=" * 70)
    print("[2/4] COMPILAZIONE MOTORE HEADLESS LEGGERO (PyInstaller --onedir)")
    print("=" * 70)

    cmd = [
        sys.executable,
        "-m",
        "PyInstaller",
        "--name=GetlyEngine",
        "--onedir",
        "--windowed",
        "--noconfirm",
    ]
    if workpath is not None:
        workpath.mkdir(parents=True, exist_ok=True)
        cmd.append(f"--workpath={workpath}")
    else:
        cmd.append("--clean")
    cmd.extend([
        f"--icon={ico_path}",
        "--add-data=core;core",
        "--add-data=config;config",
        "--hidden-import=libtorrent",
        "--hidden-import=curl_cffi",
        "--hidden-import=aiohttp",
        "--hidden-import=quickjs",
        "--hidden-import=bs4",
        "--hidden-import=cryptography",
        "--hidden-import=core.engine.ffmpeg_manager",
    ])
    for mod in ENGINE_EXCLUDES:
        cmd.append(f"--exclude-module={mod}")

    cmd.extend([
        f"--distpath={GETLY_DIST_DIR}",
        "engine_service.py",
    ])

    print("Esecuzione comando PyInstaller per GetlyEngine:\n" + " ".join(cmd) + "\n")
    res = subprocess.run(cmd, cwd=str(PROJECT_ROOT))
    if res.returncode != 0:
        raise RuntimeError(f"PyInstaller build failed with exit code {res.returncode}")

    target_exe = GETLY_DIST_DIR / "GetlyEngine" / "GetlyEngine.exe"
    if not target_exe.exists():
        raise FileNotFoundError(f"Expected compiled engine executable not found at {target_exe}")

    print(f"\n[+] Motore compilato con successo (senza ffmpeg statico): {target_exe}")
    return target_exe


def step_3_build_frontend(ico_path: Path, png_path: Path, version: str) -> Path:
    print("\n" + "=" * 70)
    print(f"[3/4] COMPILAZIONE FRONTEND WINUI 3 v{version} (.NET 8 Release x64 IT+EN)")
    print("=" * 70)

    dotnet_exe = shutil.which("dotnet") or r"C:\Users\carlo\.dotnet\dotnet.exe"
    if not os.path.exists(dotnet_exe):
        raise FileNotFoundError("dotnet CLI non trovato!")

    cmd = [
        dotnet_exe,
        "publish",
        "src/Getly.UI",
        "-c",
        "Release",
        "-r",
        "win-x64",
        "--self-contained",
        "true",
        "-p:PublishSingleFile=false",
        "-p:AssemblyName=Getly",
        "-p:DebugType=None",
        "-p:DebugSymbols=false",
        f"-p:Version={version}",
        "-o",
        str(GETLY_DIST_DIR),
    ]

    print("Esecuzione compilazione .NET WinUI 3:\n" + " ".join(cmd) + "\n")
    res = subprocess.run(cmd, cwd=str(PROJECT_ROOT))
    if res.returncode != 0:
        assets_json = PROJECT_ROOT / "src" / "Getly.UI" / "obj" / "project.assets.json"
        if assets_json.exists():
            print("  -> Primo publish fallito; riprovo con --no-restore usando project.assets.json esistente...")
            res = subprocess.run([*cmd, "--no-restore"], cwd=str(PROJECT_ROOT))
    if res.returncode != 0:
        raise RuntimeError(f".NET publish failed with exit code {res.returncode}")

    target_exe = GETLY_DIST_DIR / "Getly.exe"
    if not target_exe.exists():
        raise FileNotFoundError(f"Expected compiled WinUI 3 executable not found at {target_exe}")

    # Strip any remaining PDB debug files
    removed_pdbs = 0
    for pdb in GETLY_DIST_DIR.rglob("*.pdb"):
        try:
            pdb.unlink()
            removed_pdbs += 1
        except OSError:
            pass

    # Keep only allowed subdirectories (IT + EN satellite locales + runtime/assets)
    removed_dirs = 0
    for child in GETLY_DIST_DIR.iterdir():
        if child.is_dir() and child.name not in ALLOWED_ROOT_SUBDIRS:
            shutil.rmtree(child, ignore_errors=True)
            removed_dirs += 1

    print(f"  -> Pulizia dist\\Getly: {removed_pdbs} PDB rimossi, {removed_dirs} cartelle extra rimosse")

    # Copy assets and Chrome extension
    assets_dest = GETLY_DIST_DIR / "assets"
    assets_dest.mkdir(parents=True, exist_ok=True)
    if ico_path.exists():
        shutil.copy2(ico_path, assets_dest / "app_icon.ico")
    if png_path.exists():
        shutil.copy2(png_path, assets_dest / "app_icon.png")

    ext_dest = GETLY_DIST_DIR / "extensions" / "chrome"
    ext_src = PROJECT_ROOT / "extensions" / "chrome"
    if ext_src.exists():
        if ext_dest.exists():
            shutil.rmtree(ext_dest, ignore_errors=True)
        ext_dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(ext_src, ext_dest)

    print(f"\n[+] Frontend WinUI 3 compilato con successo: {target_exe}")
    return target_exe


def step_4_build_installer(ico_path: Path, png_path: Path, workpath: Path | None = None) -> Path:
    print("\n" + "=" * 70)
    print("[4/4] GENERAZIONE INSTALLER PROPRIETARIO GETLY (Getly_Setup.exe)")
    print("=" * 70)

    payload_zip = DIST_DIR / "payload.zip"
    if payload_zip.exists():
        payload_zip.unlink()

    print(f"Compressione LZMA del pacchetto Getly in {payload_zip}...")
    with zipfile.ZipFile(payload_zip, "w", compression=zipfile.ZIP_LZMA) as zf:
        for file in GETLY_DIST_DIR.rglob("*"):
            if file.is_file():
                zf.write(file, file.relative_to(GETLY_DIST_DIR))

    print(f"  -> Payload LZMA generato ({payload_zip.stat().st_size:,} bytes)")

    setup_output = DIST_DIR / "Getly_Setup.exe"
    if setup_output.exists():
        setup_output.unlink()

    cmd_setup = [
        sys.executable,
        "-m",
        "PyInstaller",
        "--name=Getly_Setup",
        "--onefile",
        "--windowed",
        "--noconfirm",
    ]
    if workpath is not None:
        workpath.mkdir(parents=True, exist_ok=True)
        cmd_setup.append(f"--workpath={workpath}")
    else:
        cmd_setup.append("--clean")
    cmd_setup.extend([
        f"--icon={ico_path}",
        f"--add-data={payload_zip};.",
        f"--add-data={ico_path};.",
        f"--add-data={png_path};.",
        "--uac-admin",
    ])
    for mod in SETUP_EXCLUDES:
        cmd_setup.append(f"--exclude-module={mod}")

    cmd_setup.extend([
        f"--distpath={DIST_DIR}",
        "native_installer.py",
    ])

    try:
        res = subprocess.run(cmd_setup, cwd=str(PROJECT_ROOT))
        if res.returncode != 0:
            raise RuntimeError(f"Proprietary Getly_Setup build failed with exit code {res.returncode}")
    finally:
        if payload_zip.exists():
            try:
                payload_zip.unlink()
            except OSError:
                pass

    if not setup_output.exists():
        raise FileNotFoundError(f"Setup installer not found at {setup_output}")

    print(f"\n[+] Installer proprietario Getly generato: {setup_output} ({setup_output.stat().st_size:,} bytes)")
    return setup_output


def _find_vpk_executable() -> str:
    vpk = shutil.which("vpk")
    if vpk:
        return vpk
    candidate = Path.home() / ".dotnet" / "tools" / "vpk.exe"
    if candidate.is_file():
        return str(candidate)
    raise FileNotFoundError("Velopack CLI (vpk) non trovato nel PATH o in ~/.dotnet/tools/vpk.exe!")


def step_4_build_velopack(
    version: str,
    ico_path: Path,
    splash_path: Path,
    download_previous: bool = True,
) -> Path:
    print("\n" + "=" * 70)
    print(f"[4/4] GENERAZIONE PACCHETTO VELOPACK v{version} (Setup Zero-UAC + Delta)")
    print("=" * 70)

    vpk_exe = _find_vpk_executable()
    prev_stash = DIST_DIR / "_prev_releases"
    if prev_stash.exists():
        _safe_rmtree(prev_stash)

    if download_previous and RELEASES_DIR.exists():
        prev_files = [
            p for p in RELEASES_DIR.iterdir()
            if p.is_file() and (
                (p.name.endswith(".nupkg") and f"-{version}-" not in p.name)
                or p.name in ("releases.win.json", "RELEASES", "assets.win.json")
            )
        ]
        if prev_files:
            prev_stash.mkdir(parents=True, exist_ok=True)
            for pf in prev_files:
                shutil.copy2(pf, prev_stash / pf.name)

    if RELEASES_DIR.exists() and not _safe_rmtree(RELEASES_DIR):
        raise PermissionError(f"Impossibile pulire {RELEASES_DIR}.")
    RELEASES_DIR.mkdir(parents=True, exist_ok=True)

    if download_previous:
        dl_cmd = [
            vpk_exe,
            "download",
            "github",
            "--repoUrl",
            GITHUB_REPO_URL,
            "--outputDir",
            str(RELEASES_DIR),
        ]
        print("Tentativo download release precedente per delta update:\n" + " ".join(dl_cmd))
        dl_res = subprocess.run(dl_cmd, cwd=str(PROJECT_ROOT), check=False)
        has_prev_pkg = any(RELEASES_DIR.glob("*-full.nupkg"))
        if dl_res.returncode != 0 or not has_prev_pkg:
            gh_exe = shutil.which("gh") or r"C:\Program Files\GitHub CLI\gh.exe"
            if os.path.exists(gh_exe):
                gh_dl = [
                    gh_exe,
                    "release",
                    "download",
                    "--repo",
                    "Cipr3sso/Getly",
                    "--pattern",
                    "*.nupkg",
                    "--pattern",
                    "releases.win.json",
                    "--pattern",
                    "RELEASES",
                    "--dir",
                    str(RELEASES_DIR),
                    "--clobber",
                ]
                print("  -> Fallback download release precedente via gh CLI...")
                subprocess.run(gh_dl, cwd=str(PROJECT_ROOT), check=False)
                has_prev_pkg = any(RELEASES_DIR.glob("*-full.nupkg"))

        if not has_prev_pkg and prev_stash.exists():
            print("  -> Ripristino artefatti release precedente dalla cache locale per delta diff...")
            for sf in prev_stash.iterdir():
                if sf.is_file():
                    shutil.copy2(sf, RELEASES_DIR / sf.name)
            has_prev_pkg = any(RELEASES_DIR.glob("*-full.nupkg"))

        if not has_prev_pkg:
            print("  -> Nessuna release precedente disponibile: genero pacchetto full.")

    if prev_stash.exists():
        _safe_rmtree(prev_stash)

    pack_cmd = [
        vpk_exe,
        "pack",
        "--packId",
        "Getly",
        "--packVersion",
        version,
        "--packDir",
        str(GETLY_DIST_DIR),
        "--mainExe",
        "Getly.exe",
        "--packTitle",
        "Getly",
        "--packAuthors",
        "Getly Open Source",
        "--icon",
        str(ico_path),
        "--splashImage",
        str(splash_path),
        "--delta",
        "BestSpeed",
        "--outputDir",
        str(RELEASES_DIR),
    ]
    print("\nEsecuzione vpk pack:\n" + " ".join(pack_cmd) + "\n")
    res = subprocess.run(pack_cmd, cwd=str(PROJECT_ROOT))
    if res.returncode != 0:
        raise RuntimeError(f"vpk pack failed with exit code {res.returncode}")

    setup_exe = RELEASES_DIR / "Getly-win-Setup.exe"
    full_nupkg = RELEASES_DIR / f"Getly-{version}-full.nupkg"
    delta_nupkg = RELEASES_DIR / f"Getly-{version}-delta.nupkg"
    feed_json = RELEASES_DIR / "releases.win.json"
    for required in (setup_exe, full_nupkg, feed_json):
        if not required.is_file():
            raise FileNotFoundError(f"Expected Velopack artifact missing: {required}")

    print(f"\n[+] Setup Velopack zero-UAC generato: {setup_exe} ({setup_exe.stat().st_size:,} bytes)")
    print(f"[+] Pacchetto completo: {full_nupkg} ({full_nupkg.stat().st_size:,} bytes)")
    if delta_nupkg.is_file():
        print(f"[+] Pacchetto delta: {delta_nupkg} ({delta_nupkg.stat().st_size:,} bytes)")
    return setup_exe


def main() -> None:
    parser = argparse.ArgumentParser(description="Build & Packaging system for Getly")
    parser.add_argument("--version", default=read_project_version(), help="Semantic version (default: VERSION file)")
    parser.add_argument("--no-delta", action="store_true", help="Skip downloading previous GitHub release for delta diff")
    parser.add_argument("--legacy-installer", action="store_true", help="Build legacy Tkinter Getly_Setup.exe instead of Velopack")
    parser.add_argument("--publish", action="store_true", help="Publish generated dist/Releases artifacts to GitHub Releases via gh")
    args = parser.parse_args()

    version = args.version.strip()

    DIST_DIR.mkdir(parents=True, exist_ok=True)
    if GETLY_DIST_DIR.exists():
        print(f"Pulizia preventiva di {GETLY_DIST_DIR}...")
        if not _safe_rmtree(GETLY_DIST_DIR):
            raise PermissionError(
                f"Impossibile rimuovere {GETLY_DIST_DIR}: chiudere processi o cartelle aperte su {GETLY_DIST_DIR}."
            )

    engine_workpath: Path | None = None
    setup_workpath: Path | None = None
    stamp = int(time.time())
    if not _safe_rmtree(BUILD_DIR / "GetlyEngine"):
        engine_workpath = BUILD_DIR / f"work_engine_{stamp}"
        print(f"Workdir GetlyEngine bloccata; uso {engine_workpath}...")
    if not _safe_rmtree(BUILD_DIR / "Getly_Setup"):
        setup_workpath = BUILD_DIR / f"work_setup_{stamp}"
        print(f"Workdir Getly_Setup bloccata; uso {setup_workpath}...")

    ico_path, png_path, splash_path = step_1_generate_icons()
    engine_exe = step_2_build_engine(ico_path, workpath=engine_workpath)
    frontend_exe = step_3_build_frontend(ico_path, png_path, version=version)

    if args.legacy_installer:
        setup_path = step_4_build_installer(ico_path, png_path, workpath=setup_workpath)
    else:
        setup_path = step_4_build_velopack(
            version=version,
            ico_path=ico_path,
            splash_path=splash_path,
            download_previous=not args.no_delta,
        )

    total_bytes = sum(f.stat().st_size for f in GETLY_DIST_DIR.rglob("*") if f.is_file())
    print("\n" + "=" * 70)
    print(f"RIEPILOGO DISTRIBUZIONE GETLY v{version}")
    print("=" * 70)
    print(f"1. Cartella Applicazione:     {GETLY_DIST_DIR} ({total_bytes / (1024 * 1024):.1f} MB)")
    print(f"2. Frontend WinUI 3:          {frontend_exe}")
    print(f"3. Motore Headless:           {engine_exe}")
    print(f"4. Setup Installer:           {setup_path} ({setup_path.stat().st_size / (1024 * 1024):.1f} MB)")
    print("=" * 70)

    if args.publish and not args.legacy_installer:
        gh_exe = shutil.which("gh") or r"C:\Program Files\GitHub CLI\gh.exe"
        assets = [str(p) for p in sorted(RELEASES_DIR.iterdir()) if p.is_file()]
        rel_cmd = [
            gh_exe,
            "release",
            "create",
            f"v{version}",
            *assets,
            "--title",
            f"Getly v{version}",
            "--notes",
            f"Getly v{version} release (Velopack zero-UAC installer & delta update feed).",
        ]
        print("\nPubblicazione su GitHub Releases:\n" + " ".join(rel_cmd))
        pub_res = subprocess.run(rel_cmd, cwd=str(PROJECT_ROOT))
        if pub_res.returncode != 0:
            raise RuntimeError(f"gh release create failed with exit code {pub_res.returncode}")


if __name__ == "__main__":
    main()
