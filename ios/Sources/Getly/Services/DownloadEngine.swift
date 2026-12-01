import AVFoundation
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

    private init() {
        self.tasks = storage.loadTasks()
        _ = backgroundSession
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
        if isHLS && !targetFilename.lowercased().hasSuffix(".mp4") && !targetFilename.lowercased().hasSuffix(".ts") {
            let base = URL(fileURLWithPath: targetFilename).deletingPathExtension().lastPathComponent
            targetFilename = "\(base).mp4"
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
            pairedAudioURL: variantURL == nil ? media.pairedAudioURL : nil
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

        let totalSize = probe.totalSize
        let supportsRanges = probe.supportsRanges
        let useChunked = supportsRanges && totalSize >= 2 * 1024 * 1024 && maxConnections > 1

        updateTask(id: item.id) { task in
            task.filename = dest.url.lastPathComponent
            task.localRelativePath = dest.relativePath
            if totalSize > 0 { task.totalBytes = totalSize }
            task.chunkCount = useChunked ? maxConnections : 1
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
                let (bytes, response) = try await foregroundSession.bytes(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }

                if http.statusCode == 429 || http.statusCode == 503 {
                    let waitSec = retryDelaySeconds(response: http, attempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
                    continue
                }

                guard http.statusCode == 206 || (http.statusCode == 200 && downloadedInChunk == 0) else {
                    throw NSError(
                        domain: "Getly.HTTP",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                    )
                }

                let writer = try FileHandle(forWritingTo: destinationURL)
                defer { try? writer.close() }
                try writer.seek(toOffset: UInt64(currentStart))

                var buffer = [UInt8]()
                buffer.reserveCapacity(65_536)

                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    if buffer.count >= 65_536 {
                        try writer.write(contentsOf: buffer)
                        let delta = Int64(buffer.count)
                        downloadedInChunk += delta
                        await tracker.addBytes(delta)
                        buffer.removeAll(keepingCapacity: true)
                    }
                }

                if !buffer.isEmpty {
                    try writer.write(contentsOf: buffer)
                    let delta = Int64(buffer.count)
                    downloadedInChunk += delta
                    await tracker.addBytes(delta)
                }

                if downloadedInChunk >= totalInChunk || http.statusCode == 200 {
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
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

        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            var request = makeRequest(url: url, item: item)
            if downloaded > 0 {
                request.setValue("bytes=\(downloaded)-", forHTTPHeaderField: "Range")
            }

            do {
                let (bytes, response) = try await foregroundSession.bytes(for: request)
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

                if http.statusCode == 200 && downloaded > 0 {
                    downloaded = 0
                }

                let resolvedTotal = expectedSize > 0 ? expectedSize : max(0, http.expectedContentLength)
                let writer = try FileHandle(forWritingTo: destinationURL)
                defer { try? writer.close() }
                if downloaded == 0 {
                    try writer.truncate(atOffset: 0)
                } else {
                    try writer.seek(toOffset: UInt64(downloaded))
                }

                var buffer = [UInt8]()
                buffer.reserveCapacity(65_536)
                var lastReport = Date()
                var windowBytes: Int64 = 0

                for try await byte in bytes {
                    try Task.checkCancellation()
                    buffer.append(byte)
                    if buffer.count >= 65_536 {
                        try writer.write(contentsOf: buffer)
                        let delta = Int64(buffer.count)
                        downloaded += delta
                        windowBytes += delta
                        buffer.removeAll(keepingCapacity: true)

                        let elapsed = Date().timeIntervalSince(lastReport)
                        if elapsed >= 0.25 {
                            let speed = Double(windowBytes) / elapsed
                            let snapDownloaded = downloaded
                            if let onProgress {
                                onProgress(snapDownloaded, resolvedTotal, speed)
                            } else {
                                updateTask(id: item.id) { task in
                                    if task.status == .downloading {
                                        task.downloadedBytes = snapDownloaded
                                        if resolvedTotal > 0 { task.totalBytes = resolvedTotal }
                                        task.speedBytesPerSec = speed
                                    }
                                }
                            }
                            lastReport = Date()
                            windowBytes = 0
                        }
                    }
                }

                if !buffer.isEmpty {
                    try writer.write(contentsOf: buffer)
                    downloaded += Int64(buffer.count)
                }
                return
            } catch is CancellationError {
                throw CancellationError()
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
            maxConnections: maxConnections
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
            maxConnections: maxConnections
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
        onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void
    ) async throws {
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

        guard !parsed.segmentURLs.isEmpty else {
            throw NSError(
                domain: "Getly.HLS",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Nessun segmento video trovato nella playlist HLS."]
            )
        }

        let isFmp4 = parsed.initSegmentURL != nil
        let targetExt = isFmp4 ? "mp4" : "ts"
        let baseTitle = URL(fileURLWithPath: item.filename).deletingPathExtension().lastPathComponent
        let finalFilename = storage.sanitizedFilename("\(baseTitle).\(targetExt)")
        let dest = storage.uniqueDestinationURL(category: item.category, filename: finalFilename)

        updateTask(id: item.id) { task in
            task.filename = dest.url.lastPathComponent
            task.localRelativePath = dest.relativePath
            task.totalBytes = Int64(parsed.segmentURLs.count)
            task.downloadedBytes = 0
        }

        var orderedURLs: [URL] = []
        if let initSeg = parsed.initSegmentURL {
            orderedURLs.append(initSeg)
        }
        orderedURLs.append(contentsOf: parsed.segmentURLs)

        let totalSegments = orderedURLs.count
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

        try await withThrowingTaskGroup(of: Void.self) { group in
            func submitNext() {
                guard nextIndex < totalSegments else { return }
                let idx = nextIndex
                let segURL = orderedURLs[idx]
                nextIndex += 1
                group.addTask {
                    let segData = try await self.fetchDataWithRetries(url: segURL, item: item)
                    let segFile = tmpDir.appendingPathComponent(String(format: "%06d.seg", idx))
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

        FileManager.default.createFile(atPath: dest.url.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: dest.url)
        defer { try? outHandle.close() }

        var totalWrittenBytes: Int64 = 0
        for idx in 0..<totalSegments {
            let segFile = tmpDir.appendingPathComponent(String(format: "%06d.seg", idx))
            let segData = try Data(contentsOf: segFile)
            try outHandle.write(contentsOf: segData)
            totalWrittenBytes += Int64(segData.count)
        }

        updateTask(id: item.id) { task in
            task.status = .completed
            task.totalBytes = totalWrittenBytes
            task.downloadedBytes = totalWrittenBytes
            task.speedBytesPerSec = 0
            task.completedAt = Date()
        }
        runningJobs.removeValue(forKey: item.id)
    }

    // MARK: - Networking Helpers & Background Events

    private struct ProbeResult {
        let totalSize: Int64
        let supportsRanges: Bool
        let suggestedFilename: String?
    }

    private func probeRemoteResource(item: DownloadTaskItem) async throws -> ProbeResult {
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

    private func fetchDataWithRetries(url: URL, item: DownloadTaskItem) async throws -> Data {
        let maxAttempts = 5
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let req = makeRequest(url: url, item: item)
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
