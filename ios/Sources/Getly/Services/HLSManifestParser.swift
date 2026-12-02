import Foundation

public struct HLSByteRange: Sendable, Hashable {
    public let offset: Int64
    public let length: Int64

    public var httpRangeHeaderValue: String {
        let end = offset + max(0, length - 1)
        return "bytes=\(offset)-\(end)"
    }
}

public struct HLSSegment: Sendable {
    public let url: URL
    public let byteRange: HLSByteRange?
}

public struct HLSPlaylistData: Sendable {
    public let isMaster: Bool
    public let variants: [HLSVariant]
    public let initSegmentURL: URL?
    public let initSegmentByteRange: HLSByteRange?
    public let segments: [HLSSegment]
    public var segmentURLs: [URL] { segments.map(\.url) }
    public let isDRMProtected: Bool
    public let aesKeyURI: URL?
    public let aesIV: Data?
    public let mediaSequence: Int
    public let isAudioOnly: Bool
}

public enum HLSManifestParser {
    public static func parse(manifestText: String, baseURL: URL) -> HLSPlaylistData {
        let lines = manifestText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var variants: [HLSVariant] = []
        var audioRenditionVariants: [HLSVariant] = []
        var segments: [HLSSegment] = []
        var initSegmentURL: URL?
        var initSegmentByteRange: HLSByteRange?
        var aesKeyURI: URL?
        var aesIV: Data?
        var isDRMProtected = false
        var mediaSequence = 0
        var hasVideoVariant = false
        var hasAudioCodecVariant = false

        var pendingBandwidth: Int?
        var pendingResolution: String?
        var pendingByteRange: HLSByteRange?
        var lastOffsetByURL: [URL: Int64] = [:]
        var expectVariantURL = false
        var expectSegmentURL = false

        for line in lines {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let raw = line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)
                if let seq = Int(raw) {
                    mediaSequence = seq
                }
                continue
            }

