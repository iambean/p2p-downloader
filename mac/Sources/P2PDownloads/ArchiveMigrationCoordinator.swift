import AppKit
import Foundation
import P2PCore

/// Starts the resumable migration only in the real Mora app.  Mount and wake
/// notifications merely schedule a debounced check, so several volume events
/// cannot launch overlapping Python processes.
@MainActor
final class ArchiveMigrationCoordinator: NSObject {
    private weak var model: AppModel?
    private let enabled: Bool
    private var observers: [NSObjectProtocol] = []
    private var pendingWork: DispatchWorkItem?
    private var migrationProcess: Process?
    private var outputURL: URL?
    private var errorURL: URL?
    private var isRunning = false
    private var runAgain = false
    private var retryAttempt = 0
    private var activeTargets: (all: Bool, volumeUUIDs: [String])?
    private var pendingTargets = ArchiveMigrationTargets()
    private var stopped = false

    private var hasPreparedMigration: Bool {
        let env = ProcessInfo.processInfo.environment
        let support = (env["FRAME_ARCHIVE_STATE_DIR"] ?? env["FRAME_STATE_DIR"]).map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/FRAME")
        let base = support.appendingPathComponent("migrations/x-movs-v1")
        return FileManager.default.fileExists(atPath: base.appendingPathComponent("source/catalog-cache.json").path)
            && FileManager.default.fileExists(atPath: base.appendingPathComponent("ledger.json").path)
    }

    init(model: AppModel, arguments: [String] = CommandLine.arguments) {
        self.model = model
        enabled = !arguments.contains("--demo") && !arguments.contains("--render-preview")
        super.init()
    }

