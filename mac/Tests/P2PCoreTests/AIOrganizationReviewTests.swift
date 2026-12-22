import XCTest
import WebKit

@MainActor
private final class AIOrganizationFixture: NSObject, WKScriptMessageHandlerWithReply {
    let candidates: [[String: Any]] = [
        ["candidate_id": "candidate-1", "volume_id": "disk", "relative_path": "Shows/Show/S01E01.mkv", "title": "Show S01E01"],
        ["candidate_id": "candidate-2", "volume_id": "disk", "relative_path": "Shows/Show/S02E01.mkv", "title": "Show S02E01"],
        ["candidate_id": "candidate-3", "volume_id": "disk", "relative_path": "Albums/Letters/01.m4a", "title": "Morning"],
    ]
    var draft: [String: Any]
    private(set) var savedDrafts = 0
    private(set) var committedIDs: [String]?

    override init() {
        draft = [
            "draft_id": "fixture-draft",
            "revision": "fixture-revision",
            "status": "review",
            "provider": "codex",
            "model": "fixture-model",
            "candidates": [],
            "groups": [
                ["key": "show", "title": "Show", "kind": "series"],
                ["key": "album", "title": "Letters", "kind": "collection"],
            ],
            "items": [
                ["candidate_id": "candidate-1", "kind": "episode", "title": "Show S01E01", "edition": "", "group_key": "show", "season_number": 1, "episode_number": 1, "decision": "suggested", "reason": "S01E01"],
                ["candidate_id": "candidate-2", "kind": "episode", "title": "Show S02E01", "edition": "", "group_key": "show", "season_number": 2, "episode_number": 1, "decision": "suggested", "reason": "S02E01"],
                ["candidate_id": "candidate-3", "kind": "collection_item", "title": "Morning", "edition": "", "group_key": "album", "sequence_number": 1, "decision": "suggested", "reason": "目录序号 01"],
            ],
        ]
        super.init()
        draft["candidates"] = candidates
    }

    func page(view: String? = nil) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "frameArchive")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/FrameLibrary")
        var page = URLComponents(url: resources.appendingPathComponent("library.html"), resolvingAgainstBaseURL: false)!
        if let view { page.queryItems = [URLQueryItem(name: "view", value: view)] }
        web.loadFileURL(page.url!, allowingReadAccessTo: resources)
        return web
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let request = message.body as? [String: Any] ?? [:]
        let method = request["method"] as? String
        let params = request["params"] as? [String: Any] ?? [:]
        switch method {
        case "snapshot":
            replyHandler(["volumes": [["volume_id": "disk", "label": "Fixture", "online": true]], "series": [], "assets": [], "candidates": candidates], nil)
        case "scan_status":
            replyHandler(["phase": "idle"], nil)
        case "saveLibraryPosition":
            replyHandler(true, nil)
        case "ai_config":
            replyHandler(["provider": "codex", "model": "fixture-model", "base_url": "", "has_key": true], nil)
        case "ai_organize_draft":
            replyHandler(["status": "review", "draft": draft], nil)
        case "ai_organize_save_draft":
            savedDrafts += 1
            if let submitted = params["draft"] as? [String: Any] {
                draft = submitted
            }
            replyHandler(["draft": draft], nil)
        case "ai_organize_commit":
            let ids = params["approved_ids"] as? [String] ?? []
            committedIDs = ids
            var updated = draft
            var rows = updated["items"] as? [[String: Any]] ?? []
            for index in rows.indices where ids.contains(rows[index]["candidate_id"] as? String ?? "") {
                rows[index]["apply_status"] = "saved"
                rows[index]["applied_asset_uuid"] = "asset-" + (rows[index]["candidate_id"] as? String ?? "")
            }
            updated["items"] = rows
            updated["status"] = rows.allSatisfy { ($0["apply_status"] as? String) == "saved" } ? "committed" : "partial"
            draft = updated
            replyHandler(["count": ids.count, "remaining": rows.filter { ($0["apply_status"] as? String) != "saved" }.count, "draft": updated], nil)
        default:
            replyHandler(nil, "Unexpected fixture RPC: \(method ?? "nil")")
        }
    }
}

final class AIOrganizationReviewTests: XCTestCase {
    @MainActor private func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<180 {
            if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain: "AIOrganizationReviewTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: condition])
    }

