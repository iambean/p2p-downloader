import XCTest
@testable import P2PCore

final class ModelsTests: XCTestCase {
    func testHTTPProgressUses64BitByteCountsAndDistinctStatus() throws {
        let json = #"{"id":"123456789abcdef0","name":"large.bin","backend":"bt","status":"active","progress":60,"size":5368709120,"completedBytes":3221225472,"transferProtocol":"http","speed":"2 MiB/s","sources":"","path":"/tmp/large.bin","detail":"","retryAvailable":true}"#
        var item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(item.isHTTP)
        XCTAssertEqual(item.protocolTitle, "HTTP")
        XCTAssertEqual(item.completedBytes, 3221225472)
        XCTAssertEqual(item.statusTitle, "下载中")
        item.status = "error"
        XCTAssertTrue(item.canControl)
        XCTAssertEqual(item.controlAction, "retry")
        XCTAssertEqual(item.controlTitle, "重试下载")
        let unknown = json.replacingOccurrences(of: "5368709120", with: "0").replacingOccurrences(of: "3221225472", with: "0")
        let pending = try JSONDecoder().decode(DownloadTask.self, from: Data(unknown.utf8))
        XCTAssertEqual(pending.progressTitle, "—")
        XCTAssertFalse(pending.transferSizeTitle.contains("大小待确认"))
    }

    func testYouTubeTasksUseStreamPresentationAndControls() throws {
        let json = #"{"id":"yt-abc","name":"Example video.mp4","backend":"youtube","status":"active","progress":0,"size":0,"completedBytes":0,"speed":"","sources":"","path":"/tmp/Example video.mp4","detail":"","transferProtocol":"youtube","retryAvailable":true}"#
        var item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(item.isYouTube)
        XCTAssertTrue(item.isStreamDownload)
        XCTAssertEqual(item.protocolTitle, "YouTube")
        XCTAssertEqual(item.statusTitle, "下载中")
        XCTAssertEqual(item.progressTitle, "—")
        XCTAssertEqual(item.controlAction, "pause")
        item.status = "error"
        XCTAssertEqual(item.controlAction, "retry")
    }

    func testXTasksUseXLabelAndNeverExposeYouTubeAccountRecovery() throws {
        let json = #"{"id":"x-task","name":"Post video.mp4","backend":"youtube","platform":"x","transferProtocol":"x","status":"error","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"","retryAvailable":true,"retryEligible":true,"downloadAddress":"https://x.com/example/status/123"}"#
        var item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(item.isX)
        XCTAssertFalse(item.isYouTube)
        XCTAssertTrue(item.isStreamDownload)
        XCTAssertEqual(item.protocolTitle, "X")
        XCTAssertFalse(item.requiresYouTubeVerification)
        XCTAssertEqual(item.downloadAddress, "https://x.com/example/status/123")
        XCTAssertTrue(item.canRetry)
        XCTAssertTrue(item.hasErrorDetails)
        XCTAssertNil(item.currentYouTubeAccess)
        item.status = "paused"
        XCTAssertFalse(item.hasErrorDetails)
        item.status = "complete"
        item.frameArchive = ArchiveOutcome(ok: false, status: "pending", error: nil)
        XCTAssertFalse(item.hasErrorDetails)
        item.frameArchive = ArchiveOutcome(ok: false, status: "error", error: "Fixture archive write error")
        XCTAssertTrue(item.hasErrorDetails)
    }

    func testLegacyYouTubeBackendWithoutProtocolFieldIsRecognized() throws {
        let json = #"{"id":"yt-legacy","name":"Example video","backend":"youtube","status":"waiting","progress":0,"size":0,"speed":"","sources":"","path":"","detail":""}"#
        let item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(item.isYouTube)
        XCTAssertEqual(item.protocolTitle, "YouTube")
        XCTAssertEqual(item.statusTitle, "等待下载")
    }

