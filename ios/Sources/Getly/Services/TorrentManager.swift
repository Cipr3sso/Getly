import Foundation
import Observation
import SwiftTorrent

public struct TorrentTaskModel: Identifiable, Hashable, Sendable {
    public let id: String
    public let infoHash: InfoHash
    public var name: String
    public var state: TorrentState
    public var progress: Double
    public var downloadRate: Double
    public var uploadRate: Double
    public var totalDownloaded: Int64
    public var totalSize: Int64
    public var numPeers: Int
    public var numSeeds: Int
    public var piecesCompleted: Int
    public var piecesTotal: Int
    public var statusNote: String?

    public var isDownloadingOrActive: Bool {
        switch state {
        case .checkingFiles, .downloadingMetadata, .downloading:
            return true
        case .seeding, .paused, .stopped, .error:
            return false
        }
    }

    public var isPaused: Bool {
        state == .paused || state == .stopped
    }

    public var formattedSize: String {
        let dl = ByteCountFormatter.string(fromByteCount: max(0, totalDownloaded), countStyle: .file)
        if totalSize > 0 {
            let total = ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
            return "\(dl) / \(total)"
        }
        return totalDownloaded > 0 ? dl : "—"
    }

    public var formattedSpeed: String {
        guard downloadRate > 10 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(downloadRate), countStyle: .file) + "/s"
    }

    public func stateLabel(for lang: AppLanguage) -> String {
        switch state {
        case .checkingFiles: return lang == .en ? "Checking" : "Verifica file"
        case .downloadingMetadata: return lang == .en ? "Fetching metadata..." : "Recupero metadati..."
        case .downloading: return lang == .en ? "Downloading" : "In corso"
        case .seeding: return lang == .en ? "Seeding / Completed" : "Completato / Seeding"
        case .paused: return lang == .en ? "Paused" : "In pausa"
        case .stopped: return lang == .en ? "Stopped" : "Fermato"
        case .error: return lang == .en ? "Error" : "Errore"
        }
    }
}

@MainActor
@Observable
public final class TorrentManager {
    public static let shared = TorrentManager()

    public var torrents: [TorrentTaskModel] = []
    public var lastAlertMessage: String?

    public var activeCount: Int {
        torrents.filter { $0.isDownloadingOrActive }.count
    }

    public var totalDownloadSpeedBps: Double {
        torrents.filter { $0.isDownloadingOrActive }.reduce(0.0) { $0 + $1.downloadRate }
    }

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var dhtStarted = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var pauseNotes: [String: String] = [:]

    private init() {
        VPNMonitor.shared.onVPNStateChanged = { [weak self] isConnected in
            guard let self else { return }
            if !isConnected && AppSettings.shared.requireVPNForTorrents {
                Task { @MainActor [weak self] in
                    await self?.triggerVPNKillSwitch()
                }
            }
        }
    }

    public func checkVPNAllowed() -> Bool {
        let connected = VPNMonitor.shared.refreshStatus()
        if AppSettings.shared.requireVPNForTorrents && !connected {
            lastAlertMessage = AppSettings.shared.l10n.vpnShieldBlockedMsg
            return false
        }
        return true
    }

