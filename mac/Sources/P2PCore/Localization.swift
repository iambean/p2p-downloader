import Foundation

public enum AppLanguage: String, CaseIterable, Sendable {
    case system, chinese = "zh-Hans", english = "en"
    public static func stored(_ value: String?) -> AppLanguage {
        value.flatMap(AppLanguage.init(rawValue:)) ?? .english
    }

    /// Configure AppKit/Sparkle before the application or its windows are created.
    public static func prepareSystemDialogs(defaults: UserDefaults = .standard) {
        let language = stored(defaults.string(forKey: "appLanguage"))
        if language == .system { defaults.removeObject(forKey: "AppleLanguages") }
        else { defaults.set([language.rawValue], forKey: "AppleLanguages") }
    }
    public func resolved(preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        self == .system ? ((preferred.first ?? "en").hasPrefix("zh") ? .chinese : .english) : self
    }
}

public struct L10n: Sendable {
    public let language: AppLanguage
    public init(_ language: AppLanguage) { self.language = language.resolved() }
    public static let catalog: [String: String] = {
        var catalogs = [Bundle.main.resourceURL?.appendingPathComponent("locales/en.json")]
        #if DEBUG
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("locales/en.json")
        catalogs.append(source)
        #endif
        for url in catalogs.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url), let values = try? JSONDecoder().decode([String: String].self, from: data) { return values }
        }
        return [:]
    }()
    public func text(_ key: String) -> String {
        guard language == .english else { return key }
        if let translated = Self.catalog[key] { return translated }
        // Only replace known message prefixes, not file names embedded in diagnostics.
        for prefix in Self.catalog.keys.filter({ $0.hasSuffix("：") || $0.hasSuffix("\n") || $0.hasSuffix(" ") }).sorted(by: { $0.count > $1.count }) {
            if key.hasPrefix(prefix) { return Self.catalog[prefix]! + String(key.dropFirst(prefix.count)) }
        }
        return key
    }
    public func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale(identifier: language == .english ? "en_US" : "zh_CN"), arguments: arguments)
    }
}