    func testDemoUsesSameWireFormatAsBridge() throws {
        let reply = BridgeReply.demo
        XCTAssertEqual(reply.tasks?.count, 3)
        XCTAssertEqual(reply.engines?.count, 2)
        let waiting = try XCTUnwrap(reply.tasks?[1])
        XCTAssertEqual(waiting.statusTitle, "等待下载")
        XCTAssertFalse(waiting.isFinished)
        XCTAssertEqual(waiting.progressTitle, "12.5%")
    }

    func testFiltersSeparateActiveWaitingPausedAndCompletion() {
        let tasks = BridgeReply.demo.tasks!
        XCTAssertEqual(tasks.filter(TaskFilter.active.matches).count, 1)
        XCTAssertEqual(tasks.filter(TaskFilter.waiting.matches).count, 1)
        XCTAssertEqual(tasks.filter(TaskFilter.paused.matches).count, 0)
        XCTAssertEqual(tasks.filter(\.needsAttention).count, 0)
        XCTAssertEqual(tasks.filter(TaskFilter.complete.matches).count, 1)
        XCTAssertTrue(tasks.last!.isFinished)
        XCTAssertFalse(tasks.last!.canControl)
    }

    func testVisibleFiltersAndUnsuccessfulRecordsAccountForAllTasks() throws {
        let statuses = ["active", "verifying", "waiting", "paused", "complete",
                        "error", "unavailable", "removed", "future-status"]
        let tasks = try statuses.map { status -> DownloadTask in
            let value: [String: Any] = [
                "id": "status-\(status)", "name": "fixture", "backend": "youtube",
                "status": status, "progress": 0, "size": 0, "speed": "",
                "sources": "", "path": "", "detail": ""
            ]
            let data = try JSONSerialization.data(withJSONObject: value)
            return try JSONDecoder().decode(DownloadTask.self, from: data)
        }
        XCTAssertEqual(TaskFilter.allCases, [.all, .waiting, .active, .paused, .complete])
        let statusFilters = TaskFilter.allCases.filter { $0 != .all }
        let matchedCounts = statusFilters.map { filter in tasks.filter(filter.matches).count }
        XCTAssertEqual(matchedCounts.reduce(0, +), tasks.count)
        XCTAssertTrue(matchedCounts.allSatisfy { $0 > 0 })
        XCTAssertEqual(tasks.filter(TaskFilter.active.matches).count, 2)
        XCTAssertEqual(tasks.filter(\.needsAttention).count, 4)
        XCTAssertEqual(TaskFilter.category(forStatus: "future-status"), .paused)
    }

