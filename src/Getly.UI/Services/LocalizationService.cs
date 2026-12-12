using CommunityToolkit.Mvvm.ComponentModel;

namespace Getly.UI.Services;

public sealed partial class LocalizationService : ObservableObject
{
    public static LocalizationService Instance { get; } = new();

    private string _currentLanguage = "it";

    public string CurrentLanguage => _currentLanguage;

    public bool IsEnglish => string.Equals(_currentLanguage, "en", System.StringComparison.OrdinalIgnoreCase);

    public void SetLanguage(string? languageCode)
    {
        string normalized = Normalize(languageCode);
        if (!string.Equals(_currentLanguage, normalized, System.StringComparison.OrdinalIgnoreCase))
        {
            _currentLanguage = normalized;
            OnPropertyChanged(string.Empty);
        }
    }

    public static string Normalize(string? languageCode)
    {
        if (!string.IsNullOrWhiteSpace(languageCode) &&
            languageCode.Trim().StartsWith("en", System.StringComparison.OrdinalIgnoreCase))
        {
            return "en";
        }
        return "it";
    }

    public string T(string it, string en) => IsEnglish ? en : it;

    // Navigation
    public string NavAll => T("Tutti i download", "All downloads");
    public string NavDownloading => T("In corso", "Downloading");
    public string NavCompleted => T("Completati", "Completed");
    public string NavErrors => T("Errori", "Errors");
    public string NavTorrent => T("Torrent / P2P", "Torrent / P2P");
    public string NavSiteGrabber => T("Site Grabber", "Site Grabber");
    public string NavDeleted => T("Eliminati", "Deleted");
    public string NavNetwork => T("Schede di Rete", "Network Adapters");
    public string NavSettings => T("Impostazioni", "Settings");

    // CommandBar & Search
    public string CmdAddDownload => T("Nuovo Download", "New Download");
    public string CmdBatchDownload => T("Download Batch", "Batch Download");
    public string CmdBatchTooltip => T("Aggiungi una lista di download da testo o link", "Add a batch list of URLs or magnet links");
    public string CmdSiteGrabber => T("Site Grabber", "Site Grabber");
    public string CmdSiteGrabberTooltip => T("Esplora e cattura file da pagine web con scansione ricorsiva di profondità", "Crawl web pages and grab files with configurable depth");
    public string CmdResume => T("Riprendi", "Resume");
    public string CmdPause => T("Pausa", "Pause");
    public string CmdRestore => T("Ripristina", "Restore");
    public string CmdRestoreTooltip => T("Ripristina il download selezionato da Eliminati", "Restore selected download from Deleted");
    public string CmdDelete => T("Elimina", "Delete");
    public string SearchPlaceholder => T("Cerca tra i download...", "Search downloads...");
    public string SearchAccessibleName => T("Cerca tra i download", "Search downloads");

    // Table Headers
    public string SelectAllTooltip => T("Seleziona / Deseleziona tutti", "Select / Deselect all");
    public string ColName => T("Nome File / URL", "File Name / URL");
    public string ColNameSortTip => T("Ordina per nome file", "Sort by file name");
    public string ColCategory => T("Categoria", "Category");
    public string ColCategorySortTip => T("Ordina per categoria", "Sort by category");
    public string ColSize => T("Dimensioni", "Size");
    public string ColSizeSortTip => T("Ordina per dimensioni", "Sort by size");
    public string ColStatus => T("Velocità / Stato", "Speed / Status");
    public string ColStatusSortTip => T("Ordina per velocità / stato", "Sort by speed / status");
    public string ColProgress => T("Progresso / ETA", "Progress / ETA");
    public string ColProgressSortTip => T("Ordina per progresso", "Sort by progress");
    public string ColDate => T("Data", "Date");
    public string ColDateSortTip => T("Ordina per data di aggiunta", "Sort by date added");

    // Empty State
    public string EmptyTitle => T("Nessun download presente", "No downloads yet");
    public string EmptySubtitle => T("Fai clic su 'Nuovo Download' o incolla un URL per iniziare a scaricare.", "Click 'New Download' or paste a URL to start downloading.");

