import Foundation
import Observation
import SwiftUI
import UIKit
import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

private final class WebViewHolder: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    weak var tab: BrowserTab?
    private let onDirectDownload: @MainActor (DetectedMedia) -> Void
    private var observations: [NSKeyValueObservation] = []

    init(tab: BrowserTab, onDirectDownload: @escaping @MainActor (DetectedMedia) -> Void) {
        self.tab = tab
        self.onDirectDownload = onDirectDownload

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = tab.requestDesktopSite ? .desktop : .mobile

        let userScript = WKUserScript(
            source: SnifferScript.injectionSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(userScript)

        self.webView = WKWebView(frame: .zero, configuration: config)
        self.webView.allowsBackForwardNavigationGestures = true
        self.webView.scrollView.keyboardDismissMode = .interactive

        super.init()

        let weakHandler = WeakScriptMessageHandler(self)
        config.userContentController.add(weakHandler, name: SnifferScript.messageHandlerName)
        self.webView.navigationDelegate = self
        self.webView.uiDelegate = self
        setupObservations()

        if let url = tab.currentURL {
            self.webView.load(URLRequest(url: url))
        }
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    private func setupObservations() {
        observations.append(webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.tab?.estimatedProgress = wv.estimatedProgress
            }
        })
        observations.append(webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.tab?.isLoading = wv.isLoading
                self?.tab?.canGoBack = wv.canGoBack
                self?.tab?.canGoForward = wv.canGoForward
            }
        })
        observations.append(webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                if let title = wv.title, !title.isEmpty {
                    self?.tab?.title = title
                }
            }
        })
        observations.append(webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor [weak self] in
                self?.tab?.currentURL = wv.url
                if let abs = wv.url?.absoluteString {
                    self?.tab?.urlString = abs
                }
            }
        })
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == SnifferScript.messageHandlerName,
              let dict = message.body as? [String: Any],
              let rawUrl = dict["url"] as? String,
              let url = URL(string: rawUrl) else {
            return
        }

        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mimeType = (dict["mimeType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCat = (dict["category"] as? String) ?? ""
        let explicitCategory = MediaCategory(rawValue: rawCat)
        let contentLenNum = (dict["contentLength"] as? NSNumber)?.int64Value ?? 0
        let sourceKind = (dict["sourceKind"] as? String) ?? "sniffer"
        let referer = (dict["referer"] as? String) ?? webView.url?.absoluteString
        let ua = webView.value(forKey: "userAgent") as? String

        Task { @MainActor [weak self] in
            guard let self, let tab = self.tab else { return }
            let cookies = await self.extractCookies(for: url)
            let item = DetectedMedia(
                url: url,
                title: title,
                category: explicitCategory,
                mimeType: mimeType?.isEmpty == true ? nil : mimeType,
                contentLength: contentLenNum > 0 ? contentLenNum : nil,
                sourceKind: sourceKind,
                referer: referer,
                userAgent: ua,
                cookieHeader: cookies.isEmpty ? nil : cookies
            )
            tab.addDetectedMedia(item)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            if let current = webView.url, let prev = self?.tab?.currentURL,
               current.host != prev.host || current.path != prev.path {
                self?.tab?.clearDetectedMedia()
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let desktopPref = tab?.requestDesktopSite {
            webView.configuration.defaultWebpagePreferences.preferredContentMode = desktopPref ? .desktop : .mobile
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard let url = navigationResponse.response.url else {
            decisionHandler(.allow)
            return
        }

        let http = navigationResponse.response as? HTTPURLResponse
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        let contentDisposition = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        let isAttachment = contentDisposition.contains("attachment")
        let cannotDisplay = !navigationResponse.canShowMIMEType

        let isDownloadableStream = mime.hasPrefix("video/") || mime.hasPrefix("audio/") ||
            mime.contains("application/zip") || mime.contains("application/octet-stream") ||
            mime.contains("application/x-apple-diskimage") || mime.contains("application/epub")

        if navigationResponse.isForMainFrame && (isAttachment || cannotDisplay || (isDownloadableStream && mime != "text/html")) {
            let suggestedName = navigationResponse.response.suggestedFilename
            let expectedLength = navigationResponse.response.expectedContentLength
            let referer = webView.url?.absoluteString
            let ua = webView.value(forKey: "userAgent") as? String

            Task { @MainActor [weak self] in
                guard let self else { return }
                let cookies = await self.extractCookies(for: url)
                let media = DetectedMedia(
                    url: url,
                    title: suggestedName,
                    filename: suggestedName,
                    mimeType: mime.isEmpty ? nil : mime,
                    contentLength: expectedLength > 0 ? expectedLength : nil,
                    sourceKind: "navigation",
                    referer: referer,
                    userAgent: ua,
                    cookieHeader: cookies.isEmpty ? nil : cookies
                )
                self.tab?.addDetectedMedia(media)
                self.onDirectDownload(media)
            }
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    // Handle target="_blank" links cleanly inside the same tab
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    @MainActor
    func extractCookies(for url: URL) async -> String {
        let allCookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard let host = url.host?.lowercased() else { return "" }
        let matched = allCookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                return host == bare || host.hasSuffix(".\(bare)")
            }
            return host == domain
        }
        return matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

@MainActor
@Observable
public final class BrowserController {
    public var tabs: [BrowserTab] = []
    public var activeTabID: UUID
    public var toastMessage: String?

    @ObservationIgnored private var holders: [UUID: WebViewHolder] = [:]

    public var activeTab: BrowserTab {
        if let found = tabs.first(where: { $0.id == activeTabID }) {
            return found
        }
        if let first = tabs.first {
            activeTabID = first.id
            return first
        }
        let created = BrowserTab(
            url: nil,
            title: AppSettings.shared.l10n.newTab,
            requestDesktopSite: AppSettings.shared.requestDesktopSite
        )
        tabs.append(created)
        activeTabID = created.id
        return created
    }

    public init() {
        let initial = BrowserTab(
            url: nil,
            title: AppSettings.shared.l10n.newTab,
            requestDesktopSite: AppSettings.shared.requestDesktopSite
        )
        self.tabs = [initial]
        self.activeTabID = initial.id
    }

    fileprivate func holder(for tab: BrowserTab) -> WebViewHolder {
        if let existing = holders[tab.id] {
            return existing
        }
        let holder = WebViewHolder(tab: tab) { [weak self] media in
            DownloadEngine.shared.enqueue(media: media)
            let msg = AppSettings.shared.l10n.isEnglish
                ? "Download started: \(media.filename)"
                : "Download avviato: \(media.filename)"
            self?.showToast(msg)
        }
        holders[tab.id] = holder
        return holder
    }

    public func navigate(to input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetURL: URL?
        if trimmed.contains("://"), let direct = URL(string: trimmed), direct.host != nil {
            targetURL = direct
        } else if !trimmed.contains(" "), trimmed.contains(".") {
            targetURL = URL(string: "https://\(trimmed)")
        } else {
            targetURL = AppSettings.shared.searchEngine.searchURL(for: trimmed)
        }

        guard let url = targetURL else { return }
        let tab = activeTab
        tab.clearDetectedMedia()
        tab.currentURL = url
        tab.urlString = url.absoluteString
        let wv = holder(for: tab).webView
        wv.load(URLRequest(url: url))
    }

    public func goBack() {
        holder(for: activeTab).webView.goBack()
    }

    public func goForward() {
        holder(for: activeTab).webView.goForward()
    }

    public func reloadOrStop() {
        let tab = activeTab
        let wv = holder(for: tab).webView
        if tab.isLoading {
            wv.stopLoading()
        } else if let url = tab.currentURL {
            if wv.url != nil {
                wv.reload()
            } else {
                wv.load(URLRequest(url: url))
            }
        }
    }

    public func toggleDesktopMode() {
        let tab = activeTab
        tab.requestDesktopSite.toggle()
        let wv = holder(for: tab).webView
        wv.configuration.defaultWebpagePreferences.preferredContentMode = tab.requestDesktopSite ? .desktop : .mobile
        if wv.url != nil {
            wv.reload()
        }
    }

    public func openNewTab(url: URL? = nil, select: Bool = true) {
        let newTab = BrowserTab(
            url: url,
            title: AppSettings.shared.l10n.newTab,
            requestDesktopSite: AppSettings.shared.requestDesktopSite
        )
        tabs.append(newTab)
        if select {
            activeTabID = newTab.id
        }
        if let url {
            holder(for: newTab).webView.load(URLRequest(url: url))
        }
    }

    public func closeTab(id: UUID) {
        holders.removeValue(forKey: id)
        tabs.removeAll { $0.id == id }
        if tabs.isEmpty {
            let fresh = BrowserTab(
                url: nil,
                title: AppSettings.shared.l10n.newTab,
                requestDesktopSite: AppSettings.shared.requestDesktopSite
            )
            tabs.append(fresh)
            activeTabID = fresh.id
        } else if activeTabID == id {
            activeTabID = tabs.last!.id
        }
    }

    public func rescanActivePage() {
        let wv = holder(for: activeTab).webView
        wv.evaluateJavaScript("window.__getlyRescan && window.__getlyRescan();")
    }

    public func refreshCookies(for media: DetectedMedia) async -> DetectedMedia {
        var copy = media
        let cookies = await holder(for: activeTab).extractCookies(for: media.url)
        if !cookies.isEmpty {
            copy.cookieHeader = cookies
        }
        return copy
    }

    public func exportCurrentPageAsPDF() async -> DownloadTaskItem? {
        let tab = activeTab
        let wv = holder(for: tab).webView
        do {
            let data = try await wv.pdf()
            let title = tab.title.isEmpty ? (tab.currentURL?.host ?? "Pagina") : tab.title
            let saved = DownloadEngine.shared.saveGeneratedPDF(data: data, title: title)
            let msg = AppSettings.shared.l10n.isEnglish ? "PDF saved: \(saved.filename)" : "PDF salvato: \(saved.filename)"
            showToast(msg)
            return saved
        } catch {
            showToast(error.localizedDescription)
            return nil
        }
    }

    public func saveCurrentPageArticleText() async -> DownloadTaskItem? {
        let wv = holder(for: activeTab).webView
        do {
            let raw = try await wv.evaluateJavaScript(SnifferScript.extractArticleScript)
            if let dict = raw as? [String: Any],
               let markdown = dict["markdown"] as? String {
                let title = (dict["title"] as? String) ?? activeTab.title
                let saved = DownloadEngine.shared.saveArticleText(markdown: markdown, title: title)
                let msg = AppSettings.shared.l10n.isEnglish ? "Article saved: \(saved.filename)" : "Testo salvato: \(saved.filename)"
                showToast(msg)
                return saved
            }
        } catch {
            showToast(error.localizedDescription)
        }
        return nil
    }

    public func clearAllWebsiteData() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
        for tab in tabs {
            tab.clearDetectedMedia()
        }
        showToast(AppSettings.shared.l10n.browserCacheCleared)
    }

    public func showToast(_ text: String) {
        toastMessage = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self?.toastMessage == text {
                self?.toastMessage = nil
            }
        }
    }
}

public struct WebViewContainer: UIViewRepresentable {
    public let controller: BrowserController
    public let tab: BrowserTab

    public init(controller: BrowserController, tab: BrowserTab) {
        self.controller = controller
        self.tab = tab
    }

    public func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        attachWebView(to: container)
        return container
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        attachWebView(to: uiView)
    }

    private func attachWebView(to container: UIView) {
        let targetWebView = controller.holder(for: tab).webView
        if targetWebView.superview === container {
            return
        }
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
        targetWebView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(targetWebView)
        NSLayoutConstraint.activate([
            targetWebView.topAnchor.constraint(equalTo: container.topAnchor),
            targetWebView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            targetWebView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            targetWebView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
    }
}
