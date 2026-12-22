import XCTest
import WebKit

@MainActor
private final class CatalogClassificationFixture: NSObject, WKScriptMessageHandlerWithReply {
    let assets: [[String: Any]] = [
        ["asset_uuid": "red-episode", "series_uuid": "red-series", "series_title": "红楼梦",
         "work_title": "红楼梦", "group_kind": "series", "title": "第一集", "episode_number": 1,
         "status": "online", "volume_id": "disk", "relative_path": "红楼梦/01.rmvb"],
        ["asset_uuid": "red-music", "series_uuid": "red-music", "series_title": "郑绪岚-红楼梦",
         "work_title": "红楼梦", "group_kind": "collection", "tags": ["音乐"], "title": "枉凝眉",
         "sequence_number": 1, "status": "online", "volume_id": "disk", "relative_path": "红楼梦/音乐/01.mp3"],
        ["asset_uuid": "bbc-life", "series_uuid": "bbc-life", "series_title": "BBC 生命",
         "work_title": "BBC 生命", "group_kind": "series", "tags": ["纪录片", "BBC"], "title": "第一集",
         "episode_number": 1, "status": "online", "volume_id": "disk", "relative_path": "BBC 生命/01.mkv"],
    ]

    var catalogRows: [[String: Any]] = [
        ["id": "red-music", "title": "郑绪岚-红楼梦", "count": 1, "work_title": "",
         "tags": ["音乐"], "reason": "目录位于红楼梦音乐目录。", "checked": false],
        ["id": "bbc-life", "title": "BBC 生命", "count": 1, "work_title": "BBC 生命",
         "tags": ["纪录片", "BBC"], "reason": "目录和文件名都包含 BBC，且属于纪录片目录。", "checked": false],
    ]
    var catalogSaves: [[[String: Any]]] = []
    var catalogApplies: [[[String: Any]]] = []
    var aiSaves: [[[String: Any]]] = []

    var aiDraft: [String: Any] = [
        "draft_id": "candidate-draft", "revision": "candidate-revision", "status": "review",
        "provider": "codex", "model": "fixture", "candidates": [],
        "groups": [["key": "candidate", "existing_series_uuid": nil, "title": "红楼梦", "kind": "series"]],
        "items": [[
            "candidate_id": "candidate-1", "kind": "episode", "title": "红楼梦33", "edition": nil,
            "group_key": "candidate", "season_number": nil, "episode_number": 33, "sequence_number": nil,
            "work_title": nil, "tags": [], "decision": "suggested", "reason": "目录中同名连续编号。"
        ]]
    ]

    func page(view: String? = nil) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "frameArchive")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/FrameLibrary")
        var page = URLComponents(url: resources.appendingPathComponent("library.html"), resolvingAgainstBaseURL: false)!
        if let view { page.queryItems = [URLQueryItem(name: "view", value: view)] }
        web.loadFileURL(page.url!, allowingReadAccessTo: resources)
        return web
    }

    private func reply(_ value: Any?, _ replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler(value, nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let request = message.body as? [String: Any] ?? [:]
        let method = request["method"] as? String
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "snapshot":
            reply(["volumes": [["volume_id": "disk", "label": "Fixture", "online": true]],
                   "series": [], "assets": assets, "candidates": []], replyHandler)
        case "scan_status": reply(["phase": "idle"], replyHandler)
        case "sharing_status": reply(["running": false], replyHandler)
        case "saveLibraryPosition": reply(true, replyHandler)
        case "catalog_review_status":
            reply(["status": "review", "task_id": "catalog-task", "revision": "catalog-revision",
                   "provider": "codex", "rows": catalogRows], replyHandler)
        case "catalog_review_save":
            if let rows = params["rows"] as? [[String: Any]] { catalogSaves.append(rows); catalogRows = rows }
            reply(["status": "review", "task_id": "catalog-task", "revision": "catalog-revision",
                   "provider": "codex", "rows": catalogRows], replyHandler)
        case "catalog_review_apply":
            if let rows = params["rows"] as? [[String: Any]] {
                catalogApplies.append(rows.filter { $0["checked"] as? Bool == true })
            }
            reply(["status": "review", "task_id": "catalog-task", "revision": "catalog-revision",
                   "provider": "codex", "rows": catalogRows], replyHandler)
        case "ai_config": reply(["provider": "codex", "model": "fixture", "base_url": "", "has_key": true], replyHandler)
        case "ai_organize_draft": reply(["draft": aiDraft], replyHandler)
        case "ai_organize_save_draft":
            if let draft = params["draft"] as? [String: Any] {
                aiSaves.append((draft["items"] as? [[String: Any]]) ?? [])
                aiDraft = draft
            }
            reply(["draft": aiDraft], replyHandler)
        default:
            replyHandler(nil, "Unexpected fixture RPC: \(method ?? "nil")")
        }
    }
}

