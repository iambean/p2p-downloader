import XCTest
import WebKit

@MainActor
private final class TaxonomyLibraryFixture: NSObject, WKScriptMessageHandlerWithReply {
    var volumes: [[String: Any]] = [["volume_id": "disk", "label": "Fixture Disk", "online": true]]
    var assets: [[String: Any]] = [
        ["asset_uuid": "red-01", "series_uuid": "red-main", "series_title": "红楼梦", "work_title": "红楼梦", "group_kind": "series", "title": "第一集", "episode_number": 1, "status": "online", "volume_id": "disk", "relative_path": "红楼梦/01.mp4"],
        ["asset_uuid": "red-song", "series_uuid": "red-music", "series_title": "郑绪岚-红楼梦", "work_title": "红楼梦", "group_kind": "collection", "tags": ["音乐"], "title": "枉凝眉", "sequence_number": 1, "status": "online", "volume_id": "disk", "relative_path": "红楼梦/音乐/01.mp3"],
        ["asset_uuid": "red-video", "series_uuid": "red-video", "series_title": "红楼梦系列插曲视频", "work_title": "红楼梦", "group_kind": "collection", "tags": ["音乐"], "title": "红豆曲", "sequence_number": 1, "status": "online", "volume_id": "disk", "relative_path": "红楼梦/插曲/01.mp4"],
        ["asset_uuid": "bbc-life", "series_uuid": "bbc-life", "series_title": "BBC 生命", "work_title": "BBC 生命", "group_kind": "series", "tags": ["纪录片", "BBC"], "title": "第一集", "episode_number": 1, "status": "online", "volume_id": "disk", "relative_path": "BBC 生命/01.mkv"],
        ["asset_uuid": "bbc-human", "series_uuid": "bbc-human", "series_title": "BBC 人类星球", "work_title": "BBC 人类星球", "group_kind": "series", "tags": ["纪录片", "BBC"], "title": "第一集", "episode_number": 1, "status": "online", "volume_id": "disk", "relative_path": "BBC 人类星球/01.mkv"],
        ["asset_uuid": "bbc-single", "work_title": "魔法王国", "tags": ["纪录片", "BBC"], "title": "魔法王国", "status": "online", "volume_id": "disk", "relative_path": "BBC 魔法王国.mkv"],
        ["asset_uuid": "solo-track", "tags": ["音乐"], "title": "红楼梦独奏", "status": "online", "volume_id": "disk", "relative_path": "独奏.mp3"],
        ["asset_uuid": "solo-film", "title": "测试短片", "status": "offline", "volume_id": "disk", "relative_path": "短片.mp4"],
    ]
    var played: [String] = []
    var candidates: [[String: Any]] = []
    var drags: [[String: Any]] = []
    var endedDrags: [String] = []
    var holdPlayback = false
    var playbackReply: ((Any?, String?) -> Void)?
    var slideshow: [String] = []
    var posterRequests: [[String]] = []
    var posters: [String: String] = [:]
    var videoPosterRevision = ""
    var savedBlurPreference: Bool?
    var savedBlurRadius: Int?
    var cloudConnected = false
    var currentCloudFolder = "root"
    var holdsCloudFolder = false
    var cloudFolderReply: ((Any?, String?) -> Void)?
    var settingsPanes: [String] = []
    var cloudRequests: [String] = []
    var cloudPosterRequests: [[String]] = []
    var cloudPosters: [String: String] = [:]
    var openedCloudItems: [String] = []
    var cloudFolderMenuRequests: [(id: String, requestID: String)] = []
    var cloudFolderMenuCancellations: [String] = []
    var cloudFolderActions: [(method: String, id: String, requestID: String)] = []
    var cloudFolderMenuCounts: [String: Int] = ["play": 2, "slideshow": 1]
    var holdsCloudFolderMenu = false
    var cloudFolderMenuReply: ((Any?, String?) -> Void)?
    var batchActions: [String] = []
    var copiedCloudImageIDs: [String] = []
    var copiedCloudImageParamKeys: [[String]] = []
    var copiedLibraryImageIDs: [String] = []
    var copiedLibraryImageParamKeys: [[String]] = []
    var revealedID: String?
    var imagePreviewID: String?
    var originalFrameRequests: [String] = []
    var openedMediaLinks: [String] = []
    var enlargedCoverRequests: [String] = []
    var holdEnlargedCover = false
    var enlargedCoverReply: ((Any?, String?) -> Void)?
    var openedSourceManager = 0
    var shownLibraryVolumeIDs: [String] = []

