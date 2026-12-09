"""
Getly Proprietary Setup Wizard & Uninstaller
Modern dark-Fluent Tkinter installer featuring:
- Automatic Windows language detection + live IT / EN switcher
- Electric Blue -> Cyan branded gradient header
- LZMA payload extraction with live progress bar
- Clean upgrade (removes stale _internal / extension / Inno Setup uninstall keys)
- Merges chosen language ("AppLanguage") into %LOCALAPPDATA%\\Getly\\settings.json
- Built-in uninstaller (--uninstall) & safe UI preview mode (--preview)
"""

from __future__ import annotations

import ctypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, ttk
import zipfile

def _resolve_app_version(default: str = "1.1.0") -> str:
    for candidate in (
        Path(__file__).resolve().parent / "VERSION",
        Path(sys.executable).resolve().parent / "VERSION",
    ):
        try:
            if candidate.is_file():
                val = candidate.read_text(encoding="utf-8").strip()
                if val:
                    return val
        except OSError:
            pass
    return default


APP_NAME = "Getly"
APP_VERSION = _resolve_app_version()
APP_PUBLISHER = "Getly Open Source"
APP_URL = "https://github.com/Cipr3sso/Getly"
LEGACY_INNO_UNINST_KEY = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{9F82C10E-63A5-47B2-B67F-301C02D157A3}_is1"
UNINST_REG_KEY = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Getly"

BG_DARK = "#14161B"
CARD_DARK = "#1E222B"
BORDER_DARK = "#2D3340"
INPUT_DARK = "#111318"
TEXT_PRIMARY = "#F8FAFC"
TEXT_SECONDARY = "#94A3B8"
ACCENT_BLUE = "#2563EB"
ACCENT_CYAN = "#06B6D4"
ACCENT_BTN = "#0EA5E9"
ACCENT_BTN_HOVER = "#0284C7"
SUCCESS_GREEN = "#10B981"

STRINGS = {
    "it": {
        "window_title": f"Installazione di {APP_NAME} {APP_VERSION}",
        "preview_badge": "ANTEPRIMA UI",
        "header_title": f"Setup di {APP_NAME}",
        "header_subtitle": f"Download Manager Multi-NIC Resiliente  •  v{APP_VERSION}",
        "welcome_title": "Benvenuto nell'installazione di Getly",
        "welcome_desc": (
            "Questo assistente installerà Getly sul tuo computer in modo rapido e leggero "
            "(FFmpeg viene scaricato su richiesta solo quando serve per flussi HLS/DASH)."
        ),
        "dest_label": "Cartella di destinazione",
        "browse": "Sfoglia...",
        "options_label": "Opzioni di installazione",
        "opt_desktop": "Crea collegamento sul Desktop",
        "opt_autostart": "Avvia Getly all'accesso di Windows (ridotto a icona)",
        "size_note": "Spazio stimato su disco: ~227 MB (incluse sole lingue Italiano e Inglese)",
        "install_btn": "Installa",
        "cancel_btn": "Annulla",
        "installing_title": "Installazione di Getly in corso...",
        "installing_desc": "Estrazione dei file e configurazione dei collegamenti di sistema.",
        "prep_status": "Preparazione dell'installazione...",
        "stopping_status": "Chiusura eventuali istanze precedenti nella cartella target...",
        "extract_status": "Estrazione pacchetto ({done}/{total})...",
        "shortcut_status": "Creazione collegamenti e registrazione disinstallazione...",
        "done_title": "Installazione completata",
        "done_desc": (
            "Getly è stato installato con successo nella cartella scelta.\n\n"
            "La cartella dell'estensione Chrome/Edge/Brave è inclusa in extensions\\chrome."
        ),
        "opt_launch": "Avvia Getly adesso",
        "finish_btn": "Fine",
        "uac_error_title": "Permessi insufficienti",
        "uac_error_body": "L'installazione di Getly richiede i privilegi di amministratore per installare in Programmi.",
        "payload_missing_title": "Errore pacchetto",
        "payload_missing_body": "Archivio payload.zip non trovato nell'installer.",
        "install_error_title": "Errore di installazione",
        "preview_notice": "Modalità anteprima attiva: nessuna modifica verrà scritta su disco.",
        "uninst_title": f"Disinstalla {APP_NAME}",
        "uninst_confirm": f"Vuoi disinstallare {APP_NAME} da questa cartella?\n\nI tuoi file scaricati non verranno eliminati.",
        "uninst_done": f"{APP_NAME} è stato disinstallato correttamente.",
    },
    "en": {
        "window_title": f"{APP_NAME} {APP_VERSION} Setup",
        "preview_badge": "UI PREVIEW",
        "header_title": f"{APP_NAME} Setup",
        "header_subtitle": f"Resilient Multi-NIC Download Manager  •  v{APP_VERSION}",
        "welcome_title": "Welcome to Getly Setup",
        "welcome_desc": (
            "This wizard will install Getly on your computer quickly with a lean footprint "
            "(FFmpeg is fetched on-demand only when needed for HLS/DASH streams)."
        ),
        "dest_label": "Destination folder",
        "browse": "Browse...",
        "options_label": "Installation options",
        "opt_desktop": "Create a Desktop shortcut",
        "opt_autostart": "Launch Getly on Windows startup (minimized to tray)",
        "size_note": "Estimated disk space: ~227 MB (lean build with IT & EN languages)",
        "install_btn": "Install",
        "cancel_btn": "Cancel",
        "installing_title": "Installing Getly...",
        "installing_desc": "Extracting application files and configuring Windows shortcuts.",
        "prep_status": "Preparing installation...",
        "stopping_status": "Stopping running instances in target folder...",
        "extract_status": "Extracting package ({done}/{total})...",
        "shortcut_status": "Creating shortcuts and registering uninstaller...",
        "done_title": "Installation Complete",
        "done_desc": (
            "Getly has been installed successfully into the selected folder.\n\n"
            "The Chrome/Edge/Brave browser extension is bundled in extensions\\chrome."
        ),
        "opt_launch": "Launch Getly now",
        "finish_btn": "Finish",
        "uac_error_title": "Administrator Privileges Required",
        "uac_error_body": "Installing Getly into Program Files requires administrator privileges.",
        "payload_missing_title": "Package Error",
        "payload_missing_body": "payload.zip archive could not be found inside the installer.",
        "install_error_title": "Installation Error",
        "preview_notice": "Preview mode active: no files or registry entries will be modified.",
        "uninst_title": f"Uninstall {APP_NAME}",
        "uninst_confirm": f"Uninstall {APP_NAME} from this folder?\n\nYour downloaded files will not be deleted.",
        "uninst_done": f"{APP_NAME} has been uninstalled cleanly.",
    },
}


