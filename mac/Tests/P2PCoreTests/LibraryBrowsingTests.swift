import XCTest
import WebKit
@testable import P2PCore

@MainActor private final class LibraryNavigationFixture: NSObject, WKScriptMessageHandlerWithReply {
    let defaults: UserDefaults
    var assets: [[String: Any]] = (1...123).map {
        ["asset_uuid": "asset-\($0)", "series_uuid": "edition", "series_title": "Fixture",
         "title": "Fixture \($0)", "episode_number": $0, "relative_path": "e\($0).mp4", "status": "online",
         "tags": ["Fixture tag"]]
    }
    init(_ defaults: UserDefaults) { self.defaults = defaults }

    func page() throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "frameArchive")
        let json = String(decoding: try JSONEncoder().encode(LibraryBrowsingPosition.load(from: defaults)), as: UTF8.self)
        config.userContentController.addUserScript(WKUserScript(source: "window.moraLibraryPosition = \(json)",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 420), configuration: config)
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/FrameLibrary")
        web.loadFileURL(dir.appendingPathComponent("library.html"), allowingReadAccessTo: dir)
        return web
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let req = message.body as? [String: Any]
        switch req?["method"] as? String {
        case "snapshot":
            let series = assets.isEmpty ? [] : [["series_uuid": "edition", "title": "Fixture"]]
            replyHandler(["volumes": [], "candidates": [], "series": series, "assets": assets], nil)
        case "saveLibraryPosition":
            do {
                try LibraryBrowsingPosition.save(req?["params"] as? [String: Any] ?? [:], in: defaults)
                replyHandler(true, nil)
            } catch { replyHandler(nil, error.localizedDescription) }
        case "scan_status": replyHandler(["phase":"idle"], nil)
        default: replyHandler(nil, "Unexpected request")
        }
    }
}

