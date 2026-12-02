import Foundation

public enum DownloadStatus: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case completed
    case failed
    case cancelled

    public func label(for lang: AppLanguage) -> String {
        switch self {
        case .queued: return lang == .en ? "Queued" : "In coda"
        case .downloading: return lang == .en ? "Downloading" : "In corso"
        case .paused: return lang == .en ? "Paused" : "In pausa"
        case .completed: return lang == .en ? "Completed" : "Completato"
        case .failed: return lang == .en ? "Failed" : "Errore"
        case .cancelled: return lang == .en ? "Cancelled" : "Annullato"
        }
    }

    public var isTerminal: Bool {
        self == .completed || self == .cancelled
    }
}

public struct DownloadTaskItem: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public var url: URL
    public var filename: String
    public var category: MediaCategory
    public var status: DownloadStatus
    public var totalBytes: Int64
    public var downloadedBytes: Int64
    public var speedBytesPerSec: Double
    public let createdAt: Date
    public var completedAt: Date?
    public var localRelativePath: String?
    public var errorMessage: String?
    public var referer: String?
    public var userAgent: String?
    public var cookieHeader: String?
    public var isHLS: Bool
    public var chunkCount: Int
    public var pairedAudioURL: URL?
    public var youtubeVideoID: String?
    public var qualityLabel: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        filename: String,
        category: MediaCategory,
        status: DownloadStatus = .queued,
        totalBytes: Int64 = 0,
        downloadedBytes: Int64 = 0,
        speedBytesPerSec: Double = 0,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        localRelativePath: String? = nil,
        errorMessage: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil,
        isHLS: Bool = false,
        chunkCount: Int = 1,
        pairedAudioURL: URL? = nil,
        youtubeVideoID: String? = nil,
        qualityLabel: String? = nil
    ) {
        self.id = id
        self.url = url
        self.filename = filename
        self.category = category
        self.status = status
        self.totalBytes = totalBytes
        self.downloadedBytes = downloadedBytes
        self.speedBytesPerSec = speedBytesPerSec
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.localRelativePath = localRelativePath
        self.errorMessage = errorMessage
        self.referer = referer
        self.userAgent = userAgent
        self.cookieHeader = cookieHeader
        self.isHLS = isHLS
        self.chunkCount = chunkCount
        self.pairedAudioURL = pairedAudioURL
        self.youtubeVideoID = youtubeVideoID
        self.qualityLabel = qualityLabel
    }

    public var progress: Double {
        if status == .completed { return 1.0 }
        guard totalBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    public var formattedSize: String {
        let downloaded = ByteCountFormatter.string(fromByteCount: max(0, downloadedBytes), countStyle: .file)
        if totalBytes > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            if status == .completed {
                return total
            }
            return "\(downloaded) / \(total)"
        }
        return downloadedBytes > 0 ? downloaded : "—"
    }

    public var formattedSpeed: String {
        guard status == .downloading, speedBytesPerSec > 10 else { return "" }
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(speedBytesPerSec), countStyle: .file)
        return "\(formatted)/s"
    }

    public var etaText: String {
        guard status == .downloading,
              totalBytes > downloadedBytes,
              speedBytesPerSec > 100 else {
            return ""
        }
        let seconds = Int(Double(totalBytes - downloadedBytes) / speedBytesPerSec)
        if seconds < 60 { return "\(seconds)s" }
        let mins = seconds / 60
        let secs = seconds % 60
        if mins < 60 { return "\(mins)m \(secs)s" }
        let hours = mins / 60
        return "\(hours)h \(mins % 60)m"
    }
}