def detect_default_language() -> str:
    try:
        lang_id = ctypes.windll.kernel32.GetUserDefaultUILanguage()
        return "it" if (lang_id & 0x3FF) == 0x10 else "en"
    except Exception:
        return "en"


def is_admin() -> bool:
    try:
        return ctypes.windll.shell32.IsUserAnAdmin() != 0
    except Exception:
        return False


def run_as_admin(lang: str) -> None:
    params = " ".join(f'"{arg}"' for arg in sys.argv[1:])
    ret = ctypes.windll.shell32.ShellExecuteW(None, "runas", sys.executable, params, None, 1)
    if ret > 32:
        sys.exit(0)
    t = STRINGS[lang]
    ctypes.windll.user32.MessageBoxW(0, t["uac_error_body"], t["uac_error_title"], 0x10)
    sys.exit(1)


def find_resource(filename: str) -> Path | None:
    meipass = getattr(sys, "_MEIPASS", None)
    search_dirs: list[Path] = []
    if meipass:
        search_dirs.append(Path(meipass))
    search_dirs.extend([
        Path(sys.executable).resolve().parent,
        Path(__file__).resolve().parent,
        Path(__file__).resolve().parent / "assets",
        Path(__file__).resolve().parent / "dist",
    ])
    for d in search_dirs:
        cand = d / filename
        if cand.is_file():
            return cand
    return None


def stop_processes_in_dir(install_dir: Path) -> None:
    escaped = str(install_dir).replace("'", "''")
    ps_cmd = (
        f"$dir = '{escaped}'; "
        "Get-Process Getly,GetlyEngine -ErrorAction SilentlyContinue | "
        "Where-Object { $_.Path -and $_.Path.StartsWith($dir, [System.StringComparison]::OrdinalIgnoreCase) } | "
        "Stop-Process -Force -ErrorAction SilentlyContinue"
    )
    subprocess.run(
        ["powershell", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps_cmd],
        check=False,
        capture_output=True,
    )


