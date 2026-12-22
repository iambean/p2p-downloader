import Foundation
import P2PCore
import SwiftUI
import WebKit

@MainActor
enum YouTubeVerificationStore {
    static var activeProfileID: UUID? {
        let state=FrameProfile.queue
        let marker = state.appendingPathComponent("runtime/youtube-session/webkit-enabled")
        guard let bytes = try? Data(contentsOf: marker),
              let selection = try? JSONDecoder().decode(YouTubeSession.self, from: bytes),
              let identifier = selection.profileID,
              let uuid = UUID(uuidString: identifier), uuid != zeroUUID else { return nil }
        return uuid
    }

    private static let zeroUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    static let legacyProfileKey = "verifiedYouTubeWebKitProfile"

    static func store(for identifier: UUID?) -> WKWebsiteDataStore {
        if #available(macOS 14.0, *), let identifier {
            return WKWebsiteDataStore(forIdentifier: identifier)
        }
        return .default()
    }

    static func currentCookies() async -> [YouTubeSessionCookie] {
        let profile = activeProfileID
        if #unavailable(macOS 14.0), let profile,
           UserDefaults.standard.string(forKey: legacyProfileKey) != profile.uuidString {
            // An interrupted legacy-store promotion must not attach the old identity.
            return []
        }
        return await currentCookies(from: store(for: profile))
    }

    static func currentCookies(from store: WKWebsiteDataStore) async -> [YouTubeSessionCookie] {
        await store.httpCookieStore.allCookies().compactMap(YouTubeSessionCookie.init(cookie:))
    }

    static func beginAccountSwitch() -> YouTubeAccountCandidate { YouTubeAccountCandidate() }

    static func clearWebsiteData(profileID: UUID?) async {
        let store = store(for: profileID)
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        let relevant = records.filter { r in
            let name = r.displayName.lowercased()
            return ["youtube.com", "google.com", "youtu.be"].contains { name == $0 || name.hasSuffix("." + $0) }
        }
        await store.removeData(ofTypes: types, for: relevant)
        UserDefaults.standard.removeObject(forKey: legacyProfileKey)
    }
}

/// The active WebKit profile is never edited while the official sign-in page
/// is open. The backend selects the candidate only after testing this video.
@MainActor
final class YouTubeAccountCandidate {
    let id = UUID()
    private let previousProfileID = YouTubeVerificationStore.activeProfileID
    let store: WKWebsiteDataStore
    private var legacySelection: [HTTPCookie] = []

    init() {
        if #available(macOS 14.0, *) {
            store = WKWebsiteDataStore(forIdentifier: id)
        } else {
            store = .nonPersistent()
        }
    }

    func cookies() async -> [YouTubeSessionCookie] {
        let scoped = await store.httpCookieStore.allCookies().filter { YouTubeSessionCookie(cookie: $0) != nil }
        if #unavailable(macOS 14.0) { legacySelection = scoped }
        return scoped.compactMap(YouTubeSessionCookie.init(cookie:))
    }

    func finish() async -> Bool {
        guard YouTubeVerificationStore.activeProfileID == id else { return false }
        if #available(macOS 14.0, *) {
            // The candidate is already the durable profile. Retire only the
            // previous Mora-owned website data after backend confirmation.
            if YouTubeVerificationStore.activeProfileID == id {
                await YouTubeVerificationStore.clearWebsiteData(profileID: previousProfileID)
                if let previousProfileID, previousProfileID != id {
                    try? await WKWebsiteDataStore.remove(forIdentifier: previousProfileID)
                }
            }
            return true
        }
        guard !legacySelection.isEmpty else { return false }
        defer { legacySelection.removeAll() }
        let target = WKWebsiteDataStore.default()
        await YouTubeVerificationStore.clearWebsiteData(profileID: nil)
        for cookie in legacySelection { await target.httpCookieStore.setCookie(cookie) }
        let persisted = await target.httpCookieStore.allCookies()
        guard legacySelection.allSatisfy({ expected in
            persisted.contains { $0.domain == expected.domain && $0.path == expected.path &&
                $0.name == expected.name && $0.value == expected.value }
        }) else { return false }
        UserDefaults.standard.set(id.uuidString, forKey: YouTubeVerificationStore.legacyProfileKey)
        return true
    }

    func discard() async {
        guard YouTubeVerificationStore.activeProfileID != id else { return }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types)
        await store.removeData(ofTypes: types, for: records)
        if #available(macOS 14.0, *) { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
    }
}

