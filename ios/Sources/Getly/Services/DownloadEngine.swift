import AVFoundation
import CommonCrypto
import Foundation
import Observation

@MainActor
@Observable
public final class DownloadEngine {
    public static let shared = DownloadEngine()

    public var tasks: [DownloadTaskItem] = []

    public var activeCount: Int {
        tasks.filter { $0.status == .downloading || $0.status == .queued }.count
    }

    public var totalDownloadSpeedBps: Double {
        tasks.filter { $0.status == .downloading }.reduce(0.0) { $0 + $1.speedBytesPerSec }
    }

    @ObservationIgnored private let storage = FileStorageManager.shared
    @ObservationIgnored private var runningJobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var backgroundTasks: [Int: UUID] = [:]
    @ObservationIgnored private var activeBgDownloadTasks: [UUID: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var backgroundCompletionHandler: (@Sendable () -> Void)?
    @ObservationIgnored private let streamRouter = DirectStreamRouter()

    @ObservationIgnored
    private lazy var bgProxy = BackgroundSessionProxy { [weak self] event in
        Task { @MainActor [weak self] in
            self?.handleBackgroundEvent(event)
        }
    }

    @ObservationIgnored
    private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.getly.ios.bgdownloads")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config, delegate: bgProxy, delegateQueue: nil)
    }()

