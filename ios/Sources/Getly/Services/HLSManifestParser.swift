import Foundation

public struct HLSPlaylistData: Sendable {
    public let isMaster: Bool
    public let variants: [HLSVariant]
    public let initSegmentURL: URL?
    public let segmentURLs: [URL]
    public let isDRMProtected: Bool
    public let aesKeyURI: URL?
}

public enum HLSManifestParser {
    public static func parse(manifestText: String, baseURL: URL) -> HLSPlaylistData {
        let lines = manifestText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var variants: [HLSVariant] = []
        var segmentURLs: [URL] = []
        var initSegmentURL: URL?
        var aesKeyURI: URL?
        var isDRMProtected = false

        var pendingBandwidth: Int?
        var pendingResolution: String?
        var expectVariantURL = false
        var expectSegmentURL = false

        for line in lines {
            if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "").uppercased()
                if method.contains("SAMPLE-AES") || method.contains("FAIRPLAY") {
                    isDRMProtected = true
                } else if method == "AES-128", let uri = attrs["URI"],
                          let keyURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    aesKeyURI = keyURL
                }
                continue
            }

            if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"], let mapURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    initSegmentURL = mapURL
                }
                continue
            }

            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                pendingBandwidth = Int(attrs["BANDWIDTH"] ?? "")
                pendingResolution = attrs["RESOLUTION"]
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
                continue
            }

            if expectVariantURL {
                variants.append(HLSVariant(url: resolved, resolution: pendingResolution, bandwidth: pendingBandwidth))
                pendingBandwidth = nil
                pendingResolution = nil
                expectVariantURL = false
            } else if expectSegmentURL {
                segmentURLs.append(resolved)
                expectSegmentURL = false
            }
        }

        let sortedVariants = variants.sorted { ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0) }
        return HLSPlaylistData(
            isMaster: !sortedVariants.isEmpty,
            variants: sortedVariants,
            initSegmentURL: initSegmentURL,
            segmentURLs: segmentURLs,
            isDRMProtected: isDRMProtected,
            aesKeyURI: aesKeyURI
        )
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
