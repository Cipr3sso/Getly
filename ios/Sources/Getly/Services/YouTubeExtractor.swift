import Foundation

public enum YouTubeExtractor {
    private struct InnertubeClient {
        let clientID: String
        let clientVersion: String
        let context: [String: Any]
        let userAgent: String
        let sendWebHeaders: Bool
    }

    private static let iosLatestClient = InnertubeClient(
        clientID: "5",
        clientVersion: "21.02.3",
        context: [
            "client": [
                "clientName": "IOS",
                "clientVersion": "21.02.3",
                "deviceMake": "Apple",
                "deviceModel": "iPhone16,2",
                "osName": "iPhone",
                "osVersion": "18.3.2.22D82",
                "hl": "en",
                "gl": "US"
            ]
        ],
        userAgent: "com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        sendWebHeaders: false
    )

    private static let iosBackupClient = InnertubeClient(
        clientID: "5",
        clientVersion: "20.10.4",
        context: [
            "client": [
                "clientName": "IOS",
                "clientVersion": "20.10.4",
                "deviceMake": "Apple",
                "deviceModel": "iPhone16,2",
                "osName": "iPhone",
                "osVersion": "18.3.2.22D82",
                "hl": "en",
                "gl": "US"
            ]
        ],
        userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        sendWebHeaders: false
    )

    public static func isYouTubeURL(_ url: URL) -> Bool {
        extractVideoID(from: url) != nil || {
            let host = (url.host ?? "").lowercased()
            return host.contains("youtube.com") || host == "youtu.be"
        }()
    }

    public static func extractVideoID(from url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)

