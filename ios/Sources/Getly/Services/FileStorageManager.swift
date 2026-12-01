import Foundation
import Photos

public final class FileStorageManager: @unchecked Sendable {
    public static let shared = FileStorageManager()

    private let fileManager = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public let downloadsRootURL: URL
    public let torrentsRootURL: URL
    public let stateFileURL: URL

    private init() {
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        self.downloadsRootURL = documentsURL.appendingPathComponent("GetlyDownloads", isDirectory: true)
        self.torrentsRootURL = self.downloadsRootURL.appendingPathComponent("Torrents", isDirectory: true)

        let appSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? documentsURL
        let stateDir = appSupportURL.appendingPathComponent("Getly", isDirectory: true)
        self.stateFileURL = stateDir.appendingPathComponent("downloads.json")

        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted]
        self.decoder = JSONDecoder()

        ensureDirectoriesExist()
    }

    public func ensureDirectoriesExist() {
        try? fileManager.createDirectory(at: downloadsRootURL, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: torrentsRootURL, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: stateFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        for category in MediaCategory.allCases {
            let folder = downloadsRootURL.appendingPathComponent(category.folderName, isDirectory: true)
            try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    public func sanitizedFilename(_ raw: String, fallbackExtension: String? = nil) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        var cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: ".")
        }
        if cleaned.isEmpty || cleaned == "." {
            cleaned = "getly_file"
        }

        if let ext = fallbackExtension, !ext.isEmpty,
           URL(fileURLWithPath: cleaned).pathExtension.isEmpty {
            cleaned += ".\(ext)"
        }
        if cleaned.count > 140 {
            let url = URL(fileURLWithPath: cleaned)
            let ext = url.pathExtension
            let base = String(url.deletingPathExtension().lastPathComponent.prefix(120))
            cleaned = ext.isEmpty ? base : "\(base).\(ext)"
        }
        return cleaned
    }

    public func uniqueDestinationURL(category: MediaCategory, filename: String) -> (url: URL, relativePath: String) {
        ensureDirectoriesExist()
        let folderName = category.folderName
        let folderURL = downloadsRootURL.appendingPathComponent(folderName, isDirectory: true)
        let safeName = sanitizedFilename(filename)

        let rawCandidate = folderURL.appendingPathComponent(safeName)
        if !fileManager.fileExists(atPath: rawCandidate.path) {
            return (rawCandidate, "\(folderName)/\(safeName)")
        }

        let base = rawCandidate.deletingPathExtension().lastPathComponent
        let ext = rawCandidate.pathExtension
        for index in 1...999 {
            let numbered = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            let candidate = folderURL.appendingPathComponent(numbered)
            if !fileManager.fileExists(atPath: candidate.path) {
                return (candidate, "\(folderName)/\(numbered)")
            }
        }

        let fallback = "\(UUID().uuidString.prefix(8))_\(safeName)"
        return (folderURL.appendingPathComponent(fallback), "\(folderName)/\(fallback)")
    }

    public func fileURL(for relativePath: String) -> URL {
        downloadsRootURL.appendingPathComponent(relativePath)
    }

    public func deleteFile(relativePath: String?) {
        guard let relativePath, !relativePath.isEmpty else { return }
        let url = fileURL(for: relativePath)
        try? fileManager.removeItem(at: url)
    }

    public func totalDownloadedBytes() -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: downloadsRootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    public func loadTasks() -> [DownloadTaskItem] {
        guard fileManager.fileExists(atPath: stateFileURL.path),
              let data = try? Data(contentsOf: stateFileURL),
              var decoded = try? decoder.decode([DownloadTaskItem].self, from: data) else {
            return []
        }
        // Any task left in "downloading" after app termination resumes cleanly as "paused"
        for i in decoded.indices where decoded[i].status == .downloading || decoded[i].status == .queued {
            decoded[i].status = .paused
            decoded[i].speedBytesPerSec = 0
        }
        return decoded
    }

    public func saveTasks(_ tasks: [DownloadTaskItem]) {
        ensureDirectoriesExist()
        guard let data = try? encoder.encode(tasks) else { return }
        try? data.write(to: stateFileURL, options: [.atomic])
    }

    public func saveToPhotos(url: URL, isVideo: Bool) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "Getly.Photos",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Permesso libreria Foto negato nelle impostazioni di iOS."]
            )
        }

        try await PHPhotoLibrary.shared().performChanges {
            if isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            }
        }
    }
}
