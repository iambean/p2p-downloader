import Foundation

/// The small, stable result envelope emitted by Frame's resumable legacy
/// migration command.  Mora uses this type for UI and retry decisions without
/// importing Frame's Python implementation.
public struct ArchiveMigrationResult: Codable, Equatable, Sendable {
    public let status: String
    public let retry: Bool
    public let message: String?
    public let migrated: Int?
    public let pending: Int?
    public let volumes: Int?
    public let reason: String?
    public let disks: [ArchiveMigrationDiskResult]

    public init(status: String, retry: Bool, message: String? = nil,
                migrated: Int? = nil, pending: Int? = nil, volumes: Int? = nil,
                reason: String? = nil, disks: [ArchiveMigrationDiskResult] = []) {
        self.status = status
        self.retry = retry
        self.message = message
        self.migrated = migrated
        self.pending = pending
        self.volumes = volumes
        self.reason = reason
        self.disks = disks
    }
}

public struct ArchiveMigrationDiskResult: Codable, Equatable, Sendable {
    public let disk: String?
    public let physicalUUID: String?
    public let status: String
    public let matched: Int?
    public let pending: Int?
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case disk, physicalUUID = "physical_uuid", status, matched, pending, reason
    }
}

/// Mount notifications are coalesced here. A full check wins over any UUID
/// subset collected before it runs, which keeps wake/start checks complete.
public struct ArchiveMigrationTargets: Equatable, Sendable {
    public init() {}
    private(set) public var checksAllVolumes = false
    private(set) public var volumeUUIDs = Set<String>()

    public mutating func enqueue(volumeUUID: String?) {
        guard let volumeUUID, !volumeUUID.isEmpty else {
            checksAllVolumes = true
            volumeUUIDs.removeAll()
            return
        }
        guard !checksAllVolumes else { return }
        volumeUUIDs.insert(volumeUUID)
    }

    public mutating func take() -> (all: Bool, volumeUUIDs: [String]) {
        let value = (checksAllVolumes, volumeUUIDs.sorted())
        checksAllVolumes = false
        volumeUUIDs.removeAll()
        return value
    }
}

public enum ArchiveMigrationOutput {
    /// Parse a final JSON object from a command that may also print progress
    /// lines.  A non-zero exit or missing result is always retryable.
    public static func parse(_ data: Data, stderr: Data = Data(), exitStatus: Int32) -> ArchiveMigrationResult {
        let text = String(decoding: data, as: UTF8.self)
        let objects = text.split(whereSeparator: \.isNewline).reversed().compactMap { line -> [String: Any]? in
            guard let value = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { return nil }
            return value as? [String: Any]
        }
        if let object = objects.first, let rawStatus = object["status"] as? String {
            let status = exitStatus == 0 ? rawStatus : "retry"
            let retry = exitStatus != 0 || (object["retry"] as? Bool ?? (status == "retry"))
            let message = object["message"] as? String ?? object["error"] as? String
            let disks = (object["disks"] as? [[String: Any]] ?? []).compactMap { raw -> ArchiveMigrationDiskResult? in
                guard let status = raw["status"] as? String else { return nil }
                return ArchiveMigrationDiskResult(disk: raw["disk"] as? String,
                                                  physicalUUID: raw["physical_uuid"] as? String,
                                                  status: status,
                                                  matched: raw["matched"] as? Int,
                                                  pending: raw["pending"] as? Int,
                                                  reason: raw["reason"] as? String)
            }
            return ArchiveMigrationResult(status: status, retry: retry, message: message,
                                          migrated: object["migrated"] as? Int,
                                          pending: object["pending"] as? Int,
                                          volumes: object["volumes"] as? Int,
                                          reason: object["reason"] as? String ?? message,
                                          disks: disks)
        }
        let detail = String(decoding: stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ArchiveMigrationResult(status: "retry", retry: true,
                                      message: detail.isEmpty ? "Frame 旧档案迁移没有返回结果。" : detail)
    }
}