        if host == "youtu.be" || host == "www.youtu.be" {
            let id = url.pathComponents.dropFirst().first
            return validVideoID(id)
        }

        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            return nil
        }

        if let v = components?.queryItems?.first(where: { $0.name == "v" })?.value,
           let valid = validVideoID(v) {
            return valid
        }

        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.count >= 2 {
            let prefix = parts[0].lowercased()
            if prefix == "shorts" || prefix == "embed" || prefix == "live" || prefix == "v" {
                return validVideoID(parts[1])
            }
        }
        return nil
    }

    private static func validVideoID(_ candidate: String?) -> String? {
        guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count >= 8 && raw.count <= 20 else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return raw
    }

    public static func extract(
        videoID: String,
        pageURL: URL,
        cookieHeader: String?,
        fallbackPlayerJSON: String?
    ) async -> [DetectedMedia] {
        for client in [iosLatestClient, iosBackupClient] {
            if let playerDict = await fetchInnertubePlayer(videoID: videoID, client: client) {
                let results = parseStreamingData(
                    playerDict: playerDict,
                    videoID: videoID,
                    pageURL: pageURL,
                    userAgent: client.userAgent,
                    cookieHeader: nil,
                    referer: nil
                )
                if !results.isEmpty {
                    return results
                }
            }
        }

        if let jsonStr = fallbackPlayerJSON,
           let data = jsonStr.data(using: .utf8),
           let playerDict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
            let results = parseStreamingData(
                playerDict: playerDict,
                videoID: videoID,
                pageURL: pageURL,
                userAgent: ua,
                cookieHeader: cookieHeader,
                referer: pageURL.absoluteString
            )
            if !results.isEmpty {
                return results
            }
        }

        return []
    }

    public static func refreshStreamURLs(
        videoID: String,
        qualityLabel: String?,
        isAudioOnly: Bool
    ) async -> (url: URL, pairedAudioURL: URL?, userAgent: String?)? {
        guard let pageURL = URL(string: "https://www.youtube.com/watch?v=\(videoID)") else {
            return nil
        }
        let items = await extract(
            videoID: videoID,
            pageURL: pageURL,
            cookieHeader: nil,
            fallbackPlayerJSON: nil
        )
        guard !items.isEmpty else { return nil }

        if isAudioOnly {
            if let audioItem = items.first(where: { $0.category == .audio }) {
                return (audioItem.url, nil, audioItem.userAgent)
            }
            if let pairedAudio = items.first(where: { $0.pairedAudioURL != nil }) {
                return (pairedAudio.pairedAudioURL!, nil, pairedAudio.userAgent)
            }
            return nil
        }

        if let qualityLabel,
           let matched = items.first(where: { $0.category == .video && $0.qualityLabel == qualityLabel }) {
            return (matched.url, matched.pairedAudioURL, matched.userAgent)
        }
        if let firstVideo = items.first(where: { $0.category == .video }) {
            return (firstVideo.url, firstVideo.pairedAudioURL, firstVideo.userAgent)
        }
        return nil
    }

    private static func fetchInnertubePlayer(
        videoID: String,
        client: InnertubeClient
    ) async -> [String: Any]? {
        guard let apiURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }

        let body: [String: Any] = [
            "videoId": videoID,
            "context": client.context,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return nil
        }

        var request = URLRequest(url: apiURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(client.clientID, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(client.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        return json
    }

    private static func parseStreamingData(
        playerDict: [String: Any],
        videoID: String,
        pageURL: URL,
        userAgent: String,
        cookieHeader: String?,
        referer: String?
    ) -> [DetectedMedia] {
        guard let streamingData = playerDict["streamingData"] as? [String: Any] else {
            return []
        }

        let videoDetails = playerDict["videoDetails"] as? [String: Any]
        let rawTitle = (videoDetails?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = (rawTitle?.isEmpty == false) ? rawTitle! : "YouTube_\(videoID)"
        let safeBaseName = FileStorageManager.shared.sanitizedFilename(cleanTitle)

        let progressiveFormats = (streamingData["formats"] as? [[String: Any]]) ?? []
        let adaptiveFormats = (streamingData["adaptiveFormats"] as? [[String: Any]]) ?? []

        // Pick best direct AAC M4A audio stream for lossless muxing with HD adaptive MP4
        var bestAudioURL: URL?
        var bestAudioBitrate = -1
        var bestAudioSize: Int64?

        for fmt in adaptiveFormats {
            let mime = (fmt["mimeType"] as? String ?? "").lowercased()
            guard mime.contains("audio/mp4") || mime.contains("mp4a") else { continue }
            guard let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) else { continue }
            let bitrate = (fmt["bitrate"] as? Int) ?? (fmt["averageBitrate"] as? Int) ?? 0
            if bitrate > bestAudioBitrate {
                bestAudioBitrate = bitrate
                bestAudioURL = url
                if let cl = fmt["contentLength"] as? String, let parsed = Int64(cl) {
                    bestAudioSize = parsed
                } else if let clNum = fmt["contentLength"] as? NSNumber {
                    bestAudioSize = clNum.int64Value
                }
            }
        }

        var results: [DetectedMedia] = []
        var seenResolutions = Set<Int>()

        // 1. Direct H.264 MP4 adaptive streams (supports both landscape 1920x1080 and vertical Shorts 1080x1920)
        if let audioURL = bestAudioURL {
            let mp4VideoStreams = adaptiveFormats.compactMap { fmt -> (res: Int, bitrate: Int, size: Int64?, url: URL)? in
                let mime = (fmt["mimeType"] as? String ?? "").lowercased()
                guard mime.contains("video/mp4") && mime.contains("avc1") else { return nil }
                guard let urlStr = fmt["url"] as? String, let url = URL(string: urlStr) else { return nil }
                let width = (fmt["width"] as? Int) ?? 0
                let height = (fmt["height"] as? Int) ?? 0
                let shortEdge = (width > 0 && height > 0) ? min(width, height) : max(width, height)
                let bitrate = (fmt["bitrate"] as? Int) ?? 0
                let size: Int64? = {
                    if let cl = fmt["contentLength"] as? String { return Int64(cl) }
                    if let clNum = fmt["contentLength"] as? NSNumber { return clNum.int64Value }
                    return nil
                }()
                return (shortEdge, bitrate, size, url)
            }
            .sorted { ($0.res, $0.bitrate) > ($1.res, $1.bitrate) }

            for stream in mp4VideoStreams where stream.res >= 360 {
                if seenResolutions.contains(stream.res) { continue }
                seenResolutions.insert(stream.res)
                let combinedSize: Int64? = {
                    if let vs = stream.size, let asz = bestAudioSize { return vs + asz }
                    return stream.size
                }()
                results.append(
                    DetectedMedia(
                        url: stream.url,
                        title: cleanTitle,
                        filename: "\(safeBaseName)_\(stream.res)p.mp4",
                        category: .video,
                        mimeType: "video/mp4",
                        contentLength: combinedSize,
                        sourceKind: "youtube",
                        referer: referer,
                        userAgent: userAgent,
                        cookieHeader: cookieHeader,
                        isHLS: false,
                        qualityLabel: "\(stream.res)p MP4",
                        pairedAudioURL: audioURL,
                        youtubeVideoID: videoID
                    )
                )
                if results.count >= 3 { break }
            }
        }

        // 2. Direct muxed progressive MP4 streams (fallback if adaptive MP4 not available)
        for fmt in progressiveFormats {
            let mime = (fmt["mimeType"] as? String ?? "").lowercased()
            guard mime.contains("video/mp4"),
                  let urlStr = fmt["url"] as? String,
                  let url = URL(string: urlStr) else { continue }
            let width = (fmt["width"] as? Int) ?? 0
            let height = (fmt["height"] as? Int) ?? 360
            let shortEdge = (width > 0 && height > 0) ? min(width, height) : max(width, height)
            let size: Int64? = {
                if let cl = fmt["contentLength"] as? String { return Int64(cl) }
                if let clNum = fmt["contentLength"] as? NSNumber { return clNum.int64Value }
                return nil
            }()
            results.append(
                DetectedMedia(
                    url: url,
                    title: cleanTitle,
                    filename: "\(safeBaseName)_\(shortEdge)p.mp4",
                    category: .video,
                    mimeType: "video/mp4",
                    contentLength: size,
                    sourceKind: "youtube",
                    referer: referer,
                    userAgent: userAgent,
                    cookieHeader: cookieHeader,
                    isHLS: false,
                    qualityLabel: "\(shortEdge)p Fast",
                    youtubeVideoID: videoID
                )
            )
        }

        // 3. HLS fallback if no MP4 URLs were returned
        if results.isEmpty,
           let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            results.append(
                DetectedMedia(
                    url: hlsURL,
                    title: cleanTitle,
                    filename: "\(safeBaseName).mp4",
                    category: .video,
                    mimeType: "application/x-mpegURL",
                    sourceKind: "youtube-hls",
                    referer: referer,
                    userAgent: userAgent,
                    cookieHeader: cookieHeader,
                    isHLS: true,
                    qualityLabel: "HLS HD",
                    youtubeVideoID: videoID
                )
            )
        }

        // 4. Audio-only M4A option
        if let audioURL = bestAudioURL {
            results.append(
                DetectedMedia(
                    url: audioURL,
                    title: cleanTitle,
                    filename: "\(safeBaseName).m4a",
                    category: .audio,
                    mimeType: "audio/mp4",
                    contentLength: bestAudioSize,
                    sourceKind: "youtube-audio",
                    referer: referer,
                    userAgent: userAgent,
                    cookieHeader: cookieHeader,
                    isHLS: false,
                    qualityLabel: "Audio M4A",
                    youtubeVideoID: videoID
                )
            )
        }

        return results
    }
}