def create_shortcut(target_exe: Path, shortcut_path: Path, icon_path: Path, description: str) -> None:
    shortcut_path.parent.mkdir(parents=True, exist_ok=True)
    ps_cmd = (
        "$WshShell = New-Object -ComObject WScript.Shell; "
        f"$Shortcut = $WshShell.CreateShortcut('{str(shortcut_path).replace(chr(39), chr(39)*2)}'); "
        f"$Shortcut.TargetPath = '{str(target_exe).replace(chr(39), chr(39)*2)}'; "
        f"$Shortcut.WorkingDirectory = '{str(target_exe.parent).replace(chr(39), chr(39)*2)}'; "
        f"$Shortcut.IconLocation = '{str(icon_path).replace(chr(39), chr(39)*2)}'; "
        f"$Shortcut.Description = '{description}'; "
        "$Shortcut.Save()"
    )
    subprocess.run(
        ["powershell", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps_cmd],
        check=False,
        capture_output=True,
    )


def set_autostart_registry(target_exe: Path, enabled: bool) -> None:
    try:
        import winreg

        with winreg.CreateKeyEx(
            winreg.HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Run",
            0,
            winreg.KEY_ALL_ACCESS,
        ) as key:
            if enabled:
                winreg.SetValueEx(key, APP_NAME, 0, winreg.REG_SZ, f'"{target_exe}" --minimized')
            else:
                try:
                    winreg.DeleteValue(key, APP_NAME)
                except FileNotFoundError:
                    pass
            try:
                winreg.DeleteValue(key, "ResilientDownloader")
            except FileNotFoundError:
                pass
    except Exception:
        pass


def delete_registry_key_tree(root, subkey: str, wow64_flag: int = 0) -> None:
    try:
        import winreg

        with winreg.OpenKey(root, subkey, 0, winreg.KEY_ALL_ACCESS | wow64_flag):
            pass
        winreg.DeleteKeyEx(root, subkey, access=wow64_flag)
    except Exception:
        try:
            import winreg

            winreg.DeleteKey(root, subkey)
        except Exception:
            pass


def cleanup_legacy_inno_entries() -> None:
    import winreg

    delete_registry_key_tree(winreg.HKEY_LOCAL_MACHINE, LEGACY_INNO_UNINST_KEY, 0)
    delete_registry_key_tree(winreg.HKEY_LOCAL_MACHINE, LEGACY_INNO_UNINST_KEY, getattr(winreg, "KEY_WOW64_32KEY", 0))


