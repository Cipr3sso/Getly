import Foundation
import SwiftUI

public enum MediaCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case video
    case audio
    case document
    case image
    case page

    public var id: String { rawValue }

    public var folderName: String {
        switch self {
        case .video: return "Video"
        case .audio: return "Audio"
        case .document: return "Documents"
        case .image: return "Images"
        case .page: return "Pages"
        }
    }

    public var symbolName: String {
        switch self {
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .document: return "doc.fill"
        case .image: return "photo.fill"
        case .page: return "doc.richtext.fill"
        }
    }

    public var badgeColor: Color {
        switch self {
        case .video: return Color(hex: 0x2563EB)
        case .audio: return Color(hex: 0x059669)
        case .document: return Color(hex: 0xD97706)
        case .image: return Color(hex: 0x06B6D4)
        case .page: return Color(hex: 0x4F46E5)
        }
    }

    public func title(for lang: AppLanguage) -> String {
        switch self {
        case .video: return lang == .en ? "Video" : "Video"
        case .audio: return lang == .en ? "Audio" : "Audio"
        case .document: return lang == .en ? "Files" : "File"
        case .image: return lang == .en ? "Images" : "Immagini"
        case .page: return lang == .en ? "Page / PDF" : "Pagina / PDF"
        }
    }
}

public struct HLSVariant: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let url: URL
    public let resolution: String?
    public let bandwidth: Int?
    public let label: String

    public init(url: URL, resolution: String? = nil, bandwidth: Int? = nil, label: String? = nil) {
        self.id = url.absoluteString
        self.url = url
        self.resolution = resolution
        self.bandwidth = bandwidth
        if let label, !label.isEmpty {
            self.label = label
        } else if let resolution, let bandwidth {
            self.label = "\(resolution) • \(max(1, bandwidth / 1000)) kbps"
        } else if let resolution {
            self.label = resolution
        } else if let bandwidth {
            self.label = "\(max(1, bandwidth / 1000)) kbps"
        } else {
            self.label = "Auto"
        }
    }
}

