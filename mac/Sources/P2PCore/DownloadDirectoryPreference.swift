import Foundation

public enum DownloadDirectoryMode: String {
    case recent, fixed
}

public struct DownloadDirectoryPreference {
    public var mode: DownloadDirectoryMode
    public var fixed: String
    public private(set) var recent: String

    public init(defaults: UserDefaults) {
        fixed = defaults.string(forKey: "fixedDownloadDirectory") ?? defaults.string(forKey: "outputDirectory") ?? ""
        recent = defaults.string(forKey: "recentDownloadDirectory") ?? ""
        mode = defaults.string(forKey: "downloadDirectoryMode").flatMap(DownloadDirectoryMode.init)
            ?? (fixed.isEmpty ? .recent : .fixed)
        if mode == .fixed && fixed.isEmpty { mode = .recent }
    }

    public var destination: String { mode == .fixed ? fixed : recent }

    public mutating func accepted(_ directory: String?) {
        if let directory, directory.hasPrefix("/") { recent = directory }
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: "downloadDirectoryMode")
        defaults.set(fixed, forKey: "fixedDownloadDirectory")
        defaults.set(recent, forKey: "recentDownloadDirectory")
    }
}