def compute_dir_size_kb(folder: Path) -> int:
    total = 0
    for item in folder.rglob("*"):
        if item.is_file():
            try:
                total += item.stat().st_size
            except OSError:
                pass
    return max(1, total // 1024)


def register_uninstaller(install_dir: Path, uninstaller_exe: Path, icon_path: Path) -> None:
    try:
        import winreg

        cleanup_legacy_inno_entries()
        estimated_kb = compute_dir_size_kb(install_dir)
        with winreg.CreateKeyEx(winreg.HKEY_LOCAL_MACHINE, UNINST_REG_KEY, 0, winreg.KEY_ALL_ACCESS) as key:
            winreg.SetValueEx(key, "DisplayName", 0, winreg.REG_SZ, f"{APP_NAME} {APP_VERSION}")
            winreg.SetValueEx(key, "DisplayVersion", 0, winreg.REG_SZ, APP_VERSION)
            winreg.SetValueEx(key, "Publisher", 0, winreg.REG_SZ, APP_PUBLISHER)
            winreg.SetValueEx(key, "URLInfoAbout", 0, winreg.REG_SZ, APP_URL)
            winreg.SetValueEx(key, "InstallLocation", 0, winreg.REG_SZ, str(install_dir))
            winreg.SetValueEx(key, "DisplayIcon", 0, winreg.REG_SZ, str(icon_path))
            winreg.SetValueEx(key, "UninstallString", 0, winreg.REG_SZ, f'"{uninstaller_exe}" --uninstall')
            winreg.SetValueEx(key, "EstimatedSize", 0, winreg.REG_DWORD, int(estimated_kb))
            winreg.SetValueEx(key, "NoModify", 0, winreg.REG_DWORD, 1)
            winreg.SetValueEx(key, "NoRepair", 0, winreg.REG_DWORD, 1)
    except Exception:
        pass


def persist_selected_language(lang: str) -> None:
    try:
        local_app_data = os.environ.get("LOCALAPPDATA", "").strip()
        if not local_app_data:
            return
        settings_path = Path(local_app_data) / APP_NAME / "settings.json"
        settings_path.parent.mkdir(parents=True, exist_ok=True)
        data: dict = {}
        if settings_path.is_file():
            try:
                loaded = json.loads(settings_path.read_text(encoding="utf-8-sig"))
                if isinstance(loaded, dict):
                    data = loaded
            except Exception:
                data = {}
        data["AppLanguage"] = "en" if lang == "en" else "it"
        settings_path.write_text(json.dumps(data, indent=2), encoding="utf-8")
    except Exception:
        pass


def handle_uninstall() -> None:
    lang = detect_default_language()
    t = STRINGS[lang]
    if not is_admin():
        run_as_admin(lang)

    install_dir = Path(sys.executable).resolve().parent
    res = ctypes.windll.user32.MessageBoxW(0, t["uninst_confirm"], t["uninst_title"], 0x24)
    if res != 6:  # IDYES
        return

    stop_processes_in_dir(install_dir)
    set_autostart_registry(install_dir / f"{APP_NAME}.exe", False)

    desktop_lnk = Path(os.environ.get("PUBLIC", r"C:\Users\Public")) / "Desktop" / f"{APP_NAME}.lnk"
    start_lnk = (
        Path(os.environ.get("ProgramData", r"C:\ProgramData"))
        / "Microsoft"
        / "Windows"
        / "Start Menu"
        / "Programs"
        / f"{APP_NAME}.lnk"
    )
    for lnk in (desktop_lnk, start_lnk):
        try:
            if lnk.exists():
                lnk.unlink()
        except OSError:
            pass

    import winreg

    delete_registry_key_tree(winreg.HKEY_LOCAL_MACHINE, UNINST_REG_KEY, 0)
    cleanup_legacy_inno_entries()

    ctypes.windll.user32.MessageBoxW(0, t["uninst_done"], t["uninst_title"], 0x40)

    # Schedule deletion of install folder after this uninstaller process exits
    if install_dir.name.lower() == APP_NAME.lower() and install_dir.exists():
        cmd = f'ping 127.0.0.1 -n 3 >nul & rmdir /s /q "{install_dir}"'
        subprocess.Popen(
            ["cmd.exe", "/c", cmd],
            creationflags=0x08000000,
            cwd=os.environ.get("SystemRoot", r"C:\Windows"),
        )


def apply_dark_titlebar(root: tk.Tk) -> None:
    try:
        root.update_idletasks()
        hwnd = ctypes.windll.user32.GetParent(root.winfo_id())
        value = ctypes.c_int(1)
        ctypes.windll.dwmapi.DwmSetWindowAttribute(hwnd, 20, ctypes.byref(value), ctypes.sizeof(value))
    except Exception:
        pass


def hex_rgb(hex_color: str) -> tuple[int, int, int]:
    h = hex_color.lstrip("#")
    return int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16)