    // Network Interfaces View
    public string NetworkTitle => T("Monitoraggio Schede di Rete (Multi-NIC)", "Network Adapter Monitor (Multi-NIC)");
    public string NetworkSubtitle => T("Visualizza lo stato e controlla le interfacce fisiche e virtuali aggregate nel pool di download resiliente.", "Inspect status and toggle physical and virtual interfaces aggregated in the resilient download pool.");
    public string NetAggregateDl => T("Velocità Download Aggregata", "Aggregate Download Speed");
    public string NetAggregateUl => T("Velocità Upload Aggregata", "Aggregate Upload Speed");
    public string NetVpnProtection => T("Protezione VPN Shield", "VPN Shield Protection");
    public string NetIncludedInPool => T("Incluso nel pool", "Included in pool");

    // Settings Header & Storage Card
    public string SettingsTitle => T("Impostazioni di Getly", "Getly Settings");
    public string SettingsSubtitle => T("Configura cartelle di destinazione, limiti di trasferimento e integrazione di sistema.", "Configure download folders, transfer limits, appearance, and Windows integration.");
    public string CardStorageTitle => T("Download & Percorsi", "Downloads & Paths");
    public string DefaultDownloadDirLabel => T("Cartella predefinita per i download", "Default download folder");
    public string BtnBrowse => T("Sfoglia...", "Browse...");
    public string BtnOpenFolder => T("Apri cartella", "Open folder");
    public string ConcurrentChunksLabel => T("Connessioni concorrenti per file (Chunk)", "Concurrent connections per file (Chunks)");
    public string ConcurrentChunksDesc => T("Numero di stream TCP paralleli utilizzati per scaricare ciascun file segmentato.", "Number of parallel TCP streams used to download each segmented file.");
    public string ToggleRequireConfirm => T("Richiedi conferma prima di avviare il download (WaitingConfirmation)", "Ask confirmation before starting downloads (WaitingConfirmation)");
    public string ConfirmThresholdLabel => T("Soglia dimensione per richiesta conferma (MB)", "File size threshold for confirmation (MB)");
    public string ConfirmThresholdDesc => T("I download superiori a questa soglia richiederanno conferma manuale.", "Downloads larger than this threshold will require manual confirmation.");
    public string ToggleAutoCategorize => T("Smista automaticamente i download in sottocartelle per categoria (Video, Compressi, Documenti, ecc.)", "Automatically organize downloads into category subfolders (Video, Archives, Documents, etc.)");

    // Bandwidth & VPN Card
    public string CardNetworkSecurityTitle => T("Banda e Sicurezza di Rete", "Bandwidth & Network Security");
    public string SpeedLimitLabel => T("Limitatore velocità globale (KB/s, 0 = Illimitata)", "Global speed limit (KB/s, 0 = Unlimited)");
    public string SpeedLimitDesc => T("KB/s (imposta 0 per sfruttare la massima banda di rete disponibile).", "KB/s (set 0 to use full available network bandwidth).");
    public string ToggleVpnShield => T("Protezione automatica VPN Shield (Kill-Switch per VPN)", "Automatic VPN Shield protection (VPN Kill-Switch)");
    public string ToggleWarnTorrentNoVpn => T("Avviso di sicurezza per Torrent senza VPN", "Security warning for Torrents without VPN");
    public string WarnTorrentNoVpnDesc => T("Mostra un avviso di sicurezza prima di negoziare o aggiungere download Torrent o Magnet se non è connessa una VPN attiva, per proteggere il tuo indirizzo IP pubblico.", "Show a security warning before negotiating or adding Torrent/Magnet downloads without an active VPN connection, protecting your public IP.");

    // Appearance, Language & Accent Card
    public string CardAppearanceTitle => T("Aspetto & Tema", "Appearance & Theme");
    public string AppThemeLabel => T("Tema dell'applicazione", "Application theme");
    public string AppThemeDesc => T("Scegli se sincronizzare il tema con le impostazioni di Windows oppure forzare il tema Scuro o Chiaro.", "Sync theme with Windows settings or force Dark or Light mode.");
    public string ThemeSystemLabel => T("Segui sistema", "Follow system");
    public string ThemeDarkLabel => T("Tema Scuro (Dark)", "Dark theme");
    public string ThemeLightLabel => T("Tema Chiaro (Light)", "Light theme");
    public string AppLanguageLabel => T("Lingua interfaccia", "Interface language");
    public string AppLanguageDesc => T("Cambia la lingua di Getly in tempo reale tra Italiano e Inglese.", "Switch Getly UI language live between Italian and English.");
    public string AccentColorLabel => T("Colore accento", "Accent color");
    public string AccentColorDesc => T("Personalizza il colore principale dell'interfaccia, dei pulsanti e degli indicatori di navigazione in tempo reale.", "Customize the primary interface, button, and navigation indicator color in real time.");
    public string AccentOcean => T("Blu Ciano", "Ocean Blue");
    public string AccentIndigo => T("Indaco", "Indigo");
    public string AccentEmerald => T("Smeraldo", "Emerald");
    public string AccentAmber => T("Ambra", "Amber");
    public string AccentRose => T("Corallo", "Coral");
    public string AccentSystem => "Windows";