    private func ensureSession() async -> Session {
        if let existing = session {
            return existing
        }
        let savePath = FileStorageManager.shared.torrentsRootURL.path
        let settings = SessionSettings(
            listenPort: 6881,
            maxConnections: 120,
            maxConnectionsPerTorrent: 40,
            dhtEnabled: true,
            dhtPort: 6881,
            userAgent: "Getly-iOS/1.0",
            savePath: savePath
        )
        let newSession = Session(settings: settings)
        self.session = newSession
        if !dhtStarted {
            dhtStarted = true
            try? await newSession.startDHT()
        }
        startPolling()
        return newSession
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let session = self.session else { return }
                let statuses = await session.allStatus()
                self.torrents = statuses.map { st in
                    let id = st.infoHash.description
                    return TorrentTaskModel(
                        id: id,
                        infoHash: st.infoHash,
                        name: st.name.isEmpty ? "Torrent \(id.prefix(8))" : st.name,
                        state: st.state,
                        progress: st.progress,
                        downloadRate: st.downloadRate,
                        uploadRate: st.uploadRate,
                        totalDownloaded: st.totalDownloaded,
                        totalSize: st.totalSize,
                        numPeers: st.numPeers,
                        numSeeds: st.numSeeds,
                        piecesCompleted: st.piecesCompleted,
                        piecesTotal: st.piecesTotal,
                        statusNote: self.pauseNotes[id]
                    )
                }

                if AppSettings.shared.requireVPNForTorrents && !VPNMonitor.shared.refreshStatus() {
                    if self.torrents.contains(where: { $0.isDownloadingOrActive }) {
                        await self.triggerVPNKillSwitch()
                    }
                }

                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func triggerVPNKillSwitch() async {
        guard let session else { return }
        await session.pauseAll()
        let note = AppSettings.shared.l10n.vpnKillSwitchPausedMsg
        for item in torrents where item.isDownloadingOrActive {
            pauseNotes[item.id] = note
        }
        if torrents.contains(where: { $0.isDownloadingOrActive }) {
            lastAlertMessage = note
        }
        let statuses = await session.allStatus()
        self.torrents = statuses.map { st in
            let id = st.infoHash.description
            return TorrentTaskModel(
                id: id,
                infoHash: st.infoHash,
                name: st.name.isEmpty ? "Torrent \(id.prefix(8))" : st.name,
                state: .paused,
                progress: st.progress,
                downloadRate: 0,
                uploadRate: 0,
                totalDownloaded: st.totalDownloaded,
                totalSize: st.totalSize,
                numPeers: 0,
                numSeeds: 0,
                piecesCompleted: st.piecesCompleted,
                piecesTotal: st.piecesTotal,
                statusNote: self.pauseNotes[id]
            )
        }
    }

    @discardableResult
    public func addMagnet(_ uri: String) async -> Bool {
        guard checkVPNAllowed() else { return false }
        let savePath = FileStorageManager.shared.torrentsRootURL.path
        do {
            let params = try AddTorrentParams.fromMagnet(uri.trimmingCharacters(in: .whitespacesAndNewlines), savePath: savePath)
            let session = await ensureSession()
            let handle = try await session.addTorrent(params)
            let hashHex = await handle.infoHash.description
            pauseNotes.removeValue(forKey: hashHex)
            try await handle.start()
            return true
        } catch {
            lastAlertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func addTorrentFile(at url: URL) async -> Bool {
        guard checkVPNAllowed() else { return false }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            return await addTorrentData(data, suggestedName: url.lastPathComponent)
        } catch {
            lastAlertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func addTorrentData(_ data: Data, suggestedName: String = "download.torrent") async -> Bool {
        guard checkVPNAllowed() else { return false }
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("getly_\(UUID().uuidString)_\(suggestedName)")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        do {
            try data.write(to: tmpFile, options: [.atomic])
            let savePath = FileStorageManager.shared.torrentsRootURL.path
            let params = try AddTorrentParams.fromFile(tmpFile.path, savePath: savePath)
            let session = await ensureSession()
            let handle = try await session.addTorrent(params)
            let hashHex = await handle.infoHash.description
            pauseNotes.removeValue(forKey: hashHex)
            try await handle.start()
            return true
        } catch {
            lastAlertMessage = error.localizedDescription
            return false
        }
    }

    public func pause(infoHash: InfoHash) async {
        guard let session, let handle = await session.torrent(for: infoHash) else { return }
        await handle.pause()
    }

    public func resume(infoHash: InfoHash) async {
        guard checkVPNAllowed() else { return }
        pauseNotes.removeValue(forKey: infoHash.description)
        guard let session, let handle = await session.torrent(for: infoHash) else { return }
        try? await handle.resume()
    }

    public func remove(infoHash: InfoHash, deleteFiles: Bool = true) async {
        pauseNotes.removeValue(forKey: infoHash.description)
        await session?.removeTorrent(infoHash, deleteFiles: deleteFiles)
        torrents.removeAll { $0.infoHash == infoHash }
    }
}
