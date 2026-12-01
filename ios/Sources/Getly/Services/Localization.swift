import Foundation

public struct L10n: Sendable {
    public let language: AppLanguage

    public init(language: AppLanguage) {
        self.language = language
    }

    public var isEnglish: Bool { language == .en }

    public func t(_ it: String, _ en: String) -> String {
        isEnglish ? en : it
    }

    // Root tabs
    public var tabBrowser: String { t("Browser", "Browser") }
    public var tabDownloads: String { t("Download", "Downloads") }
    public var tabSettings: String { t("Impostazioni", "Settings") }

    // Browser chrome
    public var addressPlaceholder: String { t("Cerca o inserisci un indirizzo URL", "Search or enter website URL") }
    public var snifferButtonLabel: String { t("Risorse", "Resources") }
    public var startPageTitle: String { "Getly Browser" }
    public var startPageSubtitle: String {
        t(
            "Naviga liberamente e cattura video, audio, immagini, file o PDF con un tocco.",
            "Browse freely and capture videos, audio, images, files, or PDFs with one tap."
        )
    }
    public var quickLinksTitle: String { t("Accessi rapidi", "Quick Links") }
    public var desktopSite: String { t("Sito desktop", "Desktop Site") }
    public var mobileSite: String { t("Sito mobile", "Mobile Site") }
    public var rescanPage: String { t("Analizza nuovamente la pagina", "Rescan Page Media") }
    public var exportPDF: String { t("Esporta pagina in PDF", "Export Page as PDF") }
    public var saveArticle: String { t("Salva testo pulito (.md)", "Save Clean Text (.md)") }
    public var newTab: String { t("Nuovo Tab", "New Tab") }
    public var openTabs: String { t("Schede aperte", "Open Tabs") }
    public var closeAllTabs: String { t("Chiudi tutte", "Close All") }
    public var done: String { t("Fine", "Done") }
    public var close: String { t("Chiudi", "Close") }
    public var openInNewTab: String { t("Apri in una nuova scheda", "Open in New Tab") }
    public var openInBackground: String { t("Apri in sfondo", "Open in Background") }
    public var downloadLink: String { t("Scarica link", "Download Link") }
    public var copyLink: String { t("Copia link", "Copy Link") }
    public var linkCopied: String { t("Link copiato", "Link copied") }

    // Sniffer sheet
    public var snifferTitle: String { t("Risorse rilevate", "Detected Resources") }
    public var snifferEmptyTitle: String { t("Nessun media intercettato ancora", "No media captured yet") }
    public var snifferEmptySubtitle: String {
        t(
            "Avvia la riproduzione di un video/audio o premi \"Analizza nuovamente\", oppure esporta la pagina in PDF/testo qui sotto.",
            "Play a video/audio track or tap Rescan, or export the current page as PDF/text below."
        )
    }
    public var downloadAction: String { t("Scarica", "Download") }
    public var downloadAllImages: String { t("Scarica tutte", "Download All") }
    public var downloadSelectedImages: String { t("Scarica selezionate", "Download Selected") }
    public var selectQuality: String { t("Scegli qualità HLS", "Choose HLS Quality") }
    public var loadingQualities: String { t("Analisi varianti...", "Loading qualities...") }
    public var pageExportTitle: String { t("Salva contenuto della pagina", "Save Page Content") }
    public var pageExportPDFDesc: String { t("Genera un documento PDF vettoriale completo della pagina corrente.", "Generate a full vector PDF of the current webpage.") }
    public var pageExportTextDesc: String { t("Estrai titolo e testo principale pulito in formato Markdown.", "Extract clean title and article text as Markdown.") }

