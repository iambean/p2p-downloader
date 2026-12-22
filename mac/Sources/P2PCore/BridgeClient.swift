import Foundation

public enum BridgeFailure: LocalizedError {
    case message(String)
    case diagnostic(String, DiagnosticInfo)
    case missingDirectory(String, YouTubeRelocationPlan)
    public var relocationPlan: YouTubeRelocationPlan? {
        if case .missingDirectory(_, let plan) = self { return plan }
        return nil
    }
    public var errorDescription: String? {
        switch self {
        case .message(let text), .diagnostic(let text, _), .missingDirectory(let text, _): return text
        }
    }
    public var diagnosticInfo: DiagnosticInfo? {
        if case .diagnostic(_, let info) = self { return info }
        return nil
    }
}

public struct BridgeClient {
    public let script: URL
    public let stateDirectory: String?
    private let youtubeCookies: (@MainActor () async -> [YouTubeSessionCookie])?
    public init(script: URL, stateDirectory: String? = nil,
                youtubeCookies: (@MainActor () async -> [YouTubeSessionCookie])? = nil) {
        self.script = script
        self.stateDirectory = stateDirectory
        self.youtubeCookies = youtubeCookies
    }
    public func request(_ payload: [String: String], startingQueuedYouTube: Bool = false) async throws -> BridgeReply {
        let action = payload["action"] ?? ""
        let input = try JSONEncoder().encode(payload)
        if action == "preview" {
            do { return try await send(input) }
            catch let failure as BridgeFailure {
                guard DropSources.isYouTubeURL(payload["source"] ?? ""), failure.diagnosticInfo?.supportsYouTubeRecovery == true else { throw failure }
                let grant = await savedSession()
                guard !grant.cookies.isEmpty else { throw failure }
                var retry = payload
                retry["action"] = "previewWithSession"
                return try await send(JSONEncoder().encode(retry), grant: grant)
            }
        }
        // A detached worker may outlive the UI. Give the queue a local
        // fallback grant when starting work; each extractor still starts anonymously.
        let startsYouTube = startingQueuedYouTube || action == "youtubeRetryFailed" ||
            (payload["backend"] == "youtube" && payload["platform"] != "x" && ["resume", "retry"].contains(action)) ||
            (action == "add" && DropSources.isYouTubeURL(payload["source"] ?? ""))
        let grant = (startsYouTube || action == "youtubeCheck") ? await savedSession() : SessionGrant()
        return try await send(input, grant: grant)
    }

    public func enableYouTubeSession(_ cookies: [YouTubeSessionCookie]) async throws -> BridgeReply {
        guard !cookies.isEmpty else {
            throw BridgeFailure.message("请先在 Mora 的验证页打开 YouTube 视频，再试一次。")
        }
        return try await send(JSONEncoder().encode(["action": "youtubeEnable"]))
    }

    public func switchYouTubeAccount(taskID: String, profileID: UUID, expectedGeneration: Int, expectedEpoch: String,
                                     cookies: [YouTubeSessionCookie]) async throws -> BridgeReply {
        struct AccountSwitch: Encodable {
            let action = "youtubeSwitchAccount"
            let id: String
            let profileID: String
            let expectedGeneration: Int
            let expectedEpoch: String
        }
        guard !cookies.isEmpty else { throw BridgeFailure.message("请先在 Google 页面登录要使用的账号。") }
        let request = AccountSwitch(id: taskID, profileID: profileID.uuidString.lowercased(),
                                    expectedGeneration: expectedGeneration, expectedEpoch: expectedEpoch)
        return try await send(JSONEncoder().encode(request), grant: SessionGrant(cookies: cookies), timeout: 210)
    }

    public func confirm(preview: YouTubePreview) async throws -> BridgeReply {
        struct Confirmation: Encodable {
            let action: String
            let previewToken: String?
            let source: String
            let entries: [YouTubePreviewEntry]
            let output: String
            let seriesUUID: String?
            let seriesTitle: String?
            let expectedEpisodeCount: Int?
        }
        let submission = Confirmation(action: preview.isXPost ? "confirmX" : "confirmYouTube",
                                      previewToken: preview.previewToken, source: preview.source,
                                      entries: preview.entries, output: preview.destination, seriesUUID: preview.seriesUUID,
                                      seriesTitle: preview.seriesTitle, expectedEpisodeCount: preview.expectedEpisodeCount)
        let grant = preview.isXPost ? SessionGrant() : await savedSession()
        return try await send(JSONEncoder().encode(submission), grant: grant)
    }

    public func relocate(_ plan: YouTubeRelocationPlan, to directory: String, useYouTubeSession: Bool = true) async throws -> BridgeReply {
        struct Relocation: Encodable {
            let action = "relocateYouTube"
            let id: String
            let taskIDs: [String]
            let originalDirectory: String
            let partialCount: Int
            let output: String
        }
        let request = Relocation(id: plan.id, taskIDs: plan.taskIDs, originalDirectory: plan.originalDirectory,
                                 partialCount: plan.partialCount, output: directory)
        let grant = useYouTubeSession ? await savedSession() : SessionGrant()
        return try await send(JSONEncoder().encode(request), grant: grant)
    }

    public func resumePaused(_ tasks: [DownloadTask]) async throws -> BridgeReply {
        struct BatchResume: Encodable {
            let action = "resumePaused"
            let tasks: [[String: String]]
        }
        let request = BatchResume(tasks: tasks.map { ["backend": $0.backend, "id": $0.id, "status": $0.status] })
        let grant = tasks.contains(where: \.isYouTube) ? await savedSession() : SessionGrant()
        return try await send(JSONEncoder().encode(request), grant: grant, timeout: nil)
    }

