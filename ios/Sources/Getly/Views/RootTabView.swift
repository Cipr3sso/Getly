import SwiftUI

public struct RootTabView: View {
    private var settings: AppSettings { AppSettings.shared }
    private var engine: DownloadEngine { DownloadEngine.shared }
    @State private var controller = BrowserController()

    public init() {}

    public var body: some View {
        let l10n = settings.l10n
        TabView {
            BrowserContainerView(controller: controller)
                .tabItem {
                    Label(l10n.tabBrowser, systemImage: "safari.fill")
                }

            DownloadsListView()
                .tabItem {
                    Label(l10n.tabDownloads, systemImage: "arrow.down.circle.fill")
                }
                .badge(engine.activeCount + TorrentManager.shared.activeCount)

            SettingsView(controller: controller)
                .tabItem {
                    Label(l10n.tabSettings, systemImage: "gearshape.fill")
                }
        }
        .tint(settings.accentPalette.primaryColor)
        .preferredColorScheme(settings.colorScheme)
    }
}