    @MainActor private func openDraft(_ fixture: AIOrganizationFixture) async throws -> WKWebView {
        let web = fixture.page(view: "sources")
        try await wait(web, "typeof refresh === 'function' && typeof readAiDraft === 'function'")
        // Offscreen WebKit can suspend the visibility-based page poll.
        _ = try await web.evaluateJavaScript("refresh(); readAiDraft(true); true")
        try await wait(web, "Boolean(document.querySelector('[data-action=ai-review]'))")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=ai-review]').click(); true")
        try await wait(web, "document.querySelectorAll('#aiTree [data-ai-item]').length === 3")
        return web
    }

    @MainActor func testTreeMoveApprovalAndReopening() async throws {
        let fixture = AIOrganizationFixture()
        let web = try await openDraft(fixture)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }

        // Drag the first episode to the existing second season via the normal drop handler.
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-ai-item="candidate-1"]').dispatchEvent(new Event('dragstart', {bubbles:true}));
            document.querySelector('ul[data-ai-drop="show"][data-ai-season="2"]').dispatchEvent(new Event('drop', {bubbles:true}));
            true
            """)
        try await wait(web, "document.querySelector('[data-ai-item=\"candidate-1\"]').closest('ul').dataset.aiSeason === '2'")
        _ = try await web.evaluateJavaScript("""
            for (const box of document.querySelectorAll('[data-ai-approve]')) {
                box.checked = box.dataset.aiApprove === 'candidate-1';
                box.dispatchEvent(new Event('change', {bubbles:true}));
            }
            true
            """)
        try await wait(web, "!aiDraftDirty && !aiDraftSavePromise")
        XCTAssertGreaterThan(fixture.savedDrafts, 0)
        XCTAssertNil(fixture.committedIDs)

        _ = try await web.evaluateJavaScript("document.getElementById('aiCommit').click(); true")
        try await wait(web, "aiDraft?.status === 'partial' && !aiBusy")
        XCTAssertEqual(fixture.committedIDs, ["candidate-1"])
        try await wait(web, "document.querySelectorAll('#aiTree [data-ai-approve]').length === 2")
        let reopened = fixture.page(view: "sources")
        defer { reopened.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(reopened, "typeof readAiDraft === 'function'")
        _ = try await reopened.evaluateJavaScript("refresh(); readAiDraft(true); true")
        try await wait(reopened, "aiDraft?.status === 'partial' && aiDraft.items.filter(i => i.apply_status === 'saved').length === 1")
        XCTAssertEqual(fixture.committedIDs, ["candidate-1"])
    }

    @MainActor func testReviewTreeOmitsFullySavedGroupsAndCountsRemainingItems() async throws {
        let fixture = AIOrganizationFixture()
        let web = try await openDraft(fixture)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }

        // A partial commit leaves the work visible with only its unsaved items.
        _ = try await web.evaluateJavaScript("""
            const first = aiDraft.items.find(item => item.candidate_id === 'candidate-1');
            first.apply_status = 'saved';
            first.applied_asset_uuid = 'asset-candidate-1';
            renderAiTree();
            true
            """)
        try await wait(web, "Boolean(document.querySelector('[data-ai-group=show]'))")
        let partial = try await web.evaluateJavaScript("""
            (() => {
              const group = document.querySelector('[data-ai-group="show"]');
              return Boolean(group)
                && group.querySelector('.ai-group-meta')?.textContent.trim() === '1 个文件'
                && group.querySelectorAll('[data-ai-item]').length === 1
                && group.querySelector('[data-ai-item="candidate-2"]') !== null
                && group.querySelector('[data-ai-item="candidate-1"]') === null;
            })()
            """) as? Bool
        XCTAssertEqual(partial, true)

        // Once every item in a work is saved, its empty group disappears from
        // the review tree while other pending groups remain available.
        _ = try await web.evaluateJavaScript("""
            const second = aiDraft.items.find(item => item.candidate_id === 'candidate-2');
            second.apply_status = 'saved';
            second.applied_asset_uuid = 'asset-candidate-2';
            renderAiTree();
            true
            """)
        let completed = try await web.evaluateJavaScript("""
            !document.querySelector('[data-ai-group="show"]')
              && Boolean(document.querySelector('[data-ai-group="album"]'))
              && document.querySelectorAll('#aiTree [data-ai-item]').length === 1
            """) as? Bool
        XCTAssertEqual(completed, true)
    }

    @MainActor func testNoSeasonEpisodesStayAtSeriesLevel() async throws {
        let fixture = AIOrganizationFixture()
        let web = try await openDraft(fixture)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }

        // Historical documentary and drama releases use a continuous episode
        // number without a season concept. A mixed group must keep those items
        // alongside the season buckets instead of inventing a "待确认季".
        _ = try await web.evaluateJavaScript("""
            aiDraft.groups.push(
              {key: 'national', existing_series_uuid: null, title: '大国崛起', kind: 'series'},
              {key: 'mixed', existing_series_uuid: null, title: '混合样本', kind: 'series'}
            );
            aiDraft.items.push(
              {candidate_id: 'national-1', kind: 'episode', title: '海洋时代', edition: null,
               group_key: 'national', season_number: null, episode_number: 1, sequence_number: null,
               decision: 'suggested', approved: true, reason: '目录和文件名均未提供季号。'},
              {candidate_id: 'national-2', kind: 'episode', title: '小国大业', edition: null,
               group_key: 'national', season_number: null, episode_number: 2, sequence_number: null,
               decision: 'suggested', approved: true, reason: '目录和文件名均未提供季号。'},
              {candidate_id: 'mixed-1', kind: 'episode', title: '连续剧第一集', edition: null,
               group_key: 'mixed', season_number: null, episode_number: 1, sequence_number: null,
               decision: 'suggested', approved: true, reason: '该条目没有季号依据。'},
              {candidate_id: 'mixed-2', kind: 'episode', title: '第二季第一集', edition: null,
               group_key: 'mixed', season_number: 2, episode_number: 1, sequence_number: null,
               decision: 'suggested', approved: true, reason: '文件名明确标记第二季。'}
              ,
              {candidate_id: 'special-0', kind: 'episode', title: '特别篇', edition: null,
               group_key: 'show', season_number: 0, episode_number: 1, sequence_number: null,
               decision: 'suggested', approved: true, reason: '文件名明确标记 S00 特别篇。'}
            );
            renderAiTree();
            true
            """)

        try await wait(web, "Boolean(document.querySelector(\"[data-ai-group='national']\"))")
        let noSeasonIsFlat = try await web.evaluateJavaScript("""
            (() => {
              const group = document.querySelector('[data-ai-group="national"]');
              return Boolean(group)
                && group.querySelector(':scope > .ai-season') === null
                && group.querySelectorAll('[data-ai-item]').length === 2
                && group.querySelector('[data-ai-item="national-1"] [data-ai-field="season_number"]') === null
                && group.querySelector('[data-ai-item="national-2"] [data-ai-field="season_number"]') === null
                && !group.textContent.includes('待确认季');
            })()
            """) as? Bool
        XCTAssertEqual(noSeasonIsFlat, true)

        let mixedSeasonIsSeparate = try await web.evaluateJavaScript("""
            (() => {
              const group = document.querySelector('[data-ai-group="mixed"]');
              const noSeason = document.querySelector('[data-ai-item="mixed-1"]');
              const seasonTwo = document.querySelector('[data-ai-item="mixed-2"]');
              return Boolean(group && noSeason && seasonTwo)
                && noSeason.closest('.ai-season') === null
                && seasonTwo.closest('.ai-season')?.dataset.aiSeasonDetails === 'mixed:2'
                && noSeason.querySelector('[data-ai-field="season_number"]')?.value === ''
                && seasonTwo.querySelector('[data-ai-field="season_number"]') !== null
                && !group.textContent.includes('待确认季');
            })()
            """) as? Bool
        XCTAssertEqual(mixedSeasonIsSeparate, true)

        let specialEpisode = try await web.evaluateJavaScript("""
            (() => {
              const row = document.querySelector('[data-ai-item="special-0"]');
              const season = row?.closest('.ai-season');
              return Boolean(row && season)
                && season.dataset.aiSeasonDetails === 'show:0'
                && row.querySelector('[data-ai-field="season_number"]')?.value === '0';
            })()
            """) as? Bool
        XCTAssertEqual(specialEpisode, true)
    }
}