    func testTotalExplainsInterruptedTaskAsQueueChanges() throws {
        func row(_ status: String, interrupted: Bool = false) throws -> DownloadTask {
            var value: [String: Any] = [
                "id": UUID().uuidString, "name": "Fixture", "backend": "youtube", "status": status,
                "progress": 0, "size": 0, "speed": "", "sources": "", "path": "", "detail": ""
            ]
            if interrupted {
                value["diagnostic"] = ["code": "download_interrupted", "stage": "download", "upstream": ""]
            }
            return try JSONDecoder().decode(DownloadTask.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let zh = L10n(.chinese)
        var rows = try (0..<41).map { _ in try row("waiting") }
        rows += try (0..<3).map { _ in try row("complete") }
        rows += [try row("active"), try row("error", interrupted: true)]
        let counts = TaskCounts(rows)
        XCTAssertEqual(TaskFilter.allCases.map { counts[$0] }, [46, 41, 1, 1, 3])
        XCTAssertEqual(counts[.paused], 1)

        rows.append(try row("future-state"))
        XCTAssertEqual(TaskCounts(rows)[.paused], 2)
        rows[45] = try row("waiting")
        XCTAssertEqual(TaskCounts(rows)[.paused], 1)
        rows.removeLast()
        XCTAssertEqual(TaskCounts(rows)[.waiting], 42)
        XCTAssertEqual(TaskCounts(rows)[.paused], 0)
    }

    func testAttentionTasksDoNotExposeDownloadControls() throws {
        for status in ["error", "unavailable", "removed", "future-status"] {
            let json = #"{"id":"attention-\#(status)","name":"fixture","backend":"youtube","status":"\#(status)","progress":0,"size":0,"speed":"","sources":"","path":"","detail":""}"#
            let item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
            XCTAssertTrue(item.needsAttention, status)
            XCTAssertEqual(item.canControl, status == "error", status)
            let expected = "暂停"
            XCTAssertEqual(item.statusTitle, expected)
        }
    }

    func testOfflineAndHeldWaitingRowsDoNotOfferActions() throws {
        let offlineJSON = #"{"id":"offline","name":"fixture","backend":"youtube","status":"waiting","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"下载目录未连接","volumeOffline":true,"canStartWaiting":false,"attentionCode":"download_volume_missing"}"#
        let offline = try JSONDecoder().decode(DownloadTask.self, from: Data(offlineJSON.utf8))
        XCTAssertTrue(TaskFilter.waiting.matches(offline))
        XCTAssertTrue(offline.volumeOffline == true)
        XCTAssertFalse(offline.canStartWaitingNow)
        XCTAssertTrue(offline.canControl)
        XCTAssertEqual(offline.controlAction, "pause")
        XCTAssertEqual(offline.statusTitle, "等待下载")
        XCTAssertEqual(offline.attentionCode, "download_volume_missing")

        let heldJSON = #"{"id":"held","name":"fixture","backend":"youtube","status":"waiting","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"","verificationHeld":true,"verificationProbe":false,"retryEligible":true,"canStartWaiting":false}"#
        let held = try JSONDecoder().decode(DownloadTask.self, from: Data(heldJSON.utf8))
        XCTAssertTrue(TaskFilter.paused.matches(held))
        XCTAssertFalse(held.canStartWaitingNow)
        XCTAssertFalse(held.canControl)
        XCTAssertEqual(held.statusTitle, "暂停")
        XCTAssertTrue(held.retryEligible == true)

        let pausedJSON = #"{"id":"offline-paused","name":"fixture","backend":"youtube","status":"paused","progress":42.5,"size":1000,"completedBytes":425,"speed":"","sources":"","path":"/Volumes/Missing/fixture.mp4","detail":"下载目录未连接","volumeOffline":true,"attentionCode":"download_volume_missing"}"#
        let paused = try JSONDecoder().decode(DownloadTask.self, from: Data(pausedJSON.utf8))
        XCTAssertEqual(paused.controlAction, "resume")
        XCTAssertTrue(paused.canControl)

        let legacyJSON = #"{"id":"legacy-waiting","name":"fixture","backend":"youtube","status":"waiting","progress":0,"size":0,"speed":"","sources":"","path":"","detail":""}"#
        let legacy = try JSONDecoder().decode(DownloadTask.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacy.canStartWaitingNow)
        XCTAssertTrue(legacy.canControl)
    }

    func testVerificationHoldIsPausedButNotAClearableFailure() throws {
        let raw = #"{"id":"held","name":"fixture","backend":"youtube","status":"waiting","progress":0,"size":0,"speed":"","sources":"","path":"","detail":""}"#
        var task = try JSONDecoder().decode(DownloadTask.self, from: Data(raw.utf8))
        XCTAssertEqual(ClearTaskTarget(task: task).verificationBlocked, false)
        task.verificationHeld = true
        let target = ClearTaskTarget(task: task)
        XCTAssertEqual(target.verificationBlocked, true)
        for scope in TaskClearScope.allCases {
            XCTAssertEqual(scope.matches(task), scope.matches(target))
        }
        XCTAssertTrue(TaskClearScope.paused.matches(target))
        XCTAssertFalse(TaskClearScope.waiting.matches(target))
        XCTAssertFalse(TaskClearScope.failed.matches(target))
    }

    func testCompletedHistoryRemainsCompleteWhenItsVolumeIsOffline() throws {
        let json = #"{"id":"finished-offline","name":"fixture.mp4","backend":"youtube","status":"complete","progress":100,"size":123,"completedBytes":123,"speed":"","sources":"","path":"/Volumes/Missing/fixture.mp4","detail":"下载盘未连接，暂时无法核验成品。","volumeOffline":true,"attentionCode":"download_volume_missing"}"#
        let item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(item.isFinished)
        XCTAssertFalse(item.needsAttention)
        XCTAssertTrue(TaskFilter.complete.matches(item))
        XCTAssertEqual(item.statusTitle, "已完成")
    }

    func testReplayabilityAndPendingCleanupProtectUnavailableActions() throws {
        let retryableJSON = #"{"id":"yt-unavailable","name":"fixture","backend":"youtube","status":"unavailable","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"","retryAvailable":true}"#
        let retryable = try JSONDecoder().decode(DownloadTask.self, from: Data(retryableJSON.utf8))
        XCTAssertTrue(retryable.canRetry)
        XCTAssertTrue(retryable.canControl)
        XCTAssertEqual(retryable.controlAction, "retry")

        let discardedJSON = #"{"id":"yt-discarded","name":"fixture","backend":"youtube","status":"unavailable","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"","retryAvailable":false}"#
        let discarded = try JSONDecoder().decode(DownloadTask.self, from: Data(discardedJSON.utf8))
        XCTAssertFalse(discarded.canRetry)
        XCTAssertFalse(discarded.canControl)

        let cleanupJSON = #"{"id":"bt-cleanup","name":"fixture","backend":"bt","status":"error","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"","retryAvailable":true,"pendingCleanup":true}"#
        let pending = try JSONDecoder().decode(DownloadTask.self, from: Data(cleanupJSON.utf8))
        XCTAssertFalse(pending.canRetry)
        XCTAssertFalse(pending.canControl)
    }

    func testUnknownBackendIsAttentionAndHasNoEngineAction() throws {
        let json = #"{"id":"unknown","name":"fixture","backend":"mystery","status":"active","progress":0,"size":0,"speed":"","sources":"","path":"","detail":""}"#
        let item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertFalse(item.isKnownBackend)
        XCTAssertTrue(item.needsAttention)
        XCTAssertTrue(TaskClearScope.failed.matches(item))
        XCTAssertFalse(item.canControl)
        XCTAssertEqual(item.controlAction, "")
        XCTAssertEqual(item.protocolTitle, "未知")
        XCTAssertEqual(item.statusTitle, "暂停")
        let target = ClearTaskTarget(task: item)
        XCTAssertFalse(target.isSupported)
    }

    func testVerifyingYouTubeIsVisibleButNotInterruptible() throws {
        let json = #"{"id":"yt-verifying","name":"fixture","backend":"youtube","status":"verifying","progress":100,"size":123,"completedBytes":123,"speed":"","sources":"","path":"","detail":""}"#
        let item = try JSONDecoder().decode(DownloadTask.self, from: Data(json.utf8))
        XCTAssertTrue(TaskFilter.active.matches(item))
        XCTAssertFalse(item.canControl)
        XCTAssertEqual(item.statusTitle, "下载中")
    }

    func testDeletionDefaultsToRetainingFilesForEveryBackend() {
        let tasks = BridgeReply.demo.tasks!
        let options = RemovalOptions()
        XCTAssertFalse(options.deleteFiles)
        for task in tasks {
            XCTAssertEqual(options.payload(for: task)["delete_files"], "false")
            XCTAssertTrue(task.deletionMessage(deleteFiles: false).contains("保留"))
        }
        var checked = RemovalOptions()
        checked.deleteFiles = true
        XCTAssertEqual(checked.payload(for: tasks[1])["delete_files"], "true")
        XCTAssertTrue(tasks[1].deletionMessage(deleteFiles: true).contains("废纸篓"))
        XCTAssertFalse(RemovalOptions().deleteFiles)
    }

    func testClearScopesAndTargetsUseTheStableTaskIdentity() throws {
        let tasks = BridgeReply.demo.tasks!
        XCTAssertEqual(tasks.filter(TaskClearScope.failed.matches).count, 0)
        XCTAssertEqual(tasks.filter(TaskClearScope.completed.matches).count, 1)
        XCTAssertEqual(tasks.filter(TaskClearScope.all.matches).count, tasks.count)
        let target = ClearTaskTarget(task: tasks[0])
        XCTAssertEqual(target.backend, tasks[0].backend)
        XCTAssertEqual(target.id, tasks[0].id)
        XCTAssertEqual(target.status, tasks[0].status)
    }

    func testClearTaskTargetValidatesBackendAndStableID() throws {
        func target(backend: String, id: String, status: String) throws -> ClearTaskTarget {
            let data = try JSONEncoder().encode(["backend": backend, "id": id, "status": status])
            return try JSONDecoder().decode(ClearTaskTarget.self, from: data)
        }
        let valid = try target(backend: "youtube", id: String(repeating: "a", count: 64), status: "error")
        XCTAssertTrue(valid.isSupported)
        let unknownBackend = try target(backend: "mystery", id: String(repeating: "a", count: 64), status: "complete")
        XCTAssertFalse(unknownBackend.isSupported)
        let wrongLength = try target(backend: "bt", id: String(repeating: "a", count: 64), status: "error")
        XCTAssertFalse(wrongLength.isSupported)
        let unknownStatus = try target(backend: "ed2k", id: String(repeating: "a", count: 32), status: "future-status")
        XCTAssertFalse(unknownStatus.isSupported)
    }

    func testDiagnosticClipboardRedactsURLsAndCredentials() {
        let text = DiagnosticInfo.safeText("HTTP 403 https://example.org/watch?v=secret\nAuthorization: Bearer private")
        XCTAssertTrue(text.contains("HTTP 403"))
        XCTAssertFalse(text.contains("example.org"))
        XCTAssertFalse(text.contains("secret"))
        XCTAssertFalse(text.contains("private"))
    }

    func testClearResponseCountsDecodeWithoutTaskData() throws {
        let json = #"{"cleared":4,"skipped":1,"failed":0,"message":"清除完成"}"#
        let reply = try JSONDecoder().decode(BridgeReply.self, from: Data(json.utf8))
        XCTAssertEqual(reply.cleared, 4)
        XCTAssertEqual(reply.skipped, 1)
        XCTAssertEqual(reply.failed, 0)
    }

    func testErrorResponseCanDecodeWithoutTaskData() throws {
        let reply = try JSONDecoder().decode(BridgeReply.self, from: Data(#"{"error":"Engine unavailable"}"#.utf8))
        XCTAssertEqual(reply.error, "Engine unavailable")
        XCTAssertNil(reply.tasks)
    }

    func testDiagnosticDetailsDecodeForTaskAndErrorReply() throws {
        let json = #"{"error":"YouTube 请求被拦截","diagnostic":{"code":"youtube_bot_check","stage":"download","upstream":"Sign in to confirm you’re not a bot","exitCode":1}}"#
        let reply = try JSONDecoder().decode(BridgeReply.self, from: Data(json.utf8))
        XCTAssertEqual(reply.diagnostic?.code, "youtube_bot_check")
        XCTAssertEqual(reply.diagnostic?.stage, "download")
        XCTAssertEqual(reply.diagnostic?.exitCode, 1)

        let taskJSON = #"{"id":"yt-error","name":"video","backend":"youtube","status":"error","progress":0,"size":0,"speed":"","sources":"","path":"","detail":"需要检查","retryAvailable":true,"diagnostic":{"code":"youtube_bot_check","stage":"download","upstream":"Sign in to confirm you’re not a bot"}}"#
        let task = try JSONDecoder().decode(DownloadTask.self, from: Data(taskJSON.utf8))
        XCTAssertEqual(task.diagnostic?.code, "youtube_bot_check")
        XCTAssertTrue(task.canControl)
    }

    func testYouTubeRecoveryCodesAndSessionStatusDecode() throws {
        XCTAssertTrue(DiagnosticInfo(code: "youtube_bot_verification", stage: "download", upstream: "", exitCode: 1).supportsYouTubeRecovery)
        XCTAssertTrue(DiagnosticInfo(code: "youtube_age_restricted", stage: "download", upstream: "", exitCode: nil).supportsYouTubeRecovery)
        XCTAssertFalse(DiagnosticInfo(code: "youtube_extractor_failed", stage: "download", upstream: "", exitCode: 1).supportsYouTubeRecovery)
        let reply = try JSONDecoder().decode(BridgeReply.self, from: Data(#"{"youtubeSession":{"enabled":true,"message":"已启用"},"youtubeRecovery":{"verificationHeld":true,"retryEligible":46,"waiting":46}}"#.utf8))
        XCTAssertEqual(reply.youtubeSession?.enabled, true)
        XCTAssertEqual(reply.youtubeRecovery?.retryEligible, 46)
    }

    func testBulkResumeRequiresAnActionablePausedRow() throws {
        let data = #"{"id":"fixture","name":"fixture","backend":"youtube","status":"error","progress":37,"size":1000,"speed":"","sources":"","path":"","detail":""}"#
        var row = try JSONDecoder().decode(DownloadTask.self, from: Data(data.utf8))
        row.retryAvailable = true
        XCTAssertTrue(row.canResumeInBatch)
        row.retryEligible = true
        XCTAssertFalse(row.canResumeInBatch)
        row.retryEligible = false
        row.diagnostic = DiagnosticInfo(code: "youtube_login_required", stage: "download", upstream: "", exitCode: 1)
        XCTAssertFalse(row.canResumeInBatch)
        row.diagnostic = nil
        row.pendingCleanup = true
        XCTAssertFalse(row.canResumeInBatch)
        row.pendingCleanup = nil
        row.status = "paused"
        XCTAssertTrue(row.canResumeInBatch)
        row.status = "waiting"
        XCTAssertFalse(row.canResumeInBatch)
    }

    func testDisplayedAccessIsDerivedFromTheRunningAttempt() throws {
        let data = #"{"id":"fixture","name":"fixture","backend":"youtube","status":"active","progress":2,"size":10,"speed":"","sources":"","path":"","detail":""}"#
        var task = try JSONDecoder().decode(DownloadTask.self, from: Data(data.utf8))
        XCTAssertEqual(task.currentYouTubeAccess, .unreported)
        task.youtubeAccessMode = "anonymous"
        XCTAssertEqual(task.currentYouTubeAccess, .anonymous)
        task.youtubeAccessMode = "account"
        XCTAssertEqual(task.currentYouTubeAccess, .account)
        task.status = "waiting"
        XCTAssertNil(task.currentYouTubeAccess)
        task.status = "complete"
        XCTAssertNil(task.currentYouTubeAccess)
    }

    func testBackendIsPartOfTaskIdentity() throws {
        let first = BridgeReply.demo.tasks!.first!
        XCTAssertTrue(first.key.hasPrefix("bt:"))
        XCTAssertEqual(first.fraction, 0.648, accuracy: 0.00001)
    }

    func testNativeClientTalksToPythonBridgeWithoutStartingEngines() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("p2p-native-test-" + UUID().uuidString)
        let client = BridgeClient(script: root.appendingPathComponent("gui_bridge.py"), stateDirectory: state.path)
        let reply = try await client.request(["action": "snapshot"])
        XCTAssertEqual(reply.tasks?.count, 0)
        XCTAssertEqual(reply.engines?.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))
    }
}
