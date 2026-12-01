import SwiftUI

public struct BrowserContainerView: View {
    @Bindable public var controller: BrowserController
    @State private var addressInput: String = ""
    @FocusState private var isAddressFocused: Bool
    @State private var showSnifferSheet = false
    @State private var showTabsSheet = false

    private var settings: AppSettings { AppSettings.shared }
    private var l10n: L10n { settings.l10n }
    private var tab: BrowserTab { controller.activeTab }

    public init(controller: BrowserController) {
        self.controller = controller
    }

    private struct QuickBookmark: Identifiable {
        let id = UUID()
        let name: String
        let url: String
        let icon: String
    }

    private let bookmarks: [QuickBookmark] = [
        QuickBookmark(name: "YouTube", url: "https://m.youtube.com", icon: "play.circle.fill"),
        QuickBookmark(name: "DuckDuckGo", url: "https://duckduckgo.com", icon: "magnifyingglass"),
        QuickBookmark(name: "Wikipedia", url: "https://it.wikipedia.org", icon: "book.fill"),
        QuickBookmark(name: "Internet Archive", url: "https://archive.org", icon: "building.columns.fill"),
        QuickBookmark(name: "GitHub", url: "https://github.com", icon: "chevron.left.forwardslash.chevron.right"),
        QuickBookmark(name: "Vimeo", url: "https://vimeo.com", icon: "play.rectangle.fill"),
        QuickBookmark(name: "SoundCloud", url: "https://soundcloud.com", icon: "waveform"),
    ]

    public var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if tab.currentURL == nil {
                    startPageView
                } else {
                    WebViewContainer(controller: controller, tab: tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if tab.isLoading {
                    ProgressView(value: max(0.08, tab.estimatedProgress))
                        .progressViewStyle(.linear)
                        .tint(settings.accentPalette.secondaryColor)
                }

                if let toast = controller.toastMessage {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .shadow(radius: 6)
                        .padding(.top, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomToolbar
        }
        .onChange(of: tab.urlString) { _, newValue in
            if !isAddressFocused {
                addressInput = newValue
            }
        }
        .onChange(of: controller.activeTabID) { _, _ in
            if !isAddressFocused {
                addressInput = controller.activeTab.urlString
            }
        }
        .sheet(isPresented: $showSnifferSheet) {
            SnifferSheetView(controller: controller)
        }
        .sheet(isPresented: $showTabsSheet) {
            TabsOverlayView(controller: controller)
        }
    }

    private var startPageView: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 22)
                            .fill(settings.accentPalette.gradient)
                            .frame(width: 74, height: 74)
                            .shadow(color: settings.accentPalette.primaryColor.opacity(0.35), radius: 12, y: 6)
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 36, weight: .bold))
                            .foregroundStyle(.white)
                    }

                    Text(l10n.startPageTitle)
                        .font(.title2.weight(.bold))

                    Text(l10n.startPageSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .padding(.top, 44)

                VStack(alignment: .leading, spacing: 12) {
                    Text(l10n.quickLinksTitle)
                        .font(.headline)
                        .padding(.horizontal, 20)

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                        ForEach(bookmarks) { item in
                            Button {
                                addressInput = item.url
                                controller.navigate(to: item.url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.icon)
                                        .font(.headline)
                                        .foregroundStyle(settings.accentPalette.primaryColor)
                                        .frame(width: 28)
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(12)
                                .background(Color(.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 32)
        }
        .background(Color(.systemBackground))
    }

    private var bottomToolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: tab.currentURL?.scheme == "https" ? "lock.fill" : "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tab.currentURL?.scheme == "https" ? settings.accentPalette.secondaryColor : .secondary)

                TextField(l10n.addressPlaceholder, text: $addressInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.webSearch)
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .font(.subheadline)
                    .onSubmit {
                        controller.navigate(to: addressInput)
                        isAddressFocused = false
                    }

                if !addressInput.isEmpty && isAddressFocused {
                    Button {
                        addressInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                } else if tab.currentURL != nil {
                    Button {
                        controller.reloadOrStop()
                    } label: {
                        Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(.secondarySystemBackground))
            .clipShape(Capsule())

            HStack {
                Button {
                    controller.goBack()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.title3)
                }
                .disabled(!tab.canGoBack)

                Spacer()

                Button {
                    controller.goForward()
                } label: {
                    Image(systemName: "chevron.forward")
                        .font(.title3)
                }
                .disabled(!tab.canGoForward)

                Spacer()

                // Highlighted Getly Sniffer Pill
                Button {
                    controller.rescanActivePage()
                    showSnifferSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.subheadline.weight(.bold))
                        if !tab.detectedItems.isEmpty {
                            Text("\(tab.detectedItems.count)")
                                .font(.subheadline.weight(.bold))
                        } else {
                            Text(l10n.snifferButtonLabel)
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        tab.detectedItems.isEmpty
                            ? AnyShapeStyle(Color(.secondarySystemBackground))
                            : AnyShapeStyle(settings.accentPalette.gradient)
                    )
                    .foregroundStyle(tab.detectedItems.isEmpty ? Color.primary : Color.white)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    showTabsSheet = true
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary, lineWidth: 1.6)
                            .frame(width: 22, height: 22)
                        Text("\(controller.tabs.count)")
                            .font(.caption2.weight(.bold))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Menu {
                    Button {
                        controller.toggleDesktopMode()
                    } label: {
                        Label(
                            tab.requestDesktopSite ? l10n.mobileSite : l10n.desktopSite,
                            systemImage: tab.requestDesktopSite ? "iphone" : "desktopcomputer"
                        )
                    }

                    Button {
                        controller.rescanActivePage()
                        showSnifferSheet = true
                    } label: {
                        Label(l10n.rescanPage, systemImage: "dot.radiowaves.left.and.right")
                    }

                    if tab.currentURL != nil {
                        Button {
                            Task { _ = await controller.exportCurrentPageAsPDF() }
                        } label: {
                            Label(l10n.exportPDF, systemImage: "doc.richtext")
                        }

                        Button {
                            Task { _ = await controller.saveCurrentPageArticleText() }
                        } label: {
                            Label(l10n.saveArticle, systemImage: "doc.plaintext")
                        }
                    }

                    Divider()

                    Button {
                        controller.openNewTab()
                        addressInput = ""
                    } label: {
                        Label(l10n.newTab, systemImage: "plus.square")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                }
            }
            .padding(.horizontal, 8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}
