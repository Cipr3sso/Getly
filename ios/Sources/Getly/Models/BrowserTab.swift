import Foundation
import Observation

@MainActor
@Observable
public final class BrowserTab: Identifiable {
    public let id: UUID
    public var urlString: String
    public var currentURL: URL?
    public var title: String
    public var isLoading: Bool = false
    public var estimatedProgress: Double = 0
    public var canGoBack: Bool = false
    public var canGoForward: Bool = false
    public var requestDesktopSite: Bool
    public var detectedItems: [DetectedMedia] = []

    public init(
        id: UUID = UUID(),
        url: URL? = nil,
        title: String = "Nuova Scheda",
        requestDesktopSite: Bool = false
    ) {
        self.id = id
        self.currentURL = url
        self.urlString = url?.absoluteString ?? ""
        self.title = title
        self.requestDesktopSite = requestDesktopSite
    }

    public func addDetectedMedia(_ item: DetectedMedia) {
        if let index = detectedItems.firstIndex(where: { $0.id == item.id }) {
            var existing = detectedItems[index]
            if existing.contentLength == nil, let len = item.contentLength {
                existing.contentLength = len
            }
            if existing.mimeType == nil, let mime = item.mimeType {
                existing.mimeType = mime
            }
            if item.title.count > existing.title.count && !item.title.hasPrefix("http") {
                existing.title = item.title
            }
            if existing.cookieHeader == nil, let cookie = item.cookieHeader {
                existing.cookieHeader = cookie
            }
            if existing.hlsVariants.isEmpty && !item.hlsVariants.isEmpty {
                existing.hlsVariants = item.hlsVariants
            }
            if existing.qualityLabel == nil, let q = item.qualityLabel {
                existing.qualityLabel = q
            }
            if existing.pairedAudioURL == nil, let a = item.pairedAudioURL {
                existing.pairedAudioURL = a
            }
            if item.category == .audio && existing.category != .audio {
                existing.category = .audio
            }
            if existing.filename.lowercased().hasPrefix("playlist.") && !item.filename.lowercased().hasPrefix("playlist.") {
                existing.filename = item.filename
            }
            if existing.youtubeVideoID == nil, let ytID = item.youtubeVideoID {
                existing.youtubeVideoID = ytID
            }
            detectedItems[index] = existing
            return
        }
        detectedItems.insert(item, at: 0)
        if detectedItems.count > 120 {
            detectedItems = Array(detectedItems.prefix(120))
        }
    }

    public func clearDetectedMedia() {
        detectedItems.removeAll()
    }

    public func count(for category: MediaCategory) -> Int {
        detectedItems.filter { $0.category == category }.count
    }
}
