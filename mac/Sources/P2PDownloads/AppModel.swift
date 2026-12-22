import AppKit
import SwiftUI
import P2PCore
import UniformTypeIdentifiers

struct ActionIssue: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct CoverBlurSettings: Equatable {
    static let key = "MoraCoverBlurRadius"
    static let range = 1...28
    static let defaultRadius = 9

    var radius = Self.storedRadius
    var enabled = true

    private static var storedRadius: Int {
        guard let value = UserDefaults.standard.object(forKey: key) as? Int, range.contains(value) else { return defaultRadius }
        return value
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var snapshot = BridgeReply.empty {
        didSet { filenamePrivacy.remember(snapshot.tasks ?? []) }
    }
    @Published var hidesFileNames = UserDefaults.standard.bool(forKey: "hideFileNames") {
        didSet { if !demo { UserDefaults.standard.set(hidesFileNames, forKey: "hideFileNames") } }
    }
    @Published private(set) var coverBlur = CoverBlurSettings()
    func setCoverBlurRadius(_ value: Int) {
        guard CoverBlurSettings.range.contains(value) else { return }
        let updated = CoverBlurSettings(radius: value, enabled: true)
        guard coverBlur != updated else { return }
        if !demo && coverBlur.radius != value {
            UserDefaults.standard.set(value, forKey: CoverBlurSettings.key)
        }
        coverBlur = updated
    }

    func setCoverBlurEnabled(_ enabled: Bool) {
        guard coverBlur.enabled != enabled else { return }
        coverBlur.enabled = enabled
    }

    @Published var isRefreshing = false
    @Published var isBusy = false
    @Published private(set) var isParsingVideo = false
    var isSubmittingDownload: Bool { isBusy || isParsingVideo }
    @Published var busyMessage = "正在处理，首次启动引擎可能需要一分钟…"
    @Published var feedback: String?
    @Published var archiveMigrationNotice: String?
    @Published var dropIssue: String?
    @Published var actionIssue: ActionIssue?
    @Published var pendingDirectoryRecovery: YouTubeRelocationPlan?
    @Published var relocationDestination: String?
    @Published var directoryRecoveryError: String?
    @Published var error: String? { didSet { errorDiagnostic = nil } }
    @Published private(set) var errorDiagnostic: DiagnosticInfo?
    @Published var archiveStatus=ArchiveStatus()
    @Published var archiveBusy=false
    @Published var archiveError=""
    @Published var framePage=UserDefaults.standard.string(forKey:"frame.page") ?? "v2"
    lazy var frame=MoraFrameHost(model:self)
    var defaultDownloadPath:String {
        #if !PLAYERQA
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
        #else
        return FrameProfile.root.appendingPathComponent("volumes/Local/Fetch").path
        #endif
    }
    @Published var downloadQueueVisible = false
    @Published var showAdd = false
    @Published var link = ""
    @Published private var directories = DownloadDirectoryPreference(defaults: .standard)
    @Published private var submissionDirectory: String?
    var output: String {
        #if !PLAYERQA
        submissionDirectory ?? (directories.destination.isEmpty ? defaultDownloadPath : directories.destination)
        #else
        let saved=directories.destination
        let base=FrameProfile.root.appendingPathComponent("volumes").path+"/"
        return submissionDirectory ?? (saved.hasPrefix(base) ? saved : defaultDownloadPath)
        #endif
    }
    var directoryMode: DownloadDirectoryMode { directories.mode }
    var fixedDirectory: String { directories.fixed }
    var recentDirectory: String { directories.recent }
    @Published var filter = TaskFilter.all
    @Published var lastUpdated: Date?
    @Published var pendingDeletion: DownloadTask?
    @Published var pendingClearScope: TaskClearScope?
    @Published private(set) var pendingClearTargets: [ClearTaskTarget] = []
    @Published var pendingTaskDiagnostic: DownloadTask?
    @Published var pendingYouTubePreview: YouTubePreview?
    @Published var showYouTubeVerification = false
    @Published private(set) var switchCandidate: YouTubeAccountCandidate?
    private var switchTask: DownloadTask?
    private var switchGeneration = 0
    private var switchEpoch = "legacy"
    @Published var youtubeVerificationError: String? { didSet { youtubeVerificationDiagnostic = nil } }
    @Published var youtubeVerificationDiagnostic: DiagnosticInfo?
    var openYouTubeVerificationWindow: (() -> Void)?
    var closeYouTubeVerificationWindow: (() -> Void)?
    @Published var retainedFilesPath: String?
    var panelVisible = false { didSet { if timer != nil { scheduleRefresh() } } }
    @Published var language = AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage"))
    var l: L10n {
        let preferred = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
        return L10n(language.resolved(preferred: preferred ?? Locale.preferredLanguages))
    }
    func setLanguage(_ value: AppLanguage) {
        language = value
        guard !demo else { return }
        UserDefaults.standard.set(value.rawValue, forKey: "appLanguage")
        if value == .system { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
        else { UserDefaults.standard.set([value.rawValue], forKey: "AppleLanguages") }
    }
    let demo: Bool
    let updater: AppUpdater
    private let client: BridgeClient
    private var timer: Timer?
    private var filenamePrivacy = FilenamePrivacy()
    private var snapshotGeneration = SnapshotGeneration()
    private var pendingYouTubeSources: [String] = []
    private var pendingYouTubeCurrentSource: String?
    private var pendingYouTubeRetrySource: String?
    private var pendingYouTubeQueued = 0
    private var pendingYouTubeDuplicates = 0
    var pendingYouTubeSourceCount: Int { pendingYouTubeSources.count }
    func visibleName(_ task: DownloadTask) -> String {
        filenamePrivacy.title(for: task, hidden: hidesFileNames, l: l)
    }
    func visibleText(_ text: String) -> String {
        filenamePrivacy.redact(text, hidden: hidesFileNames, replacement: l.text("文件名已隐藏"))
    }
    var tasks: [DownloadTask] { snapshot.tasks ?? [] }
    var filteredTasks: [DownloadTask] {
        guard filter == .all else { return tasks.filter(filter.matches) }
        let order: [TaskFilter] = [.active, .paused, .waiting, .complete]
        return order.flatMap { tasks.filter($0.matches) }
    }
    var activeCount: Int { tasks.filter { TaskFilter.active.matches($0) }.count }
    var waitingCount: Int { tasks.filter { TaskFilter.waiting.matches($0) }.count }
    var resumableWaitingCount: Int {
        tasks.filter { $0.canStartWaitingNow }.count
    }
    var hasTasksOutsideFilter: Bool {
        filter != .all && tasks.contains { !filter.matches($0) }
    }

    var filterClearScope: TaskClearScope {
        switch filter {
        case .active: return .active
        case .waiting: return .waiting
        case .paused: return .paused
        case .complete: return .completed
        case .all: return .all
        }
    }
    var clearScopes: [TaskClearScope] {
        if filter != .all { return [filterClearScope] }
        return [.failed, .completed, .all]
    }
    var defaultClearScope: TaskClearScope {
        if filter != .all { return filterClearScope }
        if tasks.contains(where: TaskClearScope.failed.matches) { return .failed }
        if tasks.contains(where: TaskClearScope.completed.matches) { return .completed }
        return .all
    }

    func clearCount(_ scope: TaskClearScope) -> Int {
        if pendingClearScope != nil {
            return pendingClearTargets.filter(scope.matches).count
        }
        return tasks.filter(scope.matches).count
    }

    func beginClear() {
        guard !isBusy, !tasks.isEmpty else { return }
        // Freeze the exact rows shown by the confirmation sheet. A refresh or
        // newly completed task must not silently change a destructive request.
        pendingClearTargets = filteredTasks.map(ClearTaskTarget.init(task:))
        pendingClearScope = defaultClearScope
    }

    func cancelClear() {
        pendingClearScope = nil
        pendingClearTargets = []
    }

    func confirmClear(_ scope: TaskClearScope) {
        guard !isBusy else { return }
        let selected = pendingClearTargets.filter(scope.matches)
        let targets = selected.filter(\.isSupported)
        let unsupported = selected.count - targets.count
        pendingClearScope = nil
        pendingClearTargets = []
        guard !targets.isEmpty else {
            feedback = unsupported > 0 ? "这些任务的状态或引擎无法识别，已保留记录。" : "没有可清除的任务。"
            return
        }
        if demo {
            let keys = Set(targets.map { $0.backend + ":" + $0.id })
            snapshot.tasks?.removeAll { keys.contains($0.key) }
            feedback = "这是界面预览，未操作实际文件。"
            return
        }
        snapshotGeneration.invalidate()
        isBusy = true
        busyMessage = "正在清除任务…"
        error = nil
        errorDiagnostic = nil
        feedback = nil
        retainedFilesPath = nil
        Task {
            do {
                let response = try await client.clearTasks(targets)
                guard let cleared = response.cleared, let skipped = response.skipped, let failed = response.failed else {
                    throw BridgeFailure.message("未收到清除结果，请刷新列表。")
                }
                var messages = [l.format("已清除 %d 个任务。", cleared)]
                if unsupported > 0 { messages.append(l.format("%d 个任务的状态或引擎无法识别，已保留记录。", unsupported)) }
                if skipped > 0 { messages.append(l.format("%d 个任务已移除或状态已变化，已跳过。", skipped)) }
                if failed > 0 {
                    messages.append(l.format("%d 个任务未能清除。", failed))
                    error = (messages + (response.errors ?? []).prefix(3)).joined(separator: "\n")
                } else {
                    feedback = messages.joined(separator: " ")
                }
            } catch {
                self.record(error: error)
            }
            await finishMutation()
        }
    }

    func showDiagnostic(for task: DownloadTask) {
        pendingTaskDiagnostic = task
    }

    var youtubeSessionEnabled: Bool { snapshot.youtubeSession?.enabled == true }
    var hasPendingYouTubeRecovery: Bool { pendingYouTubeRetrySource != nil && errorDiagnostic?.supportsYouTubeRecovery == true }

    func beginYouTubeAccountSwitch(for task: DownloadTask) {
        guard !isBusy else { return }
        if showYouTubeVerification {
            openYouTubeVerificationWindow?()
            return
        }
        guard task.isYouTube, let source = task.recoverySource, DropSources.isYouTubeURL(source) else {
            actionIssue = ActionIssue(title: "无法切换账号", message: "未找到原视频地址，请刷新列表后重试。")
            return
        }
        switchTask = task
        switchGeneration = snapshot.youtubeSession?.generation ?? 0
        switchEpoch = snapshot.youtubeSession?.epoch ?? "legacy"
        switchCandidate = YouTubeVerificationStore.beginAccountSwitch()
        youtubeVerificationError = nil
        showYouTubeVerification = true
        openYouTubeVerificationWindow?()
    }

    func verificationWindowClosed() {
        let cancelled = switchCandidate
        switchCandidate = nil
        switchTask = nil
        showYouTubeVerification = false
        if let cancelled { Task { await cancelled.discard() } }
    }

    func startYouTubeLogin(for task: DownloadTask? = nil) {
        if showYouTubeVerification { openYouTubeVerificationWindow?(); return }
        if task == nil && error == nil { pendingYouTubeRetrySource = nil }
        if let source = task?.recoverySource, !source.isEmpty {
            pendingYouTubeRetrySource = source
        }
        youtubeVerificationError = nil
        showYouTubeVerification = true
        openYouTubeVerificationWindow?()
    }

    func dismissYouTubeVerification() {
        showYouTubeVerification = false
        closeYouTubeVerificationWindow?()
    }

    func stopYouTubeLogin(completion: ((String?) -> Void)? = nil) {
        perform(["action": "youtubeLogout"], completion: completion)
    }

    var youtubeVerificationURL: URL {
        if let source = switchTask?.recoverySource, switchCandidate != nil {
            var signin = URLComponents(string: "https://www.youtube.com/signin")!
            signin.queryItems = [URLQueryItem(name: "next", value: source),
                                 URLQueryItem(name: "action_handle_signin", value: "true")]
            var chooser = URLComponents(string: "https://accounts.google.com/AccountChooser")!
            chooser.queryItems = [URLQueryItem(name: "service", value: "youtube"),
                                  URLQueryItem(name: "continue", value: signin.url?.absoluteString)]
            if let url = chooser.url { return url }
        }
        let source = pendingYouTubeRetrySource ?? pendingYouTubeCurrentSource ?? "https://www.youtube.com/"
        guard let url = URL(string: source), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
               "youtube-nocookie.com", "www.youtube-nocookie.com", "youtu.be", "www.youtu.be"].contains(host) else {
            return URL(string: "https://www.youtube.com/") ?? URL(fileURLWithPath: "/")
        }
        return url
    }

    func finishYouTubeVerification() {
        guard !isBusy else { return }
        snapshotGeneration.invalidate()
        youtubeVerificationError = nil
        busyMessage = "正在检查会话…"
        isBusy = true
        Task {
            do {
                if let candidate = switchCandidate, let task = switchTask {
                    let cookies = await candidate.cookies()
                    let reply = try await client.switchYouTubeAccount(taskID: task.id, profileID: candidate.id,
                                                                     expectedGeneration: switchGeneration, expectedEpoch: switchEpoch, cookies: cookies)
                    guard reply.switched == true else { throw BridgeFailure.message("未收到账号切换结果，请重试。") }
                    let saved = await candidate.finish()
                    switchCandidate = nil
                    switchTask = nil
                    error = nil
                    let prefix = l.text(reply.message ?? "已使用所选 Google 账号。")
                    if !saved {
                        error = "视频验证通过，但未能确认本机已保存所选账号，请重新验证。"
                        feedback = nil
                    } else if let issues = reply.errors, !issues.isEmpty {
                        error = ([prefix] + issues.map(l.text)).joined(separator: "\n")
                        feedback = nil
                    } else { feedback = prefix }
                    pendingTaskDiagnostic = nil
                    showYouTubeVerification = false
                    closeYouTubeVerificationWindow?()
                    await finishMutation()
                    return
                }
                let cookies = await YouTubeVerificationStore.currentCookies()
                _ = try await client.enableYouTubeSession(cookies)
                if let source = pendingYouTubeRetrySource ?? pendingYouTubeCurrentSource {
                    let reply = try await client.request(["action": "youtubeCheck", "source": source])
                    guard let bytes = reply.sampleBytes, bytes > 0, let codec = reply.videoCodec, !codec.isEmpty else {
                        throw BridgeFailure.message("尚未识别出视频流，暂时无法确认验证结果。")
                    }
                    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    feedback = l.format("YouTube 验证通过，已收到 %@ 的 %@ 视频样本。", size, codec.uppercased())
                } else {
                    feedback = "YouTube 会话已保存，需要登录或验证时会自动重试。"
                }
                error = nil
                pendingTaskDiagnostic = nil
                showYouTubeVerification = false
                closeYouTubeVerificationWindow?()
                await finishMutation()
            } catch {
                if let candidate = switchCandidate, YouTubeVerificationStore.activeProfileID == candidate.id {
                    let saved = await candidate.finish()
                    switchCandidate = nil
                    switchTask = nil
                    feedback = nil
                    self.error = saved ? "所选 Google 账号已保存，请在列表中确认下载进度。" : "视频验证通过，但未能确认本机已保存所选账号，请重新验证。"
                    showYouTubeVerification = false
                    closeYouTubeVerificationWindow?()
                    await finishMutation()
                    return
                }
                youtubeVerificationError = error.localizedDescription
                youtubeVerificationDiagnostic = (error as? BridgeFailure)?.diagnosticInfo
                isBusy = false
            }
        }
    }

    func retryYouTubeTask(_ task: DownloadTask) {
        perform(["action": "retry", "backend": task.backend, "id": task.id])
    }

    func retryYouTubeVerification(_ task: DownloadTask) {
        perform(["action": "youtubeRetryFailed", "id": task.id])
    }

    func retryYouTubePreview() {
        let source = pendingYouTubeRetrySource ?? pendingYouTubeCurrentSource ?? link
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        error = nil
        previewYouTube(source, destination: pendingYouTubePreview?.destination, preserveLink: true, updateCurrentSource: false)
    }

    private func record(error: Error) {
        self.error = error.localizedDescription
        errorDiagnostic = (error as? BridgeFailure)?.diagnosticInfo
    }

    private func offerDirectoryRecovery(from error: Error) -> Bool {
        guard let plan = (error as? BridgeFailure)?.relocationPlan else { return false }
        relocationDestination = nil
        directoryRecoveryError = nil
        pendingDirectoryRecovery = plan
        return true
    }

    func chooseRecoveryDirectory() {
        guard let plan = pendingDirectoryRecovery, !isBusy else { return }
        pickDownloadDirectory(startingAt: plan.originalDirectory) { [weak self] directory in
            self?.relocationDestination = directory
            self?.directoryRecoveryError = nil
        }
    }

    func cancelDirectoryRecovery() {
        guard !isBusy else { return }
        relocationDestination = nil
        pendingDirectoryRecovery = nil
        directoryRecoveryError = nil
    }

    func confirmDirectoryRecovery() {
        guard let plan = pendingDirectoryRecovery,
              let destination = relocationDestination,
              !destination.isEmpty,
              !isBusy else { return }
        directoryRecoveryError = nil
        snapshotGeneration.invalidate()
        isBusy = true
        busyMessage = "正在切换播放列表目录…"
        error = nil
        feedback = nil
        Task {
            do {
                let response = try await client.relocate(plan, to: destination, useYouTubeSession: tasks.contains { plan.taskIDs.contains($0.id) && $0.isYouTube })
                if let failed = response.failed, failed > 0 {
                    let queued = response.queued ?? 0
                    let summary = l.format("已为 %d 个视频更改目录，%d 个已加入队列。", plan.taskIDs.count, queued)
                    let message = ([summary, response.message].compactMap { $0 } + (response.errors ?? []).prefix(3)).joined(separator: "\n")
                    pendingDirectoryRecovery = nil
                    relocationDestination = nil
                    if (response.queued ?? 0) > 0 { rememberAcceptedDirectory(response.acceptedDirectory ?? destination) }
                    actionIssue = ActionIssue(title: "播放列表目录处理结果", message: message)
                } else {
                    pendingDirectoryRecovery = nil
                    relocationDestination = nil
                    feedback = response.message ?? l.format("已将 %d 个未完成视频切换到新目录。", plan.taskIDs.count)
                    if (response.queued ?? 0) > 0 { rememberAcceptedDirectory(response.acceptedDirectory ?? destination) }
                }
            } catch {
                if let replacement = (error as? BridgeFailure)?.relocationPlan,
                   replacement != plan {
                    pendingDirectoryRecovery = replacement
                    relocationDestination = nil
                }
                directoryRecoveryError = error.localizedDescription
            }
            await finishMutation()
        }
    }

    init() {
        let arguments = CommandLine.arguments
        demo = !arguments.contains("--live") && (arguments.contains("--demo") || arguments.contains("--render-preview"))
        #if !PLAYERQA
        updater=AppUpdater(enabled:!demo)
        #else
        updater=AppUpdater(enabled:false)
        #endif
        _=FrameProfile.root
        client=BridgeClient(script:Bundle.main.resourceURL!.appendingPathComponent("p2p/frame_bridge.py"), stateDirectory:FrameProfile.queue.path,
                           youtubeCookies:{ await YouTubeVerificationStore.currentCookies() })
        if let index = arguments.firstIndex(of: "--language"), arguments.count > index + 1,
           let chosen = AppLanguage(rawValue: arguments[index + 1]) { language = chosen }
        if demo {
            snapshot = .demo
            snapshot.tasks?[1].status = "paused"
            if arguments.contains("--preview-http"), var item = snapshot.tasks?.first {
                item.transferProtocol = "http"
                item.completedBytes = Int64(Double(item.size) * item.fraction)
                snapshot.tasks?[0] = item
            }
            if arguments.contains("--preview-empty") { snapshot.tasks = [] }
            if arguments.contains("--preview-error") { error = "后台引擎控制连接异常，可查看详情。" }
            showAdd = arguments.contains("--preview-add")
            if arguments.contains("--preview-private") { hidesFileNames = true }
            if arguments.contains("--preview-private-error"), let task = snapshot.tasks?.first {
                error = "无法读取种子文件：" + task.name
            }
        }
        filenamePrivacy.remember(snapshot.tasks ?? [])
    }

    func start() {
        guard !demo, timer == nil else { return }
        refresh()
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        timer?.invalidate()
        let interval: TimeInterval = panelVisible ? 5 : 60
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        timer?.tolerance = interval / 5
    }

    func refresh() {
        guard !demo, !isRefreshing, !isBusy else { return }
        isRefreshing = true
        let generation = snapshotGeneration.current
        Task {
            defer { isRefreshing = false }
            do {
                let reply = try await client.request(["action": "snapshot"])
                guard snapshotGeneration.accepts(generation), !isBusy else { return }
                snapshot = reply
                lastUpdated = Date()
            } catch {
                guard snapshotGeneration.accepts(generation), !isBusy else { return }
                self.record(error: error)
            }
        }
    }

    private func finishMutation() async {
        // Keep controls disabled until the authoritative post-action snapshot is
        // installed. A previously started periodic refresh cannot overwrite it.
        defer { isBusy = false }
        guard !demo else { return }
        do {
            snapshot = try await client.request(["action": "snapshot"])
            lastUpdated = Date()
        } catch {
            if self.error == nil { self.record(error: error) }
        }
    }

    func perform(_ payload: [String: String], clearInput: Bool = false, preserveError: Bool = false,
                 startingQueuedYouTube: Bool = false, completion: ((String?) -> Void)? = nil) {
        guard !isBusy, payload["action"] != "add" || !isParsingVideo else { return }
        if demo {
            let message = "这是界面预览，未执行下载操作。"
            feedback = message
            completion?(message)
            return
        }
        var payload = payload
        if payload["backend"] == "youtube", let id = payload["id"],
           tasks.contains(where: { $0.id == id && $0.isX }) {
            payload["platform"] = "x"
        }
        let previousProfile = payload["action"] == "youtubeLogout" ? YouTubeVerificationStore.activeProfileID : nil
        snapshotGeneration.invalidate()
        isBusy = true
        switch payload["action"] {
        case "remove": busyMessage = "正在移除任务…"
        case "pause": busyMessage = "正在暂停…"
        case "resume", "retry", "youtubeRetryFailed": busyMessage = "正在恢复队列…"
        case "configure": busyMessage = "正在保存设置…"
        case "stop": busyMessage = "正在停止引擎…"
        case "youtubeLogout": busyMessage = "正在退出登录…"
        default: busyMessage = "正在处理，首次启动引擎可能需要一分钟…"
        }
        if !preserveError {
            error = nil
            if !isParsingVideo { pendingYouTubeRetrySource = nil }
        }
        feedback = nil
        retainedFilesPath = nil
        let isResuming = ["resume", "retry", "youtubeRetryFailed"].contains(payload["action"] ?? "")
        Task {
            do {
                let response = try await client.request(payload, startingQueuedYouTube: startingQueuedYouTube)
                if let errors = response.errors, !errors.isEmpty {
                    let message = ([response.message].compactMap { $0 } + errors.prefix(3)).joined(separator: "\n")
                    if isResuming { actionIssue = ActionIssue(title: "无法继续下载", message: message) }
                    else { self.error = message }
                } else { feedback = response.message }
                if payload["action"] == "add" {
                    rememberAcceptedDirectory(response.acceptedDirectory)
                    submissionDirectory = nil
                }
                if payload["action"] == "youtubeLogout" { await YouTubeVerificationStore.clearWebsiteData(profileID: previousProfile) }
                retainedFilesPath = response.revealPath
                if clearInput { link = ""; showAdd = false }
            } catch {
                if isResuming {
                    if !offerDirectoryRecovery(from: error) {
                        actionIssue = ActionIssue(title: "无法继续下载", message: error.localizedDescription)
                    }
                } else { self.record(error: error) }
            }
            await finishMutation()
            completion?(self.error)
        }
    }

    func configureTransfers(maxConcurrent: Int? = nil, httpConnections: Int? = nil,
                            completion: ((String?) -> Void)? = nil) {
        let previous = snapshot.transferSettings?["max_concurrent"] ?? 2
        let limit = maxConcurrent ?? previous
        perform(["action": "configure",
                 "max_concurrent": String(limit),
                 "http_connections": String(httpConnections ?? snapshot.transferSettings?["http_connections"] ?? 4)],
                startingQueuedYouTube: limit > previous && tasks.contains { $0.isYouTube && $0.status == "waiting" },
                completion: completion)
    }

    func resumeAllPaused() {
        guard !isBusy, filter == .paused else { return }
        let paused = tasks.filter(TaskFilter.paused.matches)
        let targets = paused.filter { $0.canResumeInBatch && (demo || ClearTaskTarget(task: $0).isSupported) }
        let verificationCount = paused.filter(\.requiresYouTubeVerification).count
        let otherCount = paused.count - targets.count - verificationCount
        var blocked: [String] = []
        if verificationCount > 0 { blocked.append(l.format("%d 个任务需要先完成验证。", verificationCount)) }
        if otherCount > 0 { blocked.append(l.format("%d 个任务需要单独处理，请查看任务详情。", otherCount)) }
        guard !targets.isEmpty else {
            if !blocked.isEmpty { error = blocked.joined(separator: "\n") }
            return
        }
        if demo { feedback = "这是界面预览，未执行下载操作。"; return }

        snapshotGeneration.invalidate()
        isBusy = true
        busyMessage = "正在将暂停任务加入队列…"
        retainedFilesPath = nil
        feedback = nil
        error = nil
        Task {
            do {
                let reply = try await client.resumePaused(targets)
                guard let queued = reply.queued, let skipped = reply.skipped, let failed = reply.failed else {
                    throw BridgeFailure.message("未收到批量恢复结果，请刷新列表。")
                }
                var messages = [l.format("已将 %d 个暂停任务加入下载队列。", queued)] + blocked
                if skipped > 0 { messages.append(l.format("%d 个任务当前不可恢复或状态已变化，已跳过。", skipped)) }
                if failed > 0 { messages.append(l.format("%d 个任务未能加入队列。", failed)) }
                if let plan = reply.relocation, queued == 0 {
                    pendingDirectoryRecovery = plan
                    relocationDestination = nil
                    directoryRecoveryError = nil
                } else if failed > 0 || !blocked.isEmpty || skipped > 0 || !(reply.errors ?? []).isEmpty {
                    let details = (reply.errors ?? []).prefix(3).map(l.text)
                    error = (messages + details).joined(separator: "\n")
                } else {
                    feedback = messages.joined(separator: " ")
                }
            } catch { self.record(error: error) }
            await finishMutation()
        }
    }

    func resumeWaitingQueue() {
        let waiting = tasks.filter(\.canStartWaitingNow)
        guard let next = waiting.first(where: { $0.volumeOffline != true && $0.attentionCode != "download_stage_unavailable" }) ?? waiting.first else { return }
        perform(["action": "resume", "backend": next.backend, "id": next.id])
    }

    func addLink() {
        let input = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSubmittingDownload, !input.isEmpty else { return }
        let source: String
        do { source = try DropSources.normalize(input) }
        catch {
            pendingYouTubeRetrySource = nil
            record(error: error)
            return
        }
        if DropSources.isYouTubeURL(source) {
            if pendingYouTubeCurrentSource != source {
                pendingYouTubeSources.removeAll()
                pendingYouTubeQueued = 0
                pendingYouTubeDuplicates = 0
            }
            previewYouTube(source)
            return
        }
        if DropSources.isXURL(source) {
            if pendingYouTubeCurrentSource != source {
                pendingYouTubeSources.removeAll()
                pendingYouTubeQueued = 0
                pendingYouTubeDuplicates = 0
            }
            previewYouTube(source)
            return
        }
        perform(["action": "add", "source": source, "output": output], clearInput: true)
    }

    private func previewYouTube(_ source: String, destination: String? = nil, preserveLink: Bool = false, updateCurrentSource: Bool = true) {
        guard !isSubmittingDownload else { return }
        pendingYouTubeRetrySource = source
        if updateCurrentSource { pendingYouTubeCurrentSource = source }
        if demo {
            feedback = "这是界面预览，未执行下载操作。"
            return
        }
        isParsingVideo = true
        error = nil
        feedback = nil
        retainedFilesPath = nil
        Task {
            defer { isParsingVideo = false }
            do {
                let reply = try await client.request(["action": "preview", "source": source, "output": destination ?? output])
                guard let preview = reply.preview else {
                    throw BridgeFailure.message("未能读取视频链接内容，请重试。")
                }
                if !preserveLink { link = source }
                pendingYouTubePreview = preview
            } catch {
                self.record(error: error)
            }
        }
    }

    func previewWholePlaylist(_ preview: YouTubePreview) {
        guard let source = preview.playlistSource, !source.isEmpty else { return }
        previewYouTube(source, destination: preview.destination, preserveLink: true, updateCurrentSource: false)
    }

    func confirmYouTubePreview(_ preview: YouTubePreview) {
        guard !isSubmittingDownload else { return }
        if demo {
            pendingYouTubePreview = nil
            feedback = "这是界面预览，未执行下载操作。"
            return
        }
        snapshotGeneration.invalidate()
        isBusy = true
        busyMessage = "正在加入下载队列…"
        error = nil
        feedback = nil
        retainedFilesPath = nil
        Task {
            do {
                let response = try await client.confirm(preview: preview)
                if (response.queued ?? 0) > 0 { rememberAcceptedDirectory(preview.destination) }
                pendingYouTubeQueued += response.queued ?? 0
                pendingYouTubeDuplicates += response.duplicates ?? 0
                if let failed = response.failed, failed > 0 {
                    let summary = l.format("已加入 %d 个，已有 %d 个，%d 个未能加入。",
                                           response.queued ?? 0, response.duplicates ?? 0, failed)
                    let failedIDs = Set(response.failedEntryIDs ?? [])
                    if !failedIDs.isEmpty {
                        pendingYouTubePreview?.entries = preview.entries.filter { failedIDs.contains($0.id) }
                    }
                    error = ([summary] + (response.errors ?? []).prefix(3)).joined(separator: "\n")
                    await finishMutation()
                    return
                }
                pendingYouTubePreview = nil
                let nextSource = pendingYouTubeSources.first
                if nextSource != nil { pendingYouTubeSources.removeFirst() }
                if let nextSource {
                    link = nextSource
                } else {
                    pendingYouTubeCurrentSource = nil
                    pendingYouTubeRetrySource = nil
                    submissionDirectory = nil
                    link = ""
                    showAdd = false
                    let summary = [
                        pendingYouTubeQueued > 0 ? l.format("已加入 %d 个下载任务。", pendingYouTubeQueued) : nil,
                        pendingYouTubeDuplicates > 0 ? l.format("跳过 %d 个已存在的任务。", pendingYouTubeDuplicates) : nil
                    ].compactMap { $0 }
                    feedback = summary.isEmpty ? response.message : summary.joined(separator: "\n")
                    pendingYouTubeQueued = 0
                    pendingYouTubeDuplicates = 0
                }
                await finishMutation()
                if let nextSource { previewYouTube(nextSource) }
            } catch {
                self.record(error: error)
                isBusy = false
            }
        }
    }

    func cancelYouTubePreview() {
        if pendingYouTubeQueued > 0 { feedback = l.format("已加入 %d 个下载任务。", pendingYouTubeQueued) }
        pendingYouTubeRetrySource = nil
        error = nil
        pendingYouTubeSources.removeAll()
        pendingYouTubeCurrentSource = nil
        pendingYouTubeQueued = 0
        pendingYouTubeDuplicates = 0
        pendingYouTubePreview = nil
        submissionDirectory = nil
    }

    func remove(_ task: DownloadTask, options: RemovalOptions) {
        guard !isBusy else { return }
        guard let current = tasks.first(where: { $0.key == task.key }), current.status == task.status,
              !options.deleteFiles || current.canTrashFiles else {
            error = "任务状态已变化，请重新确认删除。"
            return
        }
        if demo {
            snapshot.tasks?.removeAll { $0.key == task.key }
            feedback = "已移除示例任务，未操作实际文件。"
            return
        }
        perform(options.payload(for: task))
    }

    @discardableResult
    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !MoraMediaPlayer.isDraggingFromLibrary else { return false }
        guard !providers.isEmpty, pendingYouTubePreview == nil, pendingDeletion == nil, pendingClearScope == nil, pendingTaskDiagnostic == nil, pendingDirectoryRecovery == nil, !showYouTubeVerification else { return false }
        guard !isSubmittingDownload else {
            error = "正在处理上一项操作，请完成后再拖入。"
            return false
        }
        snapshotGeneration.invalidate()
        isBusy = true
        busyMessage = "正在读取拖放内容…"
        dropIssue = nil
        error = nil
        feedback = nil
        let destination = output
        pendingYouTubeRetrySource = nil
        pendingYouTubeSources.removeAll()
        pendingYouTubeCurrentSource = nil
        pendingYouTubeQueued = 0
        pendingYouTubeDuplicates = 0
        Task {
            let batch = await DropSources.read(providers)
            var errors = batch.errors
            var added = 0
            var duplicates = 0
            let previewSources = batch.sources.filter { DropSources.isYouTubeURL($0) || DropSources.isXURL($0) }
            let ordinarySources = batch.sources.filter { !DropSources.isYouTubeURL($0) && !DropSources.isXURL($0) }
            if demo {
                feedback = l.format("已识别 %d 个项目；预览模式未执行下载。", batch.sources.count)
            } else {
                for (index, source) in ordinarySources.enumerated() {
                    busyMessage = l.format("正在添加 %d / %d，首次启动可能需要一分钟…", index + 1, ordinarySources.count)
                    do {
                        let response = try await client.request(["action": "add", "source": source, "output": destination])
                        if let accepted = response.acceptedDirectory {
                            rememberAcceptedDirectory(accepted)
                            added += 1
                        } else {
                            duplicates += 1
                        }
                    } catch { errors.append(l.format("第 %d 项：%@", index + 1, l.text(error.localizedDescription))) }
                }
                let summaries = [added > 0 ? l.format("已添加 %d 个下载任务。", added) : nil,
                                 duplicates > 0 ? l.format("跳过 %d 个已存在的任务。", duplicates) : nil].compactMap { $0 }
                if !summaries.isEmpty { feedback = summaries.joined(separator: " ") }
            }
            if !errors.isEmpty {
                let prefix = added > 0 ? l.format("已添加 %d 个任务；其余项目需要处理：\n", added) : ""
                self.dropIssue = prefix + errors.prefix(5).map { l.text($0) }.joined(separator: "\n")
                    + (errors.count > 5 ? l.format("\n另有 %d 项未能添加。", errors.count - 5) : "")
            }
            if let source = previewSources.first, !demo {
                pendingYouTubeQueued = added
                pendingYouTubeDuplicates = duplicates
                pendingYouTubeSources = Array(previewSources.dropFirst())
                link = source
                isBusy = false
                previewYouTube(source, destination: destination)
            } else {
                if added > 0 { submissionDirectory = nil }
                await finishMutation()
            }
        }
        return true
    }

