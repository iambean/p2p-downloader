import AppKit
import Combine
import Foundation
import SwiftUI
import WebKit
import P2PCore

enum FrameArchive {
    struct Failure: LocalizedError {
        var detail: String
        var errorDescription: String? { detail }
    }

    static var pythonPath: String? { PythonRuntime.path }

    static func componentRoot(containing module: String) -> URL? {
        guard let root=Bundle.main.resourceURL?.appendingPathComponent("p2p"),
              FileManager.default.fileExists(atPath:root.appendingPathComponent(module).path) else{return nil}
        return root
    }
}

@MainActor
enum FrameCommand {
    private static var isQuitting = false

    static func request(_ action: String) async throws -> [String: Any] {
        guard !isQuitting else { throw CancellationError() }
        guard ["start", "stop", "status"].contains(action) else {
            throw FrameArchive.Failure(detail: "不支持的 Frame 服务操作：\(action)")
        }
        return try await FrameShare.shared.request(action)
    }

    static func closeForQuit() async throws {
        isQuitting=true
        _ = try await FrameShare.shared.request("stop")
    }

}

@MainActor
final class FrameLibrarySession {
    var position = LibraryBrowsingPosition.startup(saved: LibraryBrowsingPosition.load())
}

struct FrameLibraryView: NSViewRepresentable {
    let model: AppModel
    let session: FrameLibrarySession
    var isSourceManager = false
    var revealLibrary: () -> Void = {}
    let openSettings: @MainActor (MoraSettingsPane, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, session: session, isSourceManager: isSourceManager, openSettings: openSettings)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        var clientOptions="window.moraEmbedded=true;"
        if model.archiveStatus.frozen {clientOptions+="window.moraFrozen=true;"}
        config.userContentController.addUserScript(WKUserScript(source:clientOptions,injectionTime:.atDocumentStart,forMainFrameOnly:true))
        let data = isSourceManager ? nil : try? JSONEncoder().encode(session.position)
        let initial = data.map { String(decoding: $0, as: UTF8.self) } ?? "null"
        config.userContentController.addUserScript(WKUserScript(source: """
            window.moraLibraryPosition = \(initial);
            window.moraCoverBlurRadius = \(model.coverBlur.radius);
            window.moraBlursSensitivePreviews = \(model.coverBlur.enabled);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "frameArchive")
        let web = FrameWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        model.frame.classic=web
        web.setValue(false, forKey: "drawsBackground")
        if let file = Coordinator.file {
            var components = URLComponents(url: file, resolvingAgainstBaseURL: false)!
            var query = [URLQueryItem(name: "lang", value: model.l.language.rawValue)]
            if isSourceManager { query.append(URLQueryItem(name: "view", value: "sources")) }
            components.queryItems = query
            web.loadFileURL(components.url!, allowingReadAccessTo: file.deletingLastPathComponent())
        }
        if isSourceManager {
            FrameLibraryWindowManager.shared.registerSourceWebView(web)
        } else {
            FrameLibraryWindowManager.shared.registerMainWebView(web, revealLibrary: revealLibrary)
        }
        context.coordinator.observeCoverBlur(in: web)
        return web
    }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        if !coordinator.isSourceManager { FrameCloudDrive.shared.cancelAllFolderMenus() }
        MoraMediaPlayer.endLibraryDrag(from: web)
        coordinator.coverBlurObservation?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "frameArchive", contentWorld: .page)
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        static var file: URL? { Bundle.main.url(forResource: "library", withExtension: "html", subdirectory: "FrameLibrary") }
        let model: AppModel
        let localization: L10n
        let session: FrameLibrarySession
        let isSourceManager: Bool
        let openSettings: @MainActor (MoraSettingsPane, Bool) -> Void
        fileprivate var coverBlurObservation: AnyCancellable?
        private var demo: Bool { model.demo }
        init(model: AppModel, session: FrameLibrarySession, isSourceManager: Bool,
             openSettings: @escaping @MainActor (MoraSettingsPane, Bool) -> Void) {
            self.model = model
            self.openSettings = openSettings
            self.isSourceManager = isSourceManager
            localization = model.l
            self.session = session
        }

        func observeCoverBlur(in web: WKWebView) {
            coverBlurObservation = model.$coverBlur.sink { [weak self, weak web] settings in
                guard let web, !web.isLoading else { return }
                self?.applyCoverBlur(settings, in: web)
            }
        }

        private func applyCoverBlur(_ settings: CoverBlurSettings, in web: WKWebView) {
            web.evaluateJavaScript("window.setMoraCoverBlur?.(\(settings.radius), \(settings.enabled))")
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            model.frame.showLegacy()
            applyCoverBlur(model.coverBlur, in: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            decisionHandler(action.targetFrame?.isMainFrame == true && url?.isFileURL == true && url?.path == Self.file?.path ? .allow : .cancel)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.isFileURL == true,
                  message.frameInfo.request.url?.path == Self.file?.path,
                  let request = message.body as? [String: Any], let method = request["method"] as? String else {
                replyHandler(nil, "Invalid library request"); return
            }
            let params = request["params"] as? [String: Any] ?? [:]
            if method == "saveLibraryPosition" {
                do {
                    session.position = try LibraryBrowsingPosition.decode(params)
                    replyHandler(true,nil)
                } catch { replyHandler(nil,localization.text(error.localizedDescription)) }
                return
            }
            model.frame.classicRequest(method,params,replyHandler)
        }
    }
}
