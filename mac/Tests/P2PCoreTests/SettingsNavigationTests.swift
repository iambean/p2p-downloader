import WebKit
import XCTest

@MainActor private final class SettingsFixture: NSObject, WKScriptMessageHandlerWithReply {
    var opened: [(pane: String, expandAI: Bool)] = []
    var scan: [String: Any] = ["phase": "idle"]
    var scanActions: [String] = []

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let request = message.body as? [String: Any]
        switch request?["method"] as? String {
        case "snapshot":
            replyHandler(["volumes": [], "assets": [], "series": [], "candidates": []], nil)
        case "saveLibraryPosition":
            replyHandler(true, nil)
        case "scan_status":
            replyHandler(scan, nil)
        case "stop_scan":
            let params = request?["params"] as? [String: Any] ?? [:]
            scanActions.append("stop:" + (params["id"] as? String ?? ""))
            scan["phase"] = "stopped"
            replyHandler(scan, nil)
        case "finish_scan":
            let params = request?["params"] as? [String: Any] ?? [:]
            let decision = params["decision"] as? String ?? ""
            scanActions.append(decision + ":" + (params["id"] as? String ?? ""))
            scan["phase"] = decision == "save" ? "partial_saved" : "discarded"
            replyHandler(scan, nil)
        case "ai_config":
            replyHandler(["provider": "codex"], nil)
        case "ai_organize_draft":
            replyHandler(["status": "empty"], nil)
        case "openSettings":
            let params = request?["params"] as? [String: Any] ?? [:]
            opened.append((params["pane"] as? String ?? "", params["expandAI"] as? Bool ?? false))
            replyHandler(true, nil)
        default:
            replyHandler(nil, "Unexpected settings request")
        }
    }

    func page(sources: Bool = false) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "frameArchive")
        config.userContentController.addUserScript(WKUserScript(source: "window.moraLibraryPosition = null;",
                                                                 injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 720, height: 500), configuration: config)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/FrameLibrary")
        var url = URLComponents(url: resources.appendingPathComponent("library.html"), resolvingAgainstBaseURL: false)!
        if sources { url.queryItems = [URLQueryItem(name: "view", value: "sources")] }
        web.loadFileURL(url.url!, allowingReadAccessTo: resources)
        return web
    }
}

@MainActor
final class SettingsNavigationTests: XCTestCase {
    func testFrameOpensLibrarySettingsWithoutReplacingMediaView() async throws {
        let fixture = SettingsFixture()
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded && Boolean(document.querySelector('#tabs [data-action=open-settings]'))")
        let preserved = try await web.evaluateJavaScript("""
            el('search').value = 'lesson';
            el('search').dispatchEvent(new Event('input'));
            const heading = el('view').querySelector('h1');
            document.querySelector('#tabs [data-action=open-settings]').click();
            tab === 'media' && el('search').value === 'lesson' && heading === el('view').querySelector('h1')
              && !document.querySelector('[data-tab=sharing]');
            """) as? Bool
        XCTAssertEqual(preserved, true)
        XCTAssertEqual(fixture.opened.map(\.pane), ["library"])
        XCTAssertEqual(fixture.opened.map(\.expandAI), [false])
    }

    func testSourceManagerOpensAISettingsAndReflectsSavedProvider() async throws {
        let fixture = SettingsFixture()
        let web = fixture.page(sources: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); readAiConfig(); true")
        try await wait(web, "loaded && aiConfigLoaded && Boolean(document.querySelector('[data-action=ai-settings]'))")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=ai-settings]').click(); true")
        XCTAssertEqual(fixture.opened.map(\.pane), ["library"])
        XCTAssertEqual(fixture.opened.map(\.expandAI), [true])
        _ = try await web.evaluateJavaScript("window.setMoraAIProvider('kimi'); true")
        try await wait(web, "tab === 'sources' && document.querySelector('[data-ai-status]').textContent.includes('Kimi')")
    }

    func testStoppedSourceScanShowsBothChoicesAndSendsTheCurrentJobID() async throws {
        let fixture = SettingsFixture()
        let web = fixture.page(sources: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("Object.defineProperty(document, 'hidden', {get: () => false}); refresh(); true")
        try await wait(web, "loaded && Boolean(el('scanStop'))")

        for (job, action, finalPhase) in [("first", "save", "partial_saved"), ("second", "discard", "discarded")] {
            fixture.scan = ["id": job, "phase": "hashing", "found": 6, "done": 2, "metadata_ready": 2,
                            "candidates": 2, "issues": 0, "filename": "", "file_bytes": 0, "file_size": 0]
            _ = try await web.evaluateJavaScript("readScan(); true")
            try await wait(web, "!el('scanStop').hidden && !el('scanStop').disabled")
            _ = try await web.evaluateJavaScript("el('scanStop').click(); true")
            try await wait(web, """
                scanJob.phase === 'stopped' && el('scanStop').hidden &&
                !el('scanSave').hidden && !el('scanSave').disabled && !el('scanDiscard').hidden &&
                document.querySelector('[data-action=scan]').disabled
                """)
            let control = action == "save" ? "scanSave" : "scanDiscard"
            _ = try await web.evaluateJavaScript("el('\(control)').click(); true")
            try await wait(web, "scanJob.phase === '\(finalPhase)' && el('scanSave').hidden && el('scanDiscard').hidden")
        }
        XCTAssertEqual(fixture.scanActions, ["stop:first", "save:first", "stop:second", "discard:second"])
    }

    private func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<150 {
            if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain: "SettingsNavigationTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: condition])
    }
}
