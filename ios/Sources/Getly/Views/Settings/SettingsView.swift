import SwiftUI

public struct SettingsView: View {
    @Bindable private var settings = AppSettings.shared
    public let controller: BrowserController
    @State private var showClearedAlert = false
    @State private var storageUsedBytes: Int64 = 0

    private var l10n: L10n { settings.l10n }

    public init(controller: BrowserController) {
        self.controller = controller
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(l10n.sectionAppearance) {
                    Picker(l10n.labelLanguage, selection: $settings.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    Picker(l10n.labelTheme, selection: $settings.theme) {
                        ForEach(AppTheme.allCases) { theme in
                            Text(theme.title(for: settings.language)).tag(theme)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text(l10n.labelAccent)
                            .font(.subheadline)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(AccentPalette.allCases) { palette in
                                    let selected = settings.accentPalette == palette
                                    VStack(spacing: 5) {
                                        Circle()
                                            .fill(palette.gradient)
                                            .frame(width: 34, height: 34)
                                            .overlay(
                                                Circle()
                                                    .stroke(Color.primary, lineWidth: selected ? 2.5 : 0)
                                                    .padding(-3)
                                            )
                                        Text(palette.title(for: settings.language))
                                            .font(.caption2.weight(selected ? .bold : .regular))
                                            .foregroundStyle(selected ? .primary : .secondary)
                                    }
                                    .onTapGesture {
                                        settings.accentPalette = palette
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section(l10n.sectionEngine) {
                    Stepper(value: $settings.maxConnectionsPerDownload, in: 1...8) {
                        HStack {
                            Text(l10n.labelConnections)
                            Spacer()
                            Text("\(settings.maxConnectionsPerDownload)")
                                .fontWeight(.semibold)
                                .foregroundStyle(settings.accentPalette.primaryColor)
                        }
                    }

                    Toggle(l10n.labelBackground, isOn: $settings.useBackgroundSession)
                }

                Section(l10n.sectionTorrentVPN) {
                    HStack {
                        Label(
                            l10n.labelVPNStatus,
                            systemImage: VPNMonitor.shared.isVPNConnected ? "lock.shield.fill" : "exclamationmark.shield"
                        )
                        .foregroundStyle(VPNMonitor.shared.isVPNConnected ? Color(hex: 0x10B981) : .orange)
                        Spacer()
                        Text(
                            VPNMonitor.shared.isVPNConnected
                                ? "\(l10n.vpnActive) (\(VPNMonitor.shared.activeInterfaceName ?? "tunnel"))"
                                : l10n.vpnInactive
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    }

                    Toggle(l10n.labelRequireVPN, isOn: $settings.requireVPNForTorrents)

                    Button(l10n.refreshVPN) {
                        _ = VPNMonitor.shared.refreshStatus()
                    }
                }

                Section(l10n.sectionBrowser) {
                    Picker(l10n.labelSearchEngine, selection: $settings.searchEngine) {
                        ForEach(SearchEngine.allCases) { eng in
                            Text(eng.displayName).tag(eng)
                        }
                    }

                    Toggle(l10n.labelDesktopDefault, isOn: $settings.requestDesktopSite)

                    Button(role: .destructive) {
                        Task {
                            await controller.clearAllWebsiteData()
                            showClearedAlert = true
                        }
                    } label: {
                        Text(l10n.clearBrowserCache)
                    }
                }

                Section(l10n.sectionStorage) {
                    HStack {
                        Text(l10n.isEnglish ? "Downloaded files size" : "Spazio occupato")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: storageUsedBytes, countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                    Text(l10n.filesAppNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(l10n.settingsTitle)
            .onAppear {
                storageUsedBytes = FileStorageManager.shared.totalDownloadedBytes()
            }
            .alert("Getly", isPresented: $showClearedAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(l10n.browserCacheCleared)
            }
        }
        .tint(settings.accentPalette.primaryColor)
    }
}