            if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "").uppercased()
                if method.contains("SAMPLE-AES") || method.contains("FAIRPLAY") {
                    isDRMProtected = true
                } else if method == "AES-128", let uri = attrs["URI"],
                          let keyURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    aesKeyURI = keyURL
                    if let rawIV = attrs["IV"] {
                        aesIV = parseHexIV(rawIV)
                    }
                }
                continue
            }

            if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"], let mapURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    initSegmentURL = mapURL
                    if let rawRange = attrs["BYTERANGE"] {
                        initSegmentByteRange = parseByteRange(rawRange, defaultOffset: 0)
                    }
                }
                continue
            }

            if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                // Offset may depend on the segment URL if omitted; store sentinel offset -1 when absent
                pendingByteRange = parseByteRange(raw, defaultOffset: -1)
                continue
            }

            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                let type = (attrs["TYPE"] ?? "").uppercased()
                if type == "AUDIO", let uri = attrs["URI"],
                   let audioURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    let name = attrs["NAME"] ?? attrs["LANGUAGE"] ?? "Audio"
                    audioRenditionVariants.append(HLSVariant(url: audioURL, label: name))
                }
                continue
            }

            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                pendingBandwidth = Int(attrs["BANDWIDTH"] ?? "")
                pendingResolution = attrs["RESOLUTION"]
                let codecs = (attrs["CODECS"] ?? "").lowercased()
                let hasVideoCodec = codecs.contains("avc") || codecs.contains("hvc") || codecs.contains("hev") ||
                    codecs.contains("vp09") || codecs.contains("av01") || pendingResolution != nil
                let hasAudioCodec = codecs.contains("mp4a") || codecs.contains("mp3") ||
                    codecs.contains("opus") || codecs.contains("ac-3") || codecs.contains("ec-3")
                if hasVideoCodec {
                    hasVideoVariant = true
                } else if hasAudioCodec {
                    hasAudioCodecVariant = true
                }
                expectVariantURL = true
                continue
            }

            if line.hasPrefix("#EXTINF:") {
                expectSegmentURL = true
                continue
            }

            if line.hasPrefix("#") {
                continue
            }

            guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                expectVariantURL = false
                expectSegmentURL = false
                pendingByteRange = nil
                continue
            }

            if expectVariantURL {
                variants.append(HLSVariant(url: resolved, resolution: pendingResolution, bandwidth: pendingBandwidth))
                pendingBandwidth = nil
                pendingResolution = nil
                expectVariantURL = false
            } else if expectSegmentURL {
                var finalRange: HLSByteRange?
                if let br = pendingByteRange {
                    let offset = br.offset >= 0 ? br.offset : (lastOffsetByURL[resolved] ?? 0)
                    finalRange = HLSByteRange(offset: offset, length: br.length)
                    lastOffsetByURL[resolved] = offset + br.length
                    pendingByteRange = nil
                }
                segments.append(HLSSegment(url: resolved, byteRange: finalRange))
                expectSegmentURL = false
            }
        }

        if variants.isEmpty && !audioRenditionVariants.isEmpty {
            variants = audioRenditionVariants
        }

        let sortedVariants = variants.sorted { ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0) }
        let host = (baseURL.host ?? "").lowercased()
        let pathLower = baseURL.absoluteString.lowercased()
        let hostIsAudio = host.contains("sndcdn.com") || host.contains("soundcloud") ||
            pathLower.contains("hls-media") || pathLower.contains("hls-opus")
        let isAudioOnly = hostIsAudio ||
            (!hasVideoVariant && (hasAudioCodecVariant || !audioRenditionVariants.isEmpty && variants.count == audioRenditionVariants.count))

        return HLSPlaylistData(
            isMaster: !sortedVariants.isEmpty,
            variants: sortedVariants,
            initSegmentURL: initSegmentURL,
            initSegmentByteRange: initSegmentByteRange,
            segments: segments,
            isDRMProtected: isDRMProtected,
            aesKeyURI: aesKeyURI,
            aesIV: aesIV,
            mediaSequence: mediaSequence,
            isAudioOnly: isAudioOnly
        )
    }

    private static func parseByteRange(_ raw: String, defaultOffset: Int64) -> HLSByteRange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", maxSplits: 1)
        guard let lenStr = parts.first, let len = Int64(lenStr), len > 0 else {
            return nil
        }
        let offset: Int64
        if parts.count == 2, let parsedOffset = Int64(parts[1]), parsedOffset >= 0 {
            offset = parsedOffset
        } else {
            offset = defaultOffset
        }
        return HLSByteRange(offset: offset, length: len)
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hex.hasPrefix("0x") {
            hex = String(hex.dropFirst(2))
        }
        guard hex.count <= 32 else { return nil }
        let padded = String(repeating: "0", count: max(0, 32 - hex.count)) + hex
        var data = Data(capacity: 16)
        var idx = padded.startIndex
        for _ in 0..<16 {
            let nextIdx = padded.index(idx, offsetBy: 2)
            let byteStr = padded[idx..<nextIdx]
            guard let b = UInt8(byteStr, radix: 16) else { return nil }
            data.append(b)
            idx = nextIdx
        }
        return data
    }

    public static func fetchVariants(
        for url: URL,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil
    ) async -> [HLSVariant] {
        var req = URLRequest(url: url, timeoutInterval: 20)
        if let referer, !referer.isEmpty { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let userAgent, !userAgent.isEmpty { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if let cookieHeader, !cookieHeader.isEmpty { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }

        let finalURL = response.url ?? url
        return parse(manifestText: text, baseURL: finalURL).variants
    }

    private static func parseAttributes(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var currentKey = ""
        var currentVal = ""
        var inQuotes = false
        var readingKey = true

        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if readingKey && ch == "=" {
                readingKey = false
                continue
            }
            if !inQuotes && ch == "," {
                if !currentKey.isEmpty {
                    result[currentKey.trimmingCharacters(in: .whitespaces).uppercased()] = currentVal.trimmingCharacters(in: .whitespaces)
                }
                currentKey = ""
                currentVal = ""
                readingKey = true
                continue
            }
            if readingKey {
                currentKey.append(ch)
            } else {
                currentVal.append(ch)
            }
        }
        if !currentKey.isEmpty {
            result[currentKey.trimmingCharacters(in: .whitespaces).uppercased()] = currentVal.trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}