    func importTorrent() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "torrent") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = l.text("添加种子")
        if panel.runModal() == .OK, let url = panel.url {
            perform(["action": "add", "source": url.path, "output": output])
        }
    }

    private func pickDownloadDirectory(startingAt path: String, onSelection: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        #if !PLAYERQA
        if let start = FinderDestination.resolve(path: path), !start.selectFile {
            panel.directoryURL = start.url
        }
        #else
        let lab=FrameProfile.root.appendingPathComponent("volumes")
        panel.directoryURL=lab
        panel.message="请选择隔离模拟盘内的目录。"
        #endif
        panel.prompt = l.text("选择下载目录")
        let finish: (NSApplication.ModalResponse) -> Void = { result in
            if result == .OK, let folder = panel.url {
                #if PLAYERQA
                guard folder.path.hasPrefix(lab.path+"/"),folder.standardizedFileURL.path==folder.resolvingSymlinksInPath().path else {
                    self.error="仅允许选择隔离模拟盘内的目录。";return
                }
                #endif
                onSelection(folder.path)
            }
        }
        if var parent = NSApp.keyWindow {
            while let sheet = parent.attachedSheet { parent = sheet }
            panel.beginSheetModal(for: parent, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    func chooseDirectory() {
        pickDownloadDirectory(startingAt: output) { self.submissionDirectory = $0 }
    }

    func cancelAdd() {
        submissionDirectory = nil
        showAdd = false
    }

    func setDirectoryMode(_ mode: DownloadDirectoryMode) {
        if mode == .fixed && directories.fixed.isEmpty {
            DispatchQueue.main.async { self.chooseFixedDirectory() }
            return
        }
        directories.mode = mode
        if !demo { directories.save(to: .standard) }
    }

    func chooseFixedDirectory() {
        pickDownloadDirectory(startingAt: directories.fixed) { directory in
            self.directories.fixed = directory
            self.setDirectoryMode(.fixed)
        }
    }

    private func rememberAcceptedDirectory(_ directory: String?) {
        guard let directory else { return }
        directories.accepted(directory)
        if !demo { directories.save(to: .standard) }
    }

    func chooseYouTubeDirectory() {
        guard !isBusy, let preview = pendingYouTubePreview else { return }
        pickDownloadDirectory(startingAt: preview.destination) { directory in
            self.pendingYouTubePreview?.destination = directory
        }
    }

    func reveal(_ task: DownloadTask, play: Bool = false) {
        guard !isBusy else { return }
        if demo { feedback = "这是界面预览，未操作实际文件。"; return }
        isBusy = true
        busyMessage = "正在定位文件…"
        Task {
            defer { isBusy = false }
            do {
                let reply = try await client.request(["action": "revealTask", "backend": task.backend, "id": task.id, "status": task.status])
                guard let path = reply.revealPath, path.hasPrefix("/") else {
                    throw BridgeFailure.message("未找到任务记录的文件位置。")
                }
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else {
                    throw BridgeFailure.message(l.text("原位置不存在：") + path)
                }
                let url = URL(fileURLWithPath: path)
                if play {
                    guard task.isFinished, !directory.boolValue, MoraMediaPlayer.extensions.contains(url.pathExtension.lowercased()) else {
                        throw BridgeFailure.message(l.text("文件当前不可播放"))
                    }
                    try await frame.playDownload(url)
                } else if directory.boolValue {
                    guard !task.isFinished, NSWorkspace.shared.open(url) else {
                        throw BridgeFailure.message(l.text("无法打开记录的位置：") + path)
                    }
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                if !offerDirectoryRecovery(from: error) {
                    actionIssue = ActionIssue(title: "无法在 Finder 中显示", message: error.localizedDescription)
                }
            }
        }
    }

    func openFolder() {
        let path=output
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
              NSWorkspace.shared.open(URL(fileURLWithPath: path)) else {
            actionIssue = ActionIssue(title: "无法打开下载目录", message: l.format("无法打开下载目录：%@", path))
            return
        }
    }
}
