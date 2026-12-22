import Foundation

public struct YouTubeSessionCookie: Codable, Sendable {
    public let domain: String
    public let path: String
    public let name: String
    public let value: String
    public let secure: Bool
    public let expires: Int
    public let httpOnly: Bool

    public init?(cookie: HTTPCookie) {
        let host = cookie.domain.lowercased()
        guard host == "youtube.com" || host.hasSuffix(".youtube.com"),
              cookie.expiresDate.map({ $0.timeIntervalSinceNow > 0 }) ?? true,
              !cookie.name.isEmpty, cookie.path.hasPrefix("/"),
              [host, cookie.path, cookie.name, cookie.value].allSatisfy({
                  $0.rangeOfCharacter(from: .controlCharacters) == nil
              }) else { return nil }
        domain = host
        path = cookie.path
        name = cookie.name
        value = cookie.value
        secure = cookie.isSecure
        expires = Int(cookie.expiresDate?.timeIntervalSince1970 ?? 0)
        httpOnly = cookie.isHTTPOnly
    }
}

public struct DiagnosticInfo: Codable, Equatable, Identifiable {
    public let code: String
    public let stage: String
    public let upstream: String
    public let exitCode: Int?
    public var id: String { code + ":" + stage + ":" + upstream }
    public static func safeText(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)https?://[^\s<>]+"#, with: "<URL>", options: .regularExpression)
            .replacingOccurrences(of: #"(?im)\b(authorization|proxy-authorization|cookie|set-cookie)\s*[:=]\s*[^\n]+"#,
                                  with: "$1: <redacted>", options: .regularExpression)
    }
    public var hasUpstream: Bool { !upstream.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var supportsYouTubeRecovery: Bool {
        ["youtube_bot_verification", "youtube_login_required", "youtube_age_restricted",
         "youtube_private_video"].contains(code)
    }
}

public enum YouTubeAccessMode: String {
    case anonymous, account, unreported
}