    // Downloads
    public var downloadsTitle: String { t("Download", "Downloads") }
    public var addURLTitle: String { t("Nuovo download da URL", "New Download from URL") }
    public var addURLPlaceholder: String { t("https://esempio.com/file.mp4", "https://example.com/file.mp4") }
    public var cancel: String { t("Annulla", "Cancel") }
    public var add: String { t("Aggiungi", "Add") }
    public var noDownloadsTitle: String { t("Nessun download", "No Downloads") }
    public var noDownloadsSubtitle: String {
        t(
            "I file scaricati dal browser integrato appariranno qui e nell'app File di iOS.",
            "Files downloaded from the built-in browser appear here and in the iOS Files app."
        )
    }
    public var pause: String { t("Pausa", "Pause") }
    public var resume: String { t("Riprendi", "Resume") }
    public var retry: String { t("Riprova", "Retry") }
    public var delete: String { t("Elimina", "Delete") }
    public var preview: String { t("Anteprima", "Preview") }
    public var share: String { t("Condividi", "Share") }
    public var saveToPhotos: String { t("Salva in Foto", "Save to Photos") }
    public var savedToPhotosOK: String { t("Salvato nella libreria Foto.", "Saved to Photos library.") }
    public var clearCompleted: String { t("Pulisci completati", "Clear Completed") }
    public var allCategories: String { t("Tutti", "All") }

    // Settings
    public var settingsTitle: String { t("Impostazioni", "Settings") }
    public var sectionAppearance: String { t("Aspetto e Lingua", "Appearance & Language") }
    public var labelLanguage: String { t("Lingua interfaccia", "Interface Language") }
    public var labelTheme: String { t("Tema", "Theme") }
    public var labelAccent: String { t("Colore principale", "Accent Palette") }
    public var sectionEngine: String { t("Motore di Download", "Download Engine") }
    public var labelConnections: String { t("Connessioni parallele per file", "Parallel Connections per File") }
    public var labelBackground: String { t("Continua in background (schermo spento)", "Background Downloads (Screen Off)") }
    public var sectionBrowser: String { t("Browser Integrato", "Built-In Browser") }
    public var labelSearchEngine: String { t("Motore di ricerca", "Search Engine") }
    public var labelDesktopDefault: String { t("Richiedi siti desktop di default", "Request Desktop Sites by Default") }
    public var clearBrowserCache: String { t("Cancella cache e cookie del browser", "Clear Browser Cache & Cookies") }
    public var browserCacheCleared: String { t("Cache e cookie eliminati.", "Browser cache and cookies cleared.") }
    public var sectionStorage: String { t("Archiviazione", "Storage") }
    public var filesAppNote: String {
        t(
            "Tutti i file sono salvati in \"Su iPhone -> Getly -> GetlyDownloads\".",
            "All files are saved in \"On My iPhone -> Getly -> GetlyDownloads\"."
        )
    }

    // Torrents & VPN Shield
    public var sectionTorrentVPN: String { t("Torrent & VPN Shield", "Torrent & VPN Shield") }
    public var labelRequireVPN: String { t("Richiedi VPN attiva per i Torrent (Kill-Switch)", "Require Active VPN for Torrents (Kill-Switch)") }
    public var labelVPNStatus: String { t("Stato VPN", "VPN Status") }
    public var vpnActive: String { t("VPN Attiva", "VPN Active") }
    public var vpnInactive: String { t("VPN non attiva", "VPN Inactive") }
    public var refreshVPN: String { t("Aggiorna stato VPN", "Refresh VPN Status") }
    public var vpnShieldBlockedMsg: String {
        t(
            "Torrent bloccato da VPN Shield: attiva una VPN prima di avviare download P2P (o disattiva il blocco nelle Impostazioni).",
            "Torrent blocked by VPN Shield: connect a VPN before starting P2P downloads (or disable the guard in Settings)."
        )
    }
    public var vpnKillSwitchPausedMsg: String {
        t(
            "VPN disconnessa: Torrent messi in pausa automaticamente dal Kill-Switch.",
            "VPN disconnected: Torrents paused automatically by Kill-Switch."
        )
    }
    public var addURLOrMagnetTitle: String { t("Nuovo URL o link Magnet", "New URL or Magnet Link") }
    public var addURLOrMagnetPlaceholder: String { t("https://... oppure magnet:?xt=urn:btih:...", "https://... or magnet:?xt=urn:btih:...") }
    public var importTorrentFile: String { t("Importa file .torrent", "Import .torrent File") }
    public var torrentSectionTitle: String { t("Torrent / P2P", "Torrent / P2P") }
    public var peersLabel: String { t("Peer", "Peers") }
    public var seedsLabel: String { t("Seed", "Seeds") }
}
