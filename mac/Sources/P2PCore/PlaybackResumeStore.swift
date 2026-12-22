import CryptoKit
import Foundation
import Darwin

/// Positions are local preferences keyed by a file identity or a cloud item ID.
public struct PlaybackResumeStore {
    private static let preference = "MoraPlaybackPositions.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public static func fileKey(_ url: URL) -> String {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        if lstat(file.path, &info) == 0 {
            let volume = (try? file.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            let identity = volume.map { "\($0):\(info.st_ino):\(info.st_birthtimespec.tv_sec)" } ?? file.path
            return key(for: "file:\(identity):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)")
        }
        return key(for: "file:\(file.path)")
    }

    public static func key(for identity: String) -> String {
        SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func position(for key: String) -> TimeInterval {
        let position = positions[key] ?? 0
        return position.isFinite && position > 0 ? position : 0
    }

    public func record(_ position: TimeInterval, for key: String, completed: Bool = false) {
        guard position.isFinite, position >= 0 else { return }
        var saved = positions
        if completed || position == 0 {
            guard saved.removeValue(forKey: key) != nil else { return }
        } else {
            guard saved[key] != position else { return }
            saved[key] = position
        }
        defaults.set(saved, forKey: Self.preference)
    }

    private var positions: [String: Double] {
        defaults.dictionary(forKey: Self.preference) as? [String: Double] ?? [:]
    }
}
