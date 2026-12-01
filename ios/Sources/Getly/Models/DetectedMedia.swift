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
        detectedAt: Date = Date()
    ) {
        self.id = DetectedMedia.canonicalKey(for: url)
        self.url = url
        let resolvedCategory = category ?? DetectedMedia.inferCategory(url: url, mimeType: mimeType)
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
        self.detectedAt = detectedAt

        let derivedFilename = DetectedMedia.deriveFilename(url: url, explicit: filename, category: resolvedCategory, isHLS: hlsDetected)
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

    public static func inferCategory(url: URL, mimeType: String?) -> MediaCategory {
        let mime = mimeType?.lowercased() ?? ""
        if mime.hasPrefix("video/") || mime.contains("mpegurl") || mime.contains("dash+xml") {
            return .video
        }
        if mime.hasPrefix("audio/") {
            return .audio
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

    public static func deriveFilename(url: URL, explicit: String?, category: MediaCategory, isHLS: Bool) -> String {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        let last = url.lastPathComponent
        if !last.isEmpty && last != "/" {
            let clean = last.removingPercentEncoding ?? last
            if isHLS && clean.lowercased().hasSuffix(".m3u8") {
                return String(clean.dropLast(5)) + ".mp4"
            }
            if clean.contains(".") {
                return clean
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
            return "HLS .m3u8"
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