class GetlySetupWizard:
    def __init__(self, payload_path: Path | None, preview_mode: bool = False):
        self.payload_path = payload_path
        self.preview_mode = preview_mode
        self.lang = detect_default_language()
        self.installing = False

        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(1)
        except Exception:
            try:
                ctypes.windll.user32.SetProcessDPIAware()
            except Exception:
                pass

        self.root = tk.Tk()
        self.root.configure(bg=BG_DARK)
        self.root.resizable(False, False)

        width, height = 620, 440
        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        x = max(0, (screen_w - width) // 2)
        y = max(0, (screen_h - height) // 2)
        self.root.geometry(f"{width}x{height}+{x}+{y}")

        ico = find_resource("app_icon.ico")
        if ico:
            try:
                self.root.iconbitmap(str(ico))
            except Exception:
                pass

        self.icon_photo = None
        png = find_resource("app_icon.png")
        if png:
            try:
                img = tk.PhotoImage(file=str(png))
                factor = max(1, img.width() // 40)
                self.icon_photo = img.subsample(factor, factor)
            except Exception:
                self.icon_photo = None

        default_dir = Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / APP_NAME
        self.dest_var = tk.StringVar(value=str(default_dir))
        self.desktop_var = tk.BooleanVar(value=True)
        self.autostart_var = tk.BooleanVar(value=True)
        self.launch_var = tk.BooleanVar(value=True)

        self._build_styles()
        self._build_chrome()
        self.current_page = "welcome"
        self.render_page("welcome")
        apply_dark_titlebar(self.root)

    def _build_styles(self) -> None:
        style = ttk.Style(self.root)
        try:
            style.theme_use("clam")
        except Exception:
            pass
        style.configure(
            "Getly.Horizontal.TProgressbar",
            troughcolor=INPUT_DARK,
            background=ACCENT_CYAN,
            bordercolor=BORDER_DARK,
            lightcolor=ACCENT_CYAN,
            darkcolor=ACCENT_BLUE,
            thickness=10,
        )

    def _draw_gradient(self, canvas: tk.Canvas, w: int, h: int) -> None:
        r1, g1, b1 = hex_rgb(ACCENT_BLUE)
        r2, g2, b2 = hex_rgb(ACCENT_CYAN)
        steps = max(1, w // 2)
        for i in range(steps):
            ratio = i / max(1, steps - 1)
            r = int(r1 + (r2 - r1) * ratio)
            g = int(g1 + (g2 - g1) * ratio)
            b = int(b1 + (b2 - b1) * ratio)
            x0 = int(i * (w / steps))
            x1 = int((i + 1) * (w / steps)) + 1
            canvas.create_rectangle(x0, 0, x1, h, outline="", fill=f"#{r:02x}{g:02x}{b:02x}")

    def _build_chrome(self) -> None:
        # Gradient top header banner
        self.header_canvas = tk.Canvas(self.root, width=620, height=78, highlightthickness=0, bd=0)
        self.header_canvas.pack(fill="x", side="top")
        self._draw_gradient(self.header_canvas, 620, 78)

        if self.icon_photo:
            self.header_canvas.create_image(24, 39, image=self.icon_photo, anchor="w")

        title_x = 76 if self.icon_photo else 24
        self.hdr_title_id = self.header_canvas.create_text(
            title_x, 26, text="", fill="#FFFFFF", font=("Segoe UI Semibold", 15), anchor="w"
        )
        self.hdr_sub_id = self.header_canvas.create_text(
            title_x, 51, text="", fill="#E0F2FE", font=("Segoe UI", 9), anchor="w"
        )

        # IT / EN switcher pill in top-right of header
        lang_box = tk.Frame(self.header_canvas, bg="#0F172A", highlightthickness=1, highlightbackground="#38BDF8")
        self.btn_it = tk.Button(
            lang_box,
            text="IT",
            font=("Segoe UI Semibold", 9),
            bd=0,
            padx=9,
            pady=3,
            cursor="hand2",
            command=lambda: self.set_language("it"),
        )
        self.btn_en = tk.Button(
            lang_box,
            text="EN",
            font=("Segoe UI Semibold", 9),
            bd=0,
            padx=9,
            pady=3,
            cursor="hand2",
            command=lambda: self.set_language("en"),
        )
        self.btn_it.pack(side="left")
        self.btn_en.pack(side="left")
        self.header_canvas.create_window(596, 39, window=lang_box, anchor="e")

        # Body container
        self.body = tk.Frame(self.root, bg=BG_DARK, padx=24, pady=18)
        self.body.pack(fill="both", expand=True)

        # Footer divider & buttons
        tk.Frame(self.root, bg=BORDER_DARK, height=1).pack(fill="x")
        self.footer = tk.Frame(self.root, bg="#101216", padx=24, pady=12)
        self.footer.pack(fill="x", side="bottom")

        self.footer_note = tk.Label(self.footer, text="", bg="#101216", fg=TEXT_SECONDARY, font=("Segoe UI", 8))
        self.footer_note.pack(side="left")

        self.btn_cancel = tk.Button(
            self.footer,
            text="",
            bg=CARD_DARK,
            fg=TEXT_PRIMARY,
            activebackground="#2A303C",
            activeforeground=TEXT_PRIMARY,
            bd=0,
            padx=16,
            pady=7,
            font=("Segoe UI", 9),
            cursor="hand2",
            command=self.on_cancel,
        )
        self.btn_primary = tk.Button(
            self.footer,
            text="",
            bg=ACCENT_BTN,
            fg="#FFFFFF",
            activebackground=ACCENT_BTN_HOVER,
            activeforeground="#FFFFFF",
            bd=0,
            padx=20,
            pady=7,
            font=("Segoe UI Semibold", 9),
            cursor="hand2",
            command=self.on_primary,
        )
        self.btn_cancel.pack(side="right", padx=(8, 0))
        self.btn_primary.pack(side="right")

        self._update_header_text()

    def _update_header_text(self) -> None:
        t = STRINGS[self.lang]
        suffix = f" ({t['preview_badge']})" if self.preview_mode else ""
        self.root.title(t["window_title"] + suffix)
        self.header_canvas.itemconfigure(self.hdr_title_id, text=t["header_title"])
        self.header_canvas.itemconfigure(self.hdr_sub_id, text=t["header_subtitle"])

        if self.lang == "it":
            self.btn_it.configure(bg=ACCENT_BTN, fg="#FFFFFF", activebackground=ACCENT_BTN)
            self.btn_en.configure(bg="#0F172A", fg=TEXT_SECONDARY, activebackground="#1E293B")
        else:
            self.btn_en.configure(bg=ACCENT_BTN, fg="#FFFFFF", activebackground=ACCENT_BTN)
            self.btn_it.configure(bg="#0F172A", fg=TEXT_SECONDARY, activebackground="#1E293B")

    def set_language(self, lang: str) -> None:
        if self.installing:
            return
        self.lang = "en" if lang == "en" else "it"
        self._update_header_text()
        self.render_page(self.current_page)

    def _clear_body(self) -> None:
        for child in self.body.winfo_children():
            child.destroy()

    def render_page(self, page: str) -> None:
        self.current_page = page
        self._clear_body()
        t = STRINGS[self.lang]

        if page == "welcome":
            tk.Label(
                self.body, text=t["welcome_title"], bg=BG_DARK, fg=TEXT_PRIMARY, font=("Segoe UI Semibold", 13), anchor="w"
            ).pack(fill="x", pady=(0, 6))
            tk.Label(
                self.body,
                text=t["welcome_desc"],
                bg=BG_DARK,
                fg=TEXT_SECONDARY,
                font=("Segoe UI", 9),
                justify="left",
                wraplength=565,
                anchor="w",
            ).pack(fill="x", pady=(0, 14))

            # Destination Card
            dest_card = tk.Frame(
                self.body, bg=CARD_DARK, padx=14, pady=12, highlightthickness=1, highlightbackground=BORDER_DARK
            )
            dest_card.pack(fill="x", pady=(0, 12))
            tk.Label(
                dest_card, text=t["dest_label"], bg=CARD_DARK, fg=TEXT_PRIMARY, font=("Segoe UI Semibold", 9), anchor="w"
            ).pack(fill="x", pady=(0, 6))

            row = tk.Frame(dest_card, bg=CARD_DARK)
            row.pack(fill="x")
            entry = tk.Entry(
                row,
                textvariable=self.dest_var,
                bg=INPUT_DARK,
                fg=TEXT_PRIMARY,
                insertbackground=TEXT_PRIMARY,
                bd=0,
                highlightthickness=1,
                highlightbackground=BORDER_DARK,
                highlightcolor=ACCENT_CYAN,
                font=("Segoe UI", 9),
            )
            entry.pack(side="left", fill="x", expand=True, ipady=5, padx=(0, 8))
            tk.Button(
                row,
                text=t["browse"],
                bg="#282E3B",
                fg=TEXT_PRIMARY,
                activebackground="#333B4B",
                activeforeground=TEXT_PRIMARY,
                bd=0,
                padx=12,
                pady=5,
                font=("Segoe UI", 9),
                cursor="hand2",
                command=self._browse_dir,
            ).pack(side="right")

            # Options Card
            opt_card = tk.Frame(
                self.body, bg=CARD_DARK, padx=14, pady=10, highlightthickness=1, highlightbackground=BORDER_DARK
            )
            opt_card.pack(fill="x")
            tk.Label(
                opt_card, text=t["options_label"], bg=CARD_DARK, fg=TEXT_PRIMARY, font=("Segoe UI Semibold", 9), anchor="w"
            ).pack(fill="x", pady=(0, 4))

            for var, key in ((self.desktop_var, "opt_desktop"), (self.autostart_var, "opt_autostart")):
                tk.Checkbutton(
                    opt_card,
                    text=t[key],
                    variable=var,
                    bg=CARD_DARK,
                    fg=TEXT_PRIMARY,
                    selectcolor=INPUT_DARK,
                    activebackground=CARD_DARK,
                    activeforeground=TEXT_PRIMARY,
                    font=("Segoe UI", 9),
                    anchor="w",
                ).pack(fill="x", pady=2)

            self.footer_note.configure(text=t["preview_notice"] if self.preview_mode else t["size_note"])
            self.btn_primary.configure(text=t["install_btn"], state="normal")
            self.btn_cancel.configure(text=t["cancel_btn"], state="normal")
            self.btn_cancel.pack(side="right", padx=(8, 0))

        elif page == "installing":
            tk.Label(
                self.body, text=t["installing_title"], bg=BG_DARK, fg=TEXT_PRIMARY, font=("Segoe UI Semibold", 13), anchor="w"
            ).pack(fill="x", pady=(12, 6))
            tk.Label(
                self.body, text=t["installing_desc"], bg=BG_DARK, fg=TEXT_SECONDARY, font=("Segoe UI", 9), anchor="w"
            ).pack(fill="x", pady=(0, 20))

            card = tk.Frame(
                self.body, bg=CARD_DARK, padx=16, pady=18, highlightthickness=1, highlightbackground=BORDER_DARK
            )
            card.pack(fill="x")
            self.status_lbl = tk.Label(
                card, text=t["prep_status"], bg=CARD_DARK, fg=ACCENT_CYAN, font=("Segoe UI Semibold", 9), anchor="w"
            )
            self.status_lbl.pack(fill="x", pady=(0, 10))
            self.progress = ttk.Progressbar(
                card, style="Getly.Horizontal.TProgressbar", orient="horizontal", mode="determinate", maximum=100, value=0
            )
            self.progress.pack(fill="x", pady=(0, 6))

            self.footer_note.configure(text=self.dest_var.get())
            self.btn_primary.configure(text=t["install_btn"], state="disabled")
            self.btn_cancel.configure(state="disabled")

        elif page == "done":
            tk.Label(
                self.body, text=f"✓  {t['done_title']}", bg=BG_DARK, fg=SUCCESS_GREEN, font=("Segoe UI Semibold", 14), anchor="w"
            ).pack(fill="x", pady=(10, 8))
            tk.Label(
                self.body,
                text=t["done_desc"],
                bg=BG_DARK,
                fg=TEXT_SECONDARY,
                font=("Segoe UI", 9),
                justify="left",
                wraplength=565,
                anchor="w",
            ).pack(fill="x", pady=(0, 14))

            card = tk.Frame(
                self.body, bg=CARD_DARK, padx=14, pady=12, highlightthickness=1, highlightbackground=BORDER_DARK
            )
            card.pack(fill="x")
            tk.Label(
                card, text=self.dest_var.get(), bg=CARD_DARK, fg=TEXT_PRIMARY, font=("Segoe UI", 9), anchor="w"
            ).pack(fill="x", pady=(0, 8))
            tk.Checkbutton(
                card,
                text=t["opt_launch"],
                variable=self.launch_var,
                bg=CARD_DARK,
                fg=TEXT_PRIMARY,
                selectcolor=INPUT_DARK,
                activebackground=CARD_DARK,
                activeforeground=TEXT_PRIMARY,
                font=("Segoe UI", 9),
                anchor="w",
            ).pack(fill="x")

            self.footer_note.configure(text="")
            self.btn_cancel.pack_forget()
            self.btn_primary.configure(text=t["finish_btn"], state="normal")

    def _browse_dir(self) -> None:
        chosen = filedialog.askdirectory(parent=self.root, initialdir=self.dest_var.get())
        if chosen:
            path = Path(chosen)
            if path.name.lower() != APP_NAME.lower():
                path = path / APP_NAME
            self.dest_var.set(str(path))

    def on_cancel(self) -> None:
        if not self.installing:
            self.root.destroy()

    def on_primary(self) -> None:
        if self.current_page == "welcome":
            if self.preview_mode:
                self.render_page("done")
                return
            self.start_install()
        elif self.current_page == "done":
            if self.launch_var.get() and not self.preview_mode:
                target_exe = Path(self.dest_var.get()) / f"{APP_NAME}.exe"
                if target_exe.is_file():
                    # explorer.exe launches Getly under the user's non-elevated session
                    subprocess.Popen(["explorer.exe", str(target_exe)])
            self.root.destroy()

    def start_install(self) -> None:
        if not self.payload_path or not self.payload_path.is_file():
            t = STRINGS[self.lang]
            messagebox.showerror(t["payload_missing_title"], t["payload_missing_body"], parent=self.root)
            return

        self.installing = True
        self.btn_it.configure(state="disabled")
        self.btn_en.configure(state="disabled")
        self.render_page("installing")

        install_dir = Path(self.dest_var.get().strip())
        create_desktop = self.desktop_var.get()
        enable_autostart = self.autostart_var.get()
        chosen_lang = self.lang

        threading.Thread(
            target=self._install_worker,
            args=(install_dir, create_desktop, enable_autostart, chosen_lang),
            daemon=True,
        ).start()

    def _ui_progress(self, pct: float, status_text: str) -> None:
        def _apply():
            if self.current_page == "installing":
                self.progress["value"] = max(0, min(100, pct))
                self.status_lbl.configure(text=status_text)

        self.root.after(0, _apply)

    def _install_worker(self, install_dir: Path, create_desktop: bool, enable_autostart: bool, lang: str) -> None:
        t = STRINGS[lang]
        try:
            self._ui_progress(4, t["stopping_status"])
            stop_processes_in_dir(install_dir)
            install_dir.mkdir(parents=True, exist_ok=True)

            # Remove stale folders and legacy bloated Uninstall.exe from older Getly versions
            for stale_name in ("_internal", "extension"):
                stale = install_dir / stale_name
                if stale.exists():
                    shutil.rmtree(stale, ignore_errors=True)
            stale_uninstaller = install_dir / "Uninstall.exe"
            if stale_uninstaller.is_file():
                try:
                    stale_uninstaller.unlink()
                except OSError:
                    pass

            assert self.payload_path is not None
            with zipfile.ZipFile(self.payload_path, "r") as zf:
                members = zf.infolist()
                total = max(1, len(members))
                for idx, member in enumerate(members, start=1):
                    zf.extract(member, install_dir)
                    if idx == 1 or idx % 8 == 0 or idx == total:
                        pct = 8 + (idx / total) * 80
                        self._ui_progress(pct, t["extract_status"].format(done=idx, total=total))

            self._ui_progress(92, t["shortcut_status"])

            target_exe = install_dir / f"{APP_NAME}.exe"
            icon_path = install_dir / "assets" / "app_icon.ico"
            if not icon_path.is_file():
                icon_path = target_exe

            common_start = (
                Path(os.environ.get("ProgramData", r"C:\ProgramData"))
                / "Microsoft"
                / "Windows"
                / "Start Menu"
                / "Programs"
                / f"{APP_NAME}.lnk"
            )
            create_shortcut(target_exe, common_start, icon_path, f"{APP_NAME} - Download Manager")

            common_desktop = Path(os.environ.get("PUBLIC", r"C:\Users\Public")) / "Desktop" / f"{APP_NAME}.lnk"
            if create_desktop:
                create_shortcut(target_exe, common_desktop, icon_path, f"{APP_NAME} - Download Manager")
            elif common_desktop.exists():
                try:
                    common_desktop.unlink()
                except OSError:
                    pass

            set_autostart_registry(target_exe, enable_autostart)
            register_uninstaller(install_dir, target_exe, icon_path)
            persist_selected_language(lang)

            self._ui_progress(100, t["done_title"])
            self.root.after(150, self._on_install_success)
        except Exception as exc:
            self.root.after(0, lambda: self._on_install_error(str(exc)))

    def _on_install_success(self) -> None:
        self.installing = False
        self.btn_it.configure(state="normal")
        self.btn_en.configure(state="normal")
        self.render_page("done")

    def _on_install_error(self, message: str) -> None:
        self.installing = False
        self.btn_it.configure(state="normal")
        self.btn_en.configure(state="normal")
        t = STRINGS[self.lang]
        messagebox.showerror(t["install_error_title"], message, parent=self.root)
        self.render_page("welcome")

    def run(self) -> None:
        self.root.mainloop()


def main() -> None:
    args = {a.lower() for a in sys.argv[1:]}
    if "--uninstall" in args:
        handle_uninstall()
        return

    preview_mode = "--preview" in args
    lang = detect_default_language()
    if not preview_mode and not is_admin():
        run_as_admin(lang)

    payload_path = find_resource("payload.zip")
    if not preview_mode and not payload_path:
        t = STRINGS[lang]
        ctypes.windll.user32.MessageBoxW(0, t["payload_missing_body"], t["payload_missing_title"], 0x10)
        sys.exit(1)

    wizard = GetlySetupWizard(payload_path=payload_path, preview_mode=preview_mode)
    wizard.run()


if __name__ == "__main__":
    main()