public struct DetectedMedia: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let url: URL
    public var title: String
    public var filename: String
    public var category: MediaCategory
    public var mimeType: String?
    public var contentLength: Int64?
    public var sourceKind: String
    public var referer: String?
    public var userAgent: String?
    public var cookieHeader: String?
    public var isHLS: Bool
    public var hlsVariants: [HLSVariant]
    public var qualityLabel: String?
    public var pairedAudioURL: URL?
    public var youtubeVideoID: String?
    public let detectedAt: Date

    public init(
        url: URL,
        title: String? = nil,
        filename: String? = nil,
        category: MediaCategory? = nil,
        mimeType: String? = nil,
        contentLength: Int64? = nil,
        sourceKind: String = "sniffer",
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil,
        isHLS: Bool? = nil,
        hlsVariants: [HLSVariant] = [],
        qualityLabel: String? = nil,
        pairedAudioURL: URL? = nil,
        youtubeVideoID: String? = nil,
        detectedAt: Date = Date()
    ) {
        self.id = DetectedMedia.canonicalKey(for: url)
        self.url = url
        let resolvedCategory = category ?? DetectedMedia.inferCategory(url: url, mimeType: mimeType, referer: referer)
        self.category = resolvedCategory
        self.mimeType = mimeType
        self.contentLength = contentLength
        self.sourceKind = sourceKind
        self.referer = referer
        self.userAgent = userAgent
        self.cookieHeader = cookieHeader

        let hlsDetected = isHLS ?? DetectedMedia.looksLikeHLS(url: url, mimeType: mimeType)
        self.isHLS = hlsDetected
        self.hlsVariants = hlsVariants
        self.qualityLabel = qualityLabel
        self.pairedAudioURL = pairedAudioURL
        self.youtubeVideoID = youtubeVideoID
        self.detectedAt = detectedAt

        let derivedFilename = DetectedMedia.deriveFilename(
            url: url,
            explicit: filename,
            title: title,
            category: resolvedCategory,
            isHLS: hlsDetected
        )
        self.filename = derivedFilename
        self.title = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : derivedFilename
    }

    public static func canonicalKey(for url: URL) -> String {
        guard var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        comp.fragment = nil
        return comp.string ?? url.absoluteString
    }

    public static func looksLikeHLS(url: URL, mimeType: String?) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || ext == "m3u" {
            return true
        }
        let lowerPath = url.absoluteString.lowercased()
        if lowerPath.contains(".m3u8") {
            return true
        }
        if let mime = mimeType?.lowercased(),
           mime.contains("mpegurl") || mime.contains("vnd.apple.mpegurl") {
            return true
        }
        return false
    }

    public static func inferCategory(url: URL, mimeType: String?, referer: String? = nil) -> MediaCategory {
        let mime = mimeType?.lowercased() ?? ""
        if mime.hasPrefix("audio/") {
            return .audio
        }

        let host = (url.host ?? "").lowercased()
        let fullURL = url.absoluteString.lowercased()
        let ref = (referer ?? "").lowercased()
        let isAudioPlatform =
            host.contains("soundcloud.com") || host.contains("sndcdn.com") || host.contains("soundcloud.cloud") ||
            host.contains("bandcamp.com") || host.contains("mixcloud.com") ||
            ref.contains("soundcloud.com") || ref.contains("bandcamp.com") || ref.contains("mixcloud.com") ||
            fullURL.contains("hls-media") || fullURL.contains("hls-opus") ||
            fullURL.contains("/aac_") || fullURL.contains("/mp3_")

        if isAudioPlatform && (
            looksLikeHLS(url: url, mimeType: mimeType) ||
            mime.contains("mpegurl") ||
            mime.contains("mp4") ||
            mime.contains("octet-stream")
        ) {
            return .audio
        }

        if mime.hasPrefix("video/") || mime.contains("mpegurl") || mime.contains("dash+xml") {
            return .video
        }
        if mime.hasPrefix("image/") {
            return .image
        }
        if mime.contains("pdf") || mime.contains("zip") || mime.contains("archive") ||
            mime.contains("octet-stream") || mime.contains("epub") || mime.contains("msword") ||
            mime.contains("officedocument") {
            return .document
        }

        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov", "webm", "mkv", "avi", "m3u8", "mpd", "ts", "flv"].contains(ext) {
            return .video
        }
        if ["mp3", "m4a", "aac", "flac", "ogg", "wav", "opus", "weba"].contains(ext) {
            return .audio
        }
        if ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "avif", "bmp", "svg"].contains(ext) {
            return .image
        }
        if ["pdf", "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "epub", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "ipa", "apk", "dmg", "iso", "txt", "md", "csv", "json"].contains(ext) {
            return .document
        }
        return .document
    }

    private static let genericStreamStems: Set<String> = [
        "playlist", "index", "master", "manifest", "chunklist", "stream", "media", "audio", "video"
    ]

    public static func cleanTrackTitle(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - SoundCloud", " | SoundCloud", " on SoundCloud"] {
            if let range = cleaned.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) {
                cleaned.removeSubrange(range)
            }
        }
        if cleaned.lowercased().hasPrefix("stream ") {
            cleaned = String(cleaned.dropFirst("stream ".count))
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func deriveFilename(
        url: URL,
        explicit: String?,
        title: String? = nil,
        category: MediaCategory,
        isHLS: Bool
    ) -> String {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let defaultHLSExt = (category == .audio) ? "m4a" : "mp4"
        let last = url.lastPathComponent
        let cleanLast = (last.removingPercentEncoding ?? last).trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = URL(fileURLWithPath: cleanLast).deletingPathExtension().lastPathComponent.lowercased()
        let isGenericName = cleanLast.isEmpty || cleanLast == "/" || genericStreamStems.contains(stem)

        if isGenericName, let rawTitle = title {
            let cleanedTitle = cleanTrackTitle(rawTitle)
            if !cleanedTitle.isEmpty {
                let ext: String
                if category == .audio {
                    ext = cleanLast.lowercased().hasSuffix(".mp3") ? "mp3" : "m4a"
                } else if isHLS {
                    ext = "mp4"
                } else {
                    let pathExt = url.pathExtension
                    if !pathExt.isEmpty && pathExt.count <= 5 {
                        ext = pathExt
                    } else {
                        switch category {
                        case .video: ext = "mp4"
                        case .audio: ext = "m4a"
                        case .image: ext = "jpg"
                        case .page: ext = "pdf"
                        case .document: ext = "bin"
                        }
                    }
                }
                return "\(cleanedTitle).\(ext)"
            }
        }

        if !cleanLast.isEmpty && cleanLast != "/" {
            if isHLS && cleanLast.lowercased().hasSuffix(".m3u8") {
                return String(cleanLast.dropLast(5)) + ".\(defaultHLSExt)"
            }
            if cleanLast.contains(".") {
                return cleanLast
            }
        }
        let host = url.host ?? "getly"
        switch category {
        case .video: return isHLS ? "\(host)_stream.mp4" : "\(host)_video.mp4"
        case .audio: return "\(host)_audio.m4a"
        case .image: return "\(host)_image.jpg"
        case .page: return "\(host)_page.pdf"
        case .document: return "\(host)_file.bin"
        }
    }

    public var formattedSize: String? {
        guard let bytes = contentLength, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public var formatBadge: String {
        if let q = qualityLabel, !q.isEmpty {
            return q
        }
        if isHLS {
            return category == .audio ? "HLS Audio" : "HLS .m3u8"
        }
        let ext = url.pathExtension.uppercased()
        if !ext.isEmpty && ext.count <= 5 {
            return ext
        }
        let fileExt = URL(fileURLWithPath: filename).pathExtension.uppercased()
        if !fileExt.isEmpty && fileExt.count <= 5 {
            return fileExt
        }
        if let mime = mimeType?.lowercased() {
            if mime.contains("mp4") { return "MP4" }
            if mime.contains("webm") { return "WEBM" }
            if mime.contains("mpeg") { return "MP3" }
            if mime.contains("pdf") { return "PDF" }
            if mime.contains("zip") { return "ZIP" }
        }
        return category.folderName.uppercased()
    }
}
