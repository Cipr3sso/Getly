import Foundation
import Observation
import SwiftUI

public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case it
    case en

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .it: return "Italiano"
        case .en: return "English"
        }
    }

    public static func detectDefault() -> AppLanguage {
        for lang in Locale.preferredLanguages {
            if lang.lowercased().hasPrefix("it") {
                return .it
            }
            if lang.lowercased().hasPrefix("en") {
                return .en
            }
        }
        return .it
    }
}

public enum AppTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }

    public func title(for lang: AppLanguage) -> String {
        switch self {
        case .system: return lang == .en ? "System" : "Sistema"
        case .dark: return lang == .en ? "Dark" : "Scuro"
        case .light: return lang == .en ? "Light" : "Chiaro"
        }
    }
}

public enum AccentPalette: String, CaseIterable, Codable, Identifiable, Sendable {
    case ocean
    case indigo
    case emerald
    case amber
    case rose
    case system

    public var id: String { rawValue }

    public func title(for lang: AppLanguage) -> String {
        switch self {
        case .ocean: return lang == .en ? "Ocean" : "Oceano"
        case .indigo: return lang == .en ? "Indigo" : "Indaco"
        case .emerald: return lang == .en ? "Emerald" : "Smeraldo"
        case .amber: return lang == .en ? "Amber" : "Ambra"
        case .rose: return lang == .en ? "Rose" : "Rosa"
        case .system: return lang == .en ? "System" : "Sistema"
        }
    }

    public var primaryColor: Color {
        switch self {
        case .ocean: return Color(hex: 0x2563EB)
        case .indigo: return Color(hex: 0x4F46E5)
        case .emerald: return Color(hex: 0x059669)
        case .amber: return Color(hex: 0xD97706)
        case .rose: return Color(hex: 0xE11D48)
        case .system: return .accentColor
        }
    }

    public var secondaryColor: Color {
        switch self {
        case .ocean: return Color(hex: 0x06B6D4)
        case .indigo: return Color(hex: 0x818CF8)
        case .emerald: return Color(hex: 0x10B981)
        case .amber: return Color(hex: 0xF59E0B)
        case .rose: return Color(hex: 0xFB7185)
        case .system: return .accentColor.opacity(0.8)
        }
    }

    public var gradient: LinearGradient {
        LinearGradient(
            colors: [primaryColor, secondaryColor],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

public enum SearchEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case duckduckgo
    case google
    case brave

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .duckduckgo: return "DuckDuckGo"
        case .google: return "Google"
        case .brave: return "Brave Search"
        }
    }

    public var homePageURL: URL {
        switch self {
        case .duckduckgo: return URL(string: "https://duckduckgo.com")!
        case .google: return URL(string: "https://www.google.com")!
        case .brave: return URL(string: "https://search.brave.com")!
        }
    }

    public func searchURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return homePageURL }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        switch self {
        case .duckduckgo:
            return URL(string: "https://duckduckgo.com/?q=\(encoded)")
        case .google:
            return URL(string: "https://www.google.com/search?q=\(encoded)")
        case .brave:
            return URL(string: "https://search.brave.com/search?q=\(encoded)")
        }
    }
}

@MainActor
@Observable
public final class AppSettings {
    public static let shared = AppSettings()

    private enum Keys {
        static let language = "getly.language"
        static let theme = "getly.theme"
        static let accentPalette = "getly.accentPalette"
        static let maxConnections = "getly.maxConnections"
        static let useBackgroundSession = "getly.useBackgroundSession"
        static let requestDesktopSite = "getly.requestDesktopSite"
        static let searchEngine = "getly.searchEngine"
        static let homeURL = "getly.homeURL"
        static let requireVPNForTorrents = "getly.requireVPNForTorrents"
    }

    public var language: AppLanguage {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: Keys.language) }
    }

    public var theme: AppTheme {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: Keys.theme) }
    }

    public var accentPalette: AccentPalette {
        didSet { UserDefaults.standard.set(accentPalette.rawValue, forKey: Keys.accentPalette) }
    }

    public var maxConnectionsPerDownload: Int {
        didSet {
            let clamped = min(8, max(1, maxConnectionsPerDownload))
            if clamped != maxConnectionsPerDownload {
                maxConnectionsPerDownload = clamped
            }
            UserDefaults.standard.set(clamped, forKey: Keys.maxConnections)
        }
    }

    public var useBackgroundSession: Bool {
        didSet { UserDefaults.standard.set(useBackgroundSession, forKey: Keys.useBackgroundSession) }
    }

    public var requestDesktopSite: Bool {
        didSet { UserDefaults.standard.set(requestDesktopSite, forKey: Keys.requestDesktopSite) }
    }

    public var searchEngine: SearchEngine {
        didSet { UserDefaults.standard.set(searchEngine.rawValue, forKey: Keys.searchEngine) }
    }

    public var homeURL: String {
        didSet { UserDefaults.standard.set(homeURL, forKey: Keys.homeURL) }
    }

    public var requireVPNForTorrents: Bool {
        didSet { UserDefaults.standard.set(requireVPNForTorrents, forKey: Keys.requireVPNForTorrents) }
    }

    public var l10n: L10n { L10n(language: language) }
    public var colorScheme: ColorScheme? { theme.colorScheme }

    private init() {
        let defaults = UserDefaults.standard
        if let rawLang = defaults.string(forKey: Keys.language),
           let parsed = AppLanguage(rawValue: rawLang) {
            self.language = parsed
        } else {
            self.language = AppLanguage.detectDefault()
        }

        self.theme = AppTheme(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .system
        self.accentPalette = AccentPalette(rawValue: defaults.string(forKey: Keys.accentPalette) ?? "") ?? .ocean

        let savedConns = defaults.integer(forKey: Keys.maxConnections)
        self.maxConnectionsPerDownload = (1...8).contains(savedConns) ? savedConns : 4

        if defaults.object(forKey: Keys.useBackgroundSession) != nil {
            self.useBackgroundSession = defaults.bool(forKey: Keys.useBackgroundSession)
        } else {
            self.useBackgroundSession = true
        }

        self.requestDesktopSite = defaults.bool(forKey: Keys.requestDesktopSite)
        self.searchEngine = SearchEngine(rawValue: defaults.string(forKey: Keys.searchEngine) ?? "") ?? .duckduckgo
        self.homeURL = defaults.string(forKey: Keys.homeURL) ?? "https://duckduckgo.com"
        if defaults.object(forKey: Keys.requireVPNForTorrents) != nil {
            self.requireVPNForTorrents = defaults.bool(forKey: Keys.requireVPNForTorrents)
        } else {
            self.requireVPNForTorrents = true
        }
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