    @ObservationIgnored
    private lazy var foregroundSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: config)
    }()

    @ObservationIgnored
    private lazy var streamingSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: config, delegate: streamRouter, delegateQueue: streamRouter.delegateQueue)
    }()

    private init() {
        self.tasks = storage.loadTasks()
        _ = backgroundSession
        _ = streamingSession
    }

    public func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @Sendable () -> Void) {
        if identifier == "com.getly.ios.bgdownloads" {
            self.backgroundCompletionHandler = completionHandler
            _ = backgroundSession
        } else {
            completionHandler()
        }
    }

    // MARK: - Enqueue API

    @discardableResult
    public func enqueue(media: DetectedMedia, variantURL: URL? = nil) -> DownloadTaskItem {
        let effectiveURL = variantURL ?? media.url
        let isHLS = media.isHLS || DetectedMedia.looksLikeHLS(url: effectiveURL, mimeType: media.mimeType)
        var targetFilename = storage.sanitizedFilename(media.filename)
        if isHLS {
            let lower = targetFilename.lowercased()
            let base = URL(fileURLWithPath: targetFilename).deletingPathExtension().lastPathComponent
            if media.category == .audio {
                let validAudioExts = [".m4a", ".mp3", ".aac", ".opus"]
                if !validAudioExts.contains(where: { lower.hasSuffix($0) }) {
                    targetFilename = "\(base).m4a"
                }
            } else if !lower.hasSuffix(".mp4") && !lower.hasSuffix(".ts") {
                targetFilename = "\(base).mp4"
            }
        }

        let isMuxed = variantURL == nil && media.pairedAudioURL != nil
        let item = DownloadTaskItem(
            url: effectiveURL,
            filename: targetFilename,
            category: media.category,
            status: .queued,
            totalBytes: media.contentLength ?? 0,
            referer: media.referer,
            userAgent: media.userAgent,
            cookieHeader: media.cookieHeader,
            isHLS: isHLS,
            chunkCount: (isHLS || isMuxed) ? AppSettings.shared.maxConnectionsPerDownload : 1,
            pairedAudioURL: variantURL == nil ? media.pairedAudioURL : nil,
            youtubeVideoID: media.youtubeVideoID,
            qualityLabel: media.qualityLabel
        )
        tasks.insert(item, at: 0)
        persist()
        startTask(id: item.id)
        return item
    }

    public func enqueueBatch(items: [DetectedMedia]) {
        for media in items {
            enqueue(media: media)
        }
    }

    @discardableResult
    public func enqueueManualURL(_ rawURL: String) -> DownloadTaskItem? {
        var trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        let media = DetectedMedia(url: url, sourceKind: "manual")
        return enqueue(media: media)
    }

    public func saveGeneratedPDF(data: Data, title: String) -> DownloadTaskItem {
        let baseName = storage.sanitizedFilename(title.isEmpty ? "Pagina" : title, fallbackExtension: "pdf")
        let pdfName = baseName.lowercased().hasSuffix(".pdf") ? baseName : "\(baseName).pdf"
        let dest = storage.uniqueDestinationURL(category: .page, filename: pdfName)
        try? data.write(to: dest.url, options: [.atomic])

        let item = DownloadTaskItem(
            url: dest.url,
            filename: dest.url.lastPathComponent,
            category: .page,
            status: .completed,
            totalBytes: Int64(data.count),
            downloadedBytes: Int64(data.count),
            completedAt: Date(),
            localRelativePath: dest.relativePath
        )
        tasks.insert(item, at: 0)
        persist()
        return item
    }

    public func saveArticleText(markdown: String, title: String) -> DownloadTaskItem {
        let baseName = storage.sanitizedFilename(title.isEmpty ? "Articolo" : title)
        let mdName = baseName.lowercased().hasSuffix(".md") ? baseName : "\(baseName).md"
        let data = Data(markdown.utf8)
        let dest = storage.uniqueDestinationURL(category: .page, filename: mdName)
        try? data.write(to: dest.url, options: [.atomic])

        let item = DownloadTaskItem(
            url: dest.url,
            filename: dest.url.lastPathComponent,
            category: .page,
            status: .completed,
            totalBytes: Int64(data.count),
            downloadedBytes: Int64(data.count),
            completedAt: Date(),
            localRelativePath: dest.relativePath
        )
        tasks.insert(item, at: 0)
        persist()
        return item
    }

    // MARK: - Task Control

    public func pause(taskID: UUID) {
        runningJobs[taskID]?.cancel()
        runningJobs.removeValue(forKey: taskID)

        if let bgTask = activeBgDownloadTasks.removeValue(forKey: taskID) {
            backgroundTasks.removeValue(forKey: bgTask.taskIdentifier)
            bgTask.cancel()
        }

        updateTask(id: taskID) { item in
            if item.status == .downloading || item.status == .queued {
                item.status = .paused
                item.speedBytesPerSec = 0
            }
        }
    }

    public func resume(taskID: UUID) {
        guard let item = tasks.first(where: { $0.id == taskID }),
              item.status == .paused || item.status == .failed else {
            return
        }
        startTask(id: taskID)
    }

    public func retry(taskID: UUID) {
        updateTask(id: taskID) { item in
            item.errorMessage = nil
            item.downloadedBytes = 0
            item.speedBytesPerSec = 0
            item.status = .queued
        }
        startTask(id: taskID)
    }

    public func delete(taskID: UUID, deleteFile: Bool = true) {
        runningJobs[taskID]?.cancel()
        runningJobs.removeValue(forKey: taskID)
        if let bgTask = activeBgDownloadTasks.removeValue(forKey: taskID) {
            backgroundTasks.removeValue(forKey: bgTask.taskIdentifier)
            bgTask.cancel()
        }

        if deleteFile, let item = tasks.first(where: { $0.id == taskID }) {
            storage.deleteFile(relativePath: item.localRelativePath)
        }
        tasks.removeAll { $0.id == taskID }
        persist()
    }

    public func clearCompleted() {
        tasks.removeAll { $0.status == .completed || $0.status == .cancelled }
        persist()
    }

    // MARK: - Execution Pipeline

    private func startTask(id: UUID) {
        guard let item = tasks.first(where: { $0.id == id }) else { return }
        runningJobs[id]?.cancel()

        updateTask(id: id) { task in
            task.status = .downloading
            task.errorMessage = nil
            task.speedBytesPerSec = 0
        }

        let maxConnections = AppSettings.shared.maxConnectionsPerDownload
        let useBackground = AppSettings.shared.useBackgroundSession

        let job = Task { [weak self] in
            guard let self else { return }
            do {
                if let audioURL = item.pairedAudioURL {
                    try await self.runMuxedDownload(item: item, audioURL: audioURL, maxConnections: maxConnections)
                } else if item.isHLS {
                    try await self.runHLSDownload(item: item, maxConcurrency: maxConnections)
                } else {
                    try await self.runHTTPDownload(item: item, maxConnections: maxConnections, allowBackgroundFallback: useBackground)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.updateTask(id: id) { task in
                        if task.status == .downloading {
                            task.status = .paused
                        }
                        task.speedBytesPerSec = 0
                    }
                }
            } catch {
                await MainActor.run {
                    self.updateTask(id: id) { task in
                        task.status = .failed
                        task.speedBytesPerSec = 0
                        task.errorMessage = error.localizedDescription
                    }
                }
            }
        }
        runningJobs[id] = job
    }

    private func runHTTPDownload(
        item: DownloadTaskItem,
        maxConnections: Int,
        allowBackgroundFallback: Bool
    ) async throws {
        let probe = try await probeRemoteResource(item: item)
        let resolvedFilename = storage.sanitizedFilename(probe.suggestedFilename ?? item.filename)

        let dest: (url: URL, relativePath: String)
        if let existingRel = item.localRelativePath, !existingRel.isEmpty {
            dest = (storage.fileURL(for: existingRel), existingRel)
        } else {
            dest = storage.uniqueDestinationURL(category: item.category, filename: resolvedFilename)
        }

        let totalSize = probe.totalSize > 0
            ? probe.totalSize
            : (isYouTubeStreamURL(item.url) ? (youtubeContentLength(from: item.url) ?? item.totalBytes) : item.totalBytes)
        let isYT = isYouTubeStreamURL(item.url) && totalSize > 0
        let supportsRanges = probe.supportsRanges
        let useChunked = supportsRanges && totalSize >= 2 * 1024 * 1024 && maxConnections > 1

        updateTask(id: item.id) { task in
            task.filename = dest.url.lastPathComponent
            task.localRelativePath = dest.relativePath
            if totalSize > 0 { task.totalBytes = totalSize }
            task.chunkCount = isYT ? min(max(2, maxConnections), 4) : (useChunked ? maxConnections : 1)
        }

        if isYT {
            try await downloadYouTubeSliced(
                url: item.url,
                item: item,
                destinationURL: dest.url,
                totalSize: totalSize,
                maxConnections: maxConnections,
                isAudioTrack: item.category == .audio
            ) { [weak self] downloaded, total, speed in
                Task { @MainActor [weak self] in
                    self?.updateTask(id: item.id) { task in
                        if task.status == .downloading {
                            task.downloadedBytes = min(total, downloaded)
                            if total > 0 { task.totalBytes = total }
                            task.speedBytesPerSec = speed
                        }
                    }
                }
            }
            updateTask(id: item.id) { task in
                task.status = .completed
                task.downloadedBytes = totalSize
                task.totalBytes = totalSize
                task.speedBytesPerSec = 0
                task.completedAt = Date()
            }
            runningJobs.removeValue(forKey: item.id)
            return
        }

        if useChunked {
            try await downloadChunked(
                item: item,
                destinationURL: dest.url,
                totalSize: totalSize,
                chunkCount: maxConnections
            )
            updateTask(id: item.id) { task in
                task.status = .completed
                task.downloadedBytes = totalSize
                task.totalBytes = totalSize
                task.speedBytesPerSec = 0
                task.completedAt = Date()
            }
            runningJobs.removeValue(forKey: item.id)
            return
        }

        if allowBackgroundFallback {
            await enqueueBackgroundSessionDownload(item: item)
            return
        }

        try await downloadSingleStream(url: item.url, item: item, destinationURL: dest.url, expectedSize: totalSize)
        updateTask(id: item.id) { task in
            task.status = .completed
            task.speedBytesPerSec = 0
            task.completedAt = Date()
            if let size = try? FileManager.default.attributesOfItem(atPath: dest.url.path)[.size] as? NSNumber {
                task.downloadedBytes = size.int64Value
                if task.totalBytes == 0 {
                    task.totalBytes = size.int64Value
                }
            }
        }
        runningJobs.removeValue(forKey: item.id)
    }

    private func enqueueBackgroundSessionDownload(item: DownloadTaskItem) async {
        let request = makeRequest(url: item.url, item: item)
        let bgTask = backgroundSession.downloadTask(with: request)
        backgroundTasks[bgTask.taskIdentifier] = item.id
        activeBgDownloadTasks[item.id] = bgTask
        bgTask.resume()
    }

    private func downloadChunked(
        item: DownloadTaskItem,
        destinationURL: URL,
        totalSize: Int64,
        chunkCount: Int
    ) async throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        try handle.truncate(atOffset: UInt64(totalSize))
        try handle.close()

        let effectiveChunks = min(chunkCount, max(1, Int(totalSize / (512 * 1024))))
        let chunkSize = totalSize / Int64(effectiveChunks)
        let tracker = ChunkProgressTracker(taskID: item.id, totalSize: totalSize) { [weak self] downloaded, speed in
            Task { @MainActor [weak self] in
                self?.updateTask(id: item.id) { task in
                    if task.status == .downloading {
                        task.downloadedBytes = min(totalSize, downloaded)
                        task.speedBytesPerSec = speed
                    }
                }
            }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<effectiveChunks {
                let start = Int64(idx) * chunkSize
                let end = (idx == effectiveChunks - 1) ? (totalSize - 1) : ((Int64(idx + 1) * chunkSize) - 1)
                group.addTask {
                    try await self.downloadChunkRangeWithRetries(
                        item: item,
                        destinationURL: destinationURL,
                        startOffset: start,
                        endOffset: end,
                        tracker: tracker
                    )
                }
            }
            try await group.waitForAll()
        }
    }

    private func downloadChunkRangeWithRetries(
        item: DownloadTaskItem,
        destinationURL: URL,
        startOffset: Int64,
        endOffset: Int64,
        tracker: ChunkProgressTracker
    ) async throws {
        var downloadedInChunk: Int64 = 0
        let totalInChunk = (endOffset - startOffset) + 1
        let maxAttempts = 5

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let currentStart = startOffset + downloadedInChunk
            if currentStart > endOffset { return }

            var request = makeRequest(url: item.url, item: item)
            request.setValue("bytes=\(currentStart)-\(endOffset)", forHTTPHeaderField: "Range")

            do {
                let result = try await streamRouter.stream(
                    request: request,
                    using: streamingSession,
                    destinationURL: destinationURL,
                    writeOffset: currentStart,
                    truncateIfZeroOffset: false
                ) { delta in
                    Task { await tracker.addBytes(delta) }
                }

                downloadedInChunk += result.bytesWritten
                if downloadedInChunk >= totalInChunk || result.statusCode == 200 {
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let partial as StreamPartialError {
                downloadedInChunk += partial.bytesWritten
                if let httpErr = partial.underlying as? StreamHTTPError,
                   httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }
                if attempt == maxAttempts - 1 {
                    throw partial.underlying
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.5...1.5), 30.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            } catch let httpErr as StreamHTTPError {
                if httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }
                throw NSError(
                    domain: "Getly.HTTP",
                    code: httpErr.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpErr.statusCode)"]
                )
            } catch {
                if attempt == maxAttempts - 1 {
                    throw error
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.5...1.5), 30.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    private func downloadSingleStream(
        url: URL,
        item: DownloadTaskItem,
        destinationURL: URL,
        expectedSize: Int64,
        onProgress: (@Sendable (Int64, Int64, Double) -> Void)? = nil
    ) async throws {
        var downloaded: Int64 = 0
        let maxAttempts = 4

        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let speedState = StreamSpeedState(expectedSize: expectedSize)

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            var request = makeRequest(url: url, item: item)
            if downloaded > 0 {
                request.setValue("bytes=\(downloaded)-", forHTTPHeaderField: "Range")
            }

            let startOffset = downloaded
            do {
                let result = try await streamRouter.stream(
                    request: request,
                    using: streamingSession,
                    destinationURL: destinationURL,
                    writeOffset: startOffset,
                    truncateIfZeroOffset: startOffset == 0
                ) { [weak self] delta in
                    let engine = self
                    Task {
                        if let snap = await speedState.record(delta: delta) {
                            if let onProgress {
                                onProgress(snap.downloaded, snap.total, snap.speed)
                            } else if let engine {
                                await MainActor.run {
                                    engine.updateTask(id: item.id) { task in
                                        if task.status == .downloading {
                                            task.downloadedBytes = snap.downloaded
                                            if snap.total > 0 { task.totalBytes = snap.total }
                                            task.speedBytesPerSec = snap.speed
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if result.resetToZero {
                    downloaded = result.bytesWritten
                } else {
                    downloaded += result.bytesWritten
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let partial as StreamPartialError {
                downloaded += partial.bytesWritten
                if let httpErr = partial.underlying as? StreamHTTPError,
                   httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }
                if attempt == maxAttempts - 1 {
                    throw partial.underlying
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.5...1.5), 30.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            } catch let httpErr as StreamHTTPError {
                if httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }
                throw NSError(
                    domain: "Getly.HTTP",
                    code: httpErr.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpErr.statusCode)"]
                )
            } catch {
                if attempt == maxAttempts - 1 {
                    throw error
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.5...1.5), 30.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    // MARK: - Muxed Video + Audio Downloader (YouTube / DASH HD)

    private func runMuxedDownload(item: DownloadTaskItem, audioURL: URL, maxConnections: Int) async throws {
        let safeName = storage.sanitizedFilename(item.filename, fallbackExtension: "mp4")
        let mp4Name = safeName.lowercased().hasSuffix(".mp4")
            ? safeName
            : URL(fileURLWithPath: safeName).deletingPathExtension().lastPathComponent + ".mp4"
        let dest = storage.uniqueDestinationURL(category: .video, filename: mp4Name)

        var mutableVideoItem = item
        mutableVideoItem.pairedAudioURL = nil
        let videoItem = mutableVideoItem

        var mutableAudioItem = item
        mutableAudioItem.url = audioURL
        mutableAudioItem.pairedAudioURL = nil
        let audioItem = mutableAudioItem

        async let vProbeTask = probeRemoteResource(item: videoItem)
        async let aProbeTask = probeRemoteResource(item: audioItem)
        let vProbe = try await vProbeTask
        let aProbe = try await aProbeTask

        let vTotal = max(0, vProbe.totalSize)
        let aTotal = max(0, aProbe.totalSize)
        let combinedTotal = vTotal + aTotal

        updateTask(id: item.id) { task in
            task.filename = dest.url.lastPathComponent
            task.localRelativePath = dest.relativePath
            if combinedTotal > 0 {
                task.totalBytes = combinedTotal
            }
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("getly_mux_\(item.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let tmpVideo = tmpDir.appendingPathComponent("video.mp4")
        let tmpAudio = tmpDir.appendingPathComponent("audio.m4a")

        // 1. Download video track
        try await downloadTrack(
            url: item.url,
            item: videoItem,
            destinationURL: tmpVideo,
            probe: vProbe,
            maxConnections: maxConnections,
            isAudioTrack: false
        ) { [weak self] downloaded, _, speed in
            Task { @MainActor [weak self] in
                self?.updateTask(id: item.id) { task in
                    if task.status == .downloading {
                        task.downloadedBytes = downloaded
                        task.speedBytesPerSec = speed
                    }
                }
            }
        }

        let actualVideoBytes = (try? FileManager.default.attributesOfItem(atPath: tmpVideo.path)[.size] as? NSNumber)?.int64Value ?? vTotal

        // 2. Download audio track
        try await downloadTrack(
            url: audioURL,
            item: audioItem,
            destinationURL: tmpAudio,
            probe: aProbe,
            maxConnections: maxConnections,
            isAudioTrack: true
        ) { [weak self] downloaded, _, speed in
            Task { @MainActor [weak self] in
                self?.updateTask(id: item.id) { task in
                    if task.status == .downloading {
                        task.downloadedBytes = actualVideoBytes + downloaded
                        task.speedBytesPerSec = speed
                    }
                }
            }
        }

        try Task.checkCancellation()

        // 3. Lossless AVFoundation passthrough remux into single playable MP4
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: tmpVideo)
        let audioAsset = AVURLAsset(url: tmpAudio)

        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)

        guard let srcVideoTrack = videoTracks.first,
              let compVideoTrack = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
              ) else {
            throw NSError(
                domain: "Getly.Mux",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Traccia video non valida durante il remux MP4."]
            )
        }
        try compVideoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: srcVideoTrack, at: .zero)
        compVideoTrack.preferredTransform = try await srcVideoTrack.load(.preferredTransform)

        if let srcAudioTrack = audioTracks.first,
           let compAudioTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            let muxDuration = CMTimeMinimum(videoDuration, audioDuration)
            try compAudioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: muxDuration), of: srcAudioTrack, at: .zero)
        }

        if FileManager.default.fileExists(atPath: dest.url.path) {
            try? FileManager.default.removeItem(at: dest.url)
        }

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(
                domain: "Getly.Mux",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Impossibile creare la sessione di remux MP4."]
            )
        }
        exportSession.shouldOptimizeForNetworkUse = true
        if #available(iOS 18.0, *) {
            try await exportSession.export(to: dest.url, as: .mp4)
        } else {
            exportSession.outputURL = dest.url
            exportSession.outputFileType = .mp4
            await exportSession.export()
            if exportSession.status != .completed {
                throw exportSession.error ?? NSError(
                    domain: "Getly.Mux",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Remux MP4 non riuscito."]
                )
            }
        }

        let finalSize = (try? FileManager.default.attributesOfItem(atPath: dest.url.path)[.size] as? NSNumber)?.int64Value ?? combinedTotal
        updateTask(id: item.id) { task in
            task.status = .completed
            task.totalBytes = finalSize
            task.downloadedBytes = finalSize
            task.speedBytesPerSec = 0
            task.completedAt = Date()
        }
        runningJobs.removeValue(forKey: item.id)
    }

    private func downloadTrack(
        url: URL,
        item: DownloadTaskItem,
        destinationURL: URL,
        probe: ProbeResult,
        maxConnections: Int,
        isAudioTrack: Bool = false,
        onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void
    ) async throws {
        if isYouTubeStreamURL(url) && probe.totalSize > 0 {
            try await downloadYouTubeSliced(
                url: url,
                item: item,
                destinationURL: destinationURL,
                totalSize: probe.totalSize,
                maxConnections: maxConnections,
                isAudioTrack: isAudioTrack,
                onProgress: onProgress
            )
            return
        }

        if probe.supportsRanges && probe.totalSize >= 2 * 1024 * 1024 && maxConnections > 1 {
            try await downloadChunkedToURL(
                url: url,
                item: item,
                destinationURL: destinationURL,
                totalSize: probe.totalSize,
                chunkCount: maxConnections,
                onProgress: onProgress
            )
        } else {
            try await downloadSingleStream(
                url: url,
                item: item,
                destinationURL: destinationURL,
                expectedSize: probe.totalSize,
                onProgress: onProgress
            )
        }
    }

    private func isYouTubeStreamURL(_ url: URL) -> Bool {
        (url.host ?? "").lowercased().contains("googlevideo.com")
    }

    private func youtubeContentLength(from url: URL) -> Int64? {
        guard let comp = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let raw = comp.queryItems?.first(where: { $0.name == "clen" })?.value,
              let val = Int64(raw), val > 0 else {
            return nil
        }
        return val
    }

    private func urlWithYouTubeRange(_ baseURL: URL, start: Int64, end: Int64) -> URL {
        guard var comp = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        var items = (comp.queryItems ?? []).filter { $0.name != "range" }
        items.append(URLQueryItem(name: "range", value: "\(start)-\(end)"))
        comp.queryItems = items
        return comp.url ?? baseURL
    }

    private func downloadYouTubeSliced(
        url: URL,
        item: DownloadTaskItem,
        destinationURL: URL,
        totalSize: Int64,
        maxConnections: Int,
        isAudioTrack: Bool,
        onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void
    ) async throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        try handle.truncate(atOffset: UInt64(totalSize))
        try handle.close()

        let sliceSize: Int64 = 4 * 1024 * 1024
        var slices: [(Int64, Int64)] = []
        var offset: Int64 = 0
        while offset < totalSize {
            let end = min(offset + sliceSize - 1, totalSize - 1)
            slices.append((offset, end))
            offset = end + 1
        }

        let coordinator = YouTubeSliceCoordinator(
            slices: slices,
            initialURL: url,
            initialUserAgent: item.userAgent,
            videoID: item.youtubeVideoID,
            qualityLabel: item.qualityLabel,
            isAudioTrack: isAudioTrack
        )
        let tracker = ChunkProgressTracker(taskID: item.id, totalSize: totalSize) { downloaded, speed in
            onProgress(min(totalSize, downloaded), totalSize, speed)
        }

        let workerCount = min(slices.count, min(max(2, maxConnections), 4))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    while let slice = await coordinator.nextSlice() {
                        try await self.downloadYouTubeSliceWithRetries(
                            sliceStart: slice.0,
                            sliceEnd: slice.1,
                            coordinator: coordinator,
                            destinationURL: destinationURL,
                            tracker: tracker
                        )
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func downloadYouTubeSliceWithRetries(
        sliceStart: Int64,
        sliceEnd: Int64,
        coordinator: YouTubeSliceCoordinator,
        destinationURL: URL,
        tracker: ChunkProgressTracker
    ) async throws {
        var writtenInSlice: Int64 = 0
        let expectedSliceBytes = (sliceEnd - sliceStart) + 1
        let maxAttempts = 6

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let currentStart = sliceStart + writtenInSlice
            if currentStart > sliceEnd { return }

            let active = await coordinator.currentStream()
            let sliceURL = urlWithYouTubeRange(active.url, start: currentStart, end: sliceEnd)
            var request = URLRequest(url: sliceURL, timeoutInterval: 30)
            if let ua = active.userAgent, !ua.isEmpty {
                request.setValue(ua, forHTTPHeaderField: "User-Agent")
            }

            do {
                let result = try await streamRouter.stream(
                    request: request,
                    using: streamingSession,
                    destinationURL: destinationURL,
                    writeOffset: currentStart,
                    truncateIfZeroOffset: false
                ) { delta in
                    Task { await tracker.addBytes(delta) }
                }
                writtenInSlice += result.bytesWritten
                if writtenInSlice >= expectedSliceBytes {
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let partial as StreamPartialError {
                writtenInSlice += partial.bytesWritten
                if let httpErr = partial.underlying as? StreamHTTPError {
                    if httpErr.statusCode == 403 || httpErr.statusCode == 410 {
                        if let _ = await coordinator.refreshIfNeeded(failedURL: active.url) {
                            continue
                        }
                        throw NSError(
                            domain: "Getly.HTTP",
                            code: httpErr.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpErr.statusCode)"]
                        )
                    }
                    if httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                        let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                        try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                        continue
                    }
                }
                if attempt == maxAttempts - 1 {
                    throw partial.underlying
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.4...1.2), 20.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            } catch let httpErr as StreamHTTPError {
                if httpErr.statusCode == 403 || httpErr.statusCode == 410 {
                    if let _ = await coordinator.refreshIfNeeded(failedURL: active.url) {
                        continue
                    }
                    throw NSError(
                        domain: "Getly.HTTP",
                        code: httpErr.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpErr.statusCode)"]
                    )
                }
                if httpErr.statusCode == 429 || httpErr.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: httpErr.response, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }
                throw NSError(
                    domain: "Getly.HTTP",
                    code: httpErr.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpErr.statusCode)"]
                )
            } catch {
                if attempt == maxAttempts - 1 {
                    throw error
                }
                let backoff = min(pow(2.0, Double(attempt)) + Double.random(in: 0.4...1.2), 20.0)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    private func downloadChunkedToURL(
        url: URL,
        item: DownloadTaskItem,
        destinationURL: URL,
        totalSize: Int64,
        chunkCount: Int,
        onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void
    ) async throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        try handle.truncate(atOffset: UInt64(totalSize))
        try handle.close()

        let effectiveChunks = min(chunkCount, max(1, Int(totalSize / (512 * 1024))))
        let chunkSize = totalSize / Int64(effectiveChunks)
        let tracker = ChunkProgressTracker(taskID: item.id, totalSize: totalSize) { downloaded, speed in
            onProgress(min(totalSize, downloaded), totalSize, speed)
        }

        var trackItem = item
        trackItem.url = url

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<effectiveChunks {
                let start = Int64(idx) * chunkSize
                let end = (idx == effectiveChunks - 1) ? (totalSize - 1) : ((Int64(idx + 1) * chunkSize) - 1)
                group.addTask {
                    try await self.downloadChunkRangeWithRetries(
                        item: trackItem,
                        destinationURL: destinationURL,
                        startOffset: start,
                        endOffset: end,
                        tracker: tracker
                    )
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: - HLS Stream Downloader

    private func runHLSDownload(item: DownloadTaskItem, maxConcurrency: Int) async throws {
        var playlistURL = item.url
        var playlistText = try await fetchTextWithRetries(url: playlistURL, item: item)
        var parsed = HLSManifestParser.parse(manifestText: playlistText, baseURL: playlistURL)

        if parsed.isMaster, let best = parsed.variants.first {
            playlistURL = best.url
            playlistText = try await fetchTextWithRetries(url: playlistURL, item: item)
            parsed = HLSManifestParser.parse(manifestText: playlistText, baseURL: playlistURL)
        }

        if parsed.isDRMProtected {
            throw NSError(
                domain: "Getly.HLS",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Questo stream HLS è protetto da DRM e non può essere salvato offline."]
            )
        }

        guard !parsed.segments.isEmpty else {
            throw NSError(
                domain: "Getly.HLS",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Nessun segmento video trovato nella playlist HLS."]
            )
        }

        let aesKeyData: Data? = if let keyURI = parsed.aesKeyURI {
            try await fetchDataWithRetries(url: keyURI, item: item)
        } else {
            nil
        }

        let isFmp4 = parsed.initSegmentURL != nil
        let firstSegExt = parsed.segments.first?.url.pathExtension.lowercased() ?? ""
        let isSoundCloud = (item.referer?.lowercased().contains("soundcloud") == true) ||
            (playlistURL.host?.lowercased().contains("sndcdn.com") == true)
        let isAudioStream = item.category == .audio || parsed.isAudioOnly || isSoundCloud ||
            ["mp3", "aac", "m4a", "opus"].contains(firstSegExt)

        let targetCategory: MediaCategory = isAudioStream ? .audio : item.category
        let baseTitle = URL(fileURLWithPath: item.filename).deletingPathExtension().lastPathComponent
        let targetExt: String
        if firstSegExt == "mp3" {
            targetExt = "mp3"
        } else if isAudioStream {
            targetExt = firstSegExt == "opus" ? "opus" : "m4a"
        } else {
            targetExt = isFmp4 ? "mp4" : "ts"
        }

        let finalFilename = storage.sanitizedFilename("\(baseTitle).\(targetExt)")
        let dest = storage.uniqueDestinationURL(category: targetCategory, filename: finalFilename)

        updateTask(id: item.id) { task in
            task.category = targetCategory
            task.filename = dest.url.lastPathComponent
            task.localRelativePath = dest.relativePath
            task.totalBytes = Int64(parsed.segments.count)
            task.downloadedBytes = 0
        }

        struct SegmentJob: Sendable {
            let index: Int
            let url: URL
            let byteRange: HLSByteRange?
            let isInitSegment: Bool
            let sequenceNumber: Int
        }

        var jobs: [SegmentJob] = []
        if let initSeg = parsed.initSegmentURL {
            jobs.append(SegmentJob(
                index: 0,
                url: initSeg,
                byteRange: parsed.initSegmentByteRange,
                isInitSegment: true,
                sequenceNumber: 0
            ))
        }
        let seqOffset = parsed.initSegmentURL != nil ? 1 : 0
        for (i, seg) in parsed.segments.enumerated() {
            jobs.append(SegmentJob(
                index: i + seqOffset,
                url: seg.url,
                byteRange: seg.byteRange,
                isInitSegment: false,
                sequenceNumber: parsed.mediaSequence + i
            ))
        }

        let totalSegments = jobs.count
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("getly_hls_\(item.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let tracker = HLSProgressTracker(totalSegments: totalSegments) { [weak self] doneCount, totalBytes, speed in
            Task { @MainActor [weak self] in
                self?.updateTask(id: item.id) { task in
                    if task.status == .downloading {
                        task.totalBytes = Int64(totalSegments)
                        task.downloadedBytes = Int64(doneCount)
                        task.speedBytesPerSec = speed
                    }
                }
            }
        }

        let batchWidth = max(1, min(6, maxConcurrency))
        var nextIndex = 0
        let fixedIV = parsed.aesIV

        try await withThrowingTaskGroup(of: Void.self) { group in
            func submitNext() {
                guard nextIndex < totalSegments else { return }
                let job = jobs[nextIndex]
                nextIndex += 1
                group.addTask {
                    var segData = try await self.fetchDataWithRetries(url: job.url, item: item, byteRange: job.byteRange)
                    if !job.isInitSegment, let key = aesKeyData {
                        let iv = fixedIV ?? Self.hlsSequenceIV(sequence: job.sequenceNumber)
                        if let decrypted = Self.decryptAES128(data: segData, key: key, iv: iv) {
                            segData = decrypted
                        }
                    }
                    let segFile = tmpDir.appendingPathComponent(String(format: "%06d.seg", job.index))
                    try segData.write(to: segFile, options: [.atomic])
                    await tracker.markCompleted(bytes: Int64(segData.count))
                }
            }

            for _ in 0..<min(batchWidth, totalSegments) {
                submitNext()
            }
            while try await group.next() != nil {
                try Task.checkCancellation()
                submitNext()
            }
        }

        let needsAudioRemux = isAudioStream && firstSegExt != "mp3" && firstSegExt != "opus"
        let assembleURL: URL
        if needsAudioRemux {
            let rawExt = isFmp4 ? "mp4" : (firstSegExt.isEmpty ? "ts" : firstSegExt)
            assembleURL = tmpDir.appendingPathComponent("raw_audio.\(rawExt)")
        } else {
            assembleURL = dest.url
        }

        FileManager.default.createFile(atPath: assembleURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: assembleURL)
        var assembledBytes: Int64 = 0
        for idx in 0..<totalSegments {
            let segFile = tmpDir.appendingPathComponent(String(format: "%06d.seg", idx))
            let segData = try Data(contentsOf: segFile)
            try outHandle.write(contentsOf: segData)
            assembledBytes += Int64(segData.count)
        }
        try? outHandle.close()

        var finalDestURL = dest.url
        var finalRelativePath = dest.relativePath

        if needsAudioRemux {
            if FileManager.default.fileExists(atPath: dest.url.path) {
                try? FileManager.default.removeItem(at: dest.url)
            }
            let exported = await exportAudioPassthrough(sourceURL: assembleURL, destinationURL: dest.url)
            if !exported {
                if isFmp4 {
                    try? FileManager.default.moveItem(at: assembleURL, to: dest.url)
                } else {
                    let fallbackExt = firstSegExt.isEmpty ? "ts" : firstSegExt
                    let fallbackName = storage.sanitizedFilename("\(baseTitle).\(fallbackExt)")
                    let fallbackDest = storage.uniqueDestinationURL(category: .audio, filename: fallbackName)
                    try? FileManager.default.moveItem(at: assembleURL, to: fallbackDest.url)
                    finalDestURL = fallbackDest.url
                    finalRelativePath = fallbackDest.relativePath
                }
            }
        }

        let totalWrittenBytes = (try? FileManager.default.attributesOfItem(atPath: finalDestURL.path)[.size] as? NSNumber)?.int64Value ?? assembledBytes

        updateTask(id: item.id) { task in
            task.status = .completed
            task.category = targetCategory
            task.filename = finalDestURL.lastPathComponent
            task.localRelativePath = finalRelativePath
            task.totalBytes = totalWrittenBytes
            task.downloadedBytes = totalWrittenBytes
            task.speedBytesPerSec = 0
            task.completedAt = Date()
        }
        runningJobs.removeValue(forKey: item.id)
    }

    private func exportAudioPassthrough(sourceURL: URL, destinationURL: URL) async -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        session.shouldOptimizeForNetworkUse = true
        if #available(iOS 18.0, *) {
            do {
                try await session.export(to: destinationURL, as: .m4a)
                return true
            } catch {
                return false
            }
        } else {
            session.outputURL = destinationURL
            session.outputFileType = .m4a
            await session.export()
            return session.status == .completed
        }
    }

    nonisolated private static func hlsSequenceIV(sequence: Int) -> Data {
        var bigEndian = UInt64(max(0, sequence)).bigEndian
        var iv = Data(repeating: 0, count: 8)
        withUnsafeBytes(of: &bigEndian) { iv.append(contentsOf: $0) }
        return iv
    }

    nonisolated private static func decryptAES128(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            return nil
        }
        let outLength = data.count + kCCBlockSizeAES128
        var outData = Data(count: outLength)
        var numBytesDecrypted: size_t = 0

        let status = outData.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                iv.withUnsafeBytes { ivPtr in
                    key.withUnsafeBytes { keyPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress,
                            data.count,
                            outPtr.baseAddress,
                            outLength,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        outData.count = numBytesDecrypted
        return outData
    }

    // MARK: - Networking Helpers & Background Events

    private struct ProbeResult {
        let totalSize: Int64
        let supportsRanges: Bool
        let suggestedFilename: String?
    }

    private func probeRemoteResource(item: DownloadTaskItem) async throws -> ProbeResult {
        if isYouTubeStreamURL(item.url) {
            let knownSize = youtubeContentLength(from: item.url) ?? (item.totalBytes > 0 ? item.totalBytes : 0)
            if knownSize > 0 {
                return ProbeResult(totalSize: knownSize, supportsRanges: true, suggestedFilename: nil)
            }
            let probeURL = urlWithYouTubeRange(item.url, start: 0, end: 0)
            var req = URLRequest(url: probeURL, timeoutInterval: 20)
            if let ua = item.userAgent, !ua.isEmpty {
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
            }
            if let (_, response) = try? await foregroundSession.data(for: req),
               let http = response as? HTTPURLResponse,
               http.statusCode == 206,
               let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let totalPart = contentRange.split(separator: "/").last,
               let parsedTotal = Int64(totalPart) {
                return ProbeResult(totalSize: parsedTotal, supportsRanges: true, suggestedFilename: nil)
            }
            return ProbeResult(totalSize: item.totalBytes, supportsRanges: true, suggestedFilename: nil)
        }

        var req = makeRequest(url: item.url, item: item)
        req.httpMethod = "HEAD"

        if let (_, response) = try? await foregroundSession.data(for: req),
           let http = response as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
            let length = max(0, http.expectedContentLength)
            return ProbeResult(totalSize: length, supportsRanges: acceptRanges, suggestedFilename: http.suggestedFilename)
        }

        // Fallback Range: bytes=0-0 probe when servers block HEAD
        var rangeReq = makeRequest(url: item.url, item: item)
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        if let (_, response) = try? await foregroundSession.data(for: rangeReq),
           let http = response as? HTTPURLResponse {
            if http.statusCode == 206,
               let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let totalPart = contentRange.split(separator: "/").last,
               let parsedTotal = Int64(totalPart) {
                return ProbeResult(totalSize: parsedTotal, supportsRanges: true, suggestedFilename: http.suggestedFilename)
            }
            return ProbeResult(totalSize: max(0, http.expectedContentLength), supportsRanges: false, suggestedFilename: http.suggestedFilename)
        }

        return ProbeResult(totalSize: item.totalBytes, supportsRanges: false, suggestedFilename: nil)
    }

    private func fetchTextWithRetries(url: URL, item: DownloadTaskItem) async throws -> String {
        let data = try await fetchDataWithRetries(url: url, item: item)
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func fetchDataWithRetries(url: URL, item: DownloadTaskItem, byteRange: HLSByteRange? = nil) async throws -> Data {
        let maxAttempts = 5
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            var req = makeRequest(url: url, item: item)
            if let byteRange {
                req.setValue(byteRange.httpRangeHeaderValue, forHTTPHeaderField: "Range")
            }
            let (data, response) = try await foregroundSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if http.statusCode == 429 || http.statusCode == 503 {
                let waitSec = retryDelaySeconds(response: http, attempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                throw NSError(domain: "Getly.HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
            }
            return data
        }
        throw URLError(.timedOut)
    }

    private func makeRequest(url: URL, item: DownloadTaskItem) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 45)
        if let referer = item.referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let ua = item.userAgent, !ua.isEmpty {
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let cookies = item.cookieHeader, !cookies.isEmpty {
            req.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        return req
    }

    private func retryDelaySeconds(response: HTTPURLResponse, attempt: Int) -> Double {
        if let retryAfter = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let numeric = Double(retryAfter), numeric > 0 {
                return min(60.0, numeric)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: retryAfter) {
                let delta = date.timeIntervalSinceNow
                if delta > 0 {
                    return min(60.0, delta)
                }
            }
        }
        return min(pow(2.0, Double(attempt)) + Double.random(in: 0.5...1.5), 30.0)
    }

    private func handleBackgroundEvent(_ event: BackgroundSessionEvent) {
        switch event {
        case let .progress(taskId, written, total):
            guard let id = backgroundTasks[taskId] else { return }
            updateTask(id: id) { task in
                task.downloadedBytes = written
                if total > 0 { task.totalBytes = total }
            }
        case let .finished(taskId, tempURL, suggestedName):
            guard let id = backgroundTasks.removeValue(forKey: taskId),
                  let item = tasks.first(where: { $0.id == id }) else {
                return
            }
            activeBgDownloadTasks.removeValue(forKey: id)
            runningJobs.removeValue(forKey: id)

            let targetName = storage.sanitizedFilename(suggestedName ?? item.filename)
            let dest = storage.uniqueDestinationURL(category: item.category, filename: targetName)
            do {
                try FileManager.default.moveItem(at: tempURL, to: dest.url)
                let size = (try? FileManager.default.attributesOfItem(atPath: dest.url.path)[.size] as? NSNumber)?.int64Value ?? item.totalBytes
                updateTask(id: id) { task in
                    task.status = .completed
                    task.filename = dest.url.lastPathComponent
                    task.localRelativePath = dest.relativePath
                    task.downloadedBytes = size
                    if task.totalBytes == 0 { task.totalBytes = size }
                    task.speedBytesPerSec = 0
                    task.completedAt = Date()
                }
            } catch {
                updateTask(id: id) { task in
                    task.status = .failed
                    task.speedBytesPerSec = 0
                    task.errorMessage = error.localizedDescription
                }
            }
        case let .failed(taskId, errorMessage):
            guard let id = backgroundTasks.removeValue(forKey: taskId) else { return }
            activeBgDownloadTasks.removeValue(forKey: id)
            runningJobs.removeValue(forKey: id)
            updateTask(id: id) { task in
                if task.status != .paused && task.status != .cancelled {
                    task.status = .failed
                    task.speedBytesPerSec = 0
                    task.errorMessage = errorMessage
                }
            }
        case .eventsCompleted:
            let handler = backgroundCompletionHandler
            backgroundCompletionHandler = nil
            handler?()
        }
    }

    private func updateTask(id: UUID, mutate: (inout DownloadTaskItem) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        var copy = tasks[idx]
        mutate(&copy)
        tasks[idx] = copy
        if copy.status != .downloading || copy.downloadedBytes == 0 {
            persist()
        }
    }

    private func persist() {
        storage.saveTasks(tasks)
    }
}

private actor ChunkProgressTracker {
    private let taskID: UUID
    private let totalSize: Int64
    private var accumulated: Int64 = 0
    private var windowBytes: Int64 = 0
    private var lastReport = Date()
    private let onUpdate: @Sendable (Int64, Double) -> Void

    init(taskID: UUID, totalSize: Int64, onUpdate: @escaping @Sendable (Int64, Double) -> Void) {
        self.taskID = taskID
        self.totalSize = totalSize
        self.onUpdate = onUpdate
    }

    func addBytes(_ delta: Int64) {
        accumulated += delta
        windowBytes += delta
        let elapsed = Date().timeIntervalSince(lastReport)
        if elapsed >= 0.25 {
            let speed = Double(windowBytes) / elapsed
            onUpdate(accumulated, speed)
            windowBytes = 0
            lastReport = Date()
        }
    }
}

private actor HLSProgressTracker {
    private let totalSegments: Int
    private var completedSegments = 0
    private var totalBytes: Int64 = 0
    private var windowBytes: Int64 = 0
    private var lastReport = Date()
    private let onUpdate: @Sendable (Int, Int64, Double) -> Void

    init(totalSegments: Int, onUpdate: @escaping @Sendable (Int, Int64, Double) -> Void) {
        self.totalSegments = totalSegments
        self.onUpdate = onUpdate
    }

    func markCompleted(bytes: Int64) {
        completedSegments += 1
        totalBytes += bytes
        windowBytes += bytes
        let elapsed = Date().timeIntervalSince(lastReport)
        if elapsed >= 0.25 || completedSegments == totalSegments {
            let speed = elapsed > 0 ? Double(windowBytes) / elapsed : 0
            onUpdate(completedSegments, totalBytes, speed)
            windowBytes = 0
            lastReport = Date()
        }
    }
}

private enum BackgroundSessionEvent: Sendable {
    case progress(Int, Int64, Int64)
    case finished(Int, URL, String?)
    case failed(Int, String)
    case eventsCompleted
}

private final class BackgroundSessionProxy: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let emit: @Sendable (BackgroundSessionEvent) -> Void

    init(emit: @escaping @Sendable (BackgroundSessionEvent) -> Void) {
        self.emit = emit
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("bg_\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: tempCopy)
            emit(.finished(downloadTask.taskIdentifier, tempCopy, downloadTask.response?.suggestedFilename))
        } catch {
            emit(.failed(downloadTask.taskIdentifier, error.localizedDescription))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        emit(.progress(downloadTask.taskIdentifier, totalBytesWritten, totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            emit(.failed(task.taskIdentifier, error.localizedDescription))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        emit(.eventsCompleted)
    }
}

private struct StreamResult: Sendable {
    let bytesWritten: Int64
    let statusCode: Int
    let resetToZero: Bool
}

private struct StreamHTTPError: Error, @unchecked Sendable {
    let statusCode: Int
    let response: HTTPURLResponse
}

private struct StreamPartialError: Error, @unchecked Sendable {
    let bytesWritten: Int64
    let underlying: Error
}

private actor StreamSpeedState {
    private let expectedSize: Int64
    private var totalDownloaded: Int64 = 0
    private var windowBytes: Int64 = 0
    private var lastReport = Date()

    init(expectedSize: Int64) {
        self.expectedSize = expectedSize
    }

    func record(delta: Int64) -> (downloaded: Int64, total: Int64, speed: Double)? {
        totalDownloaded += delta
        windowBytes += delta
        let elapsed = Date().timeIntervalSince(lastReport)
        guard elapsed >= 0.25 else { return nil }
        let speed = Double(windowBytes) / elapsed
        windowBytes = 0
        lastReport = Date()
        return (totalDownloaded, expectedSize, speed)
    }
}

private actor YouTubeSliceCoordinator {
    private let slices: [(Int64, Int64)]
    private var nextIndex: Int = 0
    private var activeURL: URL
    private var activeUserAgent: String?
    private let videoID: String?
    private let qualityLabel: String?
    private let isAudioTrack: Bool
    private var refreshAttempts: Int = 0
    private var inFlightRefresh: Task<(url: URL, userAgent: String?)?, Never>?

    init(
        slices: [(Int64, Int64)],
        initialURL: URL,
        initialUserAgent: String?,
        videoID: String?,
        qualityLabel: String?,
        isAudioTrack: Bool
    ) {
        self.slices = slices
        self.activeURL = initialURL
        self.activeUserAgent = initialUserAgent
        self.videoID = videoID
        self.qualityLabel = qualityLabel
        self.isAudioTrack = isAudioTrack
    }

    func nextSlice() -> (Int64, Int64)? {
        guard nextIndex < slices.count else { return nil }
        let slice = slices[nextIndex]
        nextIndex += 1
        return slice
    }

    func currentStream() -> (url: URL, userAgent: String?) {
        (activeURL, activeUserAgent)
    }

    func refreshIfNeeded(failedURL: URL) async -> (url: URL, userAgent: String?)? {
        if activeURL != failedURL {
            return (activeURL, activeUserAgent)
        }
        if let existingTask = inFlightRefresh {
            return await existingTask.value
        }
        guard refreshAttempts < 3, let videoID, !videoID.isEmpty else {
            return nil
        }
        refreshAttempts += 1

        let targetQuality = qualityLabel
        let audioOnly = isAudioTrack
        let task = Task<(url: URL, userAgent: String?)?, Never> {
            guard let refreshed = await YouTubeExtractor.refreshStreamURLs(
                videoID: videoID,
                qualityLabel: targetQuality,
                isAudioOnly: audioOnly
            ) else {
                return nil
            }
            return (refreshed.url, refreshed.userAgent)
        }
        inFlightRefresh = task
        let outcome = await task.value
        inFlightRefresh = nil

        if activeURL != failedURL {
            return (activeURL, activeUserAgent)
        }
        if let outcome {
            activeURL = outcome.url
            if let ua = outcome.userAgent, !ua.isEmpty {
                activeUserAgent = ua
            }
            return (activeURL, activeUserAgent)
        }
        return nil
    }
}

private final class DirectStreamRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.getly.ios.streamwriter"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private final class StreamState {
        let task: URLSessionDataTask
        let destinationURL: URL
        var writeOffset: Int64
        let truncateIfZeroOffset: Bool
        let onBytesProgress: (@Sendable (Int64) -> Void)?
        var continuation: CheckedContinuation<StreamResult, Error>?
        var fileHandle: FileHandle?
        var statusCode: Int = 200
        var resetToZero: Bool = false
        var bytesWritten: Int64 = 0
        var pendingBytes: Int64 = 0

        init(
            task: URLSessionDataTask,
            destinationURL: URL,
            writeOffset: Int64,
            truncateIfZeroOffset: Bool,
            onBytesProgress: (@Sendable (Int64) -> Void)?,
            continuation: CheckedContinuation<StreamResult, Error>
        ) {
            self.task = task
            self.destinationURL = destinationURL
            self.writeOffset = writeOffset
            self.truncateIfZeroOffset = truncateIfZeroOffset
            self.onBytesProgress = onBytesProgress
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var states: [Int: StreamState] = [:]
    private var cancelledTaskIDs: Set<Int> = []

    func stream(
        request: URLRequest,
        using session: URLSession,
        destinationURL: URL,
        writeOffset: Int64,
        truncateIfZeroOffset: Bool,
        onBytesProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> StreamResult {
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = StreamState(
                    task: task,
                    destinationURL: destinationURL,
                    writeOffset: writeOffset,
                    truncateIfZeroOffset: truncateIfZeroOffset,
                    onBytesProgress: onBytesProgress,
                    continuation: continuation
                )
                lock.lock()
                let wasCancelledEarly = cancelledTaskIDs.remove(taskID) != nil || Task.isCancelled
                if !wasCancelledEarly {
                    states[taskID] = state
                }
                lock.unlock()

                if wasCancelledEarly {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            cancelStream(taskIdentifier: taskID)
        }
    }

    private func cancelStream(taskIdentifier: Int) {
        lock.lock()
        guard let state = states.removeValue(forKey: taskIdentifier) else {
            cancelledTaskIDs.insert(taskIdentifier)
            lock.unlock()
            return
        }
        let cont = state.continuation
        state.continuation = nil
        let handle = state.fileHandle
        state.fileHandle = nil
        let pending = state.pendingBytes
        state.pendingBytes = 0
        let progress = state.onBytesProgress
        let task = state.task
        lock.unlock()

        task.cancel()
        try? handle?.close()
        if pending > 0 {
            progress?(pending)
        }
        cont?.resume(throwing: CancellationError())
    }

    private func finish(taskIdentifier: Int, result: Result<StreamResult, Error>) {
        lock.lock()
        cancelledTaskIDs.remove(taskIdentifier)
        guard let state = states.removeValue(forKey: taskIdentifier) else {
            lock.unlock()
            return
        }
        let cont = state.continuation
        state.continuation = nil
        let handle = state.fileHandle
        state.fileHandle = nil
        let pending = state.pendingBytes
        state.pendingBytes = 0
        let progress = state.onBytesProgress
        lock.unlock()

        try? handle?.close()
        if pending > 0 {
            progress?(pending)
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(taskIdentifier: dataTask.taskIdentifier, result: .failure(URLError(.badServerResponse)))
            completionHandler(.cancel)
            return
        }

        guard (200..<300).contains(http.statusCode) else {
            finish(taskIdentifier: dataTask.taskIdentifier, result: .failure(StreamHTTPError(statusCode: http.statusCode, response: http)))
            completionHandler(.cancel)
            return
        }

        lock.lock()
        guard let state = states[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let destURL = state.destinationURL
        var offset = state.writeOffset
        let shouldTruncateZero = state.truncateIfZeroOffset
        var didReset = false
        if offset > 0 && http.statusCode == 200 {
            offset = 0
            didReset = true
        }
        lock.unlock()

        do {
            let handle = try FileHandle(forWritingTo: destURL)
            if didReset || (shouldTruncateZero && offset == 0) {
                try handle.truncate(atOffset: 0)
            } else if offset > 0 {
                try handle.seek(toOffset: UInt64(offset))
            }

            lock.lock()
            if let liveState = states[dataTask.taskIdentifier] {
                liveState.fileHandle = handle
                liveState.statusCode = http.statusCode
                liveState.writeOffset = offset
                liveState.resetToZero = didReset
                lock.unlock()
                completionHandler(.allow)
            } else {
                lock.unlock()
                try? handle.close()
                completionHandler(.cancel)
            }
        } catch {
            finish(taskIdentifier: dataTask.taskIdentifier, result: .failure(error))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        lock.lock()
        guard let state = states[dataTask.taskIdentifier], let handle = state.fileHandle else {
            lock.unlock()
            return
        }
        lock.unlock()

        do {
            try handle.write(contentsOf: data)
        } catch {
            lock.lock()
            let written = states[dataTask.taskIdentifier]?.bytesWritten ?? 0
            lock.unlock()
            let wrapped: Error = written > 0 ? StreamPartialError(bytesWritten: written, underlying: error) : error
            finish(taskIdentifier: dataTask.taskIdentifier, result: .failure(wrapped))
            dataTask.cancel()
            return
        }

        let delta = Int64(data.count)
        var progressToEmit: Int64 = 0
        var progressHandler: (@Sendable (Int64) -> Void)?

        lock.lock()
        if let liveState = states[dataTask.taskIdentifier] {
            liveState.bytesWritten += delta
            liveState.pendingBytes += delta
            if liveState.pendingBytes >= 65_536 {
                progressToEmit = liveState.pendingBytes
                liveState.pendingBytes = 0
                progressHandler = liveState.onBytesProgress
            }
        }
        lock.unlock()

        if progressToEmit > 0 {
            progressHandler?(progressToEmit)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = states[task.taskIdentifier] else {
            lock.unlock()
            return
        }
        let written = state.bytesWritten
        let status = state.statusCode
        let reset = state.resetToZero
        lock.unlock()

        if let error {
            if (error as? URLError)?.code == .cancelled {
                finish(taskIdentifier: task.taskIdentifier, result: .failure(CancellationError()))
            } else {
                let wrapped: Error = written > 0 ? StreamPartialError(bytesWritten: written, underlying: error) : error
                finish(taskIdentifier: task.taskIdentifier, result: .failure(wrapped))
            }
        } else {
            finish(
                taskIdentifier: task.taskIdentifier,
                result: .success(StreamResult(bytesWritten: written, statusCode: status, resetToZero: reset))
            )
        }
    }
}