struct YouTubeVerificationSheet: View {
    @ObservedObject var model: AppModel
    @StateObject private var browser = YouTubeVerificationController()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.l.text(model.switchCandidate == nil ? "在 Mora 中验证 YouTube" : "切换 Google 账号"))
                        .font(.system(size: 20, weight: .medium, design: .serif))
                    Text(model.l.text(model.switchCandidate == nil
                                      ? "在页面中完成登录或人机验证。完成后点击下方按钮，返回 Mora 重试。"
                                      : "在 Google 页面选择账号并返回 YouTube。验证通过后，正在下载的 YouTube 视频会保留进度并重新排队。"))
                        .font(.system(size: 12)).foregroundStyle(MoraStyle.muted)
                }
                Spacer()
                Button { model.dismissYouTubeVerification() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(MoraStyle.muted)
                    .disabled(model.isBusy).accessibilityLabel(model.l.text("取消"))
            }
            HStack(spacing: 8) {
                Button { browser.goBack() } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel(model.l.text("后退")).disabled(!browser.canGoBack)
                Button { browser.goForward() } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel(model.l.text("前进")).disabled(!browser.canGoForward)
                Button { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel(model.l.text("重新载入页面"))
                Image(systemName: "lock.fill").font(.system(size: 10))
                Text(browser.currentHost ?? model.youtubeVerificationURL.host ?? "www.youtube.com")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(MoraStyle.muted)
                Spacer()
            }.buttonStyle(.plain).foregroundStyle(MoraStyle.muted)
            YouTubeWebView(url: model.youtubeVerificationURL,
                           dataStore: model.switchCandidate?.store ?? YouTubeVerificationStore.store(for: YouTubeVerificationStore.activeProfileID),
                           controller: browser) { message in
                model.youtubeVerificationError = message
            }
            .id(model.switchCandidate?.id.uuidString ?? "default-youtube-profile")
            .frame(minWidth: 480, minHeight: 220, maxHeight: .infinity)
            if let error = model.youtubeVerificationError {
                Text(model.visibleText(error)).font(.system(size: 12))
                    .foregroundStyle(MoraStyle.coral)
                if let diagnostic = model.youtubeVerificationDiagnostic {
                    DiagnosticButton(detail: error, diagnostic: diagnostic, model: model)
                }
            }
            HStack {
                Spacer()
                Button(model.l.text("取消")) { model.dismissYouTubeVerification() }
                    .buttonStyle(.bordered).disabled(model.isBusy)
                Button(model.l.text(model.isBusy ? "正在检查会话…" : (model.switchCandidate == nil ? "完成验证" : "验证并切换账号"))) {
                    model.finishYouTubeVerification()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy)
            }
        }
        .padding(22)
        .frame(minWidth: 620, minHeight: 460, maxHeight: .infinity)
        .background(MoraStyle.ink)
        .foregroundStyle(MoraStyle.paper)
        .tint(MoraStyle.coral)
        .preferredColorScheme(.dark)
    }
}

private struct YouTubeWebView: NSViewRepresentable {
    let url: URL
    let dataStore: WKWebsiteDataStore
    @ObservedObject var controller: YouTubeVerificationController
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onError: onError) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        let view = FrameWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        context.coordinator.requestedURL = url
        view.load(URLRequest(url: url))
        context.coordinator.controller = controller
        controller.attach(view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.onError = onError
        context.coordinator.controller = controller
        if context.coordinator.requestedURL != url {
            context.coordinator.requestedURL = url
            view.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var requestedURL: URL?
        var controller: YouTubeVerificationController?
        weak var webView: WKWebView?
        var onError: (String) -> Void

        init(onError: @escaping (String) -> Void) {
            self.onError = onError
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url, Self.isAllowedNavigation(url) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            controller?.update(from: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            controller?.update(from: webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            report(error)
        }

        private func report(_ error: Error) {
            let underlying = error as NSError
            guard !(underlying.domain == NSURLErrorDomain && underlying.code == NSURLErrorCancelled) else { return }
            let cleaned = error.localizedDescription
                .components(separatedBy: .controlCharacters).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            onError(String(cleaned.prefix(600)))
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard let url = navigationAction.request.url, Self.isAllowedNavigation(url) else { return nil }
            webView.load(URLRequest(url: url))
            return nil
        }

        private static func isAllowedNavigation(_ url: URL) -> Bool {
            guard url.scheme?.lowercased() == "https",
                  url.user == nil,
                  url.password == nil,
                  url.port == nil || url.port == 443,
                  let rawHost = url.host?.lowercased() else { return false }
            let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let allowed = host == "youtube.com" || host.hasSuffix(".youtube.com") ||
                host == "youtu.be" || host == "www.youtu.be" ||
                host == "google.com" || host.hasSuffix(".google.com")
            return allowed
        }
    }
}

final class YouTubeVerificationController: ObservableObject {
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var currentURL: URL?
    var currentHost: String? { currentURL?.host?.lowercased() }
    weak var webView: WKWebView?

    func attach(_ view: WKWebView) {
        webView = view
        update(from: view)
    }

    func update(from view: WKWebView) {
        canGoBack = view.canGoBack
        canGoForward = view.canGoForward
        currentURL = view.url
    }

    func goBack() { webView?.goBack(); if let webView { update(from: webView) } }
    func goForward() { webView?.goForward(); if let webView { update(from: webView) } }
    func reload() { webView?.reload() }
}
