import Foundation

/// The last library view on this Mac, independent of the download queue and disk archives.
public struct LibraryBrowsingPosition: Codable, Equatable {
    public enum Tab: String, Codable {
        case media, sources, cloud, sharing

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if value == "series" || value == "singles" {
                self = .media
            } else if let tab = Tab(rawValue: value) {
                self = tab
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown library tab")
            }
        }
    }
    public enum MediaLayout: String, Codable { case list, card }
    public enum MediaAvailability: String, Codable { case all, offline, online }

    public let tab: Tab
    public let seriesID: String?
    public let volumeID: String?
    public let mediaLayout: MediaLayout?
    public let cloudLayout: MediaLayout?
    public let mediaSidebarCollapsed: Bool?
    // Keep decoding the old switch state for previously saved views.
    public let mediaOnline: Bool?
    public let mediaAvailability: MediaAvailability?
    public let mediaTag: String?
    public let mediaPage: Int?
    public let mediaPageSize: Int?
    public let query: String
    public let scrollY: Double

    private static let key = "FrameLibraryBrowsingPosition.v1"

    public static func startup(saved: Self?) -> Self {
        Self(tab: .media, seriesID: nil, volumeID: nil, mediaLayout: .card, cloudLayout: saved?.cloudLayout,
             mediaSidebarCollapsed: saved?.mediaSidebarCollapsed, mediaOnline: nil,
             mediaAvailability: .online, mediaTag: nil, mediaPage: 1,
             mediaPageSize: saved?.mediaPageSize, query: "", scrollY: 0)
    }

    public static func load(from defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public static func decode(_ payload: [String: Any]) throws -> Self {
        guard JSONSerialization.isValidJSONObject(payload) else { throw CocoaError(.coderInvalidValue) }
        let data = try JSONSerialization.data(withJSONObject: payload)
        let position = try JSONDecoder().decode(Self.self, from: data)
        guard position.scrollY.isFinite, position.scrollY >= 0 else { throw CocoaError(.coderInvalidValue) }
        return position
    }

    public func save(in defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
    }

    public static func save(_ payload: [String: Any], in defaults: UserDefaults = .standard) throws {
        try decode(payload).save(in: defaults)
    }
}