public struct DownloadTask: Codable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let backend: String
    public var status: String
    public let progress: Double
    public let size: Int64
    public let speed: String
    public let sources: String
    public let path: String
    public let detail: String
    public var diagnostic: DiagnosticInfo? = nil
    public var retryEligible: Bool? = nil
    public var retryGroupCount: Int? = nil
    public var retryGroupKind: String? = nil
    public var recoverySource: String? = nil
    public var downloadAddress: String? = nil
    public var verificationHeld: Bool? = nil
    public var verificationProbe: Bool? = nil
    public var volumeOffline: Bool? = nil
    public var canStartWaiting: Bool? = nil
    public var attentionCode: String? = nil
    public var retryAvailable: Bool? = nil
    public var pendingCleanup: Bool? = nil
    public var transferProtocol: String? = nil
    public var completedBytes: Int64? = nil
    public var frameArchive: ArchiveOutcome? = nil
    public var youtubeAccessMode: String? = nil
    public var platform: String? = nil
    public var isX: Bool { backend == "youtube" && (platform?.lowercased() == "x" || transferProtocol?.lowercased() == "x") }
    public var isYouTube: Bool { backend == "youtube" && !isX }
    public var currentYouTubeAccess: YouTubeAccessMode? {
        guard isYouTube, status == "active" else { return nil }
        return youtubeAccessMode.flatMap(YouTubeAccessMode.init(rawValue:)) ?? .unreported
    }
    public var isHTTP: Bool { backend == "bt" && transferProtocol == "http" }
    public var isStreamDownload: Bool { isHTTP || isYouTube || isX }
    public var isKnownBackend: Bool { ["youtube", "bt", "ed2k"].contains(backend) }
    public var protocolTitle: String {
        if isX { return "X" }
        if isYouTube { return "YouTube" }
        if isHTTP { return "HTTP" }
        switch backend {
        case "ed2k": return "ED2K"
        case "bt": return "BT"
        default: return "未知"
        }
    }
    public var canPauseWaitingNow: Bool {
        status == "waiting"
            && isKnownBackend
            && !(verificationHeld == true && verificationProbe != true)
    }
    public var canStartWaitingNow: Bool {
        status == "waiting"
            && isYouTube
            && canStartWaiting == true
            && !(verificationHeld == true && verificationProbe != true)
    }
    public var canRetry: Bool {
        guard isKnownBackend, pendingCleanup != true, isStreamDownload,
              status == "error" || status == "unavailable" else { return false }
        return retryAvailable ?? (status == "error")
    }
    public var controlAction: String {
        guard isKnownBackend, pendingCleanup != true else { return "" }
        if canRetry { return "retry" }
        if status == "paused" { return "resume" }
        if status == "active" || canPauseWaitingNow { return "pause" }
        return ""
    }
    public var controlTitle: String { controlAction == "retry" ? "重试下载" : controlAction == "resume" ? "恢复" : "暂停" }
    public var transferSizeTitle: String {
        guard isStreamDownload else { return sizeTitle }
        let done = ByteCountFormatter.string(fromByteCount: completedBytes ?? 0, countStyle: .file)
        return done + " / " + (size > 0 || isFinished ? sizeTitle : "—")
    }
    public var key: String { backend + ":" + id }
    public var isFinished: Bool { TaskFilter.category(for: self) == .complete }
    /// Keep actionable problems in row metadata while exposing one of four
    /// visible states to the user.
    public var needsAttention: Bool {
        guard isKnownBackend else { return true }
        if pendingCleanup == true { return true }
        if isYouTube && status == "waiting" && verificationHeld == true && verificationProbe != true { return true }
        return !["active", "verifying", "waiting", "paused", "complete"].contains(status)
    }
    public var requiresYouTubeVerification: Bool {
        isYouTube && (retryEligible == true || (needsAttention && diagnostic?.supportsYouTubeRecovery == true))
    }
    public var failedArchive: ArchiveOutcome? {
        guard status == "complete", let archive = frameArchive, archive.ok == false,
              archive.status != "pending" else { return nil }
        return archive
    }
    public var hasErrorDetails: Bool {
        needsAttention || requiresYouTubeVerification || diagnostic != nil || failedArchive != nil
    }
    public var canResumeInBatch: Bool {
        guard TaskFilter.paused.matches(self), !requiresYouTubeVerification else { return false }
        return controlAction == "resume" || controlAction == "retry"
    }
    public var canControl: Bool { !controlAction.isEmpty }
    public var canTrashFiles: Bool {
        isKnownBackend && volumeOffline != true && attentionCode != "download_stage_unavailable"
            && (status != "unavailable" || ((isYouTube || isX) && attentionCode == "download_file_missing"))
    }
    public func deletionMessage(deleteFiles: Bool) -> String {
        if deleteFiles {
            return "该任务对应的已下载文件将移到废纸篓，包括未完成文件和续传数据。"
        }
        if backend == "ed2k" && !isFinished {
            return "仅移除任务。未完成的文件和续传数据会保留到恢复目录，删除后可以打开查看。"
        }
        return "仅移除任务，已下载的文件保留在原目录。"
    }
    public var statusTitle: String {
        TaskFilter.category(for: self).rawValue
    }
    public var sizeTitle: String {
        size > 0 || isFinished ? ByteCountFormatter.string(fromByteCount: size, countStyle: .file) : "大小待确认"
    }
    public var progressTitle: String { isStreamDownload && size == 0 && !isFinished ? "—" : String(format: "%.1f%%", min(100, max(0, progress))) }
    public var fraction: Double { min(1, max(0, progress / 100)) }

}

public enum TaskClearScope: String, CaseIterable, Identifiable {
    case failed
    case active
    case waiting
    case paused
    case completed
    case all

    public var id: String { rawValue }

    public func matches(_ task: DownloadTask) -> Bool { matches(ClearTaskTarget(task: task)) }