    // Browser Extension & System Cards
    public string CardExtensionTitle => T("Estensione Browser & Sniffer Flussi", "Browser Extension & Stream Sniffer");
    public string CardExtensionDesc => T("Installa l'estensione Getly nel tuo browser per intercettare automaticamente i download dal web, catturare video protetti HLS/m3u8 e musica/audio in riproduzione con un click.", "Install the Getly browser extension to capture web downloads automatically and grab HLS/m3u8 videos or playing audio in one click.");
    public string BtnInstallExtension => T("Installa nel Browser Predefinito", "Install in Default Browser");
    public string BtnOpenExtensionFolder => T("Apri Cartella Estensione", "Open Extension Folder");
    public string CardSystemTitle => T("Integrazione con Windows", "Windows Integration");
    public string ToggleAutostart => T("Avvia Getly all'avvio del sistema", "Launch Getly when Windows starts");
    public string ToggleFloatingWindow => T("Mostra finestra mini galleggiante durante i download in background", "Show floating mini window during background downloads");
    public string ToggleMinimizeToTray => T("Minimizza nella System Tray alla chiusura ('X')", "Minimize to System Tray when closing ('X')");
    public string BtnApplySettings => T("Applica Impostazioni", "Apply Settings");

    // Status Bar & Common Statuses
    public string StatusTotalLabel => T("Totale:", "Total:");
    public string StatusReady => T("Pronto", "Ready");
    public string StatusLoading => T("Caricamento download...", "Loading downloads...");
    public string SettingsAppliedSuccess => T("Impostazioni applicate con successo.", "Settings applied successfully.");
    public string VpnShieldActive => T("VPN Shield Attivo (Kill-Switch)", "VPN Shield Active (Kill-Switch)");
    public string VpnShieldActiveShort => T("VPN Shield Attivo", "VPN Shield Active");
    public string VpnShieldInactive => T("VPN Shield Disattivo", "VPN Shield Inactive");
    public string DetectingNetworks => T("Rilevamento reti in corso...", "Detecting networks...");

    // Add Download Dialog
    public string AddDialogTitle => T("Nuovo Download", "New Download");
    public string AddDialogPrimary => T("Avvia Download", "Start Download");
    public string AddDialogCancel => T("Annulla", "Cancel");
    public string AddDialogPrompt => T("Inserisci l'URL HTTP/HTTPS, link Magnet o seleziona un file .torrent:", "Enter HTTP/HTTPS URL, Magnet link, or choose a .torrent file:");
    public string AddDialogPlaceholder => T("Incolla URL HTTP/HTTPS, Magnet o .torrent...", "Paste HTTP/HTTPS URL, Magnet or .torrent...");
    public string AddDialogBrowseTorrent => T("Sfoglia .torrent...", "Browse .torrent...");

    // Context Menu Integrity & Redownload
    public string MenuRedownload => T("Riscarica file", "Redownload file");
    public string MenuVerifyIntegrity => T("Verifica integrità", "Verify integrity");

    // Auto-Update Settings & Banner
    public string CardUpdatesTitle => T("Aggiornamenti automatici", "Automatic Updates");
    public string CurrentVersionLabel => T("Versione installata:", "Installed version:");
    public string ToggleAutoCheckUpdates => T("Controlla automaticamente nuovi aggiornamenti all'avvio", "Automatically check for updates at startup");
    public string BtnCheckUpdates => T("Controlla aggiornamenti", "Check for updates");
    public string BtnUpdateNow => T("Aggiorna e riavvia", "Update & Restart");
    public string UpdateChecking => T("Controllo aggiornamenti in corso...", "Checking for updates...");
    public string UpdateUpToDate => T("Getly è già aggiornato all'ultima versione.", "Getly is already up to date.");
    public string UpdateAvailableTitle => T("Aggiornamento disponibile", "Update available");
    public string UpdateDownloading => T("Download aggiornamento in corso...", "Downloading update...");
    public string UpdateDevModeNote => T("Aggiornamento automatico attivo nella versione installata con Setup.", "Automatic updates are active in Setup-installed builds.");
}