final class LibraryBrowsingTests: XCTestCase {
    @MainActor private func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<150 {
            if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain:"LibraryBrowsingTests",code:1,userInfo:[NSLocalizedDescriptionKey:condition])
    }

    @MainActor func testScrolledMediaControlsStayUnderBothStickyToolbars() async throws {
        let name = "mora-toolbar-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = LibraryNavigationFixture(defaults)
        let web = try fixture.page()
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "!!document.querySelector('#mediaResults .media-file-card')")

        for layout in ["card", "list"] {
            if layout == "list" {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout]').click(); true")
            }
            let failures = try await web.evaluateJavaScript("""
                (() => {
                    const item = document.querySelector('#mediaResults .media-item');
                    const controls = item.querySelectorAll('input, .connection-state, button:not(.media-open)');
                    const failures = [];
                    for (const bar of document.querySelectorAll('header, #mediaNavigation')) {
                        const bounds = bar.getBoundingClientRect();
                        const targetY = bounds.top + bounds.height / 2;
                        for (const control of controls) {
                            const before = control.getBoundingClientRect();
                            window.scrollBy(0, before.top + before.height / 2 - targetY);
                            const r = control.getBoundingClientRect();
                            const y = r.top + r.height / 2;
                            const hit = document.elementFromPoint(r.left + r.width / 2, y);
                            if (Math.abs(y - targetY) > 1 || !bar.contains(hit)) {
                                failures.push((bar.id || bar.tagName) + ' / ' + (control.className || control.tagName));
                            }
                        }
                    }
                    return failures;
                })()
                """)
            XCTAssertEqual(failures as? [String], [], layout)
        }
    }

    @MainActor func testFirstLaunchAndRestoringASeriesAcrossWebViews() async throws {
        let name = "mora-navigation-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = LibraryNavigationFixture(defaults)
        fixture.assets.append(["asset_uuid":"version", "series_uuid":"edition", "series_title":"Fixture",
                               "title":"Alternate", "episode_number":20, "status":"offline"])
        let first = try fixture.page()
        try await wait(first, "Boolean(document.querySelector('[data-tab=media][aria-current=true]'))")
        // An offscreen WebKit test view may suspend its visibility-based poll.
        _ = try await first.evaluateJavaScript("refresh(); true")
        try await wait(first, "loaded")
        _ = try await first.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(first, """
            document.querySelectorAll('#mediaResults .media-file-card').length === 20 &&
            document.querySelector('#mediaPageSize').value === '20' &&
            [...document.querySelector('#mediaPageSize').options].map(item => item.value).join(',') === '20,50,100' &&
            !document.querySelector('.media-display #mediaPageSize') &&
            !!document.querySelector('#mediaPageSize').closest('.media-page-tools').querySelector('[data-media-page]') &&
            [document.documentElement, document.body, document.querySelector('#mediaSidebar')]
                .every(element => getComputedStyle(element).overscrollBehaviorY === 'none')
            """)
        _ = try await first.evaluateJavaScript("""
            document.querySelector('[data-action=all]').click();
            document.querySelector('#view [data-action=media-page][data-id="2"]').click();
            true
            """)
        try await wait(first, """
            document.querySelector('#mediaResults [data-action=play]')?.dataset.id === 'asset-21' &&
            document.querySelectorAll('#mediaResults input:checked').length === 0 &&
            document.querySelector('[data-action=edit]').textContent.includes('(20)')
            """)
        _ = try await first.evaluateJavaScript("""
            document.querySelector('#mediaPageSize').value='100';
            document.querySelector('#mediaPageSize').dispatchEvent(new Event('change', {bubbles:true}));
            true
            """)
        try await wait(first, "document.querySelectorAll('#mediaResults .media-file-card').length === 100")
        _ = try await first.evaluateJavaScript("""
            document.querySelector('[data-action=media-layout][aria-checked=true]').click();
            document.querySelector('#mediaTree [data-action=media-tree-go][data-id=edition]').click();
            document.querySelector('#mediaSidebarToggle').click();
            document.querySelector('#search').value='Fixture';document.querySelector('#search').dispatchEvent(new Event('input'));
            document.querySelector('#mediaTagFilter').value='Fixture tag';
            document.querySelector('#mediaTagFilter').dispatchEvent(new Event('change', {bubbles:true}));
            document.querySelector('#mediaPageSize').value='50';
            document.querySelector('#mediaPageSize').dispatchEvent(new Event('change', {bubbles:true}));
            document.querySelector('#view [data-media-page]').value='2';
            document.querySelector('#view [data-media-page]').dispatchEvent(new Event('change', {bubbles:true}));
            true
            """)
        let toggledInPlace = try await first.evaluateJavaScript("""
            (() => {
              const selector = '[data-action=media-layout]';
              const control = document.querySelector(selector);
              control.click();
              const cards = document.querySelectorAll('#mediaResults .media-file-card').length;
              const retained = document.querySelector(selector) === control &&
                  document.querySelectorAll(selector).length === 1 &&
                  control.getAttribute('role') === 'switch' && control.getAttribute('aria-checked') === 'true' &&
                  document.querySelector('#search').value === 'Fixture' &&
                  document.querySelector('#mediaTagFilter').value === 'Fixture tag' &&
                  document.querySelector('#mediaPageSize').value === '50' &&
                  document.querySelector('#view [data-media-page]').value === '2';
              control.click();
              window.scrollTo(0,350);
              return retained && cards === 50 && control.getAttribute('aria-checked') === 'false';
            })()
            """)
        XCTAssertEqual(toggledInPlace as? Bool, true)
        try await wait(first,"scrollY===350 && document.querySelectorAll('#mediaResults .row.media-item').length===50")
        for _ in 0..<100 where LibraryBrowsingPosition.load(from: defaults)?.scrollY != 350 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let saved = try XCTUnwrap(LibraryBrowsingPosition.load(from: defaults))
        XCTAssertEqual(saved.tab, .media); XCTAssertEqual(saved.seriesID,"edition"); XCTAssertEqual(saved.query,"Fixture")
        XCTAssertEqual(saved.mediaLayout, .list)
        XCTAssertEqual(saved.mediaSidebarCollapsed, true)
        XCTAssertEqual(saved.mediaTag, "Fixture tag")
        XCTAssertEqual(saved.mediaPage, 2)
        XCTAssertEqual(saved.mediaPageSize, 50)
        XCTAssertEqual(saved.scrollY,350)
        let reopened = try fixture.page()
        try await wait(reopened,"typeof refresh==='function'")
        _ = try await reopened.evaluateJavaScript("refresh(); true")
        try await wait(reopened, """
            document.querySelector('#view h1')?.textContent==='Fixture' && scrollY===350 &&
            document.querySelector('#search').value==='Fixture' && document.querySelector('#mediaTagFilter').value==='Fixture tag' &&
            document.querySelector('#mediaPageSize').value==='50' && document.querySelector('#view [data-media-page]').value==='2' &&
            document.querySelector('[data-action=media-layout]').getAttribute('aria-checked')==='false'
            """)
        try await wait(reopened,"document.querySelector('#mediaSidebar')?.hidden && document.querySelector('#mediaSidebarToggle').getAttribute('aria-expanded')==='false'")
        fixture.assets = []
        let missing = try fixture.page()
        try await wait(missing,"typeof refresh==='function'")
        _ = try await missing.evaluateJavaScript("refresh(); true")
        try await wait(missing, """
            loaded && seriesID===null && tab==='media' && scrollY===0 && document.querySelector('#search').value==='' &&
            document.querySelector('.media-page-tools #mediaPageSize')?.value === '50' &&
            document.querySelector('.media-page-summary .media-range')?.textContent === '0 / 0'
            """)
    }

    @MainActor func testAvailabilityFiltersBeforePaginationAndFollowsDirectoryNavigation() async throws {
        let name = "mora-availability-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let fixture = LibraryNavigationFixture(defaults)
        let path = [["id": "x.com", "title": "X.com"], ["id": "creator", "title": "@Fixture"]]
        fixture.assets[0]["browse_path"] = path
        fixture.assets += (1...24).map { number -> [String: Any] in
            var asset: [String: Any] = [
                "asset_uuid": "cold-\(number)", "title": "Fixture archived \(number)",
                "relative_path": "offline-\(number).mp4", "status": number == 2 ? "missing" : "offline",
                "tags": [number == 24 ? "Other" : "Fixture tag"],
            ]
            if number <= 3 { asset["browse_path"] = path }
            return asset
        }
        let web = try fixture.page()
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-tab=media]').click();
            document.querySelector('#search').value='Fixture';
            document.querySelector('#search').dispatchEvent(new Event('input', {bubbles:true}));
            document.querySelector('#mediaTagFilter').value='Fixture tag';
            document.querySelector('#mediaTagFilter').dispatchEvent(new Event('change', {bubbles:true}));
            document.querySelector('#view [data-media-page]').value='2';
            document.querySelector('#view [data-media-page]').dispatchEvent(new Event('change', {bubbles:true}));
            true
            """)
        try await wait(web, """
            document.querySelector('.media-range')?.textContent === '21–40 / 123' &&
            document.querySelector('[data-action=media-availability][data-id=online]').getAttribute('aria-pressed') === 'true'
            """)
        let switchedInPlace = try await web.evaluateJavaScript("""
            (() => {
              const switcher = document.querySelector('[data-action=media-availability][data-id=offline]');
              switcher.click();
              return switcher === document.querySelector('[data-action=media-availability][data-id=offline]') &&
                switcher.getAttribute('aria-pressed') === 'true' &&
                document.querySelector('#search').value === 'Fixture' &&
                document.querySelector('#mediaTagFilter').value === 'Fixture tag';
            })()
            """)
        XCTAssertEqual(switchedInPlace as? Bool, true)
        try await wait(web, """
            document.querySelector('.media-range')?.textContent === '1–20 / 23' &&
            document.querySelectorAll('#mediaResults .media-file-card').length === 20 &&
            !document.querySelector('#mediaResults [data-action=play]:enabled') &&
            document.querySelector('#mediaResults').textContent.includes('文件缺失')
            """)
        let summaryStayedAnchored = try await web.evaluateJavaScript("""
            (() => {
                const summary = () => document.querySelector('.media-page-tools .media-page-summary');
                const pager = () => document.querySelector('.media-page-tools .media-pagination');
                const position = () => [
                    document.querySelector('#mediaPageSize').getBoundingClientRect().left,
                    summary().querySelector('.media-range').getBoundingClientRect().right,
                ];
                const resize = value => {
                    const input = document.querySelector('#mediaPageSize');
                    input.value = value;
                    input.dispatchEvent(new Event('change', {bubbles:true}));
                };
                const pagerWasOnLeft = pager()?.nextElementSibling === summary();
                const before = position();
                resize('100');
                const after = position();
                const singlePage = !pager() && summary().querySelector('.media-range').textContent === '1–23 / 23';
                resize('20');
                return pagerWasOnLeft && singlePage && before.every((x, index) => Math.abs(x - after[index]) < 1);
            })()
            """)
        XCTAssertEqual(summaryStayedAnchored as? Bool, true)
        _ = try await web.evaluateJavaScript("""
            document.querySelector('#mediaTree [data-action=media-tree-go][data-id="path/x.com"]').click();
            document.querySelector('#mediaTree [data-action=media-tree-go][data-id="path/x.com/creator"]').click();
            true
            """)
        try await wait(web, """
            document.querySelector('#view h1')?.textContent === '@Fixture' &&
            document.querySelector('.media-range')?.textContent === '1–3 / 3' &&
            document.querySelector('.media-page-tools #mediaPageSize')?.value === '20' &&
            document.querySelector('[data-action=media-availability][data-id=offline]').getAttribute('aria-pressed') === 'true'
            """)
        for _ in 0..<100 where LibraryBrowsingPosition.load(from: defaults)?.seriesID != "path/x.com/creator" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(LibraryBrowsingPosition.load(from: defaults)?.mediaAvailability, .offline)
        let reopened = try fixture.page()
        try await wait(reopened, "typeof refresh === 'function'")
        _ = try await reopened.evaluateJavaScript("refresh(); true")
        try await wait(reopened, """
            document.querySelector('#view h1')?.textContent === '@Fixture' &&
            document.querySelector('.media-range')?.textContent === '1–3 / 3' &&
            document.querySelector('[data-action=media-availability][data-id=offline]').getAttribute('aria-pressed') === 'true'
            """)
    }

    func testStartupRestoresOnlyLayoutPreferencesThatDoNotOverrideTheUserDefaults() throws {
        let prior = try LibraryBrowsingPosition.decode([
            "tab": "sources", "seriesID": "archive", "mediaTag": "Fixture tag", "mediaLayout": "list", "cloudLayout": "list",
            "mediaSource": "cloud", "mediaAvailability": "offline", "mediaPageSize": 50,
            "mediaSidebarCollapsed": true, "mediaPage": 3, "query": "Fixture", "scrollY": 350
        ])
        let startup = LibraryBrowsingPosition.startup(saved: prior)
        XCTAssertEqual(startup.tab, .media)
        XCTAssertNil(startup.seriesID)
        XCTAssertNil(startup.volumeID)
        XCTAssertNil(startup.mediaTag)
        XCTAssertEqual(startup.mediaLayout, .card)
        XCTAssertEqual(startup.cloudLayout, .list)
        XCTAssertEqual(startup.mediaAvailability, .online)
        XCTAssertEqual(startup.mediaPage, 1)
        XCTAssertEqual(startup.mediaPageSize, 50)
        XCTAssertEqual(startup.mediaSidebarCollapsed, true)
        XCTAssertEqual(startup.query, "")
        XCTAssertEqual(startup.scrollY, 0)
    }

    func testLegacyLibraryTabsDecodeAsMedia() throws {
        for oldTab in ["series", "singles"] {
            let payload = Data("""
                {"tab":"\(oldTab)", "seriesID":"edition", "query":"Fixture", "scrollY":350, "expanded":[20]}
                """.utf8)
            let decoded = try JSONDecoder().decode(LibraryBrowsingPosition.self, from: payload)
            XCTAssertEqual(decoded.tab, .media)
            XCTAssertEqual(decoded.seriesID, "edition")
            XCTAssertNil(decoded.mediaOnline)
            XCTAssertNil(decoded.mediaSidebarCollapsed)
            XCTAssertEqual(decoded.query, "Fixture")
            XCTAssertEqual(decoded.scrollY, 350)
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
            XCTAssertEqual(encoded?["tab"] as? String, "media")
        }
    }

    func testBadgeCountsUnfinishedTasksAcrossFilters() throws {
        let base = try XCTUnwrap(BridgeReply.demo.tasks?.first)
        func task(_ status: String) -> DownloadTask { var t=base;t.status=status;return t }
        XCTAssertEqual(TaskCounts([]).unfinished,0)
        XCTAssertEqual(TaskCounts([task("complete")]).unfinished,0)
        XCTAssertEqual(TaskCounts(["active","waiting","paused","error","complete"].map(task)).unfinished,4)
    }
}