    func start() {
        guard enabled, observers.isEmpty else { return }
        stopped = false
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification,
                                            object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in self?.schedule(for: Self.volumeUUID(from: note), delay: 1.0) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule(for: nil, delay: 2.0) }
        })
        schedule(for: nil, delay: 0.8)
    }

    func stop() {
        stopped = true
        pendingWork?.cancel()
        pendingWork = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        observers.forEach {
            workspaceCenter.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
        }
        observers.removeAll()
        if let migrationProcess, migrationProcess.isRunning { migrationProcess.terminate() }
        migrationProcess = nil
        outputURL.map { try? FileManager.default.removeItem(at: $0) }
        errorURL.map { try? FileManager.default.removeItem(at: $0) }
        outputURL = nil
        errorURL = nil
    }

    private func schedule(for volumeUUID: String?, delay: TimeInterval) {
        guard !stopped else { return }
        pendingTargets.enqueue(volumeUUID: volumeUUID)
        schedulePending(delay: delay)
    }

    private func schedulePending(delay: TimeInterval) {
        if isRunning { runAgain = true; return }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.runMigration() }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func runMigration() {
        pendingWork = nil
        guard enabled, !stopped, !isRunning, hasPreparedMigration else { return }
        isRunning = true
        let targets = pendingTargets.take()
        activeTargets = targets
        do {
            let (process, output, errors) = try makeProcess(volumeUUIDs: targets.all ? [] : targets.volumeUUIDs)
            migrationProcess = process
            outputURL = output
            errorURL = errors
            process.terminationHandler = { [weak self, weak process] _ in
                let stdout = Self.readBounded(output)
                let stderr = Self.readBounded(errors)
                let status = process?.terminationStatus ?? 1
                Task { @MainActor in self?.finish(stdout: stdout, stderr: stderr, exitStatus: status) }
            }
            try process.run()
        } catch {
            finish(stdout: Data(), stderr: Data(error.localizedDescription.utf8), exitStatus: 1)
        }
    }

    private nonisolated func makeProcess(volumeUUIDs: [String]) throws -> (Process, URL, URL) {
        let root = Bundle.main.resourceURL?.appendingPathComponent("p2p")
        guard let root, FileManager.default.fileExists(atPath: root.appendingPathComponent("frame/legacy_migration.py").path) else {
            throw NSError(domain: "MoraArchiveMigration", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Mora 内置的旧档案迁移组件缺失。"])
        }
        guard let python = PythonRuntime.path else {
            throw NSError(domain: "MoraArchiveMigration", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "没有找到可运行的 Python 3.10 或更新版本，无法继续迁移旧片库。"])
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.currentDirectoryURL = root
        process.arguments = ["-m", "frame.legacy_migration", "--resume-mounted"] +
            volumeUUIDs.flatMap { ["--volume-uuid", $0] }
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONPATH"] = root.path + (environment["PYTHONPATH"].map { ":" + $0 } ?? "")
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONUTF8"] = "1"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["PATH"] ?? "")
        process.environment = environment
        let directory = FileManager.default.temporaryDirectory
        let outputURL = directory.appendingPathComponent("mora-archive-migration-\(UUID().uuidString).out")
        let errorURL = directory.appendingPathComponent("mora-archive-migration-\(UUID().uuidString).err")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: errorURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let output = FileHandle(forWritingAtPath: outputURL.path),
              let errors = FileHandle(forWritingAtPath: errorURL.path) else {
            try? FileManager.default.removeItem(at: outputURL)
            try? FileManager.default.removeItem(at: errorURL)
            throw NSError(domain: "MoraArchiveMigration", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建迁移日志。"])
        }
        process.standardOutput = output
        process.standardError = errors
        return (process, outputURL, errorURL)
    }

    private nonisolated static func readBounded(_ url: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 1_048_576)) ?? Data()
    }

    private func finish(stdout: Data, stderr: Data, exitStatus: Int32) {
        if stopped { return }
        migrationProcess = nil
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        if let errorURL { try? FileManager.default.removeItem(at: errorURL) }
        outputURL = nil
        errorURL = nil
        isRunning = false
        let result = ArchiveMigrationOutput.parse(stdout, stderr: stderr, exitStatus: exitStatus)
        let retryTargets = activeTargets
        activeTargets = nil
        let needsAnotherPass = runAgain
        runAgain = false
        if result.status == "needs_review" {
            show(.needsReview, message: humanMessage(result, fallback: "旧片库迁移有条目需要核对。"))
        } else if result.status == "completed" {
            show(.completed, message: humanMessage(result, fallback: "旧片库迁移完成。"))
        }

        if result.retry, let retryTargets {
            retryAttempt += 1
            if result.reason == "mount_not_ready" {
                // A disk can disappear between the mount notification and diskutil.
                // After a few probes, wait for the next mount/wake instead of polling.
                if retryAttempt <= 3 { schedule(targets: retryTargets, delay: retryDelay()) }
                else { retryAttempt = 0 }
            } else {
                let failed = result.disks.filter { $0.status == "retry" }.compactMap(\.physicalUUID)
                if retryAttempt == 1 && result.status != "needs_review" {
                    show(.retry, message: humanMessage(result, fallback: "旧片库暂时繁忙，Mora 会自动重试。"))
                }
                schedule(targets: failed.isEmpty ? retryTargets : (false, failed), delay: retryDelay())
            }
        } else {
            retryAttempt = 0
        }
        if needsAnotherPass { schedulePending(delay: 0.5) }
    }

    private enum Notice { case completed, needsReview, retry }
    private func show(_ notice: Notice, message: String) {
        guard let model else { return }
        switch notice {
        case .completed: model.archiveMigrationNotice = "✓ " + message
        case .needsReview: model.archiveMigrationNotice = "! " + message
        case .retry: model.archiveMigrationNotice = "… " + message
        }
    }

    private func retryDelay() -> TimeInterval { min(300, pow(2, Double(min(retryAttempt, 7))) * 5) }

    private func humanMessage(_ result: ArchiveMigrationResult, fallback: String) -> String {
        let l = model?.l ?? L10n(.system)
        if let message = result.message, !message.isEmpty { return l.text(message) }
        let details = result.disks.compactMap { disk -> String? in
            let name = disk.disk ?? l.text("磁盘")
            switch disk.status {
            case "awaiting_disk", "offline": return l.format("%@ · 等待连接", name)
            case "needs_review", "conflicts", "missing_marker", "unsafe_marker", "different_marker", "collections_changed":
                return l.format("%@ · 需要核对", name) + (disk.pending.map { l.format("（%d 条待处理）", $0) } ?? "")
            case "retired", "completed":
                return l.format("%@ · 旧档案迁移完成", name) + (disk.matched.map { l.format("（%d 条记录）", $0) } ?? "")
            default: return disk.reason.map { "\(name) · \(l.text($0))" }
            }
        }
        return details.isEmpty ? l.text(result.reason ?? fallback) : details.joined(separator: " · ")
    }

    private func schedule(targets: (all: Bool, volumeUUIDs: [String]), delay: TimeInterval) {
        if targets.all { pendingTargets.enqueue(volumeUUID: nil) }
        else { targets.volumeUUIDs.forEach { pendingTargets.enqueue(volumeUUID: $0) } }
        schedulePending(delay: delay)
    }

    private nonisolated static func volumeUUID(from notification: Notification) -> String? {
        guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
              let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]) else { return nil }
        return values.volumeUUIDString
    }
}