    func page(language: String = "zh-Hans", view: String? = nil, position: [String: Any]? = nil,
              simulatePosterVisibility: Bool = false, clientFolder: URL? = nil) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "frameArchive")
        if let position, let data = try? JSONSerialization.data(withJSONObject: position),
           let json = String(data: data, encoding: .utf8) {
            config.userContentController.addUserScript(WKUserScript(
                source: "window.moraLibraryPosition = \(json);",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if let savedBlurRadius {
            config.userContentController.addUserScript(WKUserScript(
                source: "window.moraCoverBlurRadius = \(savedBlurRadius);",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if let savedBlurPreference {
            config.userContentController.addUserScript(WKUserScript(
                source: "window.moraBlursSensitivePreviews = \(savedBlurPreference);",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if simulatePosterVisibility {
            config.userContentController.addUserScript(WKUserScript(source: """
                window.IntersectionObserver = class {
                    constructor(callback) {
                        window.showTestPosters = ids => callback([...document.querySelectorAll('[data-poster-id]')]
                            .filter(tile => ids.includes(tile.dataset.posterId)).map(target => ({target, isIntersecting: true})));
                    }
                    observe() {}
                    disconnect() {}
                };
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
        let resources = clientFolder ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/FrameLibrary")
        var page = URLComponents(url: resources.appendingPathComponent("library.html"), resolvingAgainstBaseURL: false)!
        page.queryItems = [URLQueryItem(name: "lang", value: language)]
        if let view { page.queryItems?.append(URLQueryItem(name: "view", value: view)) }
        web.loadFileURL(page.url!, allowingReadAccessTo: resources)
        return web
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let request = message.body as? [String: Any]
        switch request?["method"] as? String {
        case "snapshot":
            replyHandler(["volumes": volumes, "series": [], "assets": assets, "candidates": candidates,
                          "video_poster_revision": videoPosterRevision], nil)
        case "beginPlaybackDrag":
            drags.append(request?["params"] as? [String: Any] ?? [:])
            replyHandler(true, nil)
        case "endPlaybackDrag":
            endedDrags.append((request?["params"] as? [String: Any])?["ticket"] as? String ?? "")
            replyHandler(true, nil)
        case "set_favorite":
            let params = request?["params"] as? [String: Any]
            guard let id = params?["asset_uuid"] as? String, let selected = params?["selected"] as? Bool,
                  let index = assets.firstIndex(where: { $0["asset_uuid"] as? String == id }) else {
                replyHandler(nil, "Unknown media"); return
            }
            assets[index]["is_favorite"] = selected
            replyHandler(["selected": selected, "revision": 1], nil)
        case "revealLibraryFile":
            revealedID = (request?["params"] as? [String: Any])?["id"] as? String
            replyHandler(true, nil)
        case "openSequence":
            played = (request?["params"] as? [String: Any])?["ids"] as? [String] ?? []
            if holdPlayback { playbackReply = replyHandler } else { replyHandler(true, nil) }
        case "openSlideshow":
            slideshow = (request?["params"] as? [String: Any])?["ids"] as? [String] ?? []
            replyHandler(true, nil)
        case "legacy_thumbnail":
            replyHandler("data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC", nil)
        case "media_posters":
            let ids = (request?["params"] as? [String: Any])?["asset_uuids"] as? [String] ?? []
            posterRequests.append(ids)
            // Same limit as MoraArchiveCatalog.desktop_posters on the installed client.
            guard ids.count <= 6 else { replyHandler(nil,"invalid_params"); return }
            replyHandler(posters.filter { ids.contains($0.key) }, nil)
        case "savePreviewBlur":
            savedBlurPreference = (request?["params"] as? [String: Any])?["enabled"] as? Bool
            replyHandler(true, nil)
        case "scan_status": replyHandler(["phase": "idle"], nil)
        case "openSettings":
            if let pane = (request?["params"] as? [String: Any])?["pane"] as? String { settingsPanes.append(pane) }
            replyHandler(true, nil)
        case "cloudStatus":
            cloudRequests.append("cloudStatus")
            replyHandler(["configured": true, "connected": cloudConnected, "hasSession": cloudConnected], nil)
        case "cloudFolder":
            cloudRequests.append("cloudFolder")
            if holdsCloudFolder { cloudFolderReply = replyHandler; return }
            let folder = ["id": "drive-series", "name": "My Drive Series", "kind": "folder"]
            if let id = (request?["params"] as? [String: Any])?["id"] as? String { currentCloudFolder = id }
            let items: [[String: Any]] = [
                ["id": "drive-clip", "name": "Cloud lesson.mp4", "kind": "video"],
                ["id": "drive-audio", "name": "Cloud extras.wav", "kind": "audio"],
                ["id": "drive-photo", "name": "Cloud image.avif", "kind": "image", "has_thumbnail": true],
            ]
            replyHandler(currentCloudFolder == "root" ? ["items": [folder], "path": [], "thumbnail_scope": "fixture"]
                         : ["items": items, "path": [folder], "thumbnail_scope": "fixture"], nil)
        case "cloudThumbnails":
            let ids = (request?["params"] as? [String: Any])?["ids"] as? [String] ?? []
            cloudPosterRequests.append(ids)
            replyHandler(cloudPosters.filter { ids.contains($0.key) }, nil)
        case "cloudFolderMenu":
            let params = request?["params"] as? [String: Any]
            let id = params?["id"] as? String ?? ""
            let requestID = params?["requestID"] as? String ?? ""
            cloudFolderMenuRequests.append((id: id, requestID: requestID))
            if holdsCloudFolderMenu {
                cloudFolderMenuReply = replyHandler
                return
            }
            replyHandler(id == "drive-series" ? cloudFolderMenuCounts : ["play": 0, "slideshow": 0], nil)
        case "cancelCloudFolderMenu":
            let requestID = (request?["params"] as? [String: Any])?["requestID"] as? String ?? ""
            cloudFolderMenuCancellations.append(requestID)
            replyHandler(true, nil)
        case "playCloudFolder", "showCloudSlideshow":
            batchActions.append(request?["method"] as? String ?? "")
            let params = request?["params"] as? [String: Any]
            cloudFolderActions.append((method: request?["method"] as? String ?? "",
                                       id: params?["id"] as? String ?? "",
                                       requestID: params?["requestID"] as? String ?? ""))
            replyHandler(true, nil)
        case "openCloudItem":
            if let id = (request?["params"] as? [String: Any])?["id"] as? String { openedCloudItems.append(id) }
            if holdPlayback { playbackReply = replyHandler } else { replyHandler(true, nil) }
        case "copyCloudImage":
            let params = request?["params"] as? [String: Any] ?? [:]
            copiedCloudImageIDs.append(params["id"] as? String ?? "")
            copiedCloudImageParamKeys.append(params.keys.sorted())
            replyHandler(true, nil)
        case "copyLibraryImage":
            let params = request?["params"] as? [String: Any] ?? [:]
            copiedLibraryImageIDs.append(params["id"] as? String ?? "")
            copiedLibraryImageParamKeys.append(params.keys.sorted())
            replyHandler(true, nil)
        case "openImage":
            imagePreviewID = (request?["params"] as? [String: Any])?["id"] as? String
            replyHandler(true, nil)
        case "openMediaLink":
            if let url = (request?["params"] as? [String: Any])?["url"] as? String { openedMediaLinks.append(url) }
            replyHandler(true, nil)
        case "openVideoOriginalFrame":
            let params = request?["params"] as? [String: Any]
            let id = params?["id"] as? String ?? ""
            if params?["allowCachedThumbnail"] as? Bool == true {
                enlargedCoverRequests.append(id)
                if holdEnlargedCover { enlargedCoverReply = replyHandler }
                else { replyHandler(posters[id] != nil, nil) }
                return
            }
            originalFrameRequests.append(id)
            replyHandler(id == "ordinary-online", nil)
        case "openSourceManager":
            openedSourceManager += 1
            replyHandler(true, nil)
        case "showLibraryVolume":
            if let id = (request?["params"] as? [String: Any])?["id"] as? String { shownLibraryVolumeIDs.append(id) }
            replyHandler(true, nil)
        case "saveLibraryPosition": replyHandler(true, nil)
        default: replyHandler(nil, "Unexpected fixture request")
        }
    }
}

@MainActor
final class TaxonomyLibraryTests: XCTestCase {
    private func dispatchContextMenu(_ web: WKWebView, selector: String) async throws -> Bool {
        try await web.evaluateJavaScript("""
            (() => {
                const item = document.querySelector('\(selector)');
                if (!item) return false;
                const event = new MouseEvent('contextmenu', {bubbles:true, cancelable:true, button:2, clientX:32, clientY:110});
                item.dispatchEvent(event);
                return event.defaultPrevented;
            })()
            """) as? Bool ?? false
    }

    private func openContextMenu(_ web: WKWebView, selector: String) async throws {
        let result = try await dispatchContextMenu(web, selector: selector)
        XCTAssertEqual(result, true, "The context-menu event was not handled for \(selector)")
    }

    private func openItemMenu(_ web: WKWebView, id: String) async throws {
        try await openContextMenu(web, selector: "#mediaResults .media-item[data-asset-id=\"\(id)\"] .desc")
        try await wait(web, "!el('mediaItemMenu').hidden")
    }

    private func copyImageFromContextMenu(_ web: WKWebView, selector: String) async throws {
        try await openContextMenu(web, selector: selector)
        try await wait(web, "!el('mediaItemMenu').hidden")
        let copyVisible = try await web.evaluateJavaScript("""
            !!document.querySelector('#mediaItemMenu:not([hidden]) [data-item-action=copy-image]:not([hidden])')
            """) as? Bool
        XCTAssertEqual(copyVisible, true)
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaItemMenu:not([hidden]) [data-item-action=copy-image]:not([hidden])').click(); true")
        try await wait(web, "el('mediaItemMenu').hidden && !busy")
    }

    private func waitForCloudFolderMenuRequest(_ fixture: TaxonomyLibraryFixture, count: Int) async throws -> (id: String, requestID: String) {
        for _ in 0..<180 where fixture.cloudFolderMenuRequests.count < count {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let request = fixture.cloudFolderMenuRequests.last, fixture.cloudFolderMenuRequests.count >= count else {
            throw NSError(domain: "TaxonomyLibraryTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "cloudFolderMenu request \(count) was not received"])
        }
        return request
    }

    func testPlaybackFeedbackKeepsLibraryLayoutAndMediaNodesStable() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.holdPlayback = true
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded && !!document.querySelector('#mediaResults [data-action=play]:enabled')")
        _ = try await web.evaluateJavaScript("""
            window.playbackLayout = () => ['#mediaNavigation','#mediaSidebar','#mediaResults .media-item']
                .map(s=>document.querySelector(s).getBoundingClientRect().top).concat(scrollY);
            true
            """)
        for layout in ["card", "list"] {
            if layout == "list" {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout]').click(); true")
            }
            let before = try await web.evaluateJavaScript("""
                window.clickedItem=document.querySelector('#mediaResults [data-action=play]:enabled').closest('.media-item');
                (()=>{const coords=playbackLayout(); clickedItem.querySelector('[data-action=play]').click(); return coords})()
                """) as? [Double]
            try await wait(web, "busy && !el('notice').hidden")
            let pending = try await web.evaluateJavaScript("playbackLayout()") as? [Double]
            XCTAssertEqual(before, pending, "Pending playback moved the \(layout) layout")
            let error = layout == "list" ? "Playback fixture error" : nil
            try XCTUnwrap(fixture.playbackReply)(error == nil ? true : nil, error)
            fixture.playbackReply = nil
            try await wait(web, "!busy")
            let after = try await web.evaluateJavaScript("playbackLayout()") as? [Double]
            XCTAssertEqual(before, after, "Playback completion moved the \(layout) layout")
            let retained = try await web.evaluateJavaScript("clickedItem.isConnected") as? Bool
            XCTAssertEqual(retained, true, "Replaced the clicked media item")
            if let error {
                let message = try await web.evaluateJavaScript("el('notice').innerText") as? String
                XCTAssertTrue(message?.contains(error) == true)
            }
        }
    }

    func testMyFavoritesShowsOnlineAndOfflineEntriesAndReflectsChanges() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.assets = [
            ["asset_uuid": "movie", "title": "Movie", "status": "online", "relative_path": "movie.mp4", "is_favorite": true],
            ["asset_uuid": "song", "title": "Song", "status": "offline", "relative_path": "song.mp3", "is_favorite": true],
            ["asset_uuid": "other", "title": "Other", "status": "online", "relative_path": "other.mp4"]
        ]
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "Boolean(document.querySelector('#mediaTree [data-id=\"smart:favorites\"]'))")
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaTree [data-id=\"smart:favorites\"]').click(); true")
        try await wait(web, """
            document.querySelector('#view h1').textContent === '我的收藏' &&
            document.querySelectorAll('#mediaResults .media-item').length === 2 &&
            !!document.querySelector('#mediaResults [data-id=movie]:enabled') &&
            !!document.querySelector('#mediaResults [data-id=song]:disabled')
            """)
        _ = try await web.evaluateJavaScript("""
            const star = document.querySelector('.media-favorite[data-asset-id=movie]');
            const r = star.getBoundingClientRect(); document.elementFromPoint(r.left+r.width/2,r.top+r.height/2).click(); true
            """)
        try await wait(web, "document.querySelectorAll('#mediaResults .media-item').length === 1 && !document.querySelector('#mediaResults [data-id=movie]')")
        XCTAssertEqual(fixture.assets[0]["is_favorite"] as? Bool, false)
        XCTAssertTrue(fixture.played.isEmpty)
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaTree .media-tree-root[data-id=\"\"]').click(); true")
        try await wait(web, "displayedAvailability() === 'online' && document.querySelectorAll('#mediaResults .media-item').length === 2")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-action=media-layout]').click();
            const rowStar = document.querySelector('.row .media-favorite[data-asset-id=movie]');
            const rect = rowStar.getBoundingClientRect();
            document.elementFromPoint(rect.left+rect.width/2,rect.top+rect.height/2).click(); true
            """)
        try await wait(web, "document.querySelector('.row .media-favorite[data-asset-id=movie]')?.getAttribute('aria-pressed') === 'true'")
        XCTAssertEqual(fixture.assets[0]["is_favorite"] as? Bool, true)
        XCTAssertTrue(fixture.played.isEmpty)
    }

    func testStandaloneSourceManagerIgnoresTheMainLibraryBrowsingPosition() async throws {
        let fixture = TaxonomyLibraryFixture()
        let web = fixture.page(view: "sources", position: [
            "tab": "media", "seriesID": "red-main", "query": "红楼梦", "scrollY": 350,
            "mediaPageSize": 100, "mediaSidebarCollapsed": true
        ])
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, """
            loaded && tab === 'sources' && new URL(location.href).searchParams.get('view') === 'sources' &&
            document.querySelector('#search').value === '' &&
            document.querySelector('header').hidden &&
            document.querySelector('#view h1')?.textContent === '片源管理'
            """)
    }

    func testMediaLibraryShowsOnlyLocalMediaAndOpensTheSourceManager() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        fixture.volumes.append(["volume_id": "drive", "label": "Google Drive", "kind": "cloud", "online": true])
        fixture.assets.append([
            "asset_uuid": "archived-drive", "title": "Archived Drive clip", "status": "online", "volume_id": "drive",
            "tags": ["Drive tag"], "location": ["kind": "cloud"],
            "browse_path": [["id": "google-drive", "title": "Google Drive"]]
        ])
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, """
            loaded &&
            [...document.querySelectorAll('#tabs [data-tab]')].map(button=>button.textContent).join('|')==='媒体库|云盘' &&
            !!document.querySelector('#tabs [data-action=open-settings][data-id=library]') &&
            [...document.querySelectorAll('#mediaNavigation button')].some(button=>(button.textContent + (button.getAttribute('aria-label') || '')).includes('片源管理')) &&
            !!document.querySelector('[data-action=play][data-id=solo-track]') &&
            !document.querySelector('[data-action=media-source], [data-id="path/google-drive"], [data-id=archived-drive]') &&
            !document.querySelector('#mediaTagFilter').textContent.includes('Drive tag')
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-availability][data-id=all]').click(); true")
        try await wait(web, """
            !!document.querySelector('[data-action=media-details][data-id=solo-film]:enabled') &&
            !document.querySelector('[data-id=archived-drive]')
            """)
        _ = try await web.evaluateJavaScript("""
            [...document.querySelectorAll('#mediaNavigation button')]
                .find(button => (button.textContent + (button.getAttribute('aria-label') || '')).includes('片源管理'))?.click(); true
            """)
        for _ in 0..<20 where fixture.openedSourceManager == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fixture.openedSourceManager, 1)
        XCTAssertTrue(fixture.cloudRequests.isEmpty)
    }

    func testSlowCloudPlaybackKeepsTheFolderInPlace() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        fixture.holdPlayback = true
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-folder]:enabled')")
        _ = try await web.evaluateJavaScript("document.querySelector('#cloudItems [data-action=cloud-folder]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-open][data-id=drive-clip]:enabled')")
        _ = try await web.evaluateJavaScript("""
            window.cloudItem=document.querySelector('#cloudItems [data-action=cloud-open][data-id=drive-clip]');
            window.cloudTop=cloudItem.getBoundingClientRect().top; cloudItem.click(); true
            """)
        try await wait(web, "busy && !el('notice').hidden")
        let stable = "cloudItem.isConnected && cloudItem.getBoundingClientRect().top === cloudTop"
        let pending = try await web.evaluateJavaScript(stable) as? Bool
        XCTAssertEqual(pending, true)
        try XCTUnwrap(fixture.playbackReply)(true,nil)
        fixture.playbackReply = nil
        try await wait(web, "!busy && !cloud.action")
        let completed = try await web.evaluateJavaScript(stable) as? Bool
        XCTAssertEqual(completed, true)
    }

    func testDriveCardsAndRowsOpenOnClickAndShareThePreviewStyle() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        fixture.cloudPosters["drive-photo"] = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC"
        let web = fixture.page(language: "en", simulatePosterVisibility: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        try await wait(web, """
            !!document.querySelector('#cloudItems .series-list .cloud-card-hit[data-action=cloud-folder][data-id=drive-series]:enabled') &&
            document.querySelector('#view [aria-current=location]')?.textContent === 'My Drive' &&
            !document.querySelector('dialog[open]')
            """)
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-action=cloud-folder][data-id=drive-series]').click();
            true
            """)
        try await wait(web, """
            document.querySelector('#view [aria-current=location]')?.textContent === 'My Drive Series' &&
            document.querySelectorAll('#cloudItems .media-file-card').length === 3 &&
            document.querySelector('#cloudTools #previewBlur').getAttribute('aria-checked') === 'true'
            """)
        let partitioned = try await web.evaluateJavaScript("""
            [...document.querySelectorAll('#cloudItems .cloud-media-section')].map(section =>
              [...section.querySelectorAll('[data-action=cloud-open]')].map(b => b.dataset.id).join(',')
            ).join('|')
            """)
        XCTAssertEqual(partitioned as? String, "drive-clip,drive-audio|drive-photo")
        for action in ["cloud-play-folder", "cloud-slideshow"] {
            _ = try await web.evaluateJavaScript("document.querySelector('[data-action=\(action)]').click(); true")
            try await wait(web, "!cloud.action")
        }
        XCTAssertEqual(fixture.batchActions, ["playCloudFolder", "showCloudSlideshow"])
        _ = try await web.evaluateJavaScript("window.showTestPosters(['drive-photo']); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-poster-id=drive-photo].has-preview-image')")
        XCTAssertEqual(fixture.cloudPosterRequests, [["drive-photo"]])
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-open][data-id=drive-photo]').click(); true")
        try await wait(web, "!cloud.action")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-layout]').click(); true")
        try await wait(web, """
            document.querySelector('[data-action=cloud-layout]').getAttribute('aria-checked') === 'false' &&
            document.querySelectorAll('#cloudItems button.cloud-row').length === 3 &&
            !document.querySelector('#cloudItems .media-poster, #cloudItems .cloud-row button')
            """)
        for (id, expectedLabel) in [("drive-clip", "Play Cloud lesson.mp4"), ("drive-audio", "Play Cloud extras.wav")] {
            let selector = ".cloud-row[data-action=cloud-open][data-id=\(id)]"
            let label = try await web.evaluateJavaScript("document.querySelector('\(selector)')?.getAttribute('aria-label')")
            XCTAssertEqual(label as? String, expectedLabel)
            _ = try await web.evaluateJavaScript("document.querySelector('\(selector) b').click(); true")
            try await wait(web, "!cloud.action")
        }
        XCTAssertEqual(fixture.openedCloudItems, ["drive-photo", "drive-clip", "drive-audio"])
        XCTAssertEqual(fixture.cloudRequests, ["cloudStatus", "cloudFolder", "cloudFolder"])
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-tab=media]').click();
            document.querySelector('[data-tab=cloud]').click();
            true
            """)
        try await wait(web, "document.querySelector('#view [aria-current=location]')?.textContent === 'My Drive Series'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-layout]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-poster-id=drive-photo].has-preview-image')")
        XCTAssertEqual(fixture.cloudPosterRequests, [["drive-photo"]])
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-layout]').click(); true")
        _ = try await web.evaluateJavaScript("document.querySelector('#view [data-action=cloud-folder][data-id=root]').click(); true")
        try await wait(web, "document.querySelector('#view [aria-current=location]')?.textContent === 'My Drive'")
        _ = try await web.evaluateJavaScript("document.querySelector('.cloud-row[data-action=cloud-folder] b').click(); true")
        try await wait(web, "document.querySelector('#view [aria-current=location]')?.textContent === 'My Drive Series'")
    }

    func testCloudFolderContextMenuMatchesMediaMenuInCardsAndRows() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        let web = fixture.page(language: "en")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-folder][data-id=drive-series]:enabled')")

        let folderLayouts: [(selector: String, action: String, method: String, counts: [String: Int], holds: Bool)] = [
            ("#cloudItems .cloud-card-hit[data-action=cloud-folder][data-id=drive-series]", "play", "playCloudFolder", ["play": 2, "slideshow": 1], true),
            ("#cloudItems .cloud-row[data-action=cloud-folder][data-id=drive-series]", "slideshow", "showCloudSlideshow", ["play": 0, "slideshow": 1], false)
        ]
        var menuRequests: [(id: String, requestID: String)] = []
        for (index, layout) in folderLayouts.enumerated() {
            if index == 1 {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-layout]').click(); true")
            }
            try await wait(web, "!!document.querySelector('\(layout.selector)')")
            fixture.cloudFolderMenuCounts = layout.counts
            fixture.holdsCloudFolderMenu = layout.holds
            try await openContextMenu(web, selector: layout.selector)
            let request = try await waitForCloudFolderMenuRequest(fixture, count: index + 1)
            menuRequests.append(request)
            XCTAssertEqual(request.id, "drive-series")
            XCTAssertFalse(request.requestID.isEmpty)
            try await wait(web, "!el('mediaContextMenu').hidden")

            if layout.holds {
                let disabledWhileLoading = try await web.evaluateJavaScript("[...el('mediaContextMenu').querySelectorAll('button')].map(button => button.disabled)") as? [Bool]
                XCTAssertEqual(disabledWhileLoading, [true, true])
                try XCTUnwrap(fixture.cloudFolderMenuReply)(layout.counts, nil)
                fixture.cloudFolderMenuReply = nil
                fixture.holdsCloudFolderMenu = false
            }
            try await wait(web, "[...el('mediaContextMenu').querySelectorAll('button .queue-count')].map(node => node.textContent).join('|') === '\(layout.counts["play"]!)|\(layout.counts["slideshow"]!)'")
            let disabled = try await web.evaluateJavaScript("[...el('mediaContextMenu').querySelectorAll('button')].map(button => button.disabled)") as? [Bool]
            XCTAssertEqual(disabled, [layout.counts["play"] == 0, layout.counts["slideshow"] == 0])
            let location = try await web.evaluateJavaScript("document.querySelector('#view [aria-current=location]')?.textContent") as? String
            XCTAssertEqual(location, "My Drive")

            _ = try await web.evaluateJavaScript("el('mediaContextMenu').querySelector('[data-context-action=\(layout.action)]').click(); true")
            try await wait(web, "el('mediaContextMenu').hidden && !busy")
            let action = try XCTUnwrap(fixture.cloudFolderActions.last)
            XCTAssertEqual(action.method, layout.method)
            XCTAssertEqual(action.id, request.id)
            XCTAssertEqual(action.requestID, request.requestID)
            let afterActionLocation = try await web.evaluateJavaScript("document.querySelector('#view [aria-current=location]')?.textContent") as? String
            XCTAssertEqual(afterActionLocation, "My Drive")
        }
        XCTAssertEqual(fixture.batchActions, ["playCloudFolder", "showCloudSlideshow"])
        XCTAssertEqual(Set(menuRequests.map(\.requestID)).count, 2)

        // A late count reply must not reopen or repopulate a menu after a tab switch.
        fixture.holdsCloudFolderMenu = true
        try await openContextMenu(web, selector: folderLayouts[1].selector)
        let lateRequest = try await waitForCloudFolderMenuRequest(fixture, count: 3)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(web, "tab === 'media' && el('mediaContextMenu').hidden")
        XCTAssertTrue(fixture.cloudFolderMenuCancellations.contains(lateRequest.requestID))
        try XCTUnwrap(fixture.cloudFolderMenuReply)(["play": 2, "slideshow": 1], nil)
        fixture.cloudFolderMenuReply = nil
        fixture.holdsCloudFolderMenu = false
        try await Task.sleep(nanoseconds: 30_000_000)
        let lateState = try await web.evaluateJavaScript("[tab, el('mediaContextMenu').hidden]") as? [Any]
        XCTAssertEqual(lateState?[0] as? String, "media")
        XCTAssertEqual(lateState?[1] as? Bool, true)
    }

    func testCloudAndLibraryImageContextMenusCopyInCardsAndRows() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        fixture.assets.append([
            "asset_uuid": "local-copy-image", "title": "Local copy image", "status": "online",
            "volume_id": "disk", "relative_path": "Local copy.png", "file": ["kind": "image"]
        ])
        let web = fixture.page(language: "en")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-folder][data-id=drive-series]:enabled')")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-folder][data-id=drive-series]').click(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-open][data-id=drive-photo]:enabled')")

        let cloudImageSelectors = [
            "#cloudItems .media-file-card [data-action=cloud-open][data-id=drive-photo]",
            "#cloudItems .cloud-row[data-action=cloud-open][data-id=drive-photo]"
        ]
        for (index, selector) in cloudImageSelectors.enumerated() {
            if index == 1 {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=cloud-layout]').click(); true")
            }
            try await wait(web, "!!document.querySelector('\(selector)')")
            try await copyImageFromContextMenu(web, selector: selector)
            XCTAssertEqual(fixture.copiedCloudImageIDs.last, "drive-photo")
        }
        XCTAssertEqual(fixture.copiedCloudImageIDs, ["drive-photo", "drive-photo"])
        XCTAssertEqual(fixture.copiedCloudImageParamKeys, [["id"], ["id"]])

        for selector in ["#cloudItems .cloud-row[data-id=drive-clip]", "#view"] {
            try await openContextMenu(web, selector: cloudImageSelectors[1])
            _ = try await dispatchContextMenu(web, selector: selector)
            try await wait(web, "el('mediaItemMenu').hidden")
        }

        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); refresh(); true")
        try await wait(web, "!!document.querySelector('#mediaResults .media-item[data-asset-id=local-copy-image]')")
        for layout in ["card", "list"] {
            if layout == "list" {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout]').click(); true")
            }
            try await copyImageFromContextMenu(web, selector: "#mediaResults .media-item[data-asset-id=local-copy-image] .desc")
            XCTAssertEqual(fixture.copiedLibraryImageIDs.last, "local-copy-image")
        }
        XCTAssertEqual(fixture.copiedLibraryImageIDs, ["local-copy-image", "local-copy-image"])
        XCTAssertEqual(fixture.copiedLibraryImageParamKeys, [["id"], ["id"]])
    }

    func testPlaybackDragUsesExactSelectionInLibraryOrderAndKeepsFilePathsPrivate() async throws {
        for sources in [false, true] {
            let fixture = TaxonomyLibraryFixture()
            let rows: [[String: Any]] = ["First.mp4", "Photo.jpg", "Second.mkv", "Third.mp4", "Offline.mp4"]
                .enumerated().map { index, name in
                    [sources ? "candidate_id" : "asset_uuid": "clip-\(index)", "relative_path": "private/" + name,
                     "title": name, "status": index == 4 ? "offline" : "online", "volume_id": index == 4 ? "other" : "disk"]
                }
            fixture.volumes.append(["volume_id": "other", "label": "Other", "online": false])
            fixture.candidates = sources ? rows : []
            fixture.assets = sources ? [] : rows
            let web = fixture.page(view: sources ? "sources" : nil, position: ["tab": "media", "mediaAvailability": "all"])
            defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
            try await wait(web, "typeof refresh === 'function'")
            _ = try await web.evaluateJavaScript("refresh(); true")
            try await wait(web, "!!document.querySelector('[data-select=clip-4]')")
            let count = try await web.evaluateJavaScript("""
                for (const i of [4,2,1,0]) document.querySelector('[data-select=clip-'+i+']').click();
                document.querySelectorAll('#view [draggable=true]').length
                """)
            XCTAssertEqual(count as? Int, 3)
            guard count as? Int == 3 else { continue }
            let tickets = try await web.evaluateJavaScript("""
                (() => {
                  const drag = i => {
                    const node=document.querySelectorAll('#view [draggable=true]')[i];
                    const transfer=new DataTransfer();
                    node.dispatchEvent(new DragEvent('dragstart',{bubbles:true,dataTransfer:transfer}));
                    node.dispatchEvent(new DragEvent('dragend',{bubbles:true,dataTransfer:transfer}));
                    return transfer.getData('text/plain');
                  };
                  const first=drag(1);
                  document.querySelector('[data-action=media-layout]')?.click();
                  return [first,drag(2)];
                })()
                """) as? [String]
            XCTAssertEqual(fixture.drags.compactMap { $0["ids"] as? [String] }, [["clip-0", "clip-2"], ["clip-3"]])
            XCTAssertEqual(fixture.drags.first?["titles"] as? [String], ["First.mp4", "Second.mkv"])
            XCTAssertEqual(tickets, fixture.endedDrags)
            XCTAssertEqual(tickets, fixture.drags.compactMap { $0["ticket"] as? String })
            XCTAssertEqual(Set(tickets ?? []).count, 2)
            XCTAssertTrue((tickets ?? []).allSatisfy { !$0.contains("clip-") && !$0.contains("private") && !$0.contains("mp4") })
            XCTAssertTrue(fixture.played.isEmpty)
        }
    }

    func testMediaRowAndCardOpenFromTheirSurfaceAndCheckboxOnlySelects() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.assets = [["asset_uuid": "clip", "title": "Fixture clip", "status": "online", "relative_path": "clip.mp4"]]
        let web = fixture.page(language: "en")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "!!document.querySelector('.media-file-card .media-open')")
        for layout in ["card", "list"] {
            if layout == "list" {
                _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout]').click(); true")
            }
            fixture.played = []
            let hit = try await web.evaluateJavaScript("""
                (() => {
                    const item = document.querySelector('#mediaResults .media-item');
                    const checkbox = item.querySelector('input');
                    const center = node => {
                        const r = node.getBoundingClientRect();
                        return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
                    };
                    if (center(checkbox) !== checkbox || item.querySelector('.status')) return false;
                    const checked = checkbox.checked;
                    center(checkbox).click();
                    if (document.querySelector('#mediaResults input').checked === checked) return false;
                    const current = document.querySelector('#mediaResults .media-item');
                    const surface = center(current);
                    if (!surface?.matches('.media-open') || surface.textContent !== '') return false;
                    return true;
                })()
                """)
            XCTAssertEqual(hit as? Bool, true, layout)
            XCTAssertTrue(fixture.played.isEmpty)
            _ = try await web.evaluateJavaScript("""
                (() => {
                    const r = document.querySelector('#mediaResults .media-item').getBoundingClientRect();
                    document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2).click();
                    return true;
                })()
                """)
            try await wait(web, "!busy")
            XCTAssertEqual(fixture.played, ["clip"], layout)
        }
    }

    func testImagesUsePreviewActionsAndStayOutOfTheVideoQueue() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.assets += [
            ["asset_uuid": "video-first", "title": "First part", "status": "online", "series_uuid": "travel",
             "series_title": "Travel", "episode_number": 1, "relative_path": "First.mp4"],
            ["asset_uuid": "local-photo", "title": "Local photo", "status": "online", "series_uuid": "travel",
             "series_title": "Travel", "episode_number": 2, "relative_path": "Landscape.DNG", "file": ["kind": "image"]]
        ]
        let web = fixture.page(language: "en")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "document.querySelectorAll('[data-poster-kind=image]').length === 1")
        let label = try await web.evaluateJavaScript("document.querySelector('[data-action=play][data-id=local-photo]')?.getAttribute('aria-label')")
        XCTAssertEqual(label as? String, "Preview Local photo")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=play][data-id=local-photo]').click(); true")
        try await wait(web, "!busy")
        XCTAssertEqual(fixture.imagePreviewID, "local-photo")
        XCTAssertTrue(fixture.played.isEmpty)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=play][data-id=video-first]').click(); true")
        try await wait(web, "!busy")
        XCTAssertEqual(fixture.played, ["video-first"])
    }

    func testSidebarMenuQueuesTheRightClickedFolderAcrossPages() async throws {
        let fixture = TaxonomyLibraryFixture()
        func item(_ id: String, _ path: String, _ number: Int, status: String = "online") -> [String: Any] {
            ["asset_uuid": id, "relative_path": path, "title": path, "status": status,
             "series_uuid": "mixed", "series_title": "Mixed", "episode_number": number]
        }
        let expected = (1...23).map { "episode-\($0)" }
        for number in (1...23).reversed() {
            fixture.assets.append(item(expected[number - 1], number.isMultiple(of: 2) ? "clip.RMVB" : "track.mp3", number))
        }
        fixture.assets += [item("photo-2", "Landscape.PNG", 25), item("photo-1", "Portrait.jpg", 24),
                           item("notes", "notes.txt", 26), item("offline", "missing.mp4", 27, status: "offline")]
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "!!document.querySelector('#mediaTree [data-id=mixed]')")
        _ = try await web.evaluateJavaScript("""
            el('search').value = 'BBC';
            el('search').dispatchEvent(new Event('input'));
            true
            """)
        for label in ["目录播放视频", "幻灯片查看所有图片"] {
            let suppressed = try await web.evaluateJavaScript("""
                !document.querySelector('#mediaTree [data-id=mixed]').dispatchEvent(
                    new MouseEvent('contextmenu', {bubbles:true, cancelable:true, button:2, clientX:36, clientY:90}))
                """)
            XCTAssertEqual(suppressed as? Bool, true)
            let clicked = try await web.evaluateJavaScript("""
                (() => {
                    const menu = document.querySelector('[role=menu]:not([hidden])');
                    const actions = menu ? [...menu.querySelectorAll('button')] : [];
                    const action = actions.find(button => button.textContent.trim().startsWith('\(label)'));
                    if (!action || action.disabled || actions.length !== 2) return false;
                    action.click();
                    return true;
                })()
                """)
            XCTAssertEqual(clicked as? Bool, true)
            try await wait(web, "!busy && el('search').value === 'BBC' && !seriesID")
        }
        XCTAssertEqual(fixture.played, expected)
        XCTAssertEqual(fixture.slideshow, ["photo-1", "photo-2"])
    }

    func testCloudAccountSettingsRefreshFoldersAndClearAnInFlightListingOnSignOut() async throws {
        let fixture = TaxonomyLibraryFixture()
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        let account = "[data-action=open-settings][data-id=accounts]"
        try await wait(web, "!!document.querySelector('\(account)') && document.querySelector('#sectionTools').hidden")
        _ = try await web.evaluateJavaScript("document.querySelector('\(account)').click(); true")
        XCTAssertEqual(fixture.settingsPanes, ["accounts"])
        fixture.cloudConnected = true
        _ = try await web.evaluateJavaScript("window.moraCloudAccountChanged(); true")
        try await wait(web, "!!document.querySelector('#cloudItems [data-action=cloud-folder][data-id=drive-series]:enabled')")
        XCTAssertEqual(fixture.cloudRequests, ["cloudStatus", "cloudStatus", "cloudFolder"])
        _ = try await web.evaluateJavaScript("document.querySelector('\(account)').click(); true")
        XCTAssertEqual(fixture.settingsPanes, ["accounts", "accounts"])
        fixture.holdsCloudFolder = true
        _ = try await web.evaluateJavaScript("document.querySelector('#cloudItems [data-id=drive-series]').click(); true")
        try await wait(web, "cloud.action === 'folder'")
        fixture.cloudConnected = false
        _ = try await web.evaluateJavaScript("window.moraCloudAccountChanged(); true")
        try await wait(web, "!document.querySelector('#view .cloud-browser')")
        try XCTUnwrap(fixture.cloudFolderReply)([
            "items": [["id": "old", "name": "Old clip.mp4", "kind": "video"]], "path": []
        ], nil)
        fixture.cloudFolderReply = nil
        try await wait(web, "!!document.querySelector('\(account)') && !document.querySelector('#view .cloud-browser') && !cloud.action")
        XCTAssertEqual(fixture.cloudRequests.last, "cloudStatus")
    }

    func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<180 {
            if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw NSError(domain: "TaxonomyLibraryTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: condition])
    }

    private func clientResources() throws -> URL {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if let path=ProcessInfo.processInfo.environment["MORA_CLIENT_FIXTURE"] {return URL(fileURLWithPath:path)}
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target=tmp.appendingPathComponent("FrameLibrary")
        try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
        addTeardownBlock {try? FileManager.default.removeItem(at:tmp)}
        try FileManager.default.copyItem(at:root.appendingPathComponent("Resources/FrameLibrary"),to:target)
        let p=Process()
        p.executableURL=URL(fileURLWithPath:"/usr/bin/env")
        p.arguments=["python3","-IBS",root.appendingPathComponent("FrameClient/bundle.py").path,target.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus,0)
        return target
    }

    func testClientMigrationDoesNotNeedMountedMedia() async throws {
        let fixture=TaxonomyLibraryFixture()
        let web=fixture.page(clientFolder:try clientResources())
        defer {web.configuration.userContentController.removeScriptMessageHandler(forName:"frameArchive",contentWorld:.page)}
        fixture.assets=[]
        func run(_ expression:String) async throws {
            _=try await web.evaluateJavaScript("(()=>{\(expression);return true})()")
        }
        try await wait(web,"typeof refresh==='function'")
        try await run("window.q=s=>el('frameView').shadowRoot.querySelector(s);void refresh()")
        try await wait(web,"loaded && q('#count').textContent==='0 项' && !q('#empty').hidden")
        fixture.volumes.append(["volume_id":"other","label":"测试外盘","online":true])
        for i in 0..<1177 {
            fixture.assets.append(["asset_uuid":"sample-\(i)","relative_path":"sample-\(i).mp4",
                "volume_id":i<10 ? "disk":"other","status":i<573 ? "online":"offline",
                "legacy_pending":i>=573,"title":"样例 \(i)","tags":["分类 \(i%4)"],"is_favorite":i<14])
        }
        try await run("void refresh()")
        try await wait(web,"q('#count').textContent==='1177 项' && q('[data-go=availableNow] .num').textContent==='573' && q('[data-go=stars] .num').textContent==='14'")
        try await run("q('[data-go=availableNow]').click();q('#scroll').scrollTop=78;q('#search').focus();window.before=q('#refresh').getBoundingClientRect().x")
        for i in 10..<573 { fixture.assets[i]["status"]="offline" }
        fixture.volumes[1]["online"]=false
        try await run("void refresh()")
        try await wait(web,"q('#count').textContent==='10 项' && q('[data-go=stars] .num').textContent==='14' && q('[data-go=all] .num').textContent==='1177' && q('#refresh').getBoundingClientRect().x===before")
        try await run("q('.hit[data-play]').click()")
        try await wait(web,"!busy")
        XCTAssertEqual(fixture.played.count,1)
        XCTAssertTrue((0..<10).map{"sample-\($0)"}.contains(fixture.played.first ?? ""))
        for i in 10..<573 { fixture.assets[i]["status"]="online" }
        fixture.volumes[1]["online"]=true
        try await run("void refresh()")
        try await wait(web,"q('#count').textContent==='573 项' && q('[data-go=stars] .num').textContent==='14'")
        try await run("q('[data-group=mine]').click();q('[data-go=\"tag:分类 1\"]').click()")
        try await wait(web,"q('#count').textContent==='294 项'")
        try await run("window.dispatchEvent(new CustomEvent('mora-show-library-volume',{detail:{id:'other'}}))")
        try await wait(web,"!q('#disk')&&!!q('[data-volume=other][aria-current=page]')&&q('#count').textContent==='1167 项'")
        fixture.assets.append(["asset_uuid":"new","volume_id":"other","status":"online","title":"新下载","relative_path":"new.mp4"])
        try await run("void refresh()")
        try await wait(web,"q('#count').textContent==='1168 项'&&q('[data-go=availableNow] .num').textContent==='574'")
        try await run("q('[data-go=availableNow]').click()")
        try await wait(web,"q('#count').textContent==='574 项'&&!q('[data-volume][aria-current=page]')&&!!q('[data-go=availableNow][aria-current=page]')")
        XCTAssertEqual(fixture.openedSourceManager,0)
        XCTAssertTrue(fixture.cloudRequests.isEmpty)
    }

    func testClientRetainsSourceWindowAndEnglishDefault() async throws {
        let fixture=TaxonomyLibraryFixture()
        let resources=try clientResources()
        for source in [true,false]{
            let web=fixture.page(language:"en",view:source ? "sources":nil,clientFolder:resources)
            defer {web.configuration.userContentController.removeScriptMessageHandler(forName:"frameArchive",contentWorld:.page)}
            try await wait(web,"typeof refresh==='function'")
            _=try await web.evaluateJavaScript("refresh();true")
            if source{
                try await wait(web,"loaded&&tab==='sources'&&frameClient===null&&el('frameView').hidden&&!!document.querySelector('[data-action=scan]')")
            }else{
                try await wait(web,"loaded&&tab==='media'&&frameView==='media'&&!el('mediaNavigation').hidden&&!!document.querySelector('[data-tab=v2]')")
            }
        }
    }

    func testClientV2PosterBatches() async throws {
        let fixture=TaxonomyLibraryFixture()
        // Exercise a full first page and an incomplete second page with actual WebKit rendering.
        let pixel="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC"
        fixture.assets=(0..<27).map { i in
            ["asset_uuid":"poster-\(i)","volume_id":"disk","title":"Landscape \(i)",
             "relative_path":"Landscape \(i).mp4","status":i%3==0 ? "offline":"online"]
        }
        for i in 0..<27 {fixture.posters["poster-\(i)"]=pixel}
        let web=fixture.page(clientFolder:try clientResources())
        defer {web.configuration.userContentController.removeScriptMessageHandler(forName:"frameArchive",contentWorld:.page)}
        try await wait(web,"typeof refresh==='function'")
        _=try await web.evaluateJavaScript("""
            window.shelf=el('frameView').shadowRoot
            window.readyCovers=()=>[...shelf.querySelectorAll('#results img[data-cover]')].filter(x=>x.naturalWidth>0&&!x.hidden).length
            void refresh()
            """)
        try await wait(web,"readyCovers()===20")
        _=try await web.evaluateJavaScript("shelf.getElementById('next').click();true")
        try await wait(web,"readyCovers()===7")
        let calls=fixture.posterRequests
        XCTAssertTrue(calls.allSatisfy{(1...6).contains($0.count)})
        XCTAssertEqual(Set(calls.flatMap{$0}).count,27)
        _=try await web.evaluateJavaScript("shelf.getElementById('prev').click();true")
        try await wait(web,"readyCovers()===20")
        XCTAssertEqual(calls,fixture.posterRequests)
    }

    func testFrameV2LiveShelf() async throws {
        let fixture=TaxonomyLibraryFixture()
        fixture.cloudConnected=true
        fixture.volumes.append(["volume_id":"local","label":"本机","online":true])
        fixture.assets=[["asset_uuid":"local-01","volume_id":"local","file":["kind":"video"],"relative_path":"山谷.mp4","title":"清晨的山谷","status":"online","is_favorite":true,"tags":["自然"],"sources":[["source_url":"https://x.com/FrameExample/status/120","post_author":["handle":"FrameExample","id":"42"]]]],
                        ["asset_uuid":"sea","volume_id":"disk","title":"海边的日落","relative_path":"sea.mp4","status":"online","sources":[["platform":"youtube","source_url":"https://youtube.com/watch?v=demo","post_author":["name":"自然手记"],"playlist_id":"P01","playlist_title":"旅行影像","playlist_index":2]]],
                        ["asset_uuid":"off","volume_id":"disk","title":"离线样例","relative_path":"off.mp4","status":"offline","legacy_pending":true]]
        fixture.candidates=[["candidate_id":"candidate","volume_id":"disk","relative_path":"untitled.mp4","title":"待收录"]]
        let env=ProcessInfo.processInfo.environment
        if let samples=env["MORA_QA_PHOTOS"]{
            for (id,index) in [("local-01",4),("sea",1),("off",2)]{
                let image=try Data(contentsOf:URL(fileURLWithPath:samples).appendingPathComponent("\(index).jpg"))
                fixture.posters[id]="data:image/jpeg;base64,"+image.base64EncodedString()
            }
        }
        let web=fixture.page(clientFolder:try clientResources())
        defer {web.configuration.userContentController.removeScriptMessageHandler(forName:"frameArchive",contentWorld:.page)}
        func run(_ script:String) async throws {
            _=try await web.evaluateJavaScript("(()=>{\(script);return true})()")
        }
        func expect(_ text:String,_ expression:String)async throws{
            do{try await wait(web,"Boolean(\(expression))"); print("CHECK "+text)}
            catch{
                let state=try? await web.evaluateJavaScript("JSON.stringify([typeof frameClient,typeof mountFrameCatalog,typeof frameView==='string'&&frameView,document.querySelector('#notice')?.textContent,document.querySelector('#frameView')?.shadowRoot?.querySelector('#title')?.textContent,loaded,db.assets.length,window.errors])")
                print("CHECK FAILED "+text+" "+String(describing:state));throw error
            }
        }
        try await wait(web,"typeof refresh==='function'")
        try await run("void refresh()")
        try await expect("existing library loads", "loaded && document.querySelector('#frameView')?.shadowRoot?.querySelectorAll('.card').length===3")
        try await run("""
            window.sh=el('frameView').shadowRoot;window.q=s=>sh.querySelector(s);window.hit=s=>q(s).click()
            window.go=s=>document.querySelector('[data-tab='+s+']').click()
            window.boxes=()=>['#resolution','#tag','#search','#layout','#page','#size','#privacy'].flatMap(k=>{
                const r=q(k).getBoundingClientRect();return [r.x,r.y,r.width,r.height]})
            """)
        try await expect("native header and catalog", "frameView==='v2'&&q('#shell').offsetHeight>200&&q('.card').offsetWidth>80&&getComputedStyle(el('libraryLayout')).display==='none'&&getComputedStyle(q('#results')).display==='grid'")
        try await expect("online offline and favorites", "q('[data-play=local-01]')&&q('.hit[data-detail=off]')&&q('[data-star=local-01]').ariaPressed==='true'")
        try await run("hit('#privacy')")
        try await expect("shared blur", "!blurSensitivePreviews&&!q('.clientBody').classList.contains('protected')")
        try await run("hit('[data-go=x]')")
        try await expect("author", "q('[data-go=\"x:id:42\"]')&&q('#count').textContent==='1 项'")
        try await run("hit('[data-go=youtube]');hit('[data-go=yt-lists]')")
        try await expect("playlist", "q('[data-go=\"yt-list:P01\"]').textContent.includes('旅行影像')")
        try await run("hit('[data-go=yt-channel]')")
        try await expect("channel", "q('#tree').textContent.includes('自然手记')")
        try await run("hit('[data-go=all]');hit('[data-mode=list]');hit('.hit[data-play=sea]')")
        try await expect("player dispatch","!busy&&!!q('#results.list')")
        XCTAssertEqual(fixture.played,["sea"])
        try await run("hit('[data-mode=grid]');hit('[data-star=sea]')")
        try await expect("favorite writes once", "!busy&&q('[data-go=stars] .num').textContent==='2'")
        try await run("hit('[data-go=x]');q('#search').value='山谷';q('#search').dispatchEvent(new Event('input'));go('media')")
        try await expect("classic projection", "!!document.querySelector('.media-favorite[data-asset-id=sea][aria-pressed=true]')")
        try await run("document.querySelector('.media-favorite[data-asset-id=sea]').click()")
        try await expect("classic write", "!busy&&db.assets.find(x=>x.asset_uuid==='sea').is_favorite===false")
        try await run("go('v2')")
        try await expect("return to V2","q('#search').value==='山谷'&&q('[data-go=stars] .num').textContent==='1'&&q('[data-go=x]').getAttribute('aria-current')==='page'")
        try await run("hit('[data-go=all]');q('[data-item=local-01]').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,button:2,clientX:340,clientY:180}))")
        try await expect("right click", "!q('#mediaMenu').hidden&&!!q('[data-item-action=details]')")
        try await run("hit('[data-item-action=details]')")
        try await expect("selectable details and link", "el('mediaDetails').open&&getComputedStyle(el('mediaDetailsTitle')).webkitUserSelect==='text'&&el('mediaDetailsFields').querySelector('[data-media-url]')")
        try await run("el('mediaDetailsFields').querySelector('[data-media-url]').click();el('mediaDetails').close();hit('#chooseRows');hit('#choosePage');hit('#editChosen')")
        try await expect("native organize", "el('organize').open&&editing.items.length===2")
        XCTAssertEqual(fixture.openedMediaLinks,["https://x.com/FrameExample/status/120"])
        try await run("el('organize').close();hit('#chooseRows');go('cloud')")
        try await expect("real cloud route", "!!document.querySelector('[data-action=cloud-folder][data-id=drive-series]')")
        try await run("go('v2');document.querySelector('[data-action=open-source-manager]').click();document.querySelector('[data-action=open-settings]').click()")
        try await Task.sleep(nanoseconds:120_000_000)
        XCTAssertEqual(fixture.openedSourceManager,1)
        XCTAssertEqual(fixture.settingsPanes,["library"])
        XCTAssertEqual(fixture.cloudRequests,["cloudStatus","cloudFolder"])
        for width in [720,1180]{
            web.frame.size=CGSize(width:width,height:624)
            try await Task.sleep(nanoseconds:230_000_000)
            try await expect("toolbar fits \(width)","q('#chooseRows').getBoundingClientRect().right<=innerWidth&&!q('#disk')&&q('#resolution').getBoundingClientRect().width>90")
            try await run("window.initial=JSON.stringify(boxes());q('#search').focus()")
            fixture.assets[1]["status"]="offline";fixture.volumes[0]["online"]=false
            try await run("void refresh()")
            try await expect("unmount \(width)","q('.hit[data-detail=sea]')&&q('.hit[data-play=local-01]')&&JSON.stringify(boxes())===initial")
            fixture.assets[1]["status"]="online";fixture.volumes[0]["online"]=true
            try await run("void refresh()")
            try await expect("remount \(width)","q('.hit[data-play=sea]')&&JSON.stringify(boxes())===initial")
            if let dir=env["MORA_CLIENT_SHOTS"]{
                try await Task.sleep(nanoseconds:400_000_000)
                let img=try await web.takeSnapshot(configuration:nil)
                let png=try XCTUnwrap(NSBitmapImageRep(data:img.tiffRepresentation!)?.representation(using:.png,properties:[:]))
                try png.write(to:URL(fileURLWithPath:dir).appendingPathComponent("client-\(width).png"))
            }
        }
    }

    func testWorkGroupingAndBBCSmartCollection() async throws {
        let fixture = TaxonomyLibraryFixture()
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded && Boolean(document.querySelector('[data-tab=media]'))")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(web, "document.querySelectorAll('#mediaResults .media-file-card').length === 7")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('#mediaTree [data-action=media-tree-go][data-id="work:红楼梦"]').click(); true
            """)
        try await wait(web, "document.querySelectorAll('#mediaResults .media-file-card').length === 3")
        let sections = try await web.evaluateJavaScript("""
            (() => {
                const branch = document.querySelector('#mediaTree [data-action=media-tree-branch][data-id="work:红楼梦"]');
                return [...document.getElementById(branch.getAttribute('aria-controls')).querySelectorAll('.media-tree-link')]
                    .map(item => item.textContent).join('|');
            })()
            """) as? String
        XCTAssertEqual(sections, "电视剧正片|红楼梦系列插曲视频|郑绪岚-红楼梦")
        _ = try await web.evaluateJavaScript("""
            [...document.querySelectorAll('#mediaTree .media-tree-link')].find(item => item.textContent==='电视剧正片').click();
            true
            """)
        try await wait(web, "document.querySelectorAll('#mediaResults .media-file-card').length === 1 && !!document.querySelector('[data-id=red-01][data-action=play]')")

        _ = try await web.evaluateJavaScript("""
            document.querySelector('#mediaBreadcrumbs [data-action=media-crumb][data-id=""]').click(); true
            """)
        try await wait(web, "document.querySelectorAll('#mediaResults .media-file-card').length === 7")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('#mediaTree [data-action=media-tree-go][data-id="smart:bbc-documentaries"]').click(); true
            """)
        try await wait(web, """
            document.querySelectorAll('#mediaResults .media-file-card').length === 3 &&
            [...document.querySelectorAll('#mediaResults [data-action=play]')].every(item => item.dataset.id.startsWith('bbc-'))
            """)
    }

    func testMediaCombinesTheViewsWithContentTagsAndDirectFilePlayback() async throws {
        let fixture = TaxonomyLibraryFixture()
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(web, """
            document.querySelector('#view h1')?.textContent === '媒体库' &&
            document.querySelectorAll('#tabs button').length === 3 &&
            document.querySelectorAll('#mediaResults .media-file-card').length === 7 &&
            document.querySelectorAll('#mediaTools :is(#previewBlur, #search, #refresh)').length === 3 &&
            !document.querySelector('[data-action=play][data-id=solo-film]')
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-availability][data-id=offline]').click(); true")
        try await wait(web, """
            document.querySelectorAll('#mediaResults .media-file-card').length === 1 &&
            Boolean(document.querySelector('[data-action=media-details][data-id=solo-film]:enabled'))
            """)

        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-action=media-availability][data-id=online]').click();
            document.querySelector('#mediaTagFilter').value = '音乐';
            document.querySelector('#mediaTagFilter').dispatchEvent(new Event('change', {bubbles:true}));
            document.querySelector('#search').value = '红楼梦';
            document.querySelector('#search').dispatchEvent(new Event('input'));
            true
            """)
        try await wait(web, """
            document.querySelectorAll('#mediaResults .media-file-card').length === 3 &&
            !!document.querySelector('[data-action=play][data-id=solo-track]')
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=play][data-id=solo-track]').click(); true")
        try await wait(web, "!busy")
        XCTAssertEqual(fixture.played, ["solo-track"])
    }

    func testOrdinaryMediaShowsDetailsInBothLayoutsWithoutAccidentalPlayback() async throws {
        let fixture = TaxonomyLibraryFixture()
        let online: [String: Any] = [
            "asset_uuid": "ordinary-online", "title": "普通在线视频", "volume_id": "disk",
            "relative_path": "普通/在线.mp4", "status": "online",
            "file": ["kind": "video", "bytes": 4096, "extension": "mp4"],
            "technical": ["duration_seconds": 125, "width": 1920, "height": 1080],
            "sources": [["platform": "x", "source_url": "https://x.com/example/status/1"]]
        ]
        let offline: [String: Any] = [
            "asset_uuid": "ordinary-offline", "title": "普通离线视频", "volume_id": "disk",
            "relative_path": "普通/离线.mp4", "status": "offline",
            "file": ["kind": "video", "bytes": 2048, "extension": "mp4"],
            "technical": ["duration_seconds": 67, "width": 1280, "height": 720]
        ]
        fixture.assets = [online, offline]
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC"
        fixture.posters = ["ordinary-online": pixel, "ordinary-offline": pixel]
        let web = fixture.page(simulatePosterVisibility: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-tab=media]').click();
            document.querySelector('[data-action=media-availability][data-id=all]').click(); true
            """)
        try await wait(web, "document.querySelectorAll('#mediaResults .media-file-card').length === 2")
        let selectionStyles = try await web.evaluateJavaScript("""
            [getComputedStyle(document.querySelector('#mediaResults .desc')).webkitUserSelect,
             getComputedStyle(el('search')).webkitUserSelect]
            """)
        XCTAssertEqual(selectionStyles as? [String], ["none", "text"])
        _ = try await web.evaluateJavaScript("showTestPosters(['ordinary-online']); true")
        try await wait(web, "Boolean(document.querySelector('[data-poster-id=ordinary-online].has-preview-image'))")
        try await openItemMenu(web, id: "ordinary-online")
        let items = try await web.evaluateJavaScript("[...document.querySelectorAll('#mediaItemMenu button:enabled')].map(b=>b.textContent.trim())")
        XCTAssertEqual(items as? [String], ["在 Finder 中打开", "详情", "播放"])
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaItemMenu [data-item-action=reveal]').click(); true")
        try await wait(web, "!busy && el('mediaItemMenu').hidden")
        XCTAssertEqual(fixture.revealedID, "ordinary-online")
        try await openItemMenu(web, id: "ordinary-online")
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaItemMenu [data-item-action=details]').click(); true")
        try await wait(web, """
            Boolean(document.querySelector('#mediaDetails[open][data-availability=online]')) &&
            el('mediaDetailsAvailability').textContent === '在线视频' &&
            !el('mediaDetailsOriginal').hidden &&
            document.querySelector('#mediaDetailsTitle').textContent === '普通在线视频' &&
            document.querySelector('#mediaDetailsFields').textContent.includes('普通/在线.mp4') &&
            document.querySelector('#mediaDetailsFields').textContent.includes('https://x.com/example/status/1') &&
            !el('mediaDetailsPreview').hidden && el('mediaDetailsImage').naturalWidth === 1 &&
            el('mediaDetailsImage').src === document.querySelector('[data-poster-id=ordinary-online] img').src &&
            getComputedStyle(el('mediaDetailsImage')).filter === 'blur(9px)'
            """)
        let detailsSelectable = try await web.evaluateJavaScript("""
            [el('mediaDetailsTitle'), ...el('mediaDetailsFields').children]
                .every(node => getComputedStyle(node).webkitUserSelect === 'text')
            """)
        XCTAssertEqual(detailsSelectable as? Bool, true)
        XCTAssertEqual(fixture.posterRequests, [["ordinary-online"]])
        XCTAssertTrue(fixture.played.isEmpty)
        let onlineAccent = try await web.evaluateJavaScript("getComputedStyle(el('mediaDetails')).borderTopColor") as? String
        _ = try await web.evaluateJavaScript("el('mediaDetailsOriginal').click(); true")
        try await wait(web, "!el('mediaDetailsOriginal').disabled")
        XCTAssertEqual(fixture.originalFrameRequests, ["ordinary-online"])
        _ = try await web.evaluateJavaScript("el('mediaDetailsCoverAction').click(); true")
        try await wait(web, "!el('mediaDetails').open && !busy")
        XCTAssertEqual(fixture.played, ["ordinary-online"])
        fixture.played = []
        try await openItemMenu(web, id: "ordinary-offline")
        let offlineActions = try await web.evaluateJavaScript("[...document.querySelectorAll('#mediaItemMenu button:enabled')].map(b=>b.dataset.itemAction)")
        XCTAssertEqual(offlineActions as? [String], ["details"])
        _ = try await web.evaluateJavaScript("closeMediaContextMenu(); document.querySelector('[data-id=ordinary-offline].media-open').click(); true")
        try await wait(web, """
            el('mediaDetails').open && el('mediaDetails').dataset.availability === 'offline' &&
            el('mediaDetailsAvailability').textContent === '离线视频' && el('mediaDetailsOriginal').hidden &&
            el('mediaDetailsFields').textContent.includes('普通/离线.mp4') && !el('mediaDetailsImage').hidden
            """)
        XCTAssertEqual(fixture.posterRequests.last, ["ordinary-offline"])
        XCTAssertTrue(fixture.played.isEmpty)
        let offlineAccent = try await web.evaluateJavaScript("getComputedStyle(el('mediaDetails')).borderTopColor") as? String
        XCTAssertNotEqual(onlineAccent, offlineAccent)
        fixture.holdEnlargedCover = true
        _ = try await web.evaluateJavaScript("""
            window.detailsFieldsTop = el('mediaDetailsFields').getBoundingClientRect().top;
            window.detailsHeight = el('mediaDetails').getBoundingClientRect().height;
            el('mediaDetailsCoverAction').click(); true
            """)
        try await wait(web, "el('mediaDetailsCoverAction').disabled")
        let stayedInPlace = try await web.evaluateJavaScript("""
            el('mediaDetailsOriginalStatus').textContent === '' &&
            el('mediaDetailsFields').getBoundingClientRect().top === detailsFieldsTop &&
            el('mediaDetails').getBoundingClientRect().height === detailsHeight
            """)
        XCTAssertEqual(stayedInPlace as? Bool, true)
        try XCTUnwrap(fixture.enlargedCoverReply)(true, nil)
        fixture.enlargedCoverReply = nil
        try await wait(web, "el('mediaDetails').open && !el('mediaDetailsCoverAction').disabled")
        XCTAssertEqual(fixture.originalFrameRequests, ["ordinary-online"])
        XCTAssertEqual(fixture.enlargedCoverRequests, ["ordinary-offline"])
        XCTAssertTrue(fixture.played.isEmpty)
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaDetailsClose').click(); true")

        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout][aria-checked=true]').click(); true")
        try await wait(web, """
            document.querySelectorAll('#mediaResults .row.media-item').length === 2 &&
            Boolean(document.querySelector('#mediaResults [data-action=media-details]:enabled'))
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-id=ordinary-offline].media-open').click(); true")
        try await wait(web, "el('mediaDetails').open && el('mediaDetailsFields').textContent.includes('普通/离线.mp4') && !el('mediaDetailsImage').hidden")
        _ = try await web.evaluateJavaScript("el('mediaDetailsClose').click(); true")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-id=ordinary-online].media-open').click(); true")
        try await wait(web, "!busy && el('mediaItemMenu').hidden")
        XCTAssertEqual(fixture.played, ["ordinary-online"])
    }

    func testMediaDetailsLinksAreSelectableAndOnlyOpenWebAddressesOnClick() async throws {
        let fixture = TaxonomyLibraryFixture()
        let source = "https://example.org/watch?v=42&lang=zh#part"
        fixture.assets = [[
            "asset_uuid": "links", "volume_id": "disk", "status": "offline",
            "title": "短片 <样片>", "relative_path": "短片 & 样片.mp4",
            "sources": [["source_url": source], ["post_title": "原文 http://example.org/post。"],
                        ["source_url": "file:///tmp/movie"], ["source_url": "javascript:alert(1)"],
                        ["platform": "<img src=x>"]]
        ]]
        let web = fixture.page(position: ["tab": "media", "mediaAvailability": "all"])
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "!!document.querySelector('.media-open[data-id=links]')")
        _ = try await web.evaluateJavaScript("document.querySelector('.media-open[data-id=links]').click(); true")
        let links = try await web.evaluateJavaScript("""
            window.detailLinks = [...document.querySelectorAll('#mediaDetailsFields [role=link]')];
            detailLinks.filter(a => a.tabIndex === 0 && getComputedStyle(a).webkitUserSelect === 'text')
                .map(a => a.textContent)
            """)
        XCTAssertEqual(links as? [String], [source, "http://example.org/post"])
        let text = try await web.evaluateJavaScript("el('mediaDetailsFields').lastElementChild.textContent")
        XCTAssertEqual(text as? String, "\(source)\n原文 http://example.org/post。\nfile:///tmp/movie\njavascript:alert(1)\n<img src=x>")
        let selected = try await web.evaluateJavaScript("""
            window.getSelection().selectAllChildren(detailLinks[0]);
            detailLinks[0].dispatchEvent(new MouseEvent('click', {bubbles:true, detail:1}));
            window.getSelection().toString()
            """)
        XCTAssertEqual(selected as? String, source)
        XCTAssertTrue(fixture.openedMediaLinks.isEmpty)
        _ = try await web.evaluateJavaScript("""
            detailLinks[0].dispatchEvent(new MouseEvent('mousedown', {bubbles:true, detail:1}));
            detailLinks[0].dispatchEvent(new MouseEvent('click', {bubbles:true, detail:1}));
            detailLinks[1].dispatchEvent(new KeyboardEvent('keydown', {bubbles:true, key:'Enter'}));
            true
            """)
        XCTAssertEqual(fixture.openedMediaLinks, [source, "http://example.org/post"])
        let stillOpen = try await web.evaluateJavaScript("el('mediaDetails').open")
        XCTAssertEqual(stillOpen as? Bool, true)
        XCTAssertTrue(fixture.played.isEmpty)
    }

    func testSourceDiskShowsCachedMediaUntilItsArchiveReplacesIt() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.volumes.append(["volume_id": "old-volume", "legacy_volume_id": "old-volume",
                                "label": "Legacy disk", "online": false, "legacy_pending_count": 1])
        fixture.assets.append(["asset_uuid": "offline-preview", "title": "Original title", "display_title": "旧中文片名",
                               "volume_id": "old-volume", "relative_path": "X/old.mp4", "status": "offline", "legacy_pending": true,
                               "metadata": ["legacy_frame": ["id": "cached-id", "collection": "旧片源", "thumbnail_cached": true],
                                            "content_rating": ["status": "sensitive"]]])
        let web = fixture.page(view: "sources")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("""
            HTMLDialogElement.prototype.showModal = function(){ this.open = true };
            HTMLDialogElement.prototype.close = function(){ this.open = false };
            refresh(); true
            """)
        try await wait(web, """
            loaded && new URL(location.href).searchParams.get('view') === 'sources' && tab === 'sources' &&
            !!document.querySelector('[data-action=show-library-volume][data-id=old-volume]')
            """)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=show-library-volume][data-id=old-volume]').click(); true")
        for _ in 0..<20 where fixture.shownLibraryVolumeIDs.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fixture.shownLibraryVolumeIDs, ["old-volume"])
        let mainWeb = fixture.page()
        defer { mainWeb.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(mainWeb, "typeof refresh === 'function'")
        _ = try await mainWeb.evaluateJavaScript("refresh(); true")
        try await wait(mainWeb, "loaded && tab === 'media'")
        _ = try await mainWeb.evaluateJavaScript("window.dispatchEvent(new CustomEvent('mora-show-library-volume', {detail:{id:'old-volume'}})); true")
        try await wait(mainWeb, """
            document.querySelector('.media-disk-scope b')?.textContent === 'Legacy disk' &&
            document.querySelectorAll('#view .media-item').length === 1 &&
            !document.querySelector('#view [data-action=play], #view input[type=checkbox]')
            """)
        _ = try await mainWeb.evaluateJavaScript("document.querySelector('[data-id=offline-preview].media-open').click(); true")
        try await wait(mainWeb, """
            document.querySelector('#mediaDetails').open &&
            el('mediaDetailsAvailability').textContent === '离线视频' &&
            el('mediaDetailsOriginal').hidden &&
            document.querySelector('#mediaDetailsTitle').textContent === '旧中文片名' &&
            document.querySelector('#mediaDetailsFields').textContent.includes('X/old.mp4') &&
            !document.querySelector('#mediaDetailsImage').hidden &&
            getComputedStyle(document.querySelector('#mediaDetailsImage')).filter.includes('blur(9px)')
            """)

        fixture.volumes[1] = ["volume_id": "new-volume", "legacy_volume_id": "old-volume", "label": "Legacy disk", "online": true]
        fixture.assets[fixture.assets.count - 1] = [
            "asset_uuid": "archived", "title": "已核对媒体", "volume_id": "new-volume", "status": "online"
        ]
        _ = try await mainWeb.evaluateJavaScript("document.querySelector('#mediaDetailsClose').click(); refresh(); true")
        try await wait(mainWeb, "document.querySelector('#view .empty')?.textContent === '没有匹配的离线媒体'")
        let emptyMessageIsCentered = """
            (() => {
                const panel = document.querySelector('#view');
                const toolbar = document.querySelector('.media-results-bar');
                const message = document.querySelector('#mediaListing .empty');
                if (!toolbar || !message) return false;
                const selection = document.createRange();
                selection.selectNodeContents(message);
                const text = selection.getBoundingClientRect();
                const view = panel.getBoundingClientRect();
                const top = toolbar.getBoundingClientRect().bottom + parseFloat(getComputedStyle(toolbar).marginBottom);
                const bottom = view.bottom - parseFloat(getComputedStyle(panel).paddingBottom);
                return Math.abs(view.bottom - innerHeight) < 1 &&
                    Math.abs((text.left + text.right - view.left - view.right) / 2) < 3 &&
                    Math.abs((text.top + text.bottom - top - bottom) / 2) < 3;
            })()
            """
        try await wait(mainWeb, emptyMessageIsCentered)
        _ = try await mainWeb.evaluateJavaScript("el('mediaSidebarToggle').click(); true")
        try await wait(mainWeb, emptyMessageIsCentered)
        _ = try await mainWeb.evaluateJavaScript("document.querySelector('[data-action=media-availability][data-id=online]').click(); true")
        try await wait(mainWeb, """
            document.querySelector('.media-disk-scope b')?.textContent === 'Legacy disk' &&
            document.querySelectorAll('#view .media-item').length === 1 &&
            !!document.querySelector('[data-action=play][data-id=archived]:enabled')
            """)
    }

    func testXOverviewGroupsAuthorsAndShowsNewDownloadsFirstWithinEachAuthor() async throws {
        let fixture = TaxonomyLibraryFixture()
        func clip(_ id: String, author: String, downloadedAt: String? = nil) -> [String: Any] {
            var row: [String: Any] = [
                "asset_uuid": id, "title": id, "status": "online", "volume_id": "disk",
                "relative_path": "\(id).mp4",
                "browse_path": [["id": "x.com", "title": "X.com"], ["id": author, "title": "@\(author)"]]
            ]
            if let downloadedAt { row["metadata"] = ["timestamps": ["downloaded_at": downloadedAt]] }
            return row
        }
        fixture.assets = [
            clip("alpha-older", author: "alpha", downloadedAt: "2026-11-23T06:00:00Z"),
            clip("beta-new", author: "beta", downloadedAt: "2026-11-26T06:00:00Z"),
            clip("alpha-new", author: "alpha", downloadedAt: "2026-11-25T06:00:00Z"),
            clip("alpha-undated", author: "alpha")
        ]
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded && Boolean(findLibraryEntry('path/x.com'))")
        _ = try await web.evaluateJavaScript("navigateLibrary('media', 'path/x.com'); true")
        let ids = try await web.evaluateJavaScript(
            "[...document.querySelectorAll('#mediaResults [data-asset-id]')].filter(node => node.matches('.media-item')).map(node => node.dataset.assetId)"
        ) as? [String]
        XCTAssertEqual(ids, ["alpha-new", "alpha-older", "alpha-undated", "beta-new"])
        _ = try await web.evaluateJavaScript("navigateLibrary('media', 'path/x.com/alpha'); true")
        let authorIDs = try await web.evaluateJavaScript(
            "[...document.querySelectorAll('#mediaResults .media-item')].map(node => node.dataset.assetId)"
        ) as? [String]
        XCTAssertEqual(authorIDs, ["alpha-new", "alpha-older", "alpha-undated"])
    }

    func testNestedAuthorLibraryUsesTheSelectedTitleLanguage() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.assets.append([
            "asset_uuid": "x-clip", "title": "Original video title", "volume_id": "disk", "status": "offline",
            "localized_titles": ["original": "Original video title", "zh": "保存的中文片名"],
            "browse_path": [
                ["id": "x.com", "title": "X.com"], ["id": "author", "title": "@Example"],
                ["id": "clips", "title": "Clips", "title_zh": "短片"]
            ],
            "legacy_pending": true, "metadata": ["legacy_frame": ["id": "cached-id"]]
        ])
        for (language, title, path) in [
            ("zh-Hans", "保存的中文片名", "媒体库|X.com|@Example|短片"),
            ("en", "Original video title", "Media Library|X.com|@Example|Clips"),
        ] {
            let web = fixture.page(language: language)
            defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
            try await wait(web, "typeof refresh === 'function'")
            _ = try await web.evaluateJavaScript("refresh(); true")
            try await wait(web, "loaded")
            _ = try await web.evaluateJavaScript("""
                document.querySelector('[data-tab=media]').click();
                document.querySelector('[data-action=media-availability][data-id=offline]').click();
                document.querySelector('[data-action=media-layout][aria-checked=true]').click();
                for (const id of ['path/x.com','path/x.com/author','path/x.com/author/clips']) {
                    document.querySelector(`#mediaTree [data-action=media-tree-go][data-id="${id}"]`).click();
                }
                true
                """)
            try await wait(web, "document.querySelector('#view .row.media-item .desc b')?.textContent === '\(title)'")
            let breadcrumb = try await web.evaluateJavaScript("""
                Array.from(document.querySelectorAll('#mediaBreadcrumbs li'), item => item.lastElementChild.textContent).join('|')
                """) as? String
            XCTAssertEqual(breadcrumb, path)
            try await wait(web, """
                document.querySelector('#mediaTree [aria-current=page]')?.dataset.id === 'path/x.com/author/clips'
                """)
            _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout][aria-checked=false]').click(); true")
            try await wait(web, "document.querySelector('#view .media-poster-title')?.textContent === '\(title)'")
            try await wait(web, """
                getComputedStyle(document.querySelector('#view .series-list')).gridTemplateColumns.split(' ').length >= 3 &&
                document.querySelector('#view .media-poster-title').getAttribute('title') === '\(title)'
                """)
            _ = try await web.evaluateJavaScript("""
                document.querySelector('#mediaBreadcrumbs [data-id="path/x.com/author"]').click(); true
                """)
            try await wait(web, "document.querySelector('#view h1')?.textContent === '@Example'")

            _ = try await web.evaluateJavaScript("""
                document.querySelector('#mediaTree [data-action=media-tree-branch][data-id="path/x.com/author"]').click();
                true
                """)
            try await wait(web, """
                !document.querySelector('#mediaTree [data-action=media-tree-go][data-id="path/x.com/author/clips"]') &&
                document.querySelector('#view h1')?.textContent === '@Example'
                """)
            _ = try await web.evaluateJavaScript("""
                document.querySelector('#mediaTree [data-action=media-tree-branch][data-id="path/x.com/author"]').click();
                document.querySelector('#mediaTree [data-action=media-tree-go][data-id="path/x.com/author/clips"]').click();
                document.querySelector('#mediaSidebarToggle').click();
                true
                """)
            try await wait(web, """
                document.querySelector('#mediaSidebar')?.hidden &&
                document.querySelector('#view').getBoundingClientRect().left === 0 &&
                document.querySelector('#view .media-file-card .desc b')?.textContent === '\(title)'
                """)
            _ = try await web.evaluateJavaScript("document.querySelector('#mediaSidebarToggle').click(); true")
            try await wait(web, """
                document.querySelector('#view').getBoundingClientRect().left > 0 &&
                document.querySelector('#mediaTree [aria-current=page]')?.dataset.id === 'path/x.com/author/clips'
                """)
        }
    }

    func testCardThumbnailsLoadOnVisibilityAndAreReusedAcrossLayouts() async throws {
        let fixture = TaxonomyLibraryFixture()
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC"
        fixture.assets[fixture.assets.count - 1]["status"] = "online"
        fixture.posters["solo-film"] = pixel
        fixture.posters["flac-cover"] = pixel
        fixture.posters["bad-poster"] = "data:image/png;base64,bm90LWEtcG5n"
        fixture.assets += [
            ["asset_uuid": "flac-cover", "title": "Lossless audio", "status": "online",
             "relative_path": "Song.FLAC", "metadata": ["file": ["extension": ".FLAC"]]],
            ["asset_uuid": "bad-poster", "title": "Corrupt preview", "status": "online", "relative_path": "Movie.mkv"],
            ["asset_uuid": "generic", "title": "Other file", "status": "online", "relative_path": "Other.xyz"],
        ]
        let web = fixture.page(simulatePosterVisibility: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        try await wait(web, """
            (() => {
                const video = document.querySelector('[data-poster-id=solo-film]');
                const audio = document.querySelector('[data-poster-id=solo-track]');
                return video?.dataset.posterKind === 'video' && audio?.dataset.posterKind === 'audio' &&
                    video.querySelector('img').hidden && !audio.querySelector('.media-poster-fallback').hidden &&
                    audio.querySelector('.media-poster-title').textContent === '红楼梦独奏' &&
                    audio.querySelector('.media-poster-kind').textContent === '音频' &&
                    audio.querySelector('.media-poster-format').textContent === 'MP3' &&
                    getComputedStyle(audio.closest('article').querySelector('.media-original-details')).display === 'none' &&
                    getComputedStyle(audio.closest('article').querySelector('.media-lettered-details')).display !== 'none' &&
                    document.querySelector('[data-poster-id=flac-cover] .media-poster-format')?.textContent === 'FLAC' &&
                    document.querySelector('[data-poster-kind=file][data-poster-format=xyz] .media-poster-format')?.textContent === 'XYZ' &&
                    Math.abs(audio.clientWidth / audio.clientHeight - 16/9) < 0.03 &&
                    Math.abs(video.clientHeight - audio.clientHeight) <= 1;
            })()
            """)
        XCTAssertTrue(fixture.posterRequests.isEmpty)
        _ = try await web.evaluateJavaScript("showTestPosters(['solo-film','solo-track','flac-cover','bad-poster']); true")
        try await wait(web, """
            !document.querySelector('[data-poster-id=solo-film] img').hidden &&
            !document.querySelector('[data-poster-id=flac-cover] img').hidden &&
            document.querySelector('[data-poster-id=flac-cover] .media-poster-fallback').hidden &&
            getComputedStyle(document.querySelector('[data-poster-id=flac-cover]').closest('article')
                .querySelector('.media-original-details')).display !== 'none' &&
            getComputedStyle(document.querySelector('[data-poster-id=flac-cover]').closest('article')
                .querySelector('.media-lettered-details')).display === 'none' &&
            !document.querySelector('[data-poster-id=solo-track] .media-poster-fallback').hidden &&
            !document.querySelector('[data-poster-id=bad-poster] .media-poster-fallback').hidden &&
            document.querySelector('[data-poster-id=bad-poster] img').getAttribute('src') === null
            """)
        let expected = [Set(["solo-film", "solo-track", "flac-cover", "bad-poster"])]
        XCTAssertEqual(fixture.posterRequests.map { Set($0) }, expected)
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout][aria-checked=true]').click(); true")
        try await wait(web, "!document.querySelector('.media-poster')")
        _ = try await web.evaluateJavaScript("document.querySelector('[data-action=media-layout][aria-checked=false]').click(); true")
        try await wait(web, "!document.querySelector('[data-poster-id=solo-film] img')?.hidden")
        XCTAssertEqual(fixture.posterRequests.map { Set($0) }, expected)
        fixture.posters["bad-poster"] = pixel
        fixture.videoPosterRevision = "generated"
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "localPosterRevision === 'generated'")
        _ = try await web.evaluateJavaScript("showTestPosters(['bad-poster']); true")
        try await wait(web, "Boolean(document.querySelector('[data-poster-id=bad-poster].has-preview-image'))")
        XCTAssertEqual(fixture.posterRequests.last, ["bad-poster"])
    }

    func testNativeCoverBlurUpdateAppliesToLibraryAndFavoritesAcrossLaunches() async throws {
        let fixture = TaxonomyLibraryFixture()
        fixture.cloudConnected = true
        fixture.assets = [["asset_uuid": "cover", "relative_path": "cover.mp4", "title": "Cover",
                           "status": "online", "is_favorite": true]]
        let web = fixture.page()
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        try await wait(web, "getComputedStyle(document.querySelector('#mediaResults .media-poster img')).filter === 'blur(9px)'")
        fixture.savedBlurRadius = 17
        _ = try await web.evaluateJavaScript("window.setMoraCoverBlur(17, true); true")
        let applied = "getComputedStyle(document.querySelector('#mediaResults .media-poster img')).filter === 'blur(17px)'"
        try await wait(web, applied)
        _ = try await web.evaluateJavaScript("document.querySelector('#mediaTree [data-id=\"smart:favorites\"]').click(); true")
        try await wait(web, "el('view').querySelector('h1').textContent === '我的收藏' && " + applied)
        _ = try await web.evaluateJavaScript("el('previewBlur').click(); true")
        try await wait(web, "getComputedStyle(document.querySelector('#mediaResults .media-poster img')).filter === 'none'")
        fixture.savedBlurRadius = 20
        _ = try await web.evaluateJavaScript("window.setMoraCoverBlur(20, true); true")
        let currentFilter = try await web.evaluateJavaScript(
            "getComputedStyle(document.querySelector('#mediaResults .media-poster img')).filter"
        ) as? String
        XCTAssertEqual(currentFilter, "blur(20px)")
        let enabled = try await web.evaluateJavaScript("el('previewBlur').getAttribute('aria-checked')") as? String
        XCTAssertEqual(enabled, "true")

        _ = try await web.evaluateJavaScript("document.querySelector('[data-tab=cloud]').click(); true")
        try await wait(web, "Boolean(document.querySelector('#cloudItems [data-action=cloud-folder]'))")
        _ = try await web.evaluateJavaScript("document.querySelector('#cloudItems [data-action=cloud-folder]').click(); true")
        try await wait(web, """
            document.querySelector('#cloudTools #previewBlur')?.getAttribute('aria-checked') === 'true' &&
            getComputedStyle(document.querySelector('#cloudItems .media-poster img')).filter === 'blur(20px)'
            """)

        let newSession = TaxonomyLibraryFixture()
        newSession.savedBlurRadius = fixture.savedBlurRadius
        newSession.assets = fixture.assets
        let relaunched = newSession.page()
        defer { relaunched.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(relaunched, "typeof refresh === 'function'")
        _ = try await relaunched.evaluateJavaScript("refresh(); true")
        try await wait(relaunched, "el('previewBlur').getAttribute('aria-checked') === 'true' && " +
                       "getComputedStyle(document.querySelector('#mediaResults .media-poster img')).filter === 'blur(20px)'")
    }

    func testPreviewBlurAppliesAcrossRatingsAndResetsForNewSessions() async throws {
        let fixture = TaxonomyLibraryFixture()
        let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOYGagPAAKgARqBhHXPAAAAAElFTkSuQmCC"
        fixture.assets[fixture.assets.count - 1]["status"] = "online"
        fixture.assets[fixture.assets.count - 1]["sources"] = [["possibly_sensitive": true]]
        fixture.assets.append(["asset_uuid": "reviewed", "title": "Reviewed", "volume_id": "disk", "status": "online",
                               "relative_path": "checked.mp4", "content_rating": ["manual": true, "status": "safe"],
                               "sources": [["possibly_sensitive": true]]])
        fixture.posters = ["solo-film": pixel, "reviewed": pixel]
        let web = fixture.page(simulatePosterVisibility: true)
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(web, "typeof refresh === 'function'")
        _ = try await web.evaluateJavaScript("refresh(); true")
        try await wait(web, "loaded")
        _ = try await web.evaluateJavaScript("""
            document.querySelector('[data-tab=media]').click();
            showTestPosters(['solo-film','reviewed']); true
            """)
        try await wait(web, """
            el('previewBlur').getAttribute('aria-checked') === 'true' &&
            document.querySelector('[data-poster-id=solo-film] img').naturalWidth === 1 &&
            getComputedStyle(document.querySelector('[data-poster-id=solo-film] img')).filter.includes('blur(9px)') &&
            getComputedStyle(document.querySelector('[data-poster-id=reviewed] img')).filter === 'blur(9px)'
            """)
        _ = try await web.evaluateJavaScript("el('previewBlur').click(); true")
        try await wait(web, """
            el('previewBlur').getAttribute('aria-checked') === 'false' &&
            document.querySelector('[data-poster-id=solo-film] img').naturalWidth === 1 &&
            getComputedStyle(document.querySelector('[data-poster-id=solo-film] img')).filter === 'none'
            """)
        XCTAssertEqual(fixture.savedBlurPreference, false)
        XCTAssertEqual(fixture.posterRequests.count, 1)

        let reopened = fixture.page(language: "en", simulatePosterVisibility: true)
        defer { reopened.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page) }
        try await wait(reopened, """
            typeof refresh === 'function' && el('previewBlur').getAttribute('aria-label') === 'Blur previews' &&
            el('previewBlur').getAttribute('aria-checked') === 'false' && !document.documentElement.classList.contains('nsfw-protected')
            """)
        _ = try await reopened.evaluateJavaScript("document.querySelector('[data-tab=media]').click(); true")
        _ = try await reopened.evaluateJavaScript("el('previewBlur').click(); true")
        try await wait(reopened, "el('previewBlur').getAttribute('aria-checked') === 'true'")
        XCTAssertEqual(fixture.savedBlurPreference, true)
        let fresh = TaxonomyLibraryFixture().page()
        try await wait(fresh, "el('previewBlur').getAttribute('aria-checked') === 'true' && document.documentElement.classList.contains('nsfw-protected')")
    }
}