    public func clearTasks(_ tasks: [ClearTaskTarget]) async throws -> BridgeReply {
        struct ClearRequest: Encodable {
            let action = "clearTasks"
            let tasks: [ClearTaskTarget]
        }
        return try await send(JSONEncoder().encode(ClearRequest(tasks: tasks)), timeout: nil)
    }

    private struct SessionGrant {
        var cookies: [YouTubeSessionCookie] = []
        var version: String?
    }

    private func savedSession() async -> SessionGrant {
        let state = stateDirectory.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/p2p-downloader")
        let marker = state.appendingPathComponent("runtime/youtube-session/webkit-enabled")
        guard let youtubeCookies, let before = try? Data(contentsOf: marker) else { return SessionGrant() }
        let session = try? JSONDecoder().decode(YouTubeSession.self, from: before)
        let cookies = await youtubeCookies()
        guard !cookies.isEmpty, (try? Data(contentsOf: marker)) == before else { return SessionGrant() }
        let version = (session?.epoch ?? "legacy") + "/" + String(session?.generation ?? 0)
        return SessionGrant(cookies: cookies, version: version)
    }

    private static let processQueue = DispatchQueue(label: "mora.download-bridge", qos: .utility, attributes: .concurrent)

    private func send(_ payload: Data, grant: SessionGrant = SessionGrant(),
                      timeout: TimeInterval? = 150) async throws -> BridgeReply {
        let script = self.script
        let state = stateDirectory
        return try await withCheckedThrowingContinuation { continuation in
            Self.processQueue.async {
                continuation.resume(with: Result {
                    try Self.runProcess(script: script, state: state, payload: payload, grant: grant, timeout: timeout)
                })
            }
        }
    }

    private static func runProcess(script: URL, state: String?, payload: Data, grant: SessionGrant,
                                   timeout: TimeInterval?) throws -> BridgeReply {
        var input = payload
        if !grant.cookies.isEmpty, var request = try JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            request["_youtubeCookies"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(grant.cookies))
            request["_youtubeSessionVersion"] = grant.version
            input = try JSONSerialization.data(withJSONObject: request)
        }
        guard let python = PythonRuntime.path else {
            throw BridgeFailure.message("未找到可运行的 Python 3.10 或更新版本。请安装后重新打开应用。")
        }
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw BridgeFailure.message("应用的下载组件缺失，请重新构建或安装应用。")
        }
        let process = Process()
        if script.lastPathComponent=="frame_bridge.py" {
            guard let state else {throw BridgeFailure.message("下载队列路径缺失")}
            let home=FileManager.default.homeDirectoryForCurrentUser
            let root:URL
            let args=["-IBS",script.path,"--state-dir",state]
            var environment=["PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin",
                             "LANG":"en_US.UTF-8","PYTHONDONTWRITEBYTECODE":"1","PYTHONUTF8":"1",
                             "MORA_INTEGRATION":"v2","MORA_RELEASE_CLIENT":"1"]
            #if PLAYERQA
            root=URL(fileURLWithPath:state).deletingLastPathComponent()
            let res=script.deletingLastPathComponent().deletingLastPathComponent()
            process.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
            process.arguments=["-D","STATE="+root.path,"-D","RES="+res.path,"-D","HOMEBASE="+home.path,
                               "-f",res.appendingPathComponent("fetch-test.sb").path,python]+args
            environment["HOME"]=root.appendingPathComponent("home").path
            environment["MORA_LOOPBACK_QA"]="1"
            #else
            root=home.appendingPathComponent("Library/Application Support/Mora/Frame-v2")
            process.executableURL=URL(fileURLWithPath:python)
            process.arguments=args
            environment["HOME"]=home.path
            environment["MORA_ACTIVATED"]="1"
            #endif
            environment["FRAME_V2_LAB"]=root.path
            environment["TMPDIR"]=root.appendingPathComponent("tmp").path
            process.currentDirectoryURL=root
            process.environment=environment
        } else {
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [script.path] + (state.map { ["--state-dir", $0] } ?? [])
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["PATH"] ?? "")
            environment["PYTHONUTF8"] = "1"
            environment["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = environment
        }
        let output = Pipe(), stdin = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        let timeoutWork = timeout.map { limit in
            let work = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: work)
            return work
        }
        defer { timeoutWork?.cancel() }
        stdin.fileHandleForWriting.write(input)
        try? stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        // Bootstrap progress is stderr text; the protocol response is the final JSON line.
        guard let line = text.split(separator: "\n").last,
              let result = try? JSONDecoder().decode(BridgeReply.self, from: Data(line.utf8)) else {
            throw BridgeFailure.message(process.terminationReason == .uncaughtSignal
                ? "操作超时。下载引擎可能仍在启动，请查看日志。" : "下载组件未返回有效结果。\n" + String(text.suffix(1500)))
        }
        if let error = result.error {
            if let plan = result.relocation { throw BridgeFailure.missingDirectory(error, plan) }
            if let diagnostic = result.diagnostic { throw BridgeFailure.diagnostic(error, diagnostic) }
            throw BridgeFailure.message(error)
        }
        guard process.terminationStatus == 0 else { throw BridgeFailure.message("下载组件异常退出。") }
        return result
    }
}