    public func matches(_ target: ClearTaskTarget) -> Bool {
        if self == .failed {
            return target.pendingCleanup == true ||
                !["active", "verifying", "waiting", "paused", "complete"].contains(target.status) ||
                !["youtube", "bt", "ed2k"].contains(target.backend)
        }
        let category = TaskFilter.category(forBackend: target.backend, status: target.status,
                                           blocked: target.verificationBlocked == true || target.pendingCleanup == true)
        return categoryMatches(category)
    }

    private func categoryMatches(_ category: TaskFilter) -> Bool {
        switch self {
        case .failed: return false
        case .active: return category == .active
        case .waiting: return category == .waiting
        case .paused: return category == .paused
        case .completed: return category == .complete
        case .all: return true
        }
    }
}

public struct ClearTaskTarget: Codable, Equatable {
    public let backend: String
    public let id: String
    public let status: String
    public let verificationBlocked: Bool?
    public let pendingCleanup: Bool?

    public init(task: DownloadTask) {
        backend = task.backend
        id = task.id
        status = task.status
        verificationBlocked = task.isYouTube && task.status == "waiting"
            ? (task.verificationHeld == true && task.verificationProbe != true) : nil
        pendingCleanup = task.pendingCleanup == true ? true : nil
    }

    public var isSupported: Bool {
        guard ["youtube", "bt", "ed2k"].contains(backend),
              ["active", "waiting", "paused", "verifying", "complete", "error", "unavailable"].contains(status)
        else { return false }
        let length = backend == "youtube" ? 64 : backend == "bt" ? 16 : 32
        return id.utf8.count == length && id.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

public struct EngineState: Codable, Identifiable {
    public let id: String
    public let name: String
    public let available: Bool
    public let running: Bool
    public let detail: String
    public let error: String?
    public var explanation: String {
        if error != nil { return "后台引擎控制连接异常，可查看详情。" }
        if id == "bt" && running { return "引擎已运行，可下载 HTTP/HTTPS 文件和 BitTorrent；停止会中断两类传输。" }
        return running ? "引擎已运行，可接收任务；实际下载仍取决于来源。" : "后台引擎尚未运行，添加任务时会自动启动。"
    }
    public var title: String {
        if !available { return "未安装" }
        if error != nil { return "未就绪" }
        if !running { return "未启动" }
        if detail.contains("Not connected") || detail.contains("connecting") { return "连接中" }
        if detail.contains("LowID") { return "运行中 · LowID" }
        return "运行中"
    }
}

public struct ArchiveOutcome: Codable, Equatable {
    public let ok: Bool?
    public let status: String?
    public let error: String?
}

public struct YouTubePreviewEntry: Codable, Identifiable {
    public var playlist_id: String? = nil
    public var playlist_title: String? = nil
    public var playlist_index: Int? = nil
    public var playlist_count: Int? = nil
    public var episodeNumber: Int? = nil
    public let id: String
    public let title: String
    public let channel: String?
    public let duration: Int?
}

public struct YouTubePreview: Codable, Identifiable {
    public var id: String { source }
    public let kind: String
    public let title: String
    public let channel: String?
    public let source: String
    public let playlistSource: String?
    public var seriesUUID: String? = nil
    public var seriesTitle: String? = nil
    public var expectedEpisodeCount: Int? = nil
    public var entries: [YouTubePreviewEntry]
    public let skipped: Int
    public var destination: String
    public var platform: String? = nil
    public var previewToken: String? = nil
    public var isXPost: Bool { platform?.lowercased() == "x" }
}

public struct YouTubeRelocationPlan: Codable, Identifiable, Equatable {
    public let id: String
    public let taskIDs: [String]
    public let originalDirectory: String
    public let partialCount: Int
    public let activeCount: Int?
    public let scope: String
}

public struct BridgeReply: Codable {
    public let relocation: YouTubeRelocationPlan?
    public let preview: YouTubePreview?
    public let sampleBytes: Int64?
    public let videoCodec: String?
    public let switched: Bool?
    public let queued: Int?
    public let duplicates: Int?
    public let failed: Int?
    public let errors: [String]?
    public let failedEntryIDs: [String]?
    public let cleared: Int?
    public let skipped: Int?
    public let acceptedDirectory: String?
    public let diagnostic: DiagnosticInfo?
    public var tasks: [DownloadTask]?
    public var engines: [EngineState]?
    public var folders: [String: String]?
    public var transferSettings: [String: Int]?
    public var downloadSpeed: String?
    public let message: String?
    public let error: String?
    public let revealPath: String?
    public let youtubeSession: YouTubeSession?
    public let youtubeRecovery: YouTubeRecovery?
    public static let empty = try! JSONDecoder().decode(BridgeReply.self, from: Data("{}".utf8))
    public static let demo = try! JSONDecoder().decode(BridgeReply.self, from: Data(demoJSON.utf8))
}

public struct YouTubeSession: Codable, Equatable {
    public let profileID: String?
    public let generation: Int?
    public let epoch: String?
    public let enabled: Bool
    public let detail: String?
}

public struct YouTubeRecovery: Codable, Equatable {
    public let verificationHeld: Bool
    public let retryEligible: Int
    public let waiting: Int
}

public struct RemovalOptions {
    public var deleteFiles = false
    public init() {}
    public func payload(for item: DownloadTask) -> [String: String] {
        ["action": "remove", "backend": item.backend, "id": item.id,
         "delete_files": deleteFiles ? "true" : "false"]
    }
}

private let demoJSON = #"""
{
 "engines": [
   {"id":"ed2k","name":"eD2k","available":true,"running":true,"detail":"Connected with HighID"},
   {"id":"bt","name":"HTTP / BitTorrent","available":true,"running":true,"detail":"就绪"}
 ],
 "downloadSpeed":"2.4 MiB/s",
 "tasks":[
   {"id":"demo-one","name":"Debian 13 · arm64.iso","backend":"bt","status":"active","progress":64.8,"size":4070000000,"speed":"2.4 MiB/s","sources":"18","path":"","detail":""},
   {"id":"demo-two","name":"公开数据集 · 气象观测 2025.zip","backend":"ed2k","status":"waiting","progress":12.5,"size":896000000,"speed":"","sources":"0 / 4","path":"","detail":"Waiting"},
   {"id":"demo-three","name":"Blender 开源示例场景.zip","backend":"bt","status":"complete","progress":100,"size":245000000,"speed":"","sources":"","path":"","detail":""}
 ]
}
"""#

public enum TaskFilter: String, CaseIterable {
    case all = "全部", waiting = "等待下载", active = "下载中", paused = "暂停", complete = "已完成"

    public static func category(forStatus status: String) -> TaskFilter {
        switch status {
        case "active", "verifying":
            return .active
        case "waiting":
            return .waiting
        case "paused":
            return .paused
        case "complete":
            return .complete
        default:
            return .paused
        }
    }

    public static func category(forBackend backend: String, status: String, blocked: Bool = false) -> TaskFilter {
        guard !blocked, ["youtube", "bt", "ed2k"].contains(backend) else { return .paused }
        return category(forStatus: status)
    }

    public static func category(for task: DownloadTask) -> TaskFilter {
        let held = task.isYouTube && task.status == "waiting" && task.verificationHeld == true && task.verificationProbe != true
        return category(forBackend: task.backend, status: task.status, blocked: held || task.pendingCleanup == true)
    }

    public func matches(_ task: DownloadTask) -> Bool {
        self == .all || Self.category(for: task) == self
    }
}

/// Counts for the entire snapshot, independent of which rows are being shown.
public struct TaskCounts {
    private var counts: [TaskFilter: Int] = [:]

    public init(_ tasks: [DownloadTask]) {
        counts[.all] = tasks.count
        for task in tasks {
            counts[TaskFilter.category(for: task), default: 0] += 1
        }
    }

    public subscript(filter: TaskFilter) -> Int { counts[filter, default: 0] }
    public var unfinished: Int { self[.all] - self[.complete] }

}
