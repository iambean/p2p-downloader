import AppKit
import P2PCore
import SwiftUI
import WebKit

@MainActor
final class FrameLibraryWindowManager: NSObject, NSWindowDelegate {
    static let shared = FrameLibraryWindowManager()

    private var window: NSWindow?
    private weak var mainWebView: WKWebView?
    private weak var sourceWebView: WKWebView?
    private var revealLibrary: (() -> Void)?

    func registerMainWebView(_ webView: WKWebView, revealLibrary: @escaping () -> Void) {
        mainWebView = webView
        self.revealLibrary = revealLibrary
    }

    func registerSourceWebView(_ webView: WKWebView) {
        sourceWebView = webView
    }

    func cloudAccountChanged() {
        mainWebView?.evaluateJavaScript("window.moraCloudAccountChanged?.()")
    }

    func aiProviderChanged(_ provider: String) {
        guard let web = sourceWebView else { return }
        Task { [weak web] in
            _ = try? await web?.callAsyncJavaScript("window.setMoraAIProvider?.(provider);",
                                                   arguments: ["provider": provider], in: nil, contentWorld: .page)
        }
    }

    func open(model: AppModel, openSettings: @escaping @MainActor (MoraSettingsPane, Bool) -> Void) {
        let panel: NSWindow
        if let window {
            panel = window
        } else {
            panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            panel.identifier = NSUserInterfaceItemIdentifier("FrameSourceManager")
            panel.title = model.l.text("Frame · 片源管理")
            panel.isReleasedWhenClosed = false
            panel.contentMinSize = NSSize(width: 720, height: 560)
            panel.collectionBehavior = [.fullScreenPrimary]
            panel.delegate = self
            panel.contentView = NSHostingView(rootView: FrameLibraryView(
                model: model, session: FrameLibrarySession(),
                isSourceManager: true, openSettings: openSettings))
            panel.center()
            panel.setFrameAutosaveName("FrameSourceManager")
            window = panel
        }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showLibraryVolume(_ id: String) async throws {
        guard let web = mainWebView, let mainWindow = web.window else {
            throw FrameArchive.Failure(detail: "无法打开媒体库。")
        }
        revealLibrary?()
        if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        _ = try await web.callAsyncJavaScript(
            "window.dispatchEvent(new CustomEvent('mora-show-library-volume', {detail: {id}}));",
            arguments: ["id": id], in: nil, contentWorld: .page)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        window = nil
    }
}