@MainActor
final class CatalogClassificationReviewTests: XCTestCase {
    private func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<180 {
            if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain: "CatalogClassificationReviewTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: condition])
    }

    private func prepare(_ fixture: CatalogClassificationFixture, view: String? = nil) async throws -> WKWebView {
        let web = fixture.page(view: view)
        try await wait(web, "typeof refresh === 'function' && typeof readAiDraft === 'function'")
        _ = try await web.evaluateJavaScript("HTMLDialogElement.prototype.showModal=function(){this.open=true}; HTMLDialogElement.prototype.close=function(){this.open=false}; true")
        _ = try await web.evaluateJavaScript("refresh(); readAiDraft(true); true")
        try await wait(web, "loaded")
        return web
    }

    func testCatalogReviewKeepsUnselectedRowsAndAppliesOnlyCheckedRow() async throws {
        let fixture = CatalogClassificationFixture()
        let web = try await prepare(fixture)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }

        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(web, "document.querySelector('#mediaResults .media-item') !== null")
        try await wait(web, "document.querySelector('[data-action=\"catalog-review\"]') !== null")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=\"catalog-review\"]').click(); true")
        try await wait(web, "document.getElementById('catalogReview').open && document.querySelectorAll('#catalogReview [data-row]').length === 2")

        // Editing and closing creates a durable review draft, never an archive write.
        _ = try await web.evaluateJavaScript("""
            (() => {
            const row = document.querySelector('[data-row="red-music"]');
            row.querySelector('[data-field="work_title"]').value = '红楼梦';
            row.querySelector('[data-field="work_title"]').dispatchEvent(new Event('input', {bubbles:true}));
            row.querySelector('[data-field="checked"]').checked = false;
            return true;
            })()
            """)
        _ = try await web.evaluateJavaScript("document.getElementById('catalogKeep').click(); true")
        try await wait(web, "!document.getElementById('catalogReview').open")
        XCTAssertEqual(fixture.catalogApplies.count, 0)
        XCTAssertEqual(fixture.catalogSaves.count, 1)

        // Reopen, approve one row, and verify the other remains in the review state.
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=\"catalog-review\"]').click(); true")
        try await wait(web, "document.getElementById('catalogReview').open")
        _ = try await web.evaluateJavaScript("""
            (() => {
            const row = document.querySelector('[data-row="red-music"]');
            row.querySelector('[data-field="checked"]').checked = true;
            row.querySelector('[data-field="checked"]').dispatchEvent(new Event('input', {bubbles:true}));
            document.getElementById('catalogReviewForm').requestSubmit();
            return true;
            })()
            """)
        try await wait(web, "document.getElementById('catalogSubmit').textContent === '确认更新分类'")
        XCTAssertEqual(fixture.catalogApplies.count, 1)
        XCTAssertEqual(fixture.catalogApplies[0].map { $0["id"] as? String }, ["red-music"])
        let remaining = try await web.evaluateJavaScript("document.querySelectorAll('#catalogReview [data-row]').length") as? Int
        XCTAssertEqual(remaining, 2)
    }

    func testCandidateReviewSavesWorkTitleAndTagsWithoutCatalogApply() async throws {
        let fixture = CatalogClassificationFixture()
        let web = try await prepare(fixture, view: "sources")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        _ = try await web.evaluateJavaScript("readAiDraft(true); true")
        try await wait(web, "document.querySelector('[data-action=ai-review]') !== null")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=ai-review]').click(); true")
        try await wait(web, "document.querySelector('[data-ai-item=\"candidate-1\"]') !== null")
        _ = try await web.evaluateJavaScript("""
            (() => {
            const row = document.querySelector('[data-ai-item="candidate-1"]');
            row.querySelector('details.candidate-classification').open = true;
            const work = row.querySelector('[data-classification-field="work_title"]');
            const tags = row.querySelector('[data-classification-field="tags"]');
            work.value = '红楼梦'; work.dispatchEvent(new Event('change', {bubbles:true}));
            tags.value = '电视剧，音乐'; tags.dispatchEvent(new Event('change', {bubbles:true}));
            renderAiTree(); return true;
            })()
            """)
        try await wait(web, "aiDraftDirty === true")
        try await wait(web, "!aiDraftDirty && !aiDraftSavePromise")
        XCTAssertEqual(fixture.catalogApplies.count, 0)
        XCTAssertEqual(fixture.aiSaves.count, 1)
        XCTAssertEqual(fixture.aiSaves[0].first?["work_title"] as? String, "红楼梦")
        XCTAssertEqual(fixture.aiSaves[0].first?["tags"] as? [String], ["电视剧", "音乐"])
    }
}
